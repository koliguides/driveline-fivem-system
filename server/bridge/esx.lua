--[[============================================================================
    DRIVELINE — server/bridge/esx.lua
    ESX (es_extended) adapter. Self-disables unless ESX is the active framework.

    STATUS: Banking is fully supported on ESX (identity, money, offline money,
    honest activity feed). The Garage + Finance vehicle layer is NOT yet wired
    for ESX, because ESX's `owned_vehicles` has no row id and no standard garage
    schema — that needs a vehicle-key generalization (next release). Until then,
    the vehicle methods are SAFE no-ops (the Garage app shows empty; nothing
    throws), so an ESX server runs the Banking app cleanly today.

    Key ESX divergences handled here:
      - cash account is named 'money' (not 'cash') -> translated below.
      - identity is `identifier` (not citizenid).
      - offline money lives in users.accounts JSON (not players.money).
      - money events are esx:add/removeAccountMoney (carry a reason in modern core).
============================================================================]]

if Nexus.Framework ~= 'esx' then return end

local Bridge = Nexus.Bridge
local ESX    = exports['es_extended']:getSharedObject()

-- Logical account ('bank'|'cash') -> ESX account name. ESX cash = 'money'.
local TO_ESX = { bank = 'bank', cash = 'money' }
-- Reverse, for tagging feed rows back to our logical names.
local TO_LOGICAL = { bank = 'bank', money = 'cash' }
local function acc(a) return TO_ESX[a] or a end

-- Identity -------------------------------------------------------------------
function Bridge.GetOwnerId(source)
    local xP = ESX.GetPlayerFromId(source)
    return xP and xP.identifier or nil
end

function Bridge.GetSource(ownerId)
    if type(ownerId) ~= 'string' then return nil end
    local xP = ESX.GetPlayerFromIdentifier(ownerId)
    return xP and xP.source or nil
end

function Bridge.GetCharName(source)
    local xP = ESX.GetPlayerFromId(source)
    return (xP and xP.getName and xP.getName()) or 'Unknown'
end

function Bridge.IsAdmin(source)
    local xP = ESX.GetPlayerFromId(source)
    local g = xP and xP.getGroup and xP.getGroup()
    return g == 'admin' or g == 'superadmin' or IsPlayerAceAllowed(source, 'nexus.admin')
end

-- Money by live source -------------------------------------------------------
function Bridge.GetMoney(source, account)
    local xP = ESX.GetPlayerFromId(source)
    if not xP then return 0 end
    local a = xP.getAccount(acc(account))
    return (a and a.money) or 0
end

function Bridge.AddMoney(source, account, amount, reason)
    local xP = ESX.GetPlayerFromId(source)
    if not xP then return false end
    xP.addAccountMoney(acc(account), amount, reason)
    return true
end

function Bridge.RemoveMoney(source, account, amount, reason)
    local xP = ESX.GetPlayerFromId(source)
    if not xP then return false end
    -- ESX historically lets balances go negative; guard sufficiency ourselves.
    local a = xP.getAccount(acc(account))
    if not a or a.money < amount then return false end
    xP.removeAccountMoney(acc(account), amount, reason)
    return true
end

-- Money by owner (route online API vs offline DB) ----------------------------
local function removeOffline(ownerId, account, amount)
    if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return false end
    amount = Nexus.Util.sanitizeAmount(amount)
    if not amount then return false end
    local path = '$.' .. acc(account)
    return (MySQL.update.await(
        'UPDATE users SET accounts = JSON_SET(accounts, ?, JSON_EXTRACT(accounts, ?) - ?) '
        .. 'WHERE identifier = ? AND CAST(JSON_EXTRACT(accounts, ?) AS SIGNED) >= ?',
        { path, path, amount, ownerId, path, amount }) or 0) > 0
end

