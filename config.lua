--[[============================================================================
    DRIVELINE — config.lua
    The single source of truth for server owners. This file is intentionally
    "fat": almost every behavioural and economic value lives here so owners can
    tune the suite without ever touching logic. It ships OUTSIDE escrow.

    Money is NEVER stored by this resource. All balances live in your framework.
    These settings only control fees, limits, schedules and presentation.
============================================================================]]

Config = {}

-- ----------------------------------------------------------------------------
-- BRAND / IDENTITY
-- ----------------------------------------------------------------------------
-- Change Config.Brand to rebrand the whole suite (app names, notifications,
-- ledger labels all derive from locale + this value). One-line rename.
Config.Brand        = 'Driveline'
Config.Debug        = false           -- verbose prints + perf timers (dev only)
Config.Locale       = 'en'            -- maps to locales/<locale>.json (ox_lib)

-- ----------------------------------------------------------------------------
-- INTEGRATION DETECTION  ('auto' is correct for 99% of servers)
-- ----------------------------------------------------------------------------
-- Framework: 'auto' detects qbx_core (Qbox) then qb-core (QBCore).
--   v1 supports: 'qbox', 'qbcore'.  ESX ('esx') is a v1.1 fast-follow.
Config.Framework    = 'auto'

-- Phone: 'auto' detects a supported phone. v1 ships the 'lbphone' adapter.
--   Roadmap adapters: 'quasar', 'qbphone', 'npwd'.
Config.Phone        = 'auto'

-- Target: 'auto' prefers ox_target, falls back to qb-target.
Config.Target       = 'auto'

-- Vehicle keys: 'auto' detects the running keys system and gives keys on
-- retrieve/finance. Override: 'qb' (qb-vehiclekeys / qbx, via SetOwner event),
-- 'wasabi', 'mrnewb', 'qs', or 'none' to disable.
Config.Keys         = 'auto'

-- ----------------------------------------------------------------------------
-- ACCOUNTS
-- ----------------------------------------------------------------------------
-- Which framework money account the Banking app treats as the spendable
-- "bank" balance, and which is "cash". These are framework money types.
Config.Accounts = {
    bank = 'bank',
    cash = 'cash',
}

-- ESX ONLY: maps your owned_vehicles schema so the Garage + Finance layer can
-- read it. Defaults target vanilla esx_core. If your garage script renamed
-- columns, change them here (column names must be plain identifiers).
-- Set `impound = false` if your ESX setup has no impound column.
Config.ESX = {
    vehicleTable = 'owned_vehicles',
    columns = {
        owner   = 'owner',     -- player identifier (ESX owner id)
        plate   = 'plate',     -- primary key; doubles as our vehicle ref on ESX
        props   = 'vehicle',   -- JSON of ESX vehicle properties (model, mods, fuel...)
        stored  = 'stored',    -- 0 = out, 1 = stored
        garage  = 'parking',   -- garage/parking location (nullable)
        impound = 'pound',     -- impound location; truthy = impounded. false to disable.
        vtype   = 'type',      -- 'car' | 'bike' | ... used on insert/spawn
    },
}

-- ----------------------------------------------------------------------------
-- BANKING APP
-- ----------------------------------------------------------------------------
Config.Banking = {
    -- Player-to-player transfers (server-validated, atomic).
    transfers = {
        enabled       = true,
        minAmount     = 1,
        maxAmount     = 1000000,      -- hard ceiling per single transfer
        feePercent    = 0.0,          -- 0.0 = no fee. e.g. 0.5 = 0.5%
        feeFlat       = 0,            -- flat fee added on top, in dollars
        requireOnline = true,         -- recipient must be online (v1). Offline xfer = v1.x
    },

    -- The activity feed. We log our own transactions AND subscribe to the
    -- framework money-change event so shop/job/drug movements also appear,
    -- which keeps the feed honest (it never contradicts the real balance).
    feed = {
        subscribeFrameworkMoney = true,   -- listen to QBCore:Server:OnMoneyChange
        pageSize                = 25,     -- rows per page in the app
        retainDays              = 30,     -- prune ledger rows older than this (0 = keep forever)
        -- Money-change reasons we DON'T want to spam the feed with (substring match).
        feedReasonBlocklist     = { 'nexus-internal' },
    },
}

