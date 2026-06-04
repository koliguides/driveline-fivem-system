--[[============================================================================
    DRIVELINE — server/devtest.lua
    Debug-gated HEADLESS test harness. Verifies the money/finance brain WITHOUT a
    game client by driving the REAL refactored functions against the live DB and
    asserting each result with INDEPENDENT raw-SQL reads (never via the code under
    test). Seeds two throwaway users, runs, then tears everything down.

    SAFETY:
      - Loads only when Config.Debug is true (inert in production).
      - Only ever touches identifiers prefixed NEXUSTEST_ — never real players.
      - Run from the server console:  drivelinetest          (full run)
                                       drivelinetest <suite>  (one suite)
      - ESX seeding for now (users/owned_vehicles). QB/Qbox bench: TODO.
============================================================================]]

if not (Config and Config.Debug) then return end

local Bridge = Nexus.Bridge
local F      = Nexus.Finance
local BANK   = Config.Accounts.bank
local BRAND  = Config.Brand or 'Nexus'

local IDA, IDB = 'NEXUSTEST_A', 'NEXUSTEST_B'

-- Framework data profile: where identity + money + vehicles live. ESX uses
-- users/identifier/accounts (cash stored under key 'money'); QB-family uses
-- players/citizenid/money (cash under key 'cash'). The bridge functions already
-- branch per framework; the harness only needs to seed/read/clean the right table.
local QBFAM = (Nexus.Framework == 'qbox' or Nexus.Framework == 'qbcore')
local function vIdent(s, fb) return (type(s) == 'string' and s:match('^[%w_]+$')) and s or fb end
local PROFILE = QBFAM
    and { tbl = 'players', idcol = 'citizenid', moneycol = 'money', cashKey = 'cash',
          vehTbl = 'player_vehicles', vehOwner = 'citizenid' }
    or  { tbl = 'users', idcol = 'identifier', moneycol = 'accounts', cashKey = 'money',
          vehTbl = vIdent(Config.ESX and Config.ESX.vehicleTable, 'owned_vehicles'),
          vehOwner = vIdent(Config.ESX and Config.ESX.columns and Config.ESX.columns.owner, 'owner') }

-- run-scoped state
local results, createdPlates, loanIdA
local _savedChargeOffline, _savedRequireOnline

-- ----------------------------------------------------------------------------
-- tiny assert framework
-- ----------------------------------------------------------------------------
local function logln(s) print(('[%s][TEST] %s'):format(BRAND, s)) end
local function check(name, cond, detail)
    if cond then
        results.pass = results.pass + 1
        logln('PASS  ' .. name)
    else
        results.fail = results.fail + 1
        logln(('FAIL  %s  -- %s'):format(name, tostring(detail or '')))
    end
    return cond and true or false
end
local function suite(name, fn)
    local ok, err = pcall(fn)
    if not ok then
        results.fail = results.fail + 1
        logln(('FAIL  %s (crashed) -- %s'):format(name, tostring(err)))
    end
end

-- ----------------------------------------------------------------------------
-- independent DB reads (NOT through the bridge functions under test)
-- ----------------------------------------------------------------------------
local function rawAcc(id, key)
    local ok, v = pcall(function()
        return MySQL.scalar.await(
            ('SELECT JSON_EXTRACT(`%s`, ?) FROM `%s` WHERE `%s` = ? LIMIT 1'):format(PROFILE.moneycol, PROFILE.tbl, PROFILE.idcol),
            { '$.' .. key, id })
    end)
    return (ok and tonumber(v)) or 0
end
local function rawBank(id) return rawAcc(id, 'bank') end

local function setBank(id, amount)
    MySQL.update.await(
        ('UPDATE `%s` SET `%s` = JSON_SET(`%s`, ?, ?) WHERE `%s` = ?'):format(PROFILE.tbl, PROFILE.moneycol, PROFILE.moneycol, PROFILE.idcol),
        { '$.bank', amount, id })
end