local function addOffline(ownerId, account, amount)
    if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return false end
    amount = Nexus.Util.sanitizeAmount(amount)
    if not amount then return false end
    local path = '$.' .. acc(account)
    return (MySQL.update.await(
        'UPDATE users SET accounts = JSON_SET(accounts, ?, JSON_EXTRACT(accounts, ?) + ?) WHERE identifier = ?',
        { path, path, amount, ownerId }) or 0) > 0
end

function Bridge.AddMoneyByOwner(ownerId, account, amount, reason)
    local src = Bridge.GetSource(ownerId)
    if src then return Bridge.AddMoney(src, account, amount, reason) end
    return addOffline(ownerId, account, amount)
end

function Bridge.RemoveMoneyByOwner(ownerId, account, amount, reason)
    local src = Bridge.GetSource(ownerId)
    if src then return Bridge.RemoveMoney(src, account, amount, reason) end
    return removeOffline(ownerId, account, amount)
end

--- Read a balance by owner (online -> live source; offline -> users.accounts JSON).
function Bridge.GetMoneyByOwner(ownerId, account)
    if type(ownerId) ~= 'string' or not Nexus.Util.validAccount(account) then return 0 end
    local src = Bridge.GetSource(ownerId)
    if src then return Bridge.GetMoney(src, account) or 0 end
    local v = MySQL.scalar.await(
        'SELECT JSON_EXTRACT(accounts, ?) FROM users WHERE identifier = ? LIMIT 1', { '$.' .. acc(account), ownerId })
    return tonumber(v) or 0
end

--- Does a character exist on this server? ESX identity = users.identifier.
function Bridge.OwnerExists(ownerId)
    if type(ownerId) ~= 'string' or ownerId == '' then return false end
    return MySQL.scalar.await('SELECT 1 FROM users WHERE identifier = ? LIMIT 1', { ownerId }) ~= nil
end

-- Honest feed: ESX fires add/removeAccountMoney server-side (modern core passes
-- a reason, which lets us skip our own 'nexus-internal' moves). We translate the
-- ESX account name back to our logical 'bank'/'cash' before handing it up.
function Bridge.RegisterMoneyChange(handler)
    AddEventHandler('esx:addAccountMoney', function(src, account, amount, reason)
        handler(src, TO_LOGICAL[account] or account, amount, 'add', reason)
    end)
    AddEventHandler('esx:removeAccountMoney', function(src, account, amount, reason)
        handler(src, TO_LOGICAL[account] or account, amount, 'remove', reason)
    end)
end

-- ----------------------------------------------------------------------------
-- VEHICLE STORE (owned_vehicles). ESX has no numeric row id, so the vehicle
-- `ref` IS the plate. Column names come from Config.ESX.columns (vanilla
-- esx_core by default) and are sanitized to plain identifiers — they are server
-- config, never player input, but we still guard them since they're interpolated.
-- ----------------------------------------------------------------------------
local function ident(s, fallback)
    if type(s) ~= 'string' then return fallback end
    return s:match('^[%w_]+$') and s or error(('[Nexus] Config.ESX has an invalid SQL identifier: %s'):format(tostring(s)), 0)
end

local CM   = (Config.ESX and Config.ESX.columns) or {}
local TBL  = ident(Config.ESX and Config.ESX.vehicleTable, 'owned_vehicles')
local OWNER  = ident(CM.owner, 'owner')
local PLATE  = ident(CM.plate, 'plate')
local PROPS  = ident(CM.props, 'vehicle')
local STORED = ident(CM.stored, 'stored')
local GARAGE = (CM.garage ~= false and CM.garage ~= nil) and ident(CM.garage) or nil
local IMPND  = (CM.impound ~= false and CM.impound ~= nil) and ident(CM.impound) or nil
local VTYPE  = (CM.vtype ~= false and CM.vtype ~= nil) and ident(CM.vtype) or nil

-- Aliased SELECT so normalize() always sees fixed field names.
local SELECT = ('%s AS owner, %s AS plate, %s AS props, %s AS stored'):format(OWNER, PLATE, PROPS, STORED)
if GARAGE then SELECT = SELECT .. (', %s AS garage'):format(GARAGE) end
if IMPND  then SELECT = SELECT .. (', %s AS impound'):format(IMPND) end

