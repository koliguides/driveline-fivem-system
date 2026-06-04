--[[============================================================================
    DRIVELINE — server/garage.lua
    Garage brain. Server authorises every action (ownership, vehicle state,
    distance) and owns the player_vehicles state. The client only instantiates
    the entity AFTER the server says yes and flips the DB. Finance hooks are
    optional (Nexus.Finance) so the garage works before/after the finance module.
============================================================================]]

local Bridge = Nexus.Bridge

-- States: 0 = out, 1 = garaged, 2 = impounded
local STATE_OUT, STATE_GARAGED, STATE_IMPOUND = 0, 1, 2

--- Find a garage the player is physically standing in range of (server-side
--- distance check — never trust a client "I'm here"). Optional typeFilter.
local function nearestGarage(source, typeFilter)
    local ped = GetPlayerPed(source)
    if not ped or ped == 0 then return nil end
    local c = GetEntityCoords(ped)
    for key, g in pairs(Nexus.Settings.get('garages')) do
        if not typeFilter or g.type == typeFilter then
            if #(c - g.access) <= (g.targetRadius or 15.0) then
                return key, g
            end
        end
    end
    return nil
end

--- Finance hooks (no-ops until the finance module is loaded). Keyed on vehicle ref.
local function retrieveBlockedByFinance(ref)
    return Nexus.Finance and Nexus.Finance.isRetrieveBlocked and Nexus.Finance.isRetrieveBlocked(ref) or false
end
local function financeSeizeOnStore(ref, ownerId)
    if Nexus.Finance and Nexus.Finance.handleStoreSeize then
        return Nexus.Finance.handleStoreSeize(ref, ownerId)
    end
    return false
end

-- ----------------------------------------------------------------------------
-- List the player's vehicles + finance status (one identity ties them).
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:garageList', function(source)
    if not Nexus.RateLimit.check(source, 'garage:action') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end

    local vehicles = Bridge.GetOwnedVehicles(ownerId)

    -- Attach finance summary keyed by the vehicle ref.
    local financeByRef = {}
    local loans = MySQL.query.await(
        'SELECT id, vehicle_ref, balance_remaining, payment_amount, payments_made, term_payments, missed_count, status, '
        .. 'UNIX_TIMESTAMP(next_due_at) AS due FROM nexus_loans '
        .. "WHERE owner_id = ? AND status IN ('active','repo_pending','defaulted')", { ownerId }) or {}
    for _, l in ipairs(loans) do
        financeByRef[l.vehicle_ref] = {
            loanId           = l.id,        -- lets the Garage app pay the note (shared brain)
            balanceRemaining = l.balance_remaining,
            paymentAmount    = l.payment_amount,
            paymentsMade     = l.payments_made,
            termPayments     = l.term_payments,
            missedCount      = l.missed_count,
            status           = l.status,
            nextDue          = l.due,
        }
    end
    for _, v in ipairs(vehicles) do
        v.finance = financeByRef[v.ref]
    end

    return { ok = true, vehicles = vehicles }
end)

-- ----------------------------------------------------------------------------
-- Retrieve: authorise, flip state to OUT, return spawn data. Client spawns.
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:garageRetrieve', function(source, data)
    if not Nexus.RateLimit.check(source, 'garage:action') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end

    local ref = data and data.ref
    if type(ref) ~= 'string' or ref == '' then return { ok = false, error = 'generic' } end

    local veh = Bridge.GetVehicleByRef(ref)
    if not veh or veh.ownerId ~= ownerId then return { ok = false, error = 'not_owner' } end
    if veh.state == STATE_OUT then return { ok = false, error = 'vehicle_out' } end
    if veh.state == STATE_IMPOUND then return { ok = false, error = 'vehicle_not_impounded' } end
    if retrieveBlockedByFinance(ref) then return { ok = false, error = 'loan_repo_pending' } end

    -- Must be standing at a non-impound garage (server-side distance).
    local gKey, g = nearestGarage(source, 'public')
    if not gKey then return { ok = false, error = 'too_far' } end

    -- Atomically claim the car (state 1 -> 0). If a concurrent retrieve already
    -- claimed it, this affects 0 rows and we abort — prevents spawning two copies.
    if not Bridge.ClaimVehicleOut(ref) then return { ok = false, error = 'vehicle_out' } end

    local sp = g.spawn
    return {
        ok    = true,
        model = veh.model,
        plate = veh.plate,
        props = Bridge.GetVehicleProps(ref),
        spawn = { x = sp.x, y = sp.y, z = sp.z, w = sp.w },
    }
end)