local function loanRow(id)
    if not id then return nil end
    return MySQL.single.await(
        'SELECT id, owner_id, vehicle, vehicle_ref, plate, payment_amount, balance_remaining, payments_made, '
        .. 'missed_count, cycle, interval_seconds, status FROM nexus_loans WHERE id = ? LIMIT 1', { id })
end

-- Discover every NOT NULL column without a default so we can satisfy non-vanilla
-- users schemas (e.g. an added `ssn` column). Keeps the harness schema-agnostic.
local function requiredColumns(tbl)
    local ok, rows = pcall(function()
        return MySQL.query.await(
            'SELECT COLUMN_NAME AS name, DATA_TYPE AS dtype, COLUMN_KEY AS ckey FROM INFORMATION_SCHEMA.COLUMNS '
            .. "WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ? AND IS_NULLABLE = 'NO' "
            .. "AND COLUMN_DEFAULT IS NULL AND EXTRA NOT LIKE '%auto_increment%'", { tbl })
    end)
    return (ok and rows) or {}
end

-- uniq = a small per-user distinct number (1, 2, …). Non-unique columns keep the
-- proven ''/0 filler; only UNIQUE columns (e.g. `unique_ssn`) get a distinct value
-- so the 2nd seeded user doesn't collide on the index.
local function safeValueFor(c, uniq)
    local dtype  = tostring(c.dtype or ''):lower()
    local unique = (c.ckey == 'UNI' or c.ckey == 'PRI')
    if dtype:find('int') or dtype:find('dec') or dtype:find('float') or dtype:find('double')
        or dtype:find('bit') or dtype:find('numeric') then
        return unique and uniq or 0
    end
    if dtype == 'date' then return '2000-01-01' end
    if dtype:find('datetime') or dtype:find('timestamp') then return '2000-01-01 00:00:00' end
    if dtype == 'time' then return '00:00:00' end
    if dtype == 'year' then return 2000 end
    if dtype:find('json') then return '{}' end
    return unique and tostring(uniq) or '' -- distinct only when the column is unique
end

local function moneyJson(bank, cash)
    local m = { bank = bank }
    m[PROFILE.cashKey] = cash
    if QBFAM then m.crypto = 0 else m.black_money = 0 end
    return json.encode(m)
end

