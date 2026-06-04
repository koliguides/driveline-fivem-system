--[[============================================================================
    DRIVELINE — client/keys.lua
    Vehicle-keys bridge. Same adapter pattern as the framework/target bridges:
    auto-detect the running keys system and hand the player keys when a car is
    retrieved or a financed car is taken out. Verified give APIs:
      - wasabi_carlock          : exports.wasabi_carlock:GiveKey(plate)
      - MrNewbVehicleKeys       : exports.MrNewbVehicleKeys:GiveKeysByPlate(plate)
      - qs-vehiclekeys          : exports['qs-vehiclekeys']:GiveKeys(plate) (+ event fallback)
      - qb-vehiclekeys / qbx    : TriggerEvent('vehiclekeys:client:SetOwner', plate) (de-facto standard)
    With no keys system running, the standard event is simply unhandled — a safe no-op.
============================================================================]]

Nexus = Nexus or {}
Nexus.Keys = Nexus.Keys or {}

local function detect()
    local o = (Config and Config.Keys) or 'auto'
    if o ~= 'auto' then return o end
    if GetResourceState('wasabi_carlock')     == 'started' then return 'wasabi' end
    if GetResourceState('MrNewbVehicleKeys')  == 'started' then return 'mrnewb' end
    if GetResourceState('qs-vehiclekeys')     == 'started' then return 'qs' end
    if GetResourceState('qbx_vehiclekeys')    == 'started' then return 'qb' end
    if GetResourceState('qb-vehiclekeys')     == 'started' then return 'qb' end
    return 'qb' -- default: the universal SetOwner event (no-op if nothing listens)
end

Nexus.Keys.system = detect()

--- Give the local player keys to a freshly spawned/owned vehicle.
function Nexus.Keys.give(vehicle, plate)
    if Nexus.Keys.system == 'none' or type(plate) ~= 'string' then return end
    local sys = Nexus.Keys.system
    pcall(function()
        if sys == 'wasabi' then
            exports.wasabi_carlock:GiveKey(plate)
        elseif sys == 'mrnewb' then
            exports.MrNewbVehicleKeys:GiveKeysByPlate(plate)
        elseif sys == 'qs' then
            exports['qs-vehiclekeys']:GiveKeys(plate)
        else
            TriggerEvent('vehiclekeys:client:SetOwner', plate)
        end
    end)
end
