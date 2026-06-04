--[[============================================================================
    DRIVELINE — client/main.lua
    Registers the two phone apps (one shared UI bundle) and routes the Banking
    app's UI intents to the server. Garage UI intents live in client/garage.lua
    because they also drive world entities. Pure relays here: validate nothing
    client-side that the server re-checks anyway; the server is the authority.
============================================================================]]

Nexus = Nexus or {}
Nexus.Apps = { bank = 'nexus_bank', garage = 'nexus_garage' }

--- Relay a UI event straight to a server callback and return its result.
function Nexus.relay(event, serverName)
    Nexus.Phone.onMessage(event, function(data, cb)
        CreateThread(function()
            local res = lib.callback.await(serverName, false, data)
            cb(res or { ok = false, error = 'generic' })
        end)
    end)
end

-- Banking app intents (server resolves balances/amounts; we just forward).
Nexus.relay('bankOverview', 'nexus:sv:bankOverview')
Nexus.relay('bankFeed',     'nexus:sv:bankFeed')
Nexus.relay('bankTransfer', 'nexus:sv:bankTransfer')

-- Car finance intents (pure relays — financing a car creates it server-side as
-- a stored vehicle, so no client spawn is needed; it appears on the next list).
Nexus.relay('financeCatalog', 'nexus:sv:financeCatalog')
-- loansList enriches the vehicle name client-side (clean labels on every framework).
Nexus.Phone.onMessage('loansList', function(_, cb)
    CreateThread(function()
        local res = lib.callback.await('nexus:sv:loansList', false)
        if res and res.ok and res.loans then
            for _, l in ipairs(res.loans) do l.vehicle = Nexus.ClientFw.displayName(l.vehicle) end
        end
        cb(res or { ok = false, error = 'generic' })
    end)
end)
Nexus.relay('loanApply',      'nexus:sv:loanApply')
Nexus.relay('loanPay',        'nexus:sv:loanPay')

-- Register the apps once the phone is up. One index.html; the UI reads
-- window.appName to render Bank vs Garage, so both feel like one product.
Nexus.Phone.onReady(function()
    -- Each adapter builds the host-appropriate UI URL itself (lb-phone path,
    -- qs cfx-nui URL, or our own NUI for qb-phone/standalone).
    Nexus.Phone.registerApp({
        id = Nexus.Apps.bank,
        name = locale('app_bank_name', Config.Brand),
        description = locale('app_bank_desc'),
    })
    Nexus.Phone.registerApp({
        id = Nexus.Apps.garage,
        name = locale('app_garage_name', Config.Brand),
        description = locale('app_garage_desc'),
    })
end)

-- Server -> client: phone notification.
RegisterNetEvent('nexus:cl:notify', function(data)
    if type(data) == 'table' then Nexus.Phone.notify(data) end
end)

-- Server -> client: push live data into an app's UI (e.g. finance updates).
RegisterNetEvent('nexus:cl:push', function(appId, data)
    if type(appId) == 'string' then Nexus.Phone.sendMessage(appId, data) end
end)
