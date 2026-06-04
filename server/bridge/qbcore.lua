--[[============================================================================
    DRIVELINE — server/bridge/qbcore.lua
    QBCore (qb-core) adapter. Self-disables unless QBCore is the active
    framework. Same normalized contract as the Qbox adapter.
============================================================================]]

if Nexus.Framework ~= 'qbcore' then return end

local Bridge  = Nexus.Bridge
local QBCore  = exports['qb-core']:GetCoreObject()

-- Identity -------------------------------------------------------------------
function Bridge.GetOwnerId(source)
    local P = QBCore.Functions.GetPlayer(source)
    return P and P.PlayerData and P.PlayerData.citizenid or nil
end

function Bridge.GetSource(ownerId)
    if type(ownerId) ~= 'string' then return nil end
    local P = QBCore.Functions.GetPlayerByCitizenId(ownerId)
    return P and P.PlayerData and P.PlayerData.source or nil
end

function Bridge.GetCharName(source)
    local P = QBCore.Functions.GetPlayer(source)
    if not P or not P.PlayerData or not P.PlayerData.charinfo then return 'Unknown' end
    local ci = P.PlayerData.charinfo
    return ('%s %s'):format(ci.firstname or '', ci.lastname or ''):gsub('%s+$', '')
end

function Bridge.IsAdmin(source)
    if QBCore.Functions.HasPermission and QBCore.Functions.HasPermission(source, 'admin') then return true end
    return IsPlayerAceAllowed(source, 'group.admin') or IsPlayerAceAllowed(source, 'nexus.admin')
end

-- Money by live source -------------------------------------------------------
function Bridge.GetMoney(source, account)
    local P = QBCore.Functions.GetPlayer(source)
    return P and P.PlayerData.money[account] or 0
end

function Bridge.AddMoney(source, account, amount, reason)
    local P = QBCore.Functions.GetPlayer(source)
    if not P then return false end
    return P.Functions.AddMoney(account, amount, reason) and true or false
end

function Bridge.RemoveMoney(source, account, amount, reason)
    local P = QBCore.Functions.GetPlayer(source)
    if not P then return false end
    return P.Functions.RemoveMoney(account, amount, reason) and true or false
end

-- Money by owner (route online API vs offline DB) ----------------------------
function Bridge.AddMoneyByOwner(ownerId, account, amount, reason)
    local src = Bridge.GetSource(ownerId)
    if src then return Bridge.AddMoney(src, account, amount, reason) end
    return Nexus.QBShared.addMoneyOffline(ownerId, account, amount)
end

function Bridge.RemoveMoneyByOwner(ownerId, account, amount, reason)
    local src = Bridge.GetSource(ownerId)
    if src then return Bridge.RemoveMoney(src, account, amount, reason) end
    return Nexus.QBShared.removeMoneyOffline(ownerId, account, amount)
end

-- Money change subscription --------------------------------------------------
function Bridge.RegisterMoneyChange(handler)
    AddEventHandler('QBCore:Server:OnMoneyChange', function(source, moneyType, amount, operation, reason)
        handler(source, moneyType, amount, operation, reason)
    end)
end

-- Shared QB-family vehicle store ---------------------------------------------
Nexus.QBShared.attach(Bridge)

Bridge.framework = 'qbcore'
Bridge.ready = true
Nexus.log('QBCore adapter attached.')
