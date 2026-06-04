--[[============================================================================
    DRIVELINE — server/bridge/qbox.lua
    Qbox (qbx_core) adapter. Self-disables unless Qbox is the active framework.
    Fills Nexus.Bridge with Qbox-specific identity + money, reuses the QB-family
    shared vehicle store + offline money helpers.
============================================================================]]

if Nexus.Framework ~= 'qbox' then return end

local Bridge = Nexus.Bridge
local core   = exports.qbx_core   -- cached once at module top (never inside loops)

-- Identity -------------------------------------------------------------------
function Bridge.GetOwnerId(source)
    local p = core:GetPlayer(source)
    return p and p.PlayerData and p.PlayerData.citizenid or nil
end

function Bridge.GetSource(ownerId)
    if type(ownerId) ~= 'string' then return nil end
    local p = core:GetPlayerByCitizenId(ownerId)
    return p and p.PlayerData and p.PlayerData.source or nil
end

function Bridge.GetCharName(source)
    local p = core:GetPlayer(source)
    if not p or not p.PlayerData or not p.PlayerData.charinfo then return 'Unknown' end
    local ci = p.PlayerData.charinfo
    return ('%s %s'):format(ci.firstname or '', ci.lastname or ''):gsub('%s+$', '')
end

function Bridge.IsAdmin(source)
    return IsPlayerAceAllowed(source, 'group.admin') or IsPlayerAceAllowed(source, 'nexus.admin')
end

-- Money by live source -------------------------------------------------------
function Bridge.GetMoney(source, account)
    return core:GetMoney(source, account) or 0
end

function Bridge.AddMoney(source, account, amount, reason)
    return core:AddMoney(source, account, amount, reason) and true or false
end

function Bridge.RemoveMoney(source, account, amount, reason)
    return core:RemoveMoney(source, account, amount, reason) and true or false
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

-- Money change subscription (Qbox keeps the QBCore-named event) ---------------
function Bridge.RegisterMoneyChange(handler)
    AddEventHandler('QBCore:Server:OnMoneyChange', function(source, moneyType, amount, operation, reason)
        handler(source, moneyType, amount, operation, reason)
    end)
end

-- Shared QB-family vehicle store + finalize ----------------------------------
Nexus.QBShared.attach(Bridge)

Bridge.framework = 'qbox'
Bridge.ready = true
Nexus.log('Qbox adapter attached.')