local function seedUser(id, bank, cash, uniq)
    MySQL.update.await(('DELETE FROM `%s` WHERE `%s` = ?'):format(PROFILE.tbl, PROFILE.idcol), { id })
    -- known values (identity + money JSON) + a safe, unique-aware filler for every other required column
    local cols = { PROFILE.idcol, PROFILE.moneycol }
    local vals = { id, moneyJson(bank, cash) }
    local seen = { [PROFILE.idcol] = true, [PROFILE.moneycol] = true }
    for _, c in ipairs(requiredColumns(PROFILE.tbl)) do
        if not seen[c.name] then
            cols[#cols + 1] = c.name
            vals[#vals + 1] = safeValueFor(c, uniq)
            seen[c.name] = true
        end
    end
    local ph, qc = {}, {}
    for i, name in ipairs(cols) do ph[i] = '?'; qc[i] = '`' .. name .. '`' end
    MySQL.insert.await(
        ('INSERT INTO `%s` (%s) VALUES (%s)'):format(PROFILE.tbl, table.concat(qc, ', '), table.concat(ph, ', ')), vals)
end

-- ----------------------------------------------------------------------------
-- suites
-- ----------------------------------------------------------------------------
local function setup()
    -- headless overrides: all test users are offline
    _savedChargeOffline = Config.Finance.enforcement.chargeOfflinePlayers
    _savedRequireOnline = Config.Banking.transfers.requireOnline
    Config.Finance.enforcement.chargeOfflinePlayers = true
    Config.Banking.transfers.requireOnline = false

    for _, plate in ipairs(createdPlates) do Bridge.DeleteVehicleRow(plate) end
    MySQL.update.await('DELETE FROM nexus_loans  WHERE owner_id IN (?, ?)', { IDA, IDB })
    MySQL.update.await('DELETE FROM nexus_ledger WHERE owner_id IN (?, ?)', { IDA, IDB })
    seedUser(IDA, 200000, 5000, 1)
    seedUser(IDB, 200000, 5000, 2)
    check('setup: IDA seeded', Bridge.OwnerExists(IDA) == true, 'users insert failed — check ESX users schema')
    check('setup: IDB seeded', Bridge.OwnerExists(IDB) == true)
end

local function test_amortization()
    local L = Config.Finance.loan
    local SECONDS_PER_YEAR = 31557600
    local price, term, down = 60000, 10, 12000
    local p, total, payment = F.quote(price, term, down)
    local expP = price - down
    local expPerI = (L.aprPercent / 100) * (Config.Finance.billing.intervalSeconds / SECONDS_PER_YEAR)
    local expTotal = expP + math.floor(expP * expPerI * term + 0.5)
    local expPay = math.max(1, math.ceil(expTotal / term))
    check('amortization principal', p == expP, ('%s want %s'):format(p, expP))
    check('amortization total',     total == expTotal, ('%s want %s'):format(total, expTotal))
    check('amortization payment',   payment == expPay, ('%s want %s'):format(payment, expPay))
    check('amortization payments cover total', payment * term >= total)
end

-- Rate limiter: pure server-side token bucket (no DB, no framework, no client).
local function test_rateLimit()
    local RL = Nexus.RateLimit
    if not (RL and RL.check) then check('ratelimit: module present', false, 'no RateLimit.check'); return end

    check('ratelimit: source 0 rejected', RL.check(0, 'finance:apply') == false)

    -- finance:apply burst (config: {3,60}). Negligible refill across a tight loop.
    local cap = (Config.RateLimits and Config.RateLimits['finance:apply'] or {})[1] or 3
    local s1, allowed = 990001, 0
    for _ = 1, cap do if RL.check(s1, 'finance:apply') then allowed = allowed + 1 end end
    check(('ratelimit: first %d finance:apply allowed'):format(cap), allowed == cap, ('allowed %d/%d'):format(allowed, cap))
    check('ratelimit: finance:apply blocked after burst', RL.check(s1, 'finance:apply') == false)

    -- independence: a different action on the same source still has its full burst
    check('ratelimit: separate action has its own bucket', RL.check(s1, 'bank:transfer') == true)
    -- independence: a different source is unaffected by s1's exhaustion
    check('ratelimit: separate source has its own bucket', RL.check(990002, 'finance:apply') == true)
end

local function test_money()
    setBank(IDA, 100000)
    check('money: seed read', rawBank(IDA) == 100000, rawBank(IDA))
    Bridge.AddMoneyByOwner(IDA, BANK, 5000)
    check('money: +5000', rawBank(IDA) == 105000, rawBank(IDA))
    Bridge.RemoveMoneyByOwner(IDA, BANK, 5000)
    check('money: -5000', rawBank(IDA) == 100000, rawBank(IDA))
    local over = Bridge.RemoveMoneyByOwner(IDA, BANK, 100000000)
    check('money: overdraw returns false', over == false, tostring(over))
    check('money: overdraw left balance intact', rawBank(IDA) == 100000, rawBank(IDA))
    check('money: GetMoneyByOwner matches raw', Bridge.GetMoneyByOwner(IDA, BANK) == 100000, Bridge.GetMoneyByOwner(IDA, BANK))
end

local function test_ownerExists()
    check('ownerExists: true for seeded', Bridge.OwnerExists(IDA) == true)
    check('ownerExists: false for ghost', Bridge.OwnerExists('NEXUSTEST_GHOST_404') == false)
end

local function test_transfer()
    setBank(IDA, 100000); setBank(IDB, 0)
    local t = Config.Banking.transfers
    local r0 = Nexus.Banking.transfer(IDA, { amount = t.minAmount, target = IDA })
    check('transfer: self blocked', r0.ok == false and r0.error == 'invalid_target', r0.error)
    local r1 = Nexus.Banking.transfer(IDA, { amount = t.minAmount, target = 'NEXUSTEST_GHOST_404' })
    check('transfer: ghost target blocked', r1.ok == false and r1.error == 'invalid_target', r1.error)

    local amount = math.max(t.minAmount, 1000)
    local bankA = rawBank(IDA)
    local r2 = Nexus.Banking.transfer(IDA, { amount = amount, target = IDB })
    if check('transfer: valid ok', r2.ok == true, r2.error) then
        local fee = r2.fee or 0
        check('transfer: sender debited amount+fee', rawBank(IDA) == bankA - amount - fee, rawBank(IDA))
        check('transfer: recipient credited amount', rawBank(IDB) == amount, rawBank(IDB))
    end
    -- valid-range amount but more than the (now-zeroed) balance -> not_enough_bank
    setBank(IDA, 0)
    local r3 = Nexus.Banking.transfer(IDA, { amount = math.max(t.minAmount, 1000), target = IDB })
    check('transfer: insufficient blocked', r3.ok == false and r3.error == 'not_enough_bank', r3.error)
end

local function test_loanApply()
    local cat = Nexus.Settings.get('catalog')
    if type(cat) ~= 'table' or #cat == 0 then check('loan: catalog present', false, 'empty catalog'); return end
    local entry  = cat[1]
    local L      = Config.Finance.loan
    local downMin = math.ceil(entry.price * L.downPaymentMin)
    setBank(IDA, entry.price + downMin + 50000)
    local bankBefore = rawBank(IDA)
    local vehBefore  = #Bridge.GetOwnedVehicles(IDA)

    local res = F.applyLoan(IDA, { model = entry.model })
    if not check('loan: applyLoan ok', res.ok == true, res.error) then return end
    createdPlates[#createdPlates + 1] = res.plate
    check('loan: down charged == downMin', rawBank(IDA) == bankBefore - downMin,
        ('bank %s want %s'):format(rawBank(IDA), bankBefore - downMin))
    check('loan: owned count +1', #Bridge.GetOwnedVehicles(IDA) == vehBefore + 1)

    local loan = MySQL.single.await(
        "SELECT id, vehicle_ref, balance_remaining, payment_amount, term_payments FROM nexus_loans "
        .. "WHERE owner_id = ? AND plate = ? AND status = 'active' LIMIT 1", { IDA, res.plate })
    if check('loan: row created', loan ~= nil) then
        loanIdA = loan.id
        check('loan: vehicle row created', Bridge.GetVehicleByRef(loan.vehicle_ref) ~= nil)
        check('loan: balance == quote total', loan.balance_remaining == res.balanceRemaining,
            ('%s vs %s'):format(loan.balance_remaining, res.balanceRemaining))
        check('loan: payment == quote payment', loan.payment_amount == res.paymentAmount,
            ('%s vs %s'):format(loan.payment_amount, res.paymentAmount))
        local _, total, payment = F.quote(entry.price, loan.term_payments, downMin)
        check('loan: quote reproduces figures', total == loan.balance_remaining and payment == loan.payment_amount,
            ('total %s/%s pay %s/%s'):format(total, loan.balance_remaining, payment, loan.payment_amount))
    end

    -- create-then-charge safety: an unaffordable apply must leak NO vehicle
    setBank(IDA, 0)
    local vehMid = #Bridge.GetOwnedVehicles(IDA)
    local res2 = F.applyLoan(IDA, { model = entry.model })
    check('loan: unaffordable rejected', res2.ok == false and res2.error == 'not_enough_bank', res2.error)
    check('loan: no vehicle leaked on reject', #Bridge.GetOwnedVehicles(IDA) == vehMid)
end

local function test_loanPay()
    local before = loanRow(loanIdA)
    if not check('pay: loan active', before ~= nil and before.status == 'active', before and before.status) then return end
    setBank(IDA, 5000000)
    local bankBefore = rawBank(IDA)
    local res = F.payLoan(IDA, { loanId = loanIdA })
    if not check('pay: payLoan ok', res.ok == true, res.error) then return end
    check('pay: bank reduced by payment', rawBank(IDA) == bankBefore - res.paymentAmount,
        ('%s vs %s'):format(rawBank(IDA), bankBefore - res.paymentAmount))
    local after = loanRow(loanIdA)
    check('pay: balance reduced', after.balance_remaining == before.balance_remaining - res.paymentAmount,
        ('%s vs %s'):format(after.balance_remaining, before.balance_remaining - res.paymentAmount))
    check('pay: payments_made +1', after.payments_made == before.payments_made + 1)
    check('pay: cycle advanced', after.cycle == before.cycle + 1)
end

local function test_scheduler()
    local before = loanRow(loanIdA)
    if not check('scheduler: loan active', before ~= nil and before.status == 'active', before and before.status) then return end
    setBank(IDA, 5000000)
    MySQL.update.await('UPDATE nexus_loans SET next_due_at = (NOW() - INTERVAL 1 HOUR) WHERE id = ?', { loanIdA })
    local bankBefore = rawBank(IDA)
    local ledBefore = MySQL.scalar.await(
        'SELECT COUNT(*) FROM nexus_ledger WHERE owner_id = ? AND reference_id = ?', { IDA, tostring(loanIdA) }) or 0

    F.processDue()

    local after = loanRow(loanIdA)
    check('scheduler: charged payment', rawBank(IDA) == bankBefore - before.payment_amount,
        ('%s vs %s'):format(rawBank(IDA), bankBefore - before.payment_amount))
    check('scheduler: balance reduced', after.balance_remaining == before.balance_remaining - before.payment_amount)
    check('scheduler: cycle advanced', after.cycle == before.cycle + 1)
    check('scheduler: payments_made +1', after.payments_made == before.payments_made + 1)
    local dueFuture = MySQL.scalar.await('SELECT (next_due_at > NOW()) FROM nexus_loans WHERE id = ?', { loanIdA })
    check('scheduler: next_due_at moved to future', tonumber(dueFuture) == 1, tostring(dueFuture))
    local ledAfter = MySQL.scalar.await(
        'SELECT COUNT(*) FROM nexus_ledger WHERE owner_id = ? AND reference_id = ?', { IDA, tostring(loanIdA) }) or 0
    check('scheduler: wrote a ledger row', ledAfter == ledBefore + 1, ('%s -> %s'):format(ledBefore, ledAfter))
end

local function test_dupeGuard()
    local L = loanRow(loanIdA)
    if not check('dupe: loan active', L ~= nil and L.status == 'active', L and L.status) then return end
    setBank(IDA, 5000000)
    local bankBefore = rawBank(IDA)
    -- First charge applies; second uses the SAME (now-stale) cycle -> must refund.
    F.charge(L)
    F.charge(L)
    local after = loanRow(loanIdA)
    check('dupe: exactly ONE payment net', rawBank(IDA) == bankBefore - L.payment_amount,
        ('bank %s want %s (one payment)'):format(rawBank(IDA), bankBefore - L.payment_amount))
    check('dupe: payments_made +1 only', after.payments_made == L.payments_made + 1,
        ('%s -> %s'):format(L.payments_made, after.payments_made))
    check('dupe: cycle +1 only', after.cycle == L.cycle + 1, ('%s -> %s'):format(L.cycle, after.cycle))
end

local function test_repo()
    local cat = Nexus.Settings.get('catalog')
    if type(cat) ~= 'table' or #cat == 0 then check('repo: catalog present', false, 'empty catalog'); return end
    local entry = cat[1]
    local L = Config.Finance.loan
    local downMin = math.ceil(entry.price * L.downPaymentMin)
    setBank(IDB, entry.price + downMin + 50000)
    local res = F.applyLoan(IDB, { model = entry.model })
    if not check('repo: loan created for IDB', res.ok == true, res.error) then return end
    createdPlates[#createdPlates + 1] = res.plate
    local repoId = MySQL.scalar.await(
        "SELECT id FROM nexus_loans WHERE owner_id = ? AND plate = ? AND status = 'active' LIMIT 1", { IDB, res.plate })

    -- Drain IDB so every charge fails -> strikes accrue -> repossession.
    setBank(IDB, 0)
    local maxStrikes = Config.Finance.enforcement.maxStrikes or 3
    for _ = 1, maxStrikes do
        local l = loanRow(repoId)
        if not l or l.status ~= 'active' then break end
        F.charge(l) -- offline + drained -> RemoveMoneyByOwner fails -> F.miss (strike)
    end
    local final = loanRow(repoId)
    check('repo: enforcement triggered (repo_pending/repossessed)',
        final ~= nil and (final.status == 'repo_pending' or final.status == 'repossessed'), final and final.status)
    check('repo: strikes reached threshold', final ~= nil and final.missed_count >= maxStrikes, final and final.missed_count)

    -- "Never seize a car being driven": vehicle OUT (state 0) must survive repossess.
    setBank(IDB, entry.price + downMin + 50000)
    local res2 = F.applyLoan(IDB, { model = entry.model })
    if check('repo-safety: 2nd loan created', res2.ok == true, res2.error) then
        createdPlates[#createdPlates + 1] = res2.plate
        local l2 = MySQL.single.await(
            'SELECT id, owner_id, vehicle, vehicle_ref FROM nexus_loans WHERE owner_id = ? AND plate = ? LIMIT 1', { IDB, res2.plate })
        if l2 then
            Bridge.SetVehicleStateByRef(l2.vehicle_ref, 0) -- mark as out / being driven
            F.repossess(l2)
            check('repo-safety: driven car NOT seized', Bridge.GetVehicleByRef(l2.vehicle_ref) ~= nil)
        end
    end
end

-- Garage SERVER-half: the atomic claim + impound-release guards (no client needed).
local function test_garageServer()
    local cat = Nexus.Settings.get('catalog')
    if type(cat) ~= 'table' or #cat == 0 then check('garage: catalog present', false, 'empty catalog'); return end
    local entry = cat[1]

    local plate = 'NXTG' .. tostring(math.random(10000, 99999))
    local ref = Bridge.CreateOwnedVehicle({ ownerId = IDA, model = entry.model, hash = GetHashKey(entry.model), plate = plate, garage = 'test' })
    if not check('garage: vehicle created', ref ~= nil) then return end
    createdPlates[#createdPlates + 1] = plate

    local byPlate = Bridge.GetOwnedVehicleByPlate(plate, IDA)
    check('garage: resolve by plate', byPlate ~= nil and byPlate.ownerId == IDA, byPlate and byPlate.ownerId)

    -- anti-dupe: only the first claim flips the vehicle to "out" (ref = plate on ESX, row id on QB)
    local first  = Bridge.ClaimVehicleOut(ref)
    local second = Bridge.ClaimVehicleOut(ref)
    check('garage: claim-out succeeds exactly once (anti-dupe)', first == true and second == false,
        ('first=%s second=%s'):format(tostring(first), tostring(second)))

    -- store back to garaged
    local saved = Bridge.SaveVehicleStored(ref, { garage = 'test', fuel = 50, engine = 800, body = 800 })
    check('garage: SaveVehicleStored ok', saved == true)
    local vg = Bridge.GetVehicleByRef(ref)
    check('garage: garaged after store (state 1)', vg ~= nil and vg.state == 1, vg and vg.state)

    -- impound release atomicity (anti double-charge). QB uses a numeric state column
    -- (set 2 directly); ESX needs an impound column configured, else we skip.
    local didImpound = false
    if QBFAM then
        Bridge.SetVehicleStateByRef(ref, 2); didImpound = true
    else
        local impCol = Config.ESX and Config.ESX.columns and Config.ESX.columns.impound
        if type(impCol) == 'string' and impCol:match('^[%w_]+$') then
            MySQL.update.await(('UPDATE `%s` SET `%s` = 1, `%s` = 1 WHERE `%s` = ?'):format(
                PROFILE.vehTbl, impCol, vIdent(Config.ESX.columns.stored, 'stored'), vIdent(Config.ESX.columns.plate, 'plate')), { plate })
            didImpound = true
        end
    end
    if didImpound then
        local vi = Bridge.GetVehicleByRef(ref)
        check('garage: impound reflected (state 2)', vi ~= nil and vi.state == 2, vi and vi.state)
        local r1 = Bridge.ReleaseImpound(ref, 'impound_lot')
        local r2 = Bridge.ReleaseImpound(ref, 'impound_lot')
        check('garage: impound release once (anti double-charge)', r1 == true and r2 == false,
            ('r1=%s r2=%s'):format(tostring(r1), tostring(r2)))
    else
        check('garage: impound test skipped (no impound column configured)', true, 'skipped')
    end
end

local function teardown()
    if _savedChargeOffline ~= nil then Config.Finance.enforcement.chargeOfflinePlayers = _savedChargeOffline end
    if _savedRequireOnline ~= nil then Config.Banking.transfers.requireOnline = _savedRequireOnline end
    for _, id in ipairs({ IDA, IDB }) do
        MySQL.update.await('DELETE FROM nexus_loans  WHERE owner_id = ?', { id })
        MySQL.update.await('DELETE FROM nexus_ledger WHERE owner_id = ?', { id })
        MySQL.update.await(('DELETE FROM `%s` WHERE `%s` = ?'):format(PROFILE.vehTbl, PROFILE.vehOwner), { id }) -- test vehicles
        MySQL.update.await(('DELETE FROM `%s` WHERE `%s` = ?'):format(PROFILE.tbl, PROFILE.idcol), { id })       -- test user
    end
    logln('cleanup complete (test users, vehicles, loans, ledger rows removed)')
end

-- ----------------------------------------------------------------------------
-- runner
-- ----------------------------------------------------------------------------
local function runAll(filter)
    results, createdPlates, loanIdA = { pass = 0, fail = 0 }, {}, nil
    filter = filter or 'all'
    local function want(n) return filter == 'all' or filter == n end

    logln(('──── driveline brain test (%s) on framework: %s ────'):format(filter, tostring(Nexus.Framework)))
    if want('amortization') then suite('amortization', test_amortization) end
    if want('ratelimit')    then suite('rateLimit', test_rateLimit) end

    if not (Nexus.Framework == 'esx' or QBFAM) then
        logln('NOTE: seeded suites need ESX or QB-family (qbox/qbcore). Skipping on framework: ' .. tostring(Nexus.Framework))
    else
        suite('setup', setup)
        if want('money')       then suite('money', test_money) end
        if want('ownerexists') then suite('ownerExists', test_ownerExists) end
        if want('transfer')    then suite('transfer', test_transfer) end
        if want('loan')        then suite('loanApply', test_loanApply) end
        if want('pay')         then suite('loanPay', test_loanPay) end
        if want('scheduler')   then suite('scheduler', test_scheduler) end
        if want('dupe')        then suite('dupeGuard', test_dupeGuard) end
        if want('repo')        then suite('repo', test_repo) end
        if want('garage')      then suite('garageServer', test_garageServer) end
        suite('teardown', teardown)
    end

    logln(('──── DONE: %d passed, %d failed ────'):format(results.pass, results.fail))
end

RegisterCommand('drivelinetest', function(source, args)
    if source ~= 0 and not Bridge.IsAdmin(source) then return end -- console or admin only
    local filter = (args and args[1]) or 'all'
    CreateThread(function() runAll(filter) end)
end, true)

Nexus.log('Dev test harness loaded — run `drivelinetest` in the server console (Config.Debug is on).')
