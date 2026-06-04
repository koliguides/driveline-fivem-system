--[[============================================================================
    DRIVELINE — server/ledger.lua
    The ONE activity history. Every brain writes here through Nexus.Ledger.write.
    Reads power the Banking app feed. Parameterized SQL only.
============================================================================]]

Nexus = Nexus or {}
Nexus.Ledger = Nexus.Ledger or {}

local VALID_DIR = { credit = true, debit = true }

--- Build the internal reason tag we pass to framework money calls so our own
--- money movements are NOT double-logged by the money-change subscriber.
function Nexus.Ledger.internalReason(category)
    return ('nexus-internal:%s'):format(category or 'tx')
end

--- Write one ledger row. `entry` fields:
---   ownerId(req), account, direction(req credit|debit), amount(req >0),
---   category(req), title, description, counterparty, referenceId,
---   balanceAfter, source ('nexus'|'framework')
--- Returns insertId or nil. Never throws on bad input — it just refuses.
function Nexus.Ledger.write(entry)
    if type(entry) ~= 'table' then return nil end
    if type(entry.ownerId) ~= 'string' or entry.ownerId == '' then return nil end
    if not VALID_DIR[entry.direction] then return nil end

    local amount = Nexus.Util.sanitizeAmount(entry.amount)
    if not amount then return nil end
    if type(entry.category) ~= 'string' or entry.category == '' then return nil end

    return MySQL.insert.await(
        'INSERT INTO nexus_ledger '
        .. '(owner_id, framework, account, direction, amount, category, title, description, counterparty, reference_id, balance_after, source) '
        .. 'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        {
            entry.ownerId,
            Nexus.Bridge.framework or 'qbox',
            entry.account,                                  -- may be nil
            entry.direction,
            amount,
            entry.category,
            entry.title,
            entry.description,
            entry.counterparty,
            entry.referenceId,
            entry.balanceAfter,                             -- may be nil
            entry.source == 'framework' and 'framework' or 'nexus',
        })
end

--- Page through an owner's feed, newest first. Returns { rows = {...}, page, hasMore }.
function Nexus.Ledger.getFeed(ownerId, page)
    if type(ownerId) ~= 'string' then return { rows = {}, page = 1, hasMore = false } end
    local size = (Config.Banking.feed.pageSize) or 25
    page = math.max(1, math.floor(tonumber(page) or 1))
    local offset = (page - 1) * size

    -- Fetch one extra row to know if there's a next page without a COUNT(*).
    local rows = MySQL.query.await(
        'SELECT id, account, direction, amount, category, title, description, counterparty, reference_id, source, '
        .. 'UNIX_TIMESTAMP(created_at) AS ts '
        .. 'FROM nexus_ledger WHERE owner_id = ? ORDER BY id DESC LIMIT ? OFFSET ?',
        { ownerId, size + 1, offset }) or {}

    local hasMore = #rows > size
    if hasMore then rows[size + 1] = nil end
    return { rows = rows, page = page, hasMore = hasMore }
end

--- Prune old rows once on start (cheap; indexed on created_at via owner/time key).
function Nexus.Ledger.prune()
    local days = tonumber(Config.Banking.feed.retainDays) or 0
    if days <= 0 then return end
    local affected = MySQL.update.await(
        'DELETE FROM nexus_ledger WHERE created_at < (NOW() - INTERVAL ? DAY)', { days })
    if affected and affected > 0 then
        Nexus.log(('Ledger pruned %d old rows (> %d days).'):format(affected, days))
    end
end
