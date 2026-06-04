--[[============================================================================
    DRIVELINE — server/finance.lua
    The hero loop: finance a car in Banking -> it lands in the Garage -> weekly
    auto-payments pull from the bank -> miss them -> repossession.

    Authority + safety:
      - Server computes EVERY amount from config + the loan row. The client only
        picks a catalog car / term / down payment (all server-validated).
      - The scheduler is DB-timestamp driven (next_due_at), so it is restart-safe
        and offline-capable; nothing lives in an in-memory timer.
      - `cycle` is an optimistic lock: charge money, then finalize WHERE cycle=<old>.
        If a concurrent path (scheduler tick vs manual "pay now") already advanced
        the cycle, our finalize affects 0 rows and we REFUND — so no double charge.
      - Repossession never deletes a car that is currently out/being driven.
============================================================================]]

Nexus = Nexus or {}
Nexus.Finance = Nexus.Finance or {}
local F = Nexus.Finance

local Bridge = Nexus.Bridge
local Ledger = Nexus.Ledger
local BANK   = Config.Accounts.bank
local SECONDS_PER_YEAR = 31557600 -- 365.25 days

-- ----------------------------------------------------------------------------
-- helpers
-- ----------------------------------------------------------------------------
local function catalogEntry(model)
    if type(model) ~= 'string' then return nil end
    for _, e in ipairs(Nexus.Settings.get('catalog')) do
        if e.model == model then return e end
    end
    return nil
end

local function defaultDeliveryGarage()
    local garages = Nexus.Settings.get('garages')
    for key, g in pairs(garages) do
        if g.type == 'public' then return key end
    end
    return (next(garages))
end

--- Simple-interest amortisation. Returns principal, total repayable, per-payment.
--- Exposed on F so the headless test harness can assert the math directly.
function F.quote(price, term, down)
    local principal = price - down
    local perInterval = (Config.Finance.loan.aprPercent / 100) * (Config.Finance.billing.intervalSeconds / SECONDS_PER_YEAR)
    local interest = math.floor(principal * perInterval * term + 0.5)
    local total = principal + interest
    local payment = math.max(1, math.ceil(total / term))
    return principal, total, payment, perInterval
end

