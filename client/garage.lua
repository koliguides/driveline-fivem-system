--[[============================================================================
    DRIVELINE — client/garage.lua
    Garage client: world interaction + entity spawn/store. The server already
    authorised everything (ownership, state, distance) and owns the DB; here we
    only instantiate/remove the entity and apply the player's own props.

    Performance: garages are lib.points; the ox_target zone is created ONLY while
    the player is within range (onEnter) and torn down on exit. Zero idle cost.
============================================================================]]

Nexus = Nexus or {}
Nexus.GarageClient = Nexus.GarageClient or {}
local GC = Nexus.GarageClient

local function trim(s) return (s or ''):gsub('^%s+', ''):gsub('%s+$', '') end
local function notifyErr(key) lib.notify({ type = 'error', description = locale('error.' .. (key or 'generic')) }) end

-- ----------------------------------------------------------------------------
-- Spawn an authorised vehicle client-side, apply props, seat the player.
-- Returns true on success. Bounded waits only.
-- ----------------------------------------------------------------------------
function GC.spawn(resp)
    if type(resp) ~= 'table' or not resp.spawn then return false end
    local hash = type(resp.model) == 'string' and joaat(resp.model) or resp.model
    if not hash or not IsModelInCdimage(hash) then return false end

    RequestModel(hash)
    local waited, budget = 0, Config.Garage.spawnTimeoutMs or 10000
    while not HasModelLoaded(hash) and waited < budget do Wait(50); waited = waited + 50 end
    if not HasModelLoaded(hash) then return false end

    local s = resp.spawn
    local veh = CreateVehicle(hash, s.x + 0.0, s.y + 0.0, s.z + 0.0, s.w + 0.0, true, false)
    local exist = 0
    while not DoesEntityExist(veh) and exist < 2000 do Wait(10); exist = exist + 10 end
    SetModelAsNoLongerNeeded(hash)
    if not DoesEntityExist(veh) then return false end

    SetVehicleNumberPlateText(veh, resp.plate)
    Nexus.ClientFw.setProps(veh, resp.props)
    SetVehicleOnGroundProperly(veh)
    SetPedIntoVehicle(PlayerPedId(), veh, -1)
    SetEntityAsMissionEntity(veh, true, true) -- protect from engine cleanup
    Nexus.Keys.give(veh, resp.plate)          -- hand over keys (any keys system)
    return true
end

-- ----------------------------------------------------------------------------
-- Retrieve flow: ask server, then spawn.
-- ----------------------------------------------------------------------------
function GC.retrieve(ref)
    local res = lib.callback.await('nexus:sv:garageRetrieve', false, { ref = ref })
    if not res or not res.ok then return false, res and res.error or 'generic' end
    local ok = GC.spawn(res)
    return ok, ok and nil or 'generic'
end

-- ----------------------------------------------------------------------------
-- Store the vehicle the player is currently in.
-- ----------------------------------------------------------------------------
function GC.storeCurrent()
    local ped = PlayerPedId()
    local veh = GetVehiclePedIsIn(ped, false)
    if veh == 0 then return false, 'generic' end

    local props = Nexus.ClientFw.getProps(veh)
    local res = lib.callback.await('nexus:sv:garageStore', false, {
        plate  = trim(GetVehicleNumberPlateText(veh)),
        props  = props,
        fuel   = props and props.fuelLevel,
        engine = props and props.engineHealth,
        body   = props and props.bodyHealth,
    })
    if not (res and res.ok) then return false, res and res.error or 'generic' end

    -- Remove the entity. Briefly request control if we don't have it.
    if not NetworkHasControlOfEntity(veh) then
        NetworkRequestControlOfEntity(veh)
        local c = 0
        while not NetworkHasControlOfEntity(veh) and c < 20 do Wait(10); c = c + 1 end
    end
    SetEntityAsMissionEntity(veh, true, true)
    DeleteVehicle(veh)
    return true, res.seized and 'seized' or 'stored'
end

