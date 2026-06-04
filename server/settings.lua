--[[============================================================================
    DRIVELINE — server/settings.lua
    The Config Service. config.lua provides DEFAULTS; the nexus_config table
    overrides whole sections (garages, catalog). The in-game creator mutates
    these and we hot-reload + broadcast a live snapshot to all clients — no
    restart. Owners who never touch the creator run pure config.lua.

    In-memory the live values use vectors (so the brains use them unchanged);
    on the wire / in the DB they're plain {x,y,z[,w]} tables.
============================================================================]]

Nexus = Nexus or {}
Nexus.Settings = Nexus.Settings or {}
local S = Nexus.Settings
local live = {}

-- coord (de)serialisation -----------------------------------------------------
local function vecToPlain(v)
    local t = type(v)
    if t == 'vector4' then return { x = v.x, y = v.y, z = v.z, w = v.w } end
    if t == 'vector3' then return { x = v.x, y = v.y, z = v.z } end
    return v
end
local function toVec3(t) return type(t) == 'table' and vector3((t.x or 0) + 0.0, (t.y or 0) + 0.0, (t.z or 0) + 0.0) or t end
local function toVec4(t) return type(t) == 'table' and vector4((t.x or 0) + 0.0, (t.y or 0) + 0.0, (t.z or 0) + 0.0, (t.w or 0) + 0.0) or t end

local function serializeGarages(garages)
    local out = {}
    for k, g in pairs(garages or {}) do
        out[k] = { label = g.label, type = g.type, targetRadius = g.targetRadius, blip = g.blip,
                   access = vecToPlain(g.access), spawn = vecToPlain(g.spawn) }
    end
    return out
end
local function deserializeGarages(plain)
    local out = {}
    for k, g in pairs(plain or {}) do
        out[k] = { label = g.label, type = g.type, targetRadius = g.targetRadius, blip = g.blip,
                   access = toVec3(g.access), spawn = toVec4(g.spawn) }
    end
    return out
end

-- load: config defaults, then overlay DB rows ---------------------------------
function S.load()
    live.garages = deserializeGarages(serializeGarages(Config.Garage.locations)) -- deep copy (fresh vectors)
    live.catalog = {}
    for i, e in ipairs(Config.Finance.catalog or {}) do
        live.catalog[i] = { model = e.model, label = e.label, price = e.price, category = e.category }
    end

    local rows = MySQL.query.await('SELECT k, v FROM nexus_config') or {}
    for _, r in ipairs(rows) do
        local ok, decoded = pcall(json.decode, r.v)
        if ok and type(decoded) == 'table' then
            if r.k == 'garages' then live.garages = deserializeGarages(decoded)
            elseif r.k == 'catalog' then live.catalog = decoded end
        end
    end
    S.loaded = true
end

--- Live value for a section. Falls back to config defaults before load finishes.
function S.get(section)
    if section == 'garages' then return live.garages or Config.Garage.locations end
    if section == 'catalog' then return live.catalog or (Config.Finance.catalog or {}) end
    return live[section]
end

--- Client-safe snapshot (plain coords) for broadcast / fetch.
function S.snapshot()
    return { garages = serializeGarages(S.get('garages')), catalog = S.get('catalog') }
end

local function persist(section)
    local payload = (section == 'garages') and serializeGarages(live.garages) or live[section]
    MySQL.prepare.await('INSERT INTO nexus_config (k, v) VALUES (?, ?) ON DUPLICATE KEY UPDATE v = VALUES(v)',
        { section, json.encode(payload) })
end

function S.broadcast()
    TriggerClientEvent('nexus:cl:settings', -1, S.snapshot())
end

-- granular mutators (input comes from the admin creator, server-validated) -----
local VALID_GTYPE = { public = true, impound = true, job = true, gang = true }

function S.upsertGarage(key, def)
    if type(key) ~= 'string' or key == '' or type(def) ~= 'table' then return false end
    local access = toVec3(def.access)
    if not access then return false end
    live.garages[key] = {
        label        = tostring(def.label or key),
        type         = VALID_GTYPE[def.type] and def.type or 'public',
        targetRadius = math.min(60.0, math.max(2.0, tonumber(def.targetRadius) or 15.0)),
        blip         = def.blip ~= false,
        access       = access,
        spawn        = toVec4(def.spawn or def.access),
    }
    persist('garages'); S.broadcast(); return true
end

function S.removeGarage(key)
    if not live.garages[key] then return false end
    live.garages[key] = nil
    persist('garages'); S.broadcast(); return true
end

function S.upsertCatalog(entry)
    if type(entry) ~= 'table' or type(entry.model) ~= 'string' or entry.model == '' then return false end
    local e = {
        model    = entry.model:lower(),
        label    = tostring(entry.label or entry.model),
        price    = math.max(1, math.floor(tonumber(entry.price) or 0)),
        category = entry.category,
    }
    for i, c in ipairs(live.catalog) do
        if c.model == e.model then live.catalog[i] = e; persist('catalog'); S.broadcast(); return true end
    end
    live.catalog[#live.catalog + 1] = e
    persist('catalog'); S.broadcast(); return true
end

function S.removeCatalog(model)
    for i, c in ipairs(live.catalog) do
        if c.model == model then table.remove(live.catalog, i); persist('catalog'); S.broadcast(); return true end
    end
    return false
end

-- Clients fetch the current snapshot on load.
lib.callback.register('nexus:sv:settings', function() return S.snapshot() end)

CreateThread(function()
    local tries = 0
    while not Nexus.Bridge.ready and tries < 200 do Wait(100); tries = tries + 1 end
    Wait(400)
    S.load()
    Nexus.log(('Settings loaded — %d garages, %d catalog vehicles.')
        :format(Nexus.Util.count(S.get('garages')), #S.get('catalog')))
end)
