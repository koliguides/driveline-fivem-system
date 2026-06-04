--[[============================================================================
    DRIVELINE — client/phone/nui_host.lua
    Shared NUI host for phones that DON'T embed our HTML in their own iframe
    (standalone + qb-phone). It owns our ui_page frame: focus, open/close, push,
    and command registration. lb-phone / qs host our HTML themselves, so they
    don't use this — but it's harmless to load (it just sits idle).
============================================================================]]

Nexus = Nexus or {}
Nexus.NuiHost = Nexus.NuiHost or {}

local isOpen = false

--- Open our NUI to a given app id (Nexus.Apps.bank / .garage).
function Nexus.NuiHost.open(appId)
    if not isOpen then
        isOpen = true
        SetNuiFocus(true, true)
    end
    SendNUIMessage({ action = 'nexusOpen', data = { app = appId } })
end

function Nexus.NuiHost.close()
    if not isOpen then return end
    isOpen = false
    SetNuiFocus(false, false)
end

--- Push live data into the open UI (data carries its own `action`).
function Nexus.NuiHost.push(data)
    SendNUIMessage(data)
end

--- Register a chat command that opens an app (used by standalone + qb-phone).
function Nexus.NuiHost.registerCommand(appId, label)
    local cmd = (appId:gsub('^nexus_', ''))
    RegisterCommand(cmd, function() Nexus.NuiHost.open(appId) end, false)
    TriggerEvent('chat:addSuggestion', ('/%s'):format(cmd), ('Open %s'):format(label or appId))
end

-- The UI's close button / Esc routes here (fetchNui -> our resource).
RegisterNUICallback('nexusClose', function(_, cb)
    Nexus.NuiHost.close()
    cb({})
end)