-- ----------------------------------------------------------------------------
-- Pay impound straight from the phone/world.
-- ----------------------------------------------------------------------------
function GC.payImpound(ref, account)
    return lib.callback.await('nexus:sv:garagePayImpound', false, { ref = ref, account = account })
end

-- ----------------------------------------------------------------------------
-- World menu (ox_lib context) — the reliable retrieve/release path.
-- ----------------------------------------------------------------------------
local function financeDesc(v)
    if v.finance and v.finance.balanceRemaining then
        return ('%s • $%s left'):format(locale('status.financed'), Nexus.Util.formatMoney(v.finance.balanceRemaining))
    end
    return locale('status.garaged')
end

--- Fetch the owned-vehicle list and resolve each model to a clean display name
--- (root fix for ESX hashes; nicer labels on QB too). Used by the phone app and
--- the world menu so names look right everywhere.
function Nexus.GarageClient.fetchList()
    local res = lib.callback.await('nexus:sv:garageList', false)
    if res and res.ok and res.vehicles then
        for _, v in ipairs(res.vehicles) do v.model = Nexus.ClientFw.displayName(v.model) end
    end
    return res
end

local function openGarageMenu(g)
    CreateThread(function()
        local res = Nexus.GarageClient.fetchList()
        if not (res and res.ok) then notifyErr(res and res.error); return end

        local isImpound = g.type == 'impound'
        local options = {}
        for _, v in ipairs(res.vehicles) do
            if isImpound and v.state == 2 then
                local fee = (v.depotprice and v.depotprice > 0) and v.depotprice or (Config.Garage.impound.defaultFee or 500)
                options[#options + 1] = {
                    title = ('%s • %s'):format(v.model, v.plate),
                    description = locale('garage.pay_release', Nexus.Util.formatMoney(fee)),
                    icon = 'fas fa-money-bill',
                    onSelect = function()
                        local r = GC.payImpound(v.ref, Config.Accounts.bank)
                        if r and r.ok then
                            lib.notify({ type = 'success', description = locale('notify.impound_paid', Nexus.Util.formatMoney(r.fee), v.model) })
                        else notifyErr(r and r.error) end
                    end,
                }
            elseif not isImpound and v.state == 1 then
                options[#options + 1] = {
                    title = ('%s • %s'):format(v.model, v.plate),
                    description = financeDesc(v),
                    icon = 'fas fa-car',
                    onSelect = function()
                        local ok, err = GC.retrieve(v.ref)
                        if ok then lib.notify({ type = 'success', description = locale('notify.retrieved') })
                        else notifyErr(err) end
                    end,
                }
            end
        end
        if #options == 0 then options[1] = { title = locale('garage.empty'), disabled = true } end

        lib.registerContext({
            id = 'nexus_garage_menu',
            title = locale(isImpound and 'garage.impound_title' or 'garage.menu_title', Config.Brand),
            options = options,
        })
        lib.showContext('nexus_garage_menu')
    end)
end

-- ----------------------------------------------------------------------------
-- World setup: blips (static) + lib.points (proximity) that lazily add/remove
-- the target zone. REBUILDABLE — the Config Service broadcasts settings and we
-- tear down + rebuild live, so admins add/edit garages with no restart.
-- ----------------------------------------------------------------------------
local builtPoints, builtBlips = {}, {}
local function toV3(t) return type(t) == 'table' and vector3((t.x or 0)+0.0,(t.y or 0)+0.0,(t.z or 0)+0.0) or t end

local function clearWorld()
    for _, p in ipairs(builtPoints) do
        if p.zoneId then Nexus.Target.remove(p.zoneId); p.zoneId = nil end
        if p.remove then p:remove() end
    end
    for _, b in ipairs(builtBlips) do if DoesBlipExist(b) then RemoveBlip(b) end end
    builtPoints, builtBlips = {}, {}
end