local function decodeProps(raw)
    if not raw or raw == '' then return {} end
    local ok, d = pcall(json.decode, raw)
    return (ok and type(d) == 'table') and d or {}
end

local function normalize(row)
    if not row then return nil end
    local p = decodeProps(row.props)
    local stored = tonumber(row.stored) or 0
    local impounded = IMPND ~= nil and row.impound ~= nil and row.impound ~= '' and row.impound ~= 0 and row.impound ~= '0'
    return {
        ref     = row.plate,             -- plate is the opaque ref on ESX
        ownerId = row.owner,
        plate   = row.plate,
        model   = p.model,               -- ESX stores model (hash) inside props
        hash    = p.model,
        garage  = row.garage,
        state   = impounded and 2 or (stored == 1 and 1 or 0),
        fuel    = p.fuelLevel,
        engine  = p.engineHealth,
        body    = p.bodyHealth,
        depotprice = 0,                  -- ESX has no depot price column; config default applies
    }
end

function Bridge.GetOwnedVehicles(ownerId)
    if type(ownerId) ~= 'string' then return {} end
    local rows = MySQL.query.await(('SELECT %s FROM %s WHERE %s = ?'):format(SELECT, TBL, OWNER), { ownerId }) or {}
    local out = {}
    for i = 1, #rows do out[i] = normalize(rows[i]) end
    return out
end

function Bridge.GetOwnedVehicleByPlate(plate, ownerId)
    if type(plate) ~= 'string' or type(ownerId) ~= 'string' then return nil end
    local rows = MySQL.query.await(
        ('SELECT %s FROM %s WHERE TRIM(%s) = ? AND %s = ? LIMIT 1'):format(SELECT, TBL, PLATE, OWNER), { plate, ownerId })
    return rows and rows[1] and normalize(rows[1]) or nil
end

function Bridge.GetVehicleByRef(ref)
    if type(ref) ~= 'string' then return nil end
    local rows = MySQL.query.await(('SELECT %s FROM %s WHERE %s = ? LIMIT 1'):format(SELECT, TBL, PLATE), { ref })
    return rows and rows[1] and normalize(rows[1]) or nil
end

function Bridge.GetVehicleProps(ref)
    if type(ref) ~= 'string' then return {} end
    local raw = MySQL.scalar.await(('SELECT %s FROM %s WHERE %s = ? LIMIT 1'):format(PROPS, TBL, PLATE), { ref })
    return decodeProps(raw)
end

function Bridge.IsVehicleOwnedBy(ref, ownerId)
    if type(ref) ~= 'string' or type(ownerId) ~= 'string' then return false end
    local owner = MySQL.scalar.await(('SELECT %s FROM %s WHERE %s = ? LIMIT 1'):format(OWNER, TBL, PLATE), { ref })
    return owner ~= nil and owner == ownerId
end

function Bridge.ClaimVehicleOut(ref)
    if type(ref) ~= 'string' then return false end
    return (MySQL.update.await(
        ('UPDATE %s SET %s = 0 WHERE %s = ? AND %s = 1'):format(TBL, STORED, PLATE, STORED), { ref }) or 0) > 0
end

function Bridge.ReleaseImpound(ref, garage)
    if type(ref) ~= 'string' or not IMPND then return false end
    local sets = ('%s = 1, %s = NULL'):format(STORED, IMPND)
    local params = { ref }
    if GARAGE then sets = ('%s = 1, %s = ?, %s = NULL'):format(STORED, GARAGE, IMPND); params = { garage, ref } end
    return (MySQL.update.await(
        ('UPDATE %s SET %s WHERE %s = ? AND %s IS NOT NULL AND %s <> \'\''):format(TBL, sets, PLATE, IMPND, IMPND),
        params) or 0) > 0
end

