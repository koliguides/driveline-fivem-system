--[[============================================================================
    DRIVELINE — client/phone/standalone.lua
    Universal fallback adapter: no phone dependency at all. Renders the apps in
    our own NUI (via Nexus.NuiHost), opened by /bank and /garage commands. This
    guarantees the suite works on ANY server, even with no supported phone.
============================================================================]]

if Nexus.PhoneType ~= 'standalone' then return end

function Nexus.Phone.registerApp(def)
    if type(def) ~= 'table' or not def.id then return false end
    Nexus.NuiHost.registerCommand(def.id, def.name)
    return true
end

function Nexus.Phone.notify(opts)
    if type(opts) ~= 'table' then return end
    lib.notify({ title = opts.title or (Config and Config.Brand), description = opts.content })
end

function Nexus.Phone.sendMessage(_, data)
    Nexus.NuiHost.push(data)
end

CreateThread(function()
    Wait(200)
    Nexus.Phone._markReady()
    Nexus.log('Standalone phone adapter ready — open with /bank and /garage (no phone required).')
end)
