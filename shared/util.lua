--[[============================================================================
    DRIVELINE — shared/util.lua
    Pure helpers shared by client and server. NO framework calls, NO DB, NO
    side effects beyond logging. Keep it this way so it is safe everywhere.
============================================================================]]

Nexus = Nexus or {}
Nexus.Util = Nexus.Util or {}

local U = Nexus.Util

--- Debug log, gated by Config.Debug. Never logs money/secrets in production.
function Nexus.log(...)
    if Config and Config.Debug then
        print(('[%s]'):format(Config.Brand or 'Nexus'), ...)
    end
end

--- Always-on warning log (kept short; used for misconfig / security notices).
function Nexus.warn(...)
    print(('[%s] [WARN]'):format(Config and Config.Brand or 'Nexus'), ...)
end

--- Round to n decimal places (banker-free simple round).
function U.round(value, places)
    local m = 10 ^ (places or 0)
    return math.floor((tonumber(value) or 0) * m + 0.5) / m
end

--- Coerce to a clean non-negative integer amount of money.
--- Returns nil if the input is not a finite, sane, positive whole number.
--- This is the single choke point for "is this a valid amount" used by every
--- server economy endpoint, so client-sent garbage dies here.
function U.sanitizeAmount(value)
    local n = tonumber(value)
    if not n then return nil end
    if n ~= n or n == math.huge or n == -math.huge then return nil end -- NaN / inf
    n = math.floor(n)
    if n <= 0 then return nil end
    if n > 999999999999 then return nil end -- absurd ceiling, blocks overflow games
    return n
end

--- Whitelist check for a framework money account name. Defense in depth: even
--- though SQL/JSON paths are parameterized, an account string must match a
--- known account before it is ever used to build a JSON path or money call.
function U.validAccount(account)
    if type(account) ~= 'string' then return false end
    if not Config or not Config.Accounts then return false end
    for _, allowed in pairs(Config.Accounts) do
        if account == allowed then return true end
    end
    -- also allow raw 'crypto' if a server uses it, but only if whitelisted above
    return false
end

--- Human-friendly money string: 1234567 -> "1,234,567".
function U.formatMoney(amount)
    local n = math.floor(tonumber(amount) or 0)
    local sign = n < 0 and '-' or ''
    local s = tostring(math.abs(n))
    local out = s:reverse():gsub('(%d%d%d)', '%1,'):reverse()
    out = out:gsub('^,', '')
    return sign .. out
end

--- Shallow length for hash-style tables.
function U.count(t)
    local c = 0
    if type(t) ~= 'table' then return 0 end
    for _ in pairs(t) do c = c + 1 end
    return c
end

--- Generate a short, collision-resistant reference id (server-side use).
--- Not cryptographic; just unique enough for ledger/transfer references.
function U.ref(prefix)
    return ('%s_%d_%04d'):format(prefix or 'nx', os.time(), math.random(0, 9999))
end

-- Load ox_lib translations for this resource so the global locale() resolves
-- on both client and server. Owners set the `locale` convar to switch language.
if lib and lib.locale then lib.locale() end

return Nexus.Util