local PLATE_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789'
local function generatePlate()
    for _ = 1, 12 do
        local p = {}
        for i = 1, 8 do
            local n = math.random(1, #PLATE_CHARS)
            p[i] = PLATE_CHARS:sub(n, n)
        end
        local plate = table.concat(p)
        if Bridge.IsPlateFree(plate) then return plate end
    end
    return nil
end

local function notify(ownerId, content)
    local src = Bridge.GetSource(ownerId)
    if src then
        TriggerClientEvent('nexus:cl:notify', src, { title = locale('notify.title', Config.Brand), content = content })
        TriggerClientEvent('nexus:cl:push', src, Nexus.Apps and Nexus.Apps.bank or 'nexus_bank', { action = 'refresh' })
    end
end

-- ----------------------------------------------------------------------------
-- Payment finalisation (optimistic lock). Returns applied(bool), paidOff(bool).
-- ----------------------------------------------------------------------------
local function finalizePayment(loan, paidAmount)
    local newBalance = loan.balance_remaining - paidAmount
    if newBalance < 0 then newBalance = 0 end
    local paidOff = newBalance <= 0
    local affected = MySQL.update.await(
        'UPDATE nexus_loans SET balance_remaining = ?, payments_made = payments_made + 1, missed_count = 0, '
        .. 'cycle = cycle + 1, last_payment_at = NOW(), next_due_at = DATE_ADD(next_due_at, INTERVAL ? SECOND), '
        .. "status = ? WHERE id = ? AND cycle = ? AND status = 'active'",
        { newBalance, loan.interval_seconds, paidOff and 'paid' or 'active', loan.id, loan.cycle }) or 0
    return affected > 0, paidOff, newBalance
end

-- ----------------------------------------------------------------------------
-- Repossession
-- ----------------------------------------------------------------------------
function F.seize(loanId, ref, ownerId, vehicleLabel)
    local repo = Config.Finance.enforcement.repo
    if repo.deleteVehicle then
        Bridge.DeleteVehicleRow(ref)
    else
        Bridge.SetVehicleOwner(ref, repo.reassignTo or 'REPO')
        Bridge.SetVehicleStateByRef(ref, 1)
    end
    MySQL.update.await("UPDATE nexus_loans SET status = 'repossessed', cycle = cycle + 1 WHERE id = ?", { loanId })
    notify(ownerId, locale('notify.loan_repo', vehicleLabel or 'vehicle'))
end

--- Called when a loan first crosses into repo_pending. Seizes immediately only
--- if the car is NOT out (state 0 = being driven). Otherwise it is seized when
--- the player next stores it (handleStoreSeize).
function F.repossess(loan)
    local veh = Bridge.GetVehicleByRef(loan.vehicle_ref)
    if not veh then
        MySQL.update.await("UPDATE nexus_loans SET status = 'repossessed' WHERE id = ?", { loan.id })
        return
    end
    if veh.state ~= 0 and Config.Finance.enforcement.repo.seizeStoredImmediately then
        F.seize(loan.id, loan.vehicle_ref, loan.owner_id, loan.vehicle)
    end
end

-- ----------------------------------------------------------------------------
-- Charge one due loan (scheduler path).
-- ----------------------------------------------------------------------------
function F.charge(loan)
    local pay = math.min(loan.payment_amount, loan.balance_remaining)
    pay = Nexus.Util.sanitizeAmount(pay)
    if not pay then return end

    local online = Bridge.GetSource(loan.owner_id) ~= nil

    -- Offline + owner opted out of offline charging: defer one interval, no strike.
    if not online and not Config.Finance.enforcement.chargeOfflinePlayers then
        MySQL.update.await(
            'UPDATE nexus_loans SET next_due_at = DATE_ADD(next_due_at, INTERVAL ? SECOND), cycle = cycle + 1 '
            .. "WHERE id = ? AND cycle = ? AND status = 'active'",
            { loan.interval_seconds, loan.id, loan.cycle })
        return
    end

    local charged = Bridge.RemoveMoneyByOwner(loan.owner_id, BANK, pay, Ledger.internalReason('loan_payment'))
    if charged then
        local applied, paidOff = finalizePayment(loan, pay)
        if not applied then
            -- Lost the cycle race (manual pay happened). Refund and move on.
            Bridge.AddMoneyByOwner(loan.owner_id, BANK, pay, Ledger.internalReason('loan_refund'))
            return
        end
        Ledger.write({ ownerId = loan.owner_id, account = BANK, direction = 'debit', amount = pay,
            category = paidOff and 'loan_payoff' or 'loan_payment',
            title = locale(paidOff and 'ledger.loan_payoff' or 'ledger.loan_payment', loan.vehicle or 'vehicle'),
            referenceId = tostring(loan.id), source = 'nexus' })
        notify(loan.owner_id, paidOff
            and locale('notify.loan_payoff', loan.vehicle or 'vehicle')
            or  locale('notify.loan_paid', Nexus.Util.formatMoney(pay), loan.vehicle or 'vehicle'))
    else
        F.miss(loan)
    end
end

function F.miss(loan)
    local newMissed = loan.missed_count + 1
    local repo = newMissed >= Config.Finance.enforcement.maxStrikes
    local affected = MySQL.update.await(
        'UPDATE nexus_loans SET missed_count = missed_count + 1, cycle = cycle + 1, '
        .. 'next_due_at = DATE_ADD(next_due_at, INTERVAL ? SECOND), status = ? '
        .. "WHERE id = ? AND cycle = ? AND status = 'active'",
        { Config.Finance.billing.graceSeconds, repo and 'repo_pending' or 'active', loan.id, loan.cycle }) or 0
    if affected == 0 then return end

    if repo then
        loan.status = 'repo_pending'
        F.repossess(loan)
        notify(loan.owner_id, locale('notify.loan_repo_pending', loan.vehicle or 'vehicle'))
    else
        notify(loan.owner_id, locale('notify.loan_missed', loan.vehicle or 'vehicle',
            newMissed, Config.Finance.enforcement.maxStrikes))
    end
end

-- ----------------------------------------------------------------------------
-- Scheduler: DB-timestamp driven. Single sleeping thread + reconcile-on-start.
-- _processing guards reconcile/tick overlap; the cycle lock guards everything else.
-- ----------------------------------------------------------------------------
function F.processDue()
    if F._processing then return end
    F._processing = true
    local ok, err = pcall(function()
        local batch = Config.Finance.billing.batchSize or 50
        local guard = 0
        while guard < 40 do
            guard = guard + 1
            local due = MySQL.query.await(
                'SELECT id, owner_id, vehicle_ref, plate, vehicle, payment_amount, balance_remaining, '
                .. 'missed_count, cycle, interval_seconds FROM nexus_loans '
                .. "WHERE status = 'active' AND next_due_at <= NOW() ORDER BY next_due_at ASC LIMIT ?", { batch }) or {}
            if #due == 0 then break end
            for _, loan in ipairs(due) do F.charge(loan) end
            if #due < batch then break end
        end
    end)
    F._processing = false
    if not ok then Nexus.warn('finance processDue error:', err) end
end

-- ----------------------------------------------------------------------------
-- Garage hooks (consumed by server/garage.lua at runtime)
-- ----------------------------------------------------------------------------
function F.isRetrieveBlocked(ref)
    return MySQL.scalar.await(
        "SELECT 1 FROM nexus_loans WHERE vehicle_ref = ? AND status = 'repo_pending' LIMIT 1", { tostring(ref) }) ~= nil
end

function F.handleStoreSeize(ref, ownerId)
    local loan = MySQL.single.await(
        "SELECT id, vehicle FROM nexus_loans WHERE vehicle_ref = ? AND status = 'repo_pending' LIMIT 1", { tostring(ref) })
    if not loan then return false end
    F.seize(loan.id, ref, ownerId, loan.vehicle)
    return true
end

-- ----------------------------------------------------------------------------
-- Callbacks: catalog, apply, list, pay
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:financeCatalog', function(source)
    if not Nexus.RateLimit.check(source, 'generic') then return { ok = false, error = 'rate_limited' } end
    return {
        ok = true,
        catalog = Nexus.Settings.get('catalog'),
        downMin = Config.Finance.loan.downPaymentMin,
        apr = Config.Finance.loan.aprPercent,
        term = Config.Finance.loan.defaultTermPayments,
        minTerm = Config.Finance.loan.minTermPayments,
        maxTerm = Config.Finance.loan.maxTermPayments,
        intervalSeconds = Config.Finance.billing.intervalSeconds, -- lets the UI show an accurate estimate
    }
end)