-- ----------------------------------------------------------------------------
-- GARAGE APP
-- ----------------------------------------------------------------------------
Config.Garage = {
    spawnTimeoutMs        = 10000,    -- give up waiting for a spawned vehicle after this
    respawnStoredOnStart  = true,     -- on resource start, return any "out" cars to storage
    blipSprite            = 357,
    blipColor             = 3,
    blipScale             = 0.7,

    -- Impound: paying the fee straight from the phone is the v1 magic moment.
    impound = {
        payFromBankInPhone = true,    -- show "Pay impound" button in the app
        allowPayWithCash   = true,    -- server still authorises which account
        retrieveOnSite     = true,    -- must be at an impound lot to retrieve
        defaultFee         = 500,     -- used when a vehicle has no stored depot price
    },

    -- Garage locations. Owners add/remove freely; no restart needed if changed
    -- via the in-game creator (roadmap). Each garage is a point (cheap) that
    -- only spawns its ox_target when a player is within `targetRadius`.
    locations = {
        ['legion'] = {
            label        = 'Legion Square Parking',
            type         = 'public',          -- 'public' | 'impound' | 'job' | 'gang'
            access       = vector3(215.7, -793.7, 30.9),  -- ped interaction point
            spawn        = vector4(215.9, -809.9, 30.7, 90.0),
            targetRadius = 15.0,              -- ox_target only loads within this radius
            blip         = true,
        },
        ['impound_lot'] = {
            label        = 'City Impound',
            type         = 'impound',
            access       = vector3(409.9, -1623.3, 29.3),
            spawn        = vector4(404.6, -1622.8, 29.3, 228.0),
            targetRadius = 18.0,
            blip         = true,
        },
    },
}

-- ----------------------------------------------------------------------------
-- FINANCE ENGINE  (the hero loop: loan -> garage -> auto-pay -> repossession)
-- ----------------------------------------------------------------------------
Config.Finance = {
    enabled        = true,

    -- Loan economics. Server computes every amount from these + the loan row.
    -- The client NEVER sends an amount.
    loan = {
        minPrincipal     = 5000,
        maxPrincipal     = 2500000,
        downPaymentMin   = 0.10,      -- 10% minimum down payment (fraction of price)
        aprPercent       = 12.0,      -- annual % rate, converted to per-interval interest
        minTermPayments  = 4,
        maxTermPayments  = 52,
        defaultTermPayments = 12,     -- used when the UI doesn't specify a term
        maxActiveLoans   = 3,         -- per player; caps exposure + abuse
    },

    -- Billing cadence. Real-world seconds between auto-payment due dates.
    -- 604800 = 7 real days ("weekly"). Many servers use shorter cycles.
    billing = {
        intervalSeconds  = 604800,    -- time between payments
        tickSeconds      = 60,        -- scheduler wakes this often to check due loans
        reconcileOnStart = true,      -- on resource start, process anything overdue
        graceSeconds     = 86400,     -- after due, this long before a strike lands
        batchSize        = 50,        -- max loans processed per query page (drains backlog safely)
    },

    -- Missed payments -> strikes -> repossession.
    enforcement = {
        maxStrikes          = 3,      -- strikes at/over this = default -> repossess
        chargeOfflinePlayers = true,  -- attempt DB-level bank charge while offline
        repo = {
            -- A spawned/driven car is NEVER deleted under the player. It is
            -- flagged and seized on next store, or sent to impound.
            seizeStoredImmediately = true,
            sendDrivenToImpound    = true,   -- false = just flag, seize on next store
            impoundGarage          = 'impound_lot',
            deleteVehicle          = true,   -- true: remove the row on repo. false: reassign owner to reassignTo
            reassignTo             = 'REPO', -- holding owner id when deleteVehicle = false
        },
    },

    -- Financed cars are non-transferable until paid off (simplest exploit-safe
    -- rule). Set false only if you really want owners trading debt.
    lockTransferWhileFinanced = true,

    -- Financeable vehicles shown in the Banking app's "Finance a car" catalog.
    -- price is the sticker price; the loan principal = price - down payment.
    -- Owners expand this freely (or wire it to their dealership later).
    catalog = {
        { model = 'sultan',  label = 'Karin Sultan',        price = 42000,  category = 'sedan'  },
        { model = 'kuruma',  label = 'Karin Kuruma',        price = 95000,  category = 'sports' },
        { model = 'issi5',   label = 'Weeny Issi Sport',    price = 38000,  category = 'compact'},
        { model = 'sentinel',label = 'Ubermacht Sentinel',  price = 65000,  category = 'coupe'  },
        { model = 'baller7',  label = 'Gallivanter Baller', price = 145000, category = 'suv'    },
        { model = 'paragon',  label = 'Enus Paragon R',     price = 210000, category = 'sports' },
    },
}

-- ----------------------------------------------------------------------------
-- SECURITY / ANTI-ABUSE (token-bucket rate limits, per player source)
-- ----------------------------------------------------------------------------
-- Every economy-touching server endpoint is rate limited. Tune if legitimate
-- players hit limits, but lower = safer against spam/dupe attempts.
Config.RateLimits = {
    -- name            = { tokens, perSeconds }
    ['bank:transfer']  = { 5,  30 },
    ['bank:openApp']   = { 10, 30 },
    ['garage:action']  = { 15, 30 },   -- store/retrieve/impound
    ['finance:apply']  = { 3,  60 },
    ['finance:pay']    = { 10, 30 },
    ['generic']        = { 20, 30 },   -- fallback for any unlisted action
}

-- End of config. Add more garages, accounts, or rate-limit buckets above.
