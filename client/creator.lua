--[[============================================================================
    DRIVELINE — client/creator.lua
    In-game, no-restart creator (admins only). /drivelinecreator opens ox_lib menus
    to add/edit/remove garages (using your live position) and manage the finance
    catalog. Changes apply instantly server-wide via the Config Service — this is
    the "edit live, no restart" buyer test.
============================================================================]]

local function brand() return (Config and Config.Brand) or 'Nexus' end
local function notify(ok, msg) lib.notify({ type = ok and 'success' or 'error', description = msg }) end

local openMain, manageGarages, manageCatalog, addGarageHere

local function pushGarage(key, def)
    local r = lib.callback.await('nexus:sv:creator:garageUpsert', false, { key = key, def = def })
    notify(r and r.ok, (r and r.ok) and 'Saved — live for everyone.' or 'Save failed (admin only?).')
end

-- Add a garage at the player's current position --------------------------------
function addGarageHere()
    local input = lib.inputDialog(brand() .. ' — New garage', {
        { type = 'input',  label = 'Label', required = true, default = 'New Garage' },
        { type = 'select', label = 'Type', required = true, default = 'public', options = {
            { label = 'Public garage', value = 'public' },
            { label = 'Impound lot',   value = 'impound' },
        } },
        { type = 'number', label = 'Interaction radius (m)', default = 15, min = 2, max = 60 },
    })
    if not input then return end
    local ped = PlayerPedId()
    local c = GetEntityCoords(ped)
    local h = GetEntityHeading(ped)
    local key = ('g_%d'):format(GetGameTimer())
    pushGarage(key, {
        label = input[1], type = input[2], targetRadius = input[3], blip = true,
        access = { x = c.x, y = c.y, z = c.z },
        spawn  = { x = c.x, y = c.y, z = c.z, w = h },   -- cars spawn where you stood
    })
end

-- Per-garage actions ------------------------------------------------------------
local function editGarage(key, g)
    lib.registerContext({
        id = 'nexus_creator_garage', menu = 'nexus_creator_garages', title = g.label or key,
        options = {
            { title = 'Move here', description = 'Set access + spawn to your current position', icon = 'fas fa-location-crosshairs',
              onSelect = function()
                  local c = GetEntityCoords(PlayerPedId()); local h = GetEntityHeading(PlayerPedId())
                  pushGarage(key, { label = g.label, type = g.type, targetRadius = g.targetRadius, blip = g.blip,
                      access = { x = c.x, y = c.y, z = c.z }, spawn = { x = c.x, y = c.y, z = c.z, w = h } })
              end },
            { title = 'Remove garage', icon = 'fas fa-trash', iconColor = '#f87171',
              onSelect = function()
                  local r = lib.callback.await('nexus:sv:creator:garageRemove', false, { key = key })
                  notify(r and r.ok, (r and r.ok) and 'Removed.' or 'Failed.')
              end },
        },
    })
    lib.showContext('nexus_creator_garage')
end

function manageGarages()
    local snap = lib.callback.await('nexus:sv:settings', false)
    local options = { { title = '+ Add garage here', icon = 'fas fa-plus', onSelect = addGarageHere } }
    for key, g in pairs((snap and snap.garages) or {}) do
        options[#options + 1] = {
            title = g.label or key,
            description = ('%s · type: %s'):format(key, g.type or 'public'),
            icon = (g.type == 'impound') and 'fas fa-car-burst' or 'fas fa-warehouse',
            onSelect = function() editGarage(key, g) end,
        }
    end
    lib.registerContext({ id = 'nexus_creator_garages', menu = 'nexus_creator', title = 'Garages', options = options })
    lib.showContext('nexus_creator_garages')
end

-- Finance catalog ---------------------------------------------------------------
local function addCatalog()
    local input = lib.inputDialog(brand() .. ' — Finance a model', {
        { type = 'input',  label = 'Vehicle model (spawn name)', required = true, placeholder = 'e.g. sultan' },
        { type = 'input',  label = 'Display label', required = true, placeholder = 'e.g. Karin Sultan' },
        { type = 'number', label = 'Price', required = true, default = 50000, min = 1 },
    })
    if not input then return end
    local r = lib.callback.await('nexus:sv:creator:catalogUpsert', false,
        { entry = { model = input[1], label = input[2], price = input[3] } })
    notify(r and r.ok, (r and r.ok) and 'Catalog updated — live.' or 'Failed.')
end

function manageCatalog()
    local snap = lib.callback.await('nexus:sv:settings', false)
    local options = { { title = '+ Add / edit a model', icon = 'fas fa-plus', onSelect = addCatalog } }
    for _, c in ipairs((snap and snap.catalog) or {}) do
        options[#options + 1] = {
            title = c.label or c.model,
            description = ('%s · $%s'):format(c.model, tostring(c.price)),
            icon = 'fas fa-car',
            onSelect = function()
                local r = lib.callback.await('nexus:sv:creator:catalogRemove', false, { model = c.model })
                notify(r and r.ok, (r and r.ok) and ('Removed %s.'):format(c.label or c.model) or 'Failed.')
            end,
        }
    end
    lib.registerContext({ id = 'nexus_creator_catalog', menu = 'nexus_creator', title = 'Finance catalog', options = options })
    lib.showContext('nexus_creator_catalog')
end

function openMain()
    lib.registerContext({
        id = 'nexus_creator', title = brand() .. ' Creator',
        options = {
            { title = 'Add garage here', description = 'Drop a garage at your position', icon = 'fas fa-plus', onSelect = addGarageHere },
            { title = 'Manage garages',  description = 'Edit / move / remove garages',   icon = 'fas fa-warehouse', onSelect = manageGarages },
            { title = 'Finance catalog',  description = 'Add / remove financeable cars',   icon = 'fas fa-car', onSelect = manageCatalog },
        },
    })
    lib.showContext('nexus_creator')
end

RegisterCommand('drivelinecreator', function()
    CreateThread(function()
        if lib.callback.await('nexus:sv:creator:check', false) ~= true then
            notify(false, 'Creator is admin-only.')
            return
        end
        openMain()
    end)
end, false)

TriggerEvent('chat:addSuggestion', '/drivelinecreator', 'Open the Nexus live creator (admin)')
