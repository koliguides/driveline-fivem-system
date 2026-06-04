--[[============================================================================
    DRIVELINE — client/phone/qbphone.lua
    qb-phone (legacy) adapter. qb-phone renders its own React tabs and has no
    clean iframe-of-arbitrary-HTML model like lb-phone/qs, so we render the apps
    in OUR own NUI (Nexus.NuiHost) and expose them two ways:
      1. /bank and /garage commands  (guaranteed to work on every qb-phone fork)
      2. an in-phone icon whose onOpen opens our NUI  (best-effort; fork-dependent)
============================================================================]]

if Nexus.PhoneType ~= 'qbphone' then return end

function Nexus.Phone.registerApp(def)
    if type(def) ~= 'table' or not def.id then return false end

    -- (1) Guaranteed open path.
    Nexus.NuiHost.registerCommand(def.id, def.name)

    -- (2) Best-effort in-phone icon. Local TriggerEvent keeps the onOpen function
    -- in-process (it can't be networked). Wrapped because qb-phone forks vary.
    pcall(function()
        TriggerEvent('qb-phone:client:addApp', {
            app         = def.id,
            name        = def.name,
            color       = '#6e56f7',
            icon        = def.icon or 'fas fa-mobile-screen-button',
            tooltipText = def.description or def.name,
            tooltipPos  = 'top',
            job         = false,
            blockedjobs = {},
            slot        = 13,
            Alerts      = 0,
            onOpen      = function()
                if exports['qb-phone'] and exports['qb-phone'].Close then pcall(function() exports['qb-phone']:Close() end) end
                Nexus.NuiHost.open(def.id)
            end,
        })
    end)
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
    local tries = 0
    while GetResourceState('qb-phone') ~= 'started' and tries < 200 do Wait(250); tries = tries + 1 end
    Wait(500)
    Nexus.Phone._markReady()
    Nexus.log('qb-phone adapter ready (Nexus NUI; /bank, /garage + best-effort in-phone icon).')
end)
