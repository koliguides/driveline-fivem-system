--[[============================================================================
    DRIVELINE — server/bridge/interface.lua
    The bridge contract + framework detection + QB-family shared helpers.

    Every brain (banking, garage, finance) talks ONLY to Nexus.Bridge. No brain
    ever calls qbx_core / qb-core / MySQL-for-vehicles directly. To add a new
    framework you write ONE adapter that fills Nexus.Bridge — you never touch the
    apps. That is the whole point of this layer.

    Identity is ALWAYS derived server-side from `source`. The phone/NUI never
    asserts who the player is.
============================================================================]]

Nexus = Nexus or {}

-- ----------------------------------------------------------------------------
-- The contract. Adapters overwrite these. Defaults throw loudly so a missing
-- or half-written adapter is impossible to ship by accident.
-- ----------------------------------------------------------------------------
local function unimplemented(name)
    return function()
        error(('[Nexus] Bridge.%s called but no adapter implemented it (framework=%s)')
            :format(name, tostring(Nexus.Framework)), 2)
    end
end

Nexus.Bridge = {
    ready     = false,
    framework = nil,

    -- Identity --------------------------------------------------------------
    GetOwnerId   = unimplemented('GetOwnerId'),    -- (source)        -> citizenid|nil
    GetSource    = unimplemented('GetSource'),     -- (ownerId)       -> source|nil (online only)
    GetCharName  = unimplemented('GetCharName'),   -- (source)        -> "First Last"
    IsAdmin      = unimplemented('IsAdmin'),       -- (source)        -> bool (gates the creator)

    -- Money by live source --------------------------------------------------
    GetMoney     = unimplemented('GetMoney'),      -- (source, account)               -> number
    AddMoney     = unimplemented('AddMoney'),      -- (source, account, amount, reason)-> bool
    RemoveMoney  = unimplemented('RemoveMoney'),   -- (source, account, amount, reason)-> bool

    -- Money by owner id (routes online API vs offline DB automatically) -----
    GetMoneyByOwner    = unimplemented('GetMoneyByOwner'),    -- (ownerId, account)                 -> number
    AddMoneyByOwner    = unimplemented('AddMoneyByOwner'),    -- (ownerId, account, amount, reason) -> bool
    RemoveMoneyByOwner = unimplemented('RemoveMoneyByOwner'), -- (ownerId, account, amount, reason) -> bool

    -- Identity existence (recipient validation; framework-agnostic) ----------
    OwnerExists        = unimplemented('OwnerExists'),        -- (ownerId)                          -> bool

    -- Money change subscription (powers the honest activity feed) -----------
    RegisterMoneyChange = unimplemented('RegisterMoneyChange'), -- (handler(source, account, amount, op, reason))

    -- Vehicle store. `ref` is an OPAQUE key (QB: player_vehicles.id; ESX: plate).
    -- Brains treat it as a string and never parse framework column names.
    GetOwnedVehicles       = unimplemented('GetOwnedVehicles'),       -- (ownerId)         -> { vehicle, ... }
    GetOwnedVehicleByPlate = unimplemented('GetOwnedVehicleByPlate'), -- (plate, ownerId)  -> vehicle|nil
    GetVehicleByRef        = unimplemented('GetVehicleByRef'),        -- (ref)             -> vehicle|nil
    GetVehicleProps        = unimplemented('GetVehicleProps'),        -- (ref)             -> table (decoded props)
    IsVehicleOwnedBy       = unimplemented('IsVehicleOwnedBy'),       -- (ref, ownerId)    -> bool
    ClaimVehicleOut        = unimplemented('ClaimVehicleOut'),        -- (ref)             -> bool (atomic stored/state 1->0)
    ReleaseImpound         = unimplemented('ReleaseImpound'),         -- (ref, garage)     -> bool (atomic impound->garaged)
    SaveVehicleStored      = unimplemented('SaveVehicleStored'),      -- (ref, data)       -> bool
    SetVehicleStateByRef   = unimplemented('SetVehicleStateByRef'),   -- (ref, state)      -> bool
    SetVehicleOwner        = unimplemented('SetVehicleOwner'),        -- (ref, newOwnerId) -> bool
    DeleteVehicleRow       = unimplemented('DeleteVehicleRow'),       -- (ref)             -> bool
    CreateOwnedVehicle     = unimplemented('CreateOwnedVehicle'),     -- (data)            -> ref|nil
    IsPlateFree            = unimplemented('IsPlateFree'),            -- (plate)           -> bool
    ReconcileOutVehicles   = unimplemented('ReconcileOutVehicles'),   -- ()                -> number (rows fixed)
}

local Bridge = Nexus.Bridge

-- ----------------------------------------------------------------------------
-- Framework detection. Config.Framework = 'auto' covers ~99% of servers.
-- ----------------------------------------------------------------------------
local function detectFramework()
    local override = Config and Config.Framework
    if override and override ~= 'auto' then return override end
    if GetResourceState('qbx_core')    == 'started' then return 'qbox' end
    if GetResourceState('qb-core')     == 'started' then return 'qbcore' end
    if GetResourceState('es_extended') == 'started' then return 'esx' end
    return nil
