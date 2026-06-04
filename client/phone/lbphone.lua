--[[============================================================================
    DRIVELINE — client/phone/lbphone.lua
    lb-phone adapter. Self-disables unless lb-phone is the active phone.
    Maps the normalized Nexus.Phone contract onto lb-phone's custom-app API.

    UI <-> client wiring (verified against lb-phone docs):
      - UI calls window.fetchNui(event, data) -> routed to https://driveline/event
        -> our RegisterNUICallback(event, cb)            [Nexus.Phone.onMessage]
      - client -> UI live updates: SendCustomAppMessage(appId, data)
        -> UI listens via useNuiEvent/onNuiEvent          [Nexus.Phone.sendMessage]
      - one index.html serves both apps; the UI reads window.appName to choose
        the Bank or Garage view, so the two apps share one look.
============================================================================]]

if Nexus.PhoneType ~= 'lbphone' then return end

local phone = exports['lb-phone']
local registered = {} -- ids we added, for cleanup

function Nexus.Phone.registerApp(def)
    if type(def) ~= 'table' or not def.id then return false end
    local ok, err = phone:AddCustomApp({
        identifier  = def.id,
        name        = def.name,
        description = def.description,
        icon        = def.icon,        -- optional; lb-phone shows a default if nil
        ui          = ('%s/ui/index.html'):format(GetCurrentResourceName()),
        defaultApp  = true,            -- auto-installed, no in-phone "download" step
    })
    if ok then
        registered[def.id] = true
    else
        Nexus.warn(('lb-phone AddCustomApp failed for %s: %s'):format(def.id, tostring(err)))
    end
    return ok and true or false
end

function Nexus.Phone.notify(opts)
    if type(opts) ~= 'table' then return end
    phone:SendNotification({
        app     = opts.app,
        title   = opts.title or (Config and Config.Brand) or 'Nexus',
        content = opts.content,
    })
end

function Nexus.Phone.sendMessage(appId, data)
    phone:SendCustomAppMessage(appId, data)
end

--- UI -> client. handler signature: function(data, cb) ... cb(result) end
function Nexus.Phone.onMessage(event, handler)
    RegisterNUICallback(event, handler)
end

-- Wait until lb-phone is actually started before declaring the phone ready
-- (the export needs a moment to exist after the resource starts).
CreateThread(function()
    local tries = 0
    while GetResourceState('lb-phone') ~= 'started' and tries < 200 do
        Wait(250); tries = tries + 1
    end
    if GetResourceState('lb-phone') ~= 'started' then
        Nexus.warn('lb-phone never reached "started"; phone apps will not register.')
        return
    end
    Wait(500) -- small settle so the export is callable
    Nexus.Phone._markReady()
    Nexus.log('lb-phone adapter ready.')
end)

AddEventHandler('onResourceStop', function(resource)
    if resource ~= GetCurrentResourceName() then return end
    for id in pairs(registered) do
        pcall(function() phone:RemoveCustomApp(id) end)
    end
end)
