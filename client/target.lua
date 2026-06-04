--[[============================================================================
    DRIVELINE — client/target.lua
    Thin target abstraction so world interaction works on ox_target OR qb-target.
    The garage code speaks ONE normalized option shape; this maps it to whichever
    target system the server runs. Auto-detected (Config.Target = 'auto').

    Normalized option (array passed to addSphere):
      { name, label, icon, distance?, canInteract?()->bool, onSelect()->void }
============================================================================]]

Nexus = Nexus or {}
Nexus.Target = Nexus.Target or {}
local T = Nexus.Target

local function detect()
    local o = (Config and Config.Target) or 'auto'
    if o == 'ox_target' or o == 'ox' then return 'ox' end
    if o == 'qb-target' or o == 'qb' then return 'qb' end
    if GetResourceState('ox_target') == 'started' then return 'ox' end
    if GetResourceState('qb-target') == 'started' then return 'qb' end
    return nil
end

T.system = detect()
T.ready  = T.system ~= nil

--- Add a spherical interaction zone. Returns an opaque handle for T.remove.
---@param name string  unique zone id
---@param coords vector3
---@param radius number
---@param options table  array of normalized options
function T.addSphere(name, coords, radius, options)
    if not T.ready then return nil end

    if T.system == 'ox' then
        -- ox_target already uses {name,label,icon,distance,canInteract,onSelect}.
        return exports.ox_target:addSphereZone({
            coords = coords, radius = radius, debug = Config.Debug, options = options,
        })
    end

    -- qb-target: different option shape (action vs onSelect) + named zones.
    local maxDist, mapped = 2.5, {}
    for i = 1, #options do
        local o = options[i]
        if o.distance and o.distance > maxDist then maxDist = o.distance end
        mapped[i] = {
            type = 'client',
            icon = o.icon,
            label = o.label,
            canInteract = function() return o.canInteract == nil or o.canInteract() end,
            action = function() if o.onSelect then o.onSelect() end end,
        }
    end
    exports['qb-target']:AddCircleZone(name, coords, radius,
        { name = name, useZ = true, debugPoly = Config.Debug },
        { options = mapped, distance = maxDist })
    return name
end

function T.remove(handle)
    if not handle or not T.ready then return end
    if T.system == 'ox' then
        exports.ox_target:removeZone(handle)
    else
        exports['qb-target']:RemoveZone(handle)
    end
end