end

Nexus.Framework = detectFramework()
Bridge.framework = Nexus.Framework

CreateThread(function()
    Wait(0) -- let adapters finish attaching this same tick
    if not Nexus.Framework then
        Nexus.warn('No supported framework detected. Start qbx_core (Qbox), qb-core (QBCore), or es_extended (ESX) before driveline.')
    elseif not Bridge.ready then
        Nexus.warn(('Framework "%s" detected but its adapter did not load. Check server_scripts order in fxmanifest.')
            :format(Nexus.Framework))
    else
        Nexus.log(('Bridge ready on framework: %s'):format(Nexus.Framework))
    end
end)

-- ============================================================================
-- QB-FAMILY SHARED HELPERS
-- Qbox and QBCore share the player_vehicles schema and the players.money JSON
-- column, so their vehicle store and offline-money ops are identical. We define
-- them once here; each QB-family adapter attaches them. ESX will NOT use these.
-- ============================================================================
Nexus.QBShared = {}

--- Map a raw player_vehicles row to the normalized shape the brains/UI expect.
--- ref = the row id as a string (QB's opaque vehicle key).
local function normalizeVehicle(row)
    if not row then return nil end
    return {
        ref        = tostring(row.id),
        ownerId    = row.citizenid,
        plate      = row.plate,
        model      = row.vehicle,        -- spawn/display model name
        hash       = row.hash,
        garage     = row.garage,
        state      = row.state,          -- 0 out, 1 garaged, 2 impounded
        fuel       = row.fuel,
        engine     = row.engine,
        body       = row.body,
        depotprice = row.depotprice,
    }
end

--- Attach the shared vehicle-store + offline-money methods onto a Bridge table.
function Nexus.QBShared.attach(bridge)
    local COLS = 'id, citizenid, plate, vehicle, hash, garage, state, fuel, engine, body, depotprice'

    -- Reads -------------------------------------------------------------------
    function bridge.GetOwnedVehicles(ownerId)
        if type(ownerId) ~= 'string' then return {} end
        local rows = MySQL.query.await('SELECT ' .. COLS .. ' FROM player_vehicles WHERE citizenid = ?', { ownerId }) or {}
        local out = {}
        for i = 1, #rows do out[i] = normalizeVehicle(rows[i]) end
        return out
    end

    function bridge.GetOwnedVehicleByPlate(plate, ownerId)
        if type(plate) ~= 'string' or type(ownerId) ~= 'string' then return nil end
        local rows = MySQL.query.await(
            'SELECT ' .. COLS .. ' FROM player_vehicles WHERE citizenid = ? AND TRIM(plate) = ? LIMIT 1', { ownerId, plate })
        return rows and rows[1] and normalizeVehicle(rows[1]) or nil
    end

    function bridge.GetVehicleByRef(ref)
        local id = tonumber(ref)
        if not id then return nil end
        local rows = MySQL.query.await('SELECT ' .. COLS .. ' FROM player_vehicles WHERE id = ? LIMIT 1', { id })
        return rows and rows[1] and normalizeVehicle(rows[1]) or nil
    end

    function bridge.GetVehicleProps(ref)
        local id = tonumber(ref)
        if not id then return {} end
        local mods = MySQL.scalar.await('SELECT mods FROM player_vehicles WHERE id = ? LIMIT 1', { id })
        if not mods then return {} end
        local ok, decoded = pcall(json.decode, mods)
        return (ok and type(decoded) == 'table') and decoded or {}
    end

    function bridge.IsVehicleOwnedBy(ref, ownerId)
        local id = tonumber(ref)
        if not id or type(ownerId) ~= 'string' then return false end
        local owner = MySQL.scalar.await('SELECT citizenid FROM player_vehicles WHERE id = ? LIMIT 1', { id })
        return owner ~= nil and owner == ownerId
    end

    -- Writes ------------------------------------------------------------------
    --- Atomic claim (state 1 -> 0). Only the call that flips it returns true, so
    --- two concurrent retrieves cannot both spawn the same car. Anti-dupe gate.
    function bridge.ClaimVehicleOut(ref)
        local id = tonumber(ref)
        if not id then return false end
        return (MySQL.update.await('UPDATE player_vehicles SET state = 0 WHERE id = ? AND state = 1', { id }) or 0) > 0
    end

    --- Atomic impound release (state 2 -> 1). Guards the impound double-charge.
    function bridge.ReleaseImpound(ref, garage)
        local id = tonumber(ref)
        if not id then return false end
        return (MySQL.update.await(
            'UPDATE player_vehicles SET state = 1, garage = ?, depotprice = 0 WHERE id = ? AND state = 2',
            { type(garage) == 'string' and garage or nil, id }) or 0) > 0
    end

    function bridge.SetVehicleStateByRef(ref, state)
        local id = tonumber(ref)
        if not id or not tonumber(state) then return false end
        return (MySQL.update.await('UPDATE player_vehicles SET state = ? WHERE id = ?', { tonumber(state), id }) or 0) > 0
    end

    function bridge.SetVehicleOwner(ref, newOwnerId)
        local id = tonumber(ref)
        if not id or type(newOwnerId) ~= 'string' then return false end
        return (MySQL.update.await('UPDATE player_vehicles SET citizenid = ? WHERE id = ?', { newOwnerId, id }) or 0) > 0
    end

    --- Persist on store: state=1, garage, clamped health, opaque props blob
    --- (already JSON in the framework's own vehicle-properties format).
    function bridge.SaveVehicleStored(ref, data)
        local id = tonumber(ref)
        if not id or type(data) ~= 'table' then return false end
        local garage = type(data.garage) == 'string' and data.garage or nil
        local fuel   = math.max(0, math.min(100,  math.floor(tonumber(data.fuel)   or 100)))
        local engine = math.max(0, math.min(1000, math.floor(tonumber(data.engine) or 1000)))
        local body   = math.max(0, math.min(1000, math.floor(tonumber(data.body)   or 1000)))
        if type(data.props) == 'string' then
            return (MySQL.update.await(
                'UPDATE player_vehicles SET state = 1, garage = ?, fuel = ?, engine = ?, body = ?, mods = ? WHERE id = ?',
                { garage, fuel, engine, body, data.props, id }) or 0) > 0
        end
        return (MySQL.update.await(
            'UPDATE player_vehicles SET state = 1, garage = ?, fuel = ?, engine = ?, body = ? WHERE id = ?',
            { garage, fuel, engine, body, id }) or 0) > 0
    end

    --- Create a new owned vehicle (car financing). Returns the new ref (row id as string).
    function bridge.CreateOwnedVehicle(data)
        if type(data) ~= 'table' or type(data.ownerId) ~= 'string' then return nil end
        if type(data.plate) ~= 'string' or type(data.model) ~= 'string' then return nil end
        local license = MySQL.scalar.await('SELECT license FROM players WHERE citizenid = ? LIMIT 1', { data.ownerId })
        local id = MySQL.insert.await(
            'INSERT INTO player_vehicles (license, citizenid, vehicle, hash, mods, plate, garage, state, fuel, engine, body) '
            .. 'VALUES (?, ?, ?, ?, ?, ?, ?, 1, 100, 1000, 1000)',
            { license, data.ownerId, data.model, data.hash, data.props or '{}', data.plate, data.garage })
        return id and tostring(id) or nil
    end

    function bridge.DeleteVehicleRow(ref)
        local id = tonumber(ref)
        if not id then return false end
        return (MySQL.update.await('DELETE FROM player_vehicles WHERE id = ?', { id }) or 0) > 0
    end

    function bridge.IsPlateFree(plate)
        if type(plate) ~= 'string' then return false end
        return MySQL.scalar.await('SELECT 1 FROM player_vehicles WHERE plate = ? LIMIT 1', { plate }) == nil
    end

    --- Recover cars left "out" by a crash (state 0 -> 1). Returns rows fixed.
    function bridge.ReconcileOutVehicles()
        return MySQL.update.await('UPDATE player_vehicles SET state = 1 WHERE state = 0') or 0
    end

    --- Identity existence — QB identity = players.citizenid.
    function bridge.OwnerExists(ownerId)
        if type(ownerId) ~= 'string' or ownerId == '' then return false end
        return MySQL.scalar.await('SELECT 1 FROM players WHERE citizenid = ? LIMIT 1', { ownerId }) ~= nil
    end

    --- Read a balance by owner (online -> live source; offline -> players.money JSON).
    function bridge.GetMoneyByOwner(ownerId, account)
        if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return 0 end
        local src = bridge.GetSource(ownerId)
        if src then return bridge.GetMoney(src, account) or 0 end
        local v = MySQL.scalar.await(
            'SELECT JSON_EXTRACT(money, ?) FROM players WHERE citizenid = ? LIMIT 1', { '$.' .. account, ownerId })
        return tonumber(v) or 0
    end
end

--- Offline bank/cash mutation against players.money JSON. Parameterized, with
--- a sufficiency guard so an offline charge can never push a balance negative.
--- Used by AddMoneyByOwner/RemoveMoneyByOwner when the player is offline.
--- Returns true only if a row was actually changed.
function Nexus.QBShared.removeMoneyOffline(ownerId, account, amount)
    if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return false end
    amount = Nexus.Util.sanitizeAmount(amount)
    if not amount then return false end
    local path = '$.' .. account
    local affected = MySQL.update.await(
        'UPDATE players SET money = JSON_SET(money, ?, JSON_EXTRACT(money, ?) - ?) '
        .. 'WHERE citizenid = ? AND CAST(JSON_EXTRACT(money, ?) AS SIGNED) >= ?',
        { path, path, amount, ownerId, path, amount })
    return (affected or 0) > 0
end

function Nexus.QBShared.addMoneyOffline(ownerId, account, amount)
    if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return false end
    amount = Nexus.Util.sanitizeAmount(amount)
    if not amount then return false end
    local path = '$.' .. account
    local affected = MySQL.update.await(
        'UPDATE players SET money = JSON_SET(money, ?, JSON_EXTRACT(money, ?) + ?) WHERE citizenid = ?',
        { path, path, amount, ownerId })
    return (affected or 0) > 0
end
