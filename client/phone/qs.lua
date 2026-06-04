--[[============================================================================
    DRIVELINE — client/phone/qs.lua
    Quasar qs-smartphone adapter. Verified against the QS Developer API:
    apps are iframe UIs registered via exports['qs-smartphone']:addCustomApp,
    and the iframe talks to our resource with the standard fetchNui pattern
    (which our universal Phone.onMessage already handles). We pass the app id in
    the iframe URL query so the UI knows which view to render (QS doesn't inject
    an appName global the way lb-phone does).
============================================================================]]

if Nexus.PhoneType ~= 'qs' then return end

local phone = exports['qs-smartphone']
local registered = {}

function Nexus.Phone.registerApp(def)
    if type(def) ~= 'table' or not def.id then return false end
    local res = GetCurrentResourceName()
    local ok, err = phone:addCustomApp({
        id          = def.id,
        label       = def.name,
        description  = def.description,
        icon         = def.icon,
        category     = 'Business',
        creator      = Config and Config.Brand or 'Nexus',
        appStoreOnly = false,  -- pre-installed on the home screen
        price        = 0,
        sizeMb       = 5,
        iframe       = { url = ('https://cfx-nui-%s/ui/index.html?app=%s'):format(res, def.id) },
        custom       = { enabled = true, bridge = { enabled = true,
            allowedOrigins = { ('https://cfx-nui-%s'):format(res) } } },
    })
    if ok then registered[def.id] = true
    else Nexus.warn(('qs-smartphone addCustomApp failed for %s: %s'):format(def.id, tostring(err))) end
    return ok and true or false
end

function Nexus.Phone.notify(opts)
    if type(opts) ~= 'table' then return end
    lib.notify({ title = opts.title or (Config and Config.Brand), description = opts.content })
end

-- QS iframe apps re-fetch on open; client->UI push isn't a documented export, so
-- this is a best-effort no-op (the loop still works via request/response).
function Nexus.Phone.sendMessage(_, _) end

CreateThread(function()
    local tries = 0
    while GetResourceState('qs-smartphone') ~= 'started' and tries < 200 do Wait(250); tries = tries + 1 end
    if GetResourceState('qs-smartphone') ~= 'started' then
        Nexus.warn('qs-smartphone never started; apps will not register.'); return
    end
    Wait(500)
    Nexus.Phone._markReady()
    Nexus.log('qs-smartphone adapter ready.')
end)

AddEventHandler('onResourceStop', function(resource)
    if resource ~= GetCurrentResourceName() then return end
    for id in pairs(registered) do pcall(function() phone:removeCustomApp(id) end) end
end)
