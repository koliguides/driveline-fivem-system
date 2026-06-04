--[[============================================================================
    DRIVELINE — server/banking.lua
    Banking brain. Reads/writes the FRAMEWORK's money via the bridge (never our
    own balance). Server resolves every amount; the phone only sends intents.
    lib.callback endpoints, rate-limited, parameterized SQL via the ledger.
============================================================================]]

local Bridge = Nexus.Bridge
local Ledger = Nexus.Ledger

Nexus.Banking = Nexus.Banking or {}

local function reasonBlocked(reason)
    if not reason then return false end
    for _, b in ipairs(Config.Banking.feed.feedReasonBlocklist or {}) do
        if reason:find(b, 1, true) then return true end
    end
    return false
end

-- ----------------------------------------------------------------------------
-- Overview: balances + name + first page of the activity feed.
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:bankOverview', function(source)
    if not Nexus.RateLimit.check(source, 'bank:openApp') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end

    return {
        ok    = true,
        name  = Bridge.GetCharName(source),
        bank  = Bridge.GetMoney(source, Config.Accounts.bank) or 0,
        cash  = Bridge.GetMoney(source, Config.Accounts.cash) or 0,
        feed  = Ledger.getFeed(ownerId, 1),
    }
end)

-- ----------------------------------------------------------------------------
-- Paginated feed.
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:bankFeed', function(source, data)
    if not Nexus.RateLimit.check(source, 'generic') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end
    return { ok = true, feed = Ledger.getFeed(ownerId, data and data.page or 1) }
end)

-- ----------------------------------------------------------------------------
-- Player-to-player bank transfer. `target` is the recipient's OWNER id
-- (QB citizenid / ESX identifier) — the brain never names a framework column.
-- Saga: debit sender -> credit recipient -> on failure refund sender.
--
-- Owner-keyed core: identical for online players (the *ByOwner money ops route
-- to the live source automatically) AND exercisable headless in the test
-- harness. Recipient existence goes through Bridge.OwnerExists so it is correct
-- on every framework (the old hardcoded `players`/`citizenid` query broke ESX).
-- ----------------------------------------------------------------------------
function Nexus.Banking.transfer(ownerId, data)
    if type(ownerId) ~= 'string' then return { ok = false, error = 'no_identity' } end
    if not Config.Banking.transfers.enabled then return { ok = false, error = 'generic' } end

    -- Server-side amount validation (client value is never trusted) ----------
    local amount = Nexus.Util.sanitizeAmount(data and data.amount)
    if not amount then return { ok = false, error = 'invalid_amount' } end
    local t = Config.Banking.transfers
    if amount < t.minAmount or amount > t.maxAmount then return { ok = false, error = 'invalid_amount' } end

    -- Resolve + validate recipient -------------------------------------------
    local target = data and data.target
    if type(target) ~= 'string' or target == '' then return { ok = false, error = 'invalid_target' } end
    if target == ownerId then return { ok = false, error = 'invalid_target' } end
    if not Bridge.OwnerExists(target) then return { ok = false, error = 'invalid_target' } end

    local targetSrc = Bridge.GetSource(target)
    if t.requireOnline and not targetSrc then return { ok = false, error = 'target_offline' } end

    -- Fees (server-computed) -------------------------------------------------
    local fee = math.floor((amount * (t.feePercent or 0) / 100) + (t.feeFlat or 0))
    local totalDebit = amount + fee

    local bankBal = Bridge.GetMoneyByOwner(ownerId, Config.Accounts.bank) or 0
    if bankBal < totalDebit then return { ok = false, error = 'not_enough_bank' } end

    -- Execute: debit sender first --------------------------------------------
    local removed = Bridge.RemoveMoneyByOwner(ownerId, Config.Accounts.bank, totalDebit, Ledger.internalReason('transfer_out'))
    if not removed then return { ok = false, error = 'not_enough_bank' } end

    -- Credit recipient (online API or offline DB). On failure, refund sender.
    local credited = Bridge.AddMoneyByOwner(target, Config.Accounts.bank, amount, Ledger.internalReason('transfer_in'))
    if not credited then
        Bridge.AddMoneyByOwner(ownerId, Config.Accounts.bank, totalDebit, Ledger.internalReason('transfer_refund'))
        return { ok = false, error = 'generic' }
    end

    -- Sender display name: real name if online, else the owner id (offline/test).
    local senderSrc  = Bridge.GetSource(ownerId)
    local senderName = (senderSrc and Bridge.GetCharName(senderSrc)) or ownerId

    -- Ledger (our richer rows; framework hook skips these via internal reason)
    local newBal = bankBal - totalDebit
    Ledger.write({ ownerId = ownerId, account = Config.Accounts.bank, direction = 'debit', amount = amount,
        category = 'transfer_out', title = locale('ledger.transfer_out', target), counterparty = target,
        balanceAfter = newBal, source = 'nexus' })
    if fee > 0 then
        Ledger.write({ ownerId = ownerId, account = Config.Accounts.bank, direction = 'debit', amount = fee,
            category = 'transfer_fee', title = locale('ledger.transfer_fee'), source = 'nexus' })
    end
    Ledger.write({ ownerId = target, account = Config.Accounts.bank, direction = 'credit', amount = amount,
        category = 'transfer_in', title = locale('ledger.transfer_in', senderName), counterparty = ownerId,
        source = 'nexus' })

    -- Notify recipient if online.
    if targetSrc then
        TriggerClientEvent('nexus:cl:notify', targetSrc, {
            title = locale('notify.title', Config.Brand),
            content = locale('notify.transfer_received', Nexus.Util.formatMoney(amount), senderName),
        })
    end

    return { ok = true, newBalance = newBal, fee = fee }
end

lib.callback.register('nexus:sv:bankTransfer', function(source, data)
    if not Nexus.RateLimit.check(source, 'bank:transfer') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end
    return Nexus.Banking.transfer(ownerId, data)
end)

-- ----------------------------------------------------------------------------
-- Honest feed: mirror framework money-change events (shops/jobs/drugs), but
-- skip our own internal moves (we already wrote richer rows for those).
-- ----------------------------------------------------------------------------
CreateThread(function()
    if not Bridge.ready then return end

    if Config.Banking.feed.subscribeFrameworkMoney then
        Bridge.RegisterMoneyChange(function(src, moneyType, amount, op, reason)
            if op == 'set' then return end                       -- can't infer credit/debit
            if reasonBlocked(reason) then return end             -- our own moves
            if not Nexus.Util.validAccount(moneyType) then return end
            local a = Nexus.Util.sanitizeAmount(amount)
            if not a then return end
            local ownerId = Bridge.GetOwnerId(src)
            if not ownerId then return end
            Ledger.write({
                ownerId   = ownerId,
                account   = moneyType,
                direction = (op == 'remove') and 'debit' or 'credit',
                amount    = a,
                category  = 'external',
                title     = locale('ledger.external', reason or 'Transaction'),
                source    = 'framework',
            })
        end)
    end

    Ledger.prune()
end)
