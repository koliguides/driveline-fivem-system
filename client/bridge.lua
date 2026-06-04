--[[============================================================================
    DRIVELINE — client/bridge.lua
    Thin CLIENT-side framework bridge. The only framework-specific thing the
    client needs is vehicle-properties application, because the `mods` blob is
    stored in the framework's own format: Qbox uses ox_lib's format, QBCore uses
    its own. We pick the matching setter/getter so customisations restore right.
============================================================================]]

Nexus = Nexus or {}
Nexus.ClientFw = Nexus.ClientFw or {}

local function detect()
    local override = Config and Config.Framework
    if override and override ~= 'auto' then return override end
    if GetResourceState('qbx_core')    == 'started' then return 'qbox' end
    if GetResourceState('qb-core')     == 'started' then return 'qbcore' end
    if GetResourceState('es_extended') == 'started' then return 'esx' end
    return nil
end

Nexus.FW = detect()

local qbCore
local function QB()
    if qbCore == nil then qbCore = exports['qb-core']:GetCoreObject() end
    return qbCore
end

local esxObj
local function ESXobj()
    if esxObj == nil then esxObj = exports['es_extended']:getSharedObject() end
    return esxObj
end

--- Read vehicle properties in the active framework's format.
function Nexus.ClientFw.getProps(vehicle)
    if Nexus.FW == 'qbcore' then
        return QB().Functions.GetVehicleProperties(vehicle)
    elseif Nexus.FW == 'esx' then
        return ESXobj().Game.GetVehicleProperties(vehicle)
    end
    -- Qbox stores ox_lib format; ox_lib is the source of truth.
    return lib.getVehicleProperties(vehicle)
end

--- Apply vehicle properties using the matching setter for the stored format.
function Nexus.ClientFw.setProps(vehicle, props)
    if not props then return end
    if Nexus.FW == 'qbcore' then
        QB().Functions.SetVehicleProperties(vehicle, props)
        return
    elseif Nexus.FW == 'esx' then
        ESXobj().Game.SetVehicleProperties(vehicle, props)
        return
    end
    lib.setVehicleProperties(vehicle, props)
end

--- Resolve a vehicle model (name string OR hash) to a clean display label.
--- Root fix for ESX (owned_vehicles stores only the hash); also upgrades QB to
--- proper labels. Only the client can do this — these are game natives.
function Nexus.ClientFw.displayName(model)
    if model == nil then return 'Vehicle' end
    local hash = (type(model) == 'number') and model or joaat(tostring(model))
    local internal = GetDisplayNameFromVehicleModel(hash)
    if internal and internal ~= '' and internal ~= 'CARNOTFOUND' then
        local label = GetLabelText(internal)
        if label and label ~= '' and label ~= 'NULL' then return label end
        return internal
    end
    return tostring(model)
end
