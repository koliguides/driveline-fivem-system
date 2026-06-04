--[[============================================================================
    DRIVELINE — server/modules/ratelimit.lua
    Token-bucket rate limiting, per player source, per action. Cheap (math only,
    no timers/loops) and self-cleaning on disconnect. Every economy-touching
    server endpoint must call Nexus.RateLimit.check(src, action) and bail on false.
============================================================================]]

Nexus = Nexus or {}
Nexus.RateLimit = Nexus.RateLimit or {}

local buckets = {} -- buckets[source][action] = { tokens = number, last = ms }

local function cfgFor(action)
    local c = (Config and Config.RateLimits) or {}
    return c[action] or c['generic'] or { 20, 30 }
end

--- Returns true if the action is allowed (and consumes a token), false if the
--- player is over budget for that action right now.
function Nexus.RateLimit.check(source, action)
    if not source or source == 0 then return false end
    local cfg        = cfgFor(action)
    local capacity   = cfg[1]
    local perSeconds = cfg[2]
    if capacity <= 0 or perSeconds <= 0 then return true end -- disabled = allow

    local refillPerMs = capacity / (perSeconds * 1000)
    local now = GetGameTimer()

    local playerBuckets = buckets[source]
    if not playerBuckets then
        playerBuckets = {}
        buckets[source] = playerBuckets
    end

    local b = playerBuckets[action]
    if not b then
        b = { tokens = capacity, last = now }
        playerBuckets[action] = b
    end

    -- Refill based on elapsed time, cap at capacity.
    local elapsed = now - b.last
    if elapsed > 0 then
        b.tokens = math.min(capacity, b.tokens + elapsed * refillPerMs)
        b.last = now
    end

    if b.tokens >= 1 then
        b.tokens = b.tokens - 1
        return true
    end
    return false
end

AddEventHandler('playerDropped', function()
    local src = source
    if src then buckets[src] = nil end
end)
