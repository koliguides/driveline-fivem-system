--[[============================================================================
    DRIVELINE — server/creator.lua
    Admin-gated endpoints for the in-game creator. Every call re-checks
    Bridge.IsAdmin(source) server-side (the client menu is just UX; authority is
    here). All mutations go through Nexus.Settings, which persists + hot-reloads
    + broadcasts to every client — no restart.
============================================================================]]

local Bridge = Nexus.Bridge
local function admin(source) return Bridge.IsAdmin(source) == true end

lib.callback.register('nexus:sv:creator:check', function(source)
    return admin(source)
end)

lib.callback.register('nexus:sv:creator:garageUpsert', function(source, data)
    if not admin(source) then return { ok = false } end
    if type(data) ~= 'table' then return { ok = false } end
    return { ok = Nexus.Settings.upsertGarage(data.key, data.def) == true }
end)

lib.callback.register('nexus:sv:creator:garageRemove', function(source, data)
    if not admin(source) then return { ok = false } end
    return { ok = Nexus.Settings.removeGarage(data and data.key) == true }
end)

lib.callback.register('nexus:sv:creator:catalogUpsert', function(source, data)
    if not admin(source) then return { ok = false } end
    return { ok = Nexus.Settings.upsertCatalog(data and data.entry) == true }
end)

lib.callback.register('nexus:sv:creator:catalogRemove', function(source, data)
    if not admin(source) then return { ok = false } end
    return { ok = Nexus.Settings.removeCatalog(data and data.model) == true }
end)