lib.callback.register('nexus:sv:loansList', function(source)
    if not Nexus.RateLimit.check(source, 'generic') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end
    local loans = MySQL.query.await(
        'SELECT id, vehicle, plate, balance_remaining, payment_amount, payments_made, term_payments, '
        .. 'missed_count, status, UNIX_TIMESTAMP(next_due_at) AS due FROM nexus_loans '
        .. "WHERE owner_id = ? AND status IN ('active','repo_pending') ORDER BY id DESC", { ownerId }) or {}
    return { ok = true, loans = loans }
end)

--- Owner-keyed loan application core (testable headless; identical online).
function F.applyLoan(ownerId, data)
    if not Config.Finance.enabled then return { ok = false, error = 'generic' } end
    if type(ownerId) ~= 'string' then return { ok = false, error = 'no_identity' } end

    local entry = catalogEntry(data and data.model)
    if not entry then return { ok = false, error = 'generic' } end
    local price = entry.price

    -- Active-loan cap.
    local active = MySQL.scalar.await(
        "SELECT COUNT(*) FROM nexus_loans WHERE owner_id = ? AND status IN ('active','repo_pending')", { ownerId }) or 0
    if active >= Config.Finance.loan.maxActiveLoans then return { ok = false, error = 'loan_limit' } end

    -- Term (server-clamped).
    local L = Config.Finance.loan
    local term = math.floor(tonumber(data and data.term) or L.defaultTermPayments)
    if term < L.minTermPayments then term = L.minTermPayments end
    if term > L.maxTermPayments then term = L.maxTermPayments end

    -- Down payment: enforce minimum, cap below full price.
    local downMin = math.ceil(price * L.downPaymentMin)
    local down = Nexus.Util.sanitizeAmount(data and data.downPayment) or downMin
    if down < downMin then down = downMin end
    if down > price - 1 then down = price - 1 end

    local principal, total, payment, perInterval = F.quote(price, term, down)
    if principal < L.minPrincipal or principal > L.maxPrincipal then
        return { ok = false, error = 'loan_principal_range',
            args = { Nexus.Util.formatMoney(L.minPrincipal), Nexus.Util.formatMoney(L.maxPrincipal) } }
    end

    -- Affordability check up front (NOT a debit yet).
    if (Bridge.GetMoneyByOwner(ownerId, BANK) or 0) < down then return { ok = false, error = 'not_enough_bank' } end

    -- Create the car FIRST. If the framework's vehicle store can't (e.g. ESX,
    -- whose vehicle layer is pending), we bail before touching any money — no
    -- debit, no refund dance.
    local plate = generatePlate()
    if not plate then return { ok = false, error = 'generic' } end
    -- The adapter builds the right storage (QB: vehicle col + stock mods; ESX:
    -- props JSON with the model). It returns an opaque ref (row id or plate).
    local ref = Bridge.CreateOwnedVehicle({
        ownerId = ownerId, model = entry.model, hash = GetHashKey(entry.model),
        plate = plate, garage = defaultDeliveryGarage(),
    })
    if not ref then return { ok = false, error = 'generic' } end

    -- Now charge the down payment. If it fails, roll the car back.
    if not Bridge.RemoveMoneyByOwner(ownerId, BANK, down, Ledger.internalReason('loan_down_payment')) then
        Bridge.DeleteVehicleRow(ref)
        return { ok = false, error = 'not_enough_bank' }
    end

    local loanId = MySQL.insert.await(
        'INSERT INTO nexus_loans (owner_id, framework, vehicle_ref, plate, vehicle, principal, balance_remaining, '
        .. 'payment_amount, interest_rate, term_payments, payments_made, interval_seconds, next_due_at, missed_count, cycle, status) '
        .. "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, DATE_ADD(NOW(), INTERVAL ? SECOND), 0, 0, 'active')",
        { ownerId, Bridge.framework, ref, plate, entry.model, principal, total, payment, perInterval,
          term, Config.Finance.billing.intervalSeconds, Config.Finance.billing.intervalSeconds })

    -- If the loan row failed to insert, roll back BOTH the down payment and the
    -- car so the player never ends up with a financed car that has no loan.
    if not loanId then
        Bridge.AddMoneyByOwner(ownerId, BANK, down, Ledger.internalReason('loan_refund'))
        Bridge.DeleteVehicleRow(ref)
        return { ok = false, error = 'generic' }
    end

    Ledger.write({ ownerId = ownerId, account = BANK, direction = 'debit', amount = down,
        category = 'loan_down_payment', title = locale('ledger.loan_down_payment', entry.label or entry.model),
        referenceId = tostring(loanId), source = 'nexus' })

    notify(ownerId, locale('notify.loan_approved', entry.label or entry.model))
    return {
        ok = true, plate = plate, vehicle = entry.label or entry.model,
        paymentAmount = payment, balanceRemaining = total, principal = principal, term = term,
    }