function Bridge.SetVehicleStateByRef(ref, state)
    if type(ref) ~= 'string' then return false end
    state = tonumber(state)
    if state == 1 then
        return (MySQL.update.await(('UPDATE %s SET %s = 1 WHERE %s = ?'):format(TBL, STORED, PLATE), { ref }) or 0) > 0
    elseif state == 0 then
        return (MySQL.update.await(('UPDATE %s SET %s = 0 WHERE %s = ?'):format(TBL, STORED, PLATE), { ref }) or 0) > 0
    end
    return false
end

function Bridge.SetVehicleOwner(ref, newOwnerId)
    if type(ref) ~= 'string' or type(newOwnerId) ~= 'string' then return false end
    return (MySQL.update.await(('UPDATE %s SET %s = ? WHERE %s = ?'):format(TBL, OWNER, PLATE), { newOwnerId, ref }) or 0) > 0
end

function Bridge.SaveVehicleStored(ref, data)
    if type(ref) ~= 'string' or type(data) ~= 'table' then return false end
    -- ESX keeps fuel/health inside the props blob, so saving props persists them.
    if type(data.props) == 'string' and GARAGE then
        return (MySQL.update.await(
            ('UPDATE %s SET %s = 1, %s = ?, %s = ? WHERE %s = ?'):format(TBL, STORED, GARAGE, PROPS, PLATE),
            { data.garage, data.props, ref }) or 0) > 0
    elseif type(data.props) == 'string' then
        return (MySQL.update.await(
            ('UPDATE %s SET %s = 1, %s = ? WHERE %s = ?'):format(TBL, STORED, PROPS, PLATE),
            { data.props, ref }) or 0) > 0
    elseif GARAGE then
        return (MySQL.update.await(
            ('UPDATE %s SET %s = 1, %s = ? WHERE %s = ?'):format(TBL, STORED, GARAGE, PLATE),
            { data.garage, ref }) or 0) > 0
    end
    return (MySQL.update.await(('UPDATE %s SET %s = 1 WHERE %s = ?'):format(TBL, STORED, PLATE), { ref }) or 0) > 0
end

function Bridge.CreateOwnedVehicle(data)
    if type(data) ~= 'table' or type(data.ownerId) ~= 'string' or type(data.plate) ~= 'string' then return nil end
    -- ESX has no model column; the model lives inside the props JSON as a hash.
    local props = json.encode({ model = data.hash, plate = data.plate, fuelLevel = 100, engineHealth = 1000, bodyHealth = 1000 })
    local cols, vals, params
    if VTYPE then
        cols = ('%s, %s, %s, %s, %s'):format(OWNER, PLATE, PROPS, VTYPE, STORED)
        vals = "?, ?, ?, ?, 1"
        params = { data.ownerId, data.plate, props, 'car' }
    else
        cols = ('%s, %s, %s, %s'):format(OWNER, PLATE, PROPS, STORED)
        vals = "?, ?, ?, 1"
        params = { data.ownerId, data.plate, props }
    end
    local ok = MySQL.insert.await(('INSERT INTO %s (%s) VALUES (%s)'):format(TBL, cols, vals), params)
    -- owned_vehicles has no auto-increment id; success = the plate is the ref.
    return ok ~= nil and data.plate or nil
end

function Bridge.DeleteVehicleRow(ref)
    if type(ref) ~= 'string' then return false end
    return (MySQL.update.await(('DELETE FROM %s WHERE %s = ?'):format(TBL, PLATE), { ref }) or 0) > 0
end

function Bridge.IsPlateFree(plate)
    if type(plate) ~= 'string' then return false end
    return MySQL.scalar.await(('SELECT 1 FROM %s WHERE %s = ? LIMIT 1'):format(TBL, PLATE), { plate }) == nil
end

function Bridge.ReconcileOutVehicles()
    return MySQL.update.await(('UPDATE %s SET %s = 1 WHERE %s = 0'):format(TBL, STORED, STORED)) or 0
end

Bridge.framework = 'esx'
Bridge.ready = true
Nexus.log('ESX adapter attached — Banking + Garage + Finance (owned_vehicles, plate-keyed).')