local function buildGarage(key, g)
    local access = toV3(g.access)   -- snapshot coords arrive as plain {x,y,z}
    if g.blip then
        local blip = AddBlipForCoord(access.x, access.y, access.z)
        SetBlipSprite(blip, Config.Garage.blipSprite or 357)
        SetBlipColour(blip, Config.Garage.blipColor or 3)
        SetBlipScale(blip, Config.Garage.blipScale or 0.7)
        SetBlipAsShortRange(blip, true)
        BeginTextCommandSetBlipName('STRING')
        AddTextComponentSubstringPlayerName(g.label or 'Garage')
        EndTextCommandSetBlipName(blip)
        builtBlips[#builtBlips + 1] = blip
    end

    local point = lib.points.new({ coords = access, distance = g.targetRadius or 15.0 })
    builtPoints[#builtPoints + 1] = point

    function point:onEnter()
        if self.zoneId then return end
        local isImpound = g.type == 'impound'
        self.zoneId = Nexus.Target.addSphere('nexus_garage_' .. key, access, 3.0, {
            {
                name = 'nexus_open_' .. key,
                icon = isImpound and 'fas fa-car-burst' or 'fas fa-warehouse',
                label = locale(isImpound and 'garage.open_impound' or 'garage.open'),
                distance = 2.5,
                canInteract = function() return not IsPedInAnyVehicle(PlayerPedId(), false) end,
                onSelect = function() openGarageMenu(g) end,
            },
            {
                name = 'nexus_store_' .. key,
                icon = 'fas fa-square-parking',
                label = locale('garage.store'),
                distance = 4.0,
                canInteract = function() return IsPedInAnyVehicle(PlayerPedId(), false) end,
                onSelect = function()
                    CreateThread(function()
                        local ok, info = GC.storeCurrent()
                        if ok then
                            lib.notify({ type = 'success', description = locale(info == 'seized' and 'notify.seized' or 'notify.stored') })
                        else notifyErr(info) end
                    end)
                end,
            },
        })
    end

    function point:onExit()
        if self.zoneId then
            Nexus.Target.remove(self.zoneId)
            self.zoneId = nil
        end
    end
end

--- Tear down and rebuild every garage point/blip from a settings snapshot.
function Nexus.GarageClient.rebuildWorld(garages)
    if not Nexus.Target.ready then return end
    clearWorld()
    for key, g in pairs(garages or {}) do buildGarage(key, g) end
end

CreateThread(function()
    if not Nexus.Target.ready then
        Nexus.warn('No target system (ox_target/qb-target) detected — garage world interaction disabled (the phone app still works).')
        return
    end
    while not NetworkIsPlayerActive(PlayerId()) do Wait(500) end
    local snap = lib.callback.await('nexus:sv:settings', false)
    Nexus.GarageClient.rebuildWorld(snap and snap.garages or {})
    Nexus.log('Garage world points built from live settings.')
end)

-- Hot reload when an admin edits garages via the creator.
RegisterNetEvent('nexus:cl:settings', function(snap)
    if snap and snap.garages then Nexus.GarageClient.rebuildWorld(snap.garages) end
end)

-- ----------------------------------------------------------------------------
-- Phone app (UI) intents for the Garage app.
-- ----------------------------------------------------------------------------
-- garageList goes through fetchList so the UI gets resolved display names.
Nexus.Phone.onMessage('garageList', function(_, cb)
    CreateThread(function() cb(Nexus.GarageClient.fetchList() or { ok = false, error = 'generic' }) end)
end)

Nexus.Phone.onMessage('garageRetrieve', function(data, cb)
    CreateThread(function()
        local ok, err = GC.retrieve(data and data.ref)
        cb({ ok = ok == true, error = (ok ~= true) and (err or 'generic') or nil })
    end)
end)

Nexus.Phone.onMessage('garageStore', function(_, cb)
    CreateThread(function()
        local ok, info = GC.storeCurrent()
        cb({ ok = ok == true, seized = info == 'seized' or nil, error = (ok ~= true) and (info or 'generic') or nil })
    end)
end)

Nexus.Phone.onMessage('garagePayImpound', function(data, cb)
    CreateThread(function()
        cb(GC.payImpound(data and data.ref, data and data.account) or { ok = false, error = 'generic' })
    end)
end)