end

lib.callback.register('nexus:sv:loanApply', function(source, data)
    if not Nexus.RateLimit.check(source, 'finance:apply') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end
    return F.applyLoan(ownerId, data)
end)

--- Owner-keyed manual "pay now" core (testable headless; identical online).
function F.payLoan(ownerId, data)
    if type(ownerId) ~= 'string' then return { ok = false, error = 'no_identity' } end

    local loanId = tonumber(data and data.loanId)
    if not loanId then return { ok = false, error = 'generic' } end

    local loan = MySQL.single.await(
        'SELECT id, owner_id, vehicle, payment_amount, balance_remaining, cycle, interval_seconds '
        .. "FROM nexus_loans WHERE id = ? AND owner_id = ? AND status = 'active' LIMIT 1", { loanId, ownerId })
    if not loan then return { ok = false, error = 'generic' } end

    local pay = math.min(loan.payment_amount, loan.balance_remaining)
    if (Bridge.GetMoneyByOwner(ownerId, BANK) or 0) < pay then return { ok = false, error = 'not_enough_bank' } end
    if not Bridge.RemoveMoneyByOwner(ownerId, BANK, pay, Ledger.internalReason('loan_payment')) then
        return { ok = false, error = 'not_enough_bank' }
    end

    local applied, paidOff, newBal = finalizePayment(loan, pay)
    if not applied then
        -- Cycle race with the scheduler — refund, ask them to retry.
        Bridge.AddMoneyByOwner(ownerId, BANK, pay, Ledger.internalReason('loan_refund'))
        return { ok = false, error = 'generic' }
    end

    Ledger.write({ ownerId = ownerId, account = BANK, direction = 'debit', amount = pay,
        category = paidOff and 'loan_payoff' or 'loan_payment',
        title = locale(paidOff and 'ledger.loan_payoff' or 'ledger.loan_payment', loan.vehicle or 'vehicle'),
        referenceId = tostring(loan.id), source = 'nexus' })

    if paidOff then notify(ownerId, locale('notify.loan_payoff', loan.vehicle or 'vehicle')) end
    return { ok = true, newBalance = newBal, paidOff = paidOff, paymentAmount = pay }
end

lib.callback.register('nexus:sv:loanPay', function(source, data)
    if not Nexus.RateLimit.check(source, 'finance:pay') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end
    return F.payLoan(ownerId, data)
end)

-- ----------------------------------------------------------------------------
-- Exports so trade/vehicleshop scripts can respect "non-transferable while financed".
-- ----------------------------------------------------------------------------
exports('IsVehicleFinanced', function(ref)
    if not Config.Finance.lockTransferWhileFinanced then return false end
    return MySQL.scalar.await(
        "SELECT 1 FROM nexus_loans WHERE vehicle_ref = ? AND status IN ('active','repo_pending') LIMIT 1",
        { tostring(ref) }) ~= nil
end)

-- ----------------------------------------------------------------------------
-- Boot the scheduler.
-- ----------------------------------------------------------------------------
CreateThread(function()
    local tries = 0
    while not Bridge.ready and tries < 200 do Wait(100); tries = tries + 1 end
    if not Bridge.ready or not Config.Finance.enabled then return end

    Wait(2000) -- let the DB + framework settle on boot
    if Config.Finance.billing.reconcileOnStart then
        Nexus.log('Finance: reconcile-on-start processing overdue loans…')
        F.processDue()
    end

    local interval = (Config.Finance.billing.tickSeconds or 60) * 1000
    while true do
        Wait(interval)
        F.processDue()
    end
end)
