--[[============================================================================
    DRIVELINE — client/phone/adapter.lua
    The phone-agnostic contract. Our apps + client talk ONLY to Nexus.Phone.
    One adapter per phone fills registerApp/notify/sendMessage; everything else
    is shared. Detection always resolves to SOMETHING (standalone fallback), so
    the suite runs on any server regardless of which phone (or no phone) it has.

        Nexus.Phone.registerApp(def)          def = { id, name, description, icon, ui }
        Nexus.Phone.notify(opts)              opts = { title, content, app }
        Nexus.Phone.sendMessage(appId, data)  push live data to the app UI
        Nexus.Phone.onMessage(event, fn)      receive UI -> client; fn(data, cb)
        Nexus.Phone.onReady(fn)               run fn once the phone layer is up

    KEY INSIGHT (verified across lb-phone / qs-smartphone / qb-phone / our NUI):
    the UI's fetchNui(event) always routes to THIS resource's RegisterNUICallback,
    so onMessage is identical for every phone and lives here in the base.
============================================================================]]

Nexus = Nexus or {}

local function unimplemented(name)
    return function()
        Nexus.warn(('Phone.%s called but the "%s" adapter did not implement it.')
            :format(name, tostring(Nexus.PhoneType)))
    end
end

Nexus.Phone = {
    ready       = false,
    registerApp = unimplemented('registerApp'),
    notify      = unimplemented('notify'),
    sendMessage = unimplemented('sendMessage'),
}

--- Universal UI -> client receiver. The same for every phone: the app UI calls
--- fetchNui(event) and CFX routes it to our resource by name. handler(data, cb).
function Nexus.Phone.onMessage(event, handler)
    RegisterNUICallback(event, handler)
end

-- Pick the active phone. 'auto' resolves to the first integrated phone present,
-- else 'standalone' (always works). Explicit override via Config.Phone.
local function detectPhone()
    local o = Config and Config.Phone
    if o and o ~= 'auto' then return o end
    if GetResourceState('lb-phone')      == 'started' then return 'lbphone' end
    if GetResourceState('qs-smartphone') == 'started' then return 'qs' end
    if GetResourceState('qb-phone')      == 'started' then return 'qbphone' end
    -- 'npwd' adapter is roadmap (React module-federation model differs).
    return 'standalone'
end

Nexus.PhoneType = detectPhone()

local readyQueue = {}
function Nexus.Phone.onReady(fn)
    if Nexus.Phone.ready then return fn() end
    readyQueue[#readyQueue + 1] = fn
end

function Nexus.Phone._markReady()
    Nexus.Phone.ready = true
    for _, fn in ipairs(readyQueue) do
        local ok, err = pcall(fn)
        if not ok then Nexus.warn('Phone.onReady handler error:', err) end
    end
    readyQueue = {}
end

CreateThread(function()
    Wait(0)
    Nexus.log(('Phone layer: %s'):format(tostring(Nexus.PhoneType)))
end)