-- ----------------------------------------------------------------------------
-- Store: validate ownership + proximity, persist, or seize if repo-flagged.
-- `data`: { plate, props(table), fuel, engine, body }
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:garageStore', function(source, data)
    if not Nexus.RateLimit.check(source, 'garage:action') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end

    local plate = data and data.plate
    if type(plate) ~= 'string' or #plate == 0 or #plate > 16 then return { ok = false, error = 'generic' } end

    -- Resolve the vehicle + ownership from the plate via the bridge (framework
    -- decides the ref: row id on QB, plate on ESX).
    local veh = Bridge.GetOwnedVehicleByPlate(plate, ownerId)
    if not veh then return { ok = false, error = 'not_owner' } end
    local ref = veh.ref

    local gKey, g = nearestGarage(source)
    if not gKey then return { ok = false, error = 'too_far' } end

    -- Finance: a repo-flagged car is seized on store instead of being garaged.
    if financeSeizeOnStore(ref, ownerId) then
        return { ok = true, seized = true }
    end

    local propsJson = (type(data.props) == 'table') and json.encode(data.props) or nil
    -- Reject an oversized client-sent props blob (DB-bloat / abuse guard).
    if propsJson and #propsJson > 20000 then propsJson = nil end
    local saved = Bridge.SaveVehicleStored(ref, {
        garage = gKey, props = propsJson, fuel = data.fuel, engine = data.engine, body = data.body,
    })
    if not saved then return { ok = false, error = 'generic' } end
    return { ok = true, garage = g.label }
end)

-- ----------------------------------------------------------------------------
-- Pay impound fee straight from the phone (the v1 magic moment). Pay from
-- anywhere; the car then sits garaged at the impound lot to be retrieved there.
-- ----------------------------------------------------------------------------
lib.callback.register('nexus:sv:garagePayImpound', function(source, data)
    if not Nexus.RateLimit.check(source, 'garage:action') then return { ok = false, error = 'rate_limited' } end
    local ownerId = Bridge.GetOwnerId(source)
    if not ownerId then return { ok = false, error = 'no_identity' } end

    local ref = data and data.ref
    if type(ref) ~= 'string' or ref == '' then return { ok = false, error = 'generic' } end

    local veh = Bridge.GetVehicleByRef(ref)
    if not veh or veh.ownerId ~= ownerId then return { ok = false, error = 'not_owner' } end
    if veh.state ~= STATE_IMPOUND then return { ok = false, error = 'vehicle_not_impounded' } end

    -- Account selection (server decides what's allowed; client can't force one).
    local account = Config.Accounts.bank
    if Config.Garage.impound.allowPayWithCash and data and data.account == Config.Accounts.cash then
        account = Config.Accounts.cash
    end
    if not Nexus.Util.validAccount(account) then return { ok = false, error = 'generic' } end

    -- Fee is server-resolved: the stored depot price, else a config default.
    local fee = tonumber(veh.depotprice) or 0
    if fee <= 0 then fee = tonumber(Config.Garage.impound.defaultFee) or 500 end

    if (Bridge.GetMoney(source, account) or 0) < fee then
        return { ok = false, error = (account == Config.Accounts.bank) and 'not_enough_bank' or 'not_enough_funds' }
    end
    if not Bridge.RemoveMoney(source, account, fee, Nexus.Ledger.internalReason('impound_fee')) then
        return { ok = false, error = 'not_enough_funds' }
    end

    -- Release ONLY if still impounded (atomic, via the bridge). If a concurrent
    -- tap already released it, this returns false -> refund (never charged twice).
    if not Bridge.ReleaseImpound(ref, Config.Finance.enforcement.repo.impoundGarage or 'impound_lot') then
        Bridge.AddMoney(source, account, fee, Nexus.Ledger.internalReason('impound_refund'))
        return { ok = false, error = 'vehicle_not_impounded' }
    end

    Nexus.Ledger.write({
        ownerId = ownerId, account = account, direction = 'debit', amount = fee,
        category = 'impound_fee', title = locale('ledger.impound_fee', veh.plate),
        referenceId = veh.plate, source = 'nexus',
    })

    TriggerClientEvent('nexus:cl:notify', source, {
        title = locale('notify.title', Config.Brand),
        content = locale('notify.impound_paid', Nexus.Util.formatMoney(fee), veh.model or veh.plate),
    })
    return { ok = true, fee = fee }
end)

-- ----------------------------------------------------------------------------
-- Recover vehicles left "out" by a crash/restart (we own garage state now).
-- ----------------------------------------------------------------------------
AddEventHandler('onResourceStart', function(resource)
    if resource ~= GetCurrentResourceName() then return end
    if Config.Garage.respawnStoredOnStart == false then return end
    CreateThread(function()
        Wait(1500)
        if not Bridge.ready then return end
        local affected = Bridge.ReconcileOutVehicles() or 0
        if affected > 0 then Nexus.log(('Garage reconcile: returned %d out-vehicles to storage.'):format(affected)) end
    end)
end)
