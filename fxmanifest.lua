fx_version 'cerulean'
game 'gta5'
lua54 'yes'

name 'driveline'
author 'koli.dev'
version '0.2.0'
description 'Driveline - bank + garage + car finance in one phone, on ESX/Qbox/QBCore. Free & MIT.'

--[[
    LOAD ORDER MATTERS. Do not reorder casually.
      1. ox_lib init                (utils, locale, callbacks, points/zones)
      2. config.lua                 (single source of truth for owners)
      3. shared/util.lua            (pure helpers, no framework calls)
      4. oxmysql                    (DB driver, server only)
      5. server/bridge/interface    (framework detection + Bridge contract)
      6. server/bridge/<framework>  (adapters self-disable if not the active fw)
      7. server/modules/*           (rate limiter, logger, etc.)
      8. server brains              (banking, garage, finance) - added per task
      9. client + NUI               - added per task

    Everything below the bridge depends on Nexus.Bridge existing, so the bridge
    must finish loading before any brain runs. We never use wildcard server_script
    globs for logic files (load order + security), only an explicit list.
]]

shared_scripts {
    '@ox_lib/init.lua',
    'config.lua',
    'shared/util.lua',
}

server_scripts {
    '@oxmysql/lib/MySQL.lua',
    'server/bridge/interface.lua',
    'server/bridge/qbox.lua',
    'server/bridge/qbcore.lua',
    'server/bridge/esx.lua',
    'server/modules/ratelimit.lua',
    'server/settings.lua',        -- Config Service (defaults + DB overlay + hot reload)
    'server/ledger.lua',
    'server/banking.lua',
    'server/garage.lua',
    'server/finance.lua',
    'server/creator.lua',         -- admin-gated live-edit endpoints
    'server/devtest.lua',         -- Debug-gated headless test harness (inert unless Config.Debug)
}

client_scripts {
    'client/bridge.lua',            -- client framework bridge (vehicle props)
    'client/phone/adapter.lua',     -- phone-agnostic contract + detection (defines onMessage)
    'client/phone/nui_host.lua',    -- shared NUI host (standalone + qb-phone)
    'client/phone/lbphone.lua',     -- lb-phone adapter (iframe)
    'client/phone/qs.lua',          -- qs-smartphone adapter (iframe)
    'client/phone/qbphone.lua',     -- qb-phone adapter (our NUI + in-phone icon)
    'client/phone/standalone.lua',  -- universal fallback (our NUI, /bank /garage)
    'client/main.lua',              -- app registration + bank relays (defines Nexus.relay)
    'client/target.lua',            -- ox_target / qb-target abstraction
    'client/keys.lua',              -- vehicle-keys bridge (qb/qbx/wasabi/mrnewb/qs)
    'client/garage.lua',            -- garage world interaction + garage relays
    'client/creator.lua',           -- in-game live creator (admin)
}

-- Our own NUI page — used by the standalone + qb-phone adapters. lb-phone and
-- qs host the SAME ui/index.html inside their own iframe instead; the HOST
-- abstraction in the page detects which mode it's in.
ui_page 'ui/index.html'

-- ox_lib locale files (lib.locale() reads these; never hardcode strings)
files {
    'locales/*.json',
    'ui/index.html',
}

-- Hard dependencies that must be running for the suite to function.
-- Framework (qbx_core / qb-core), lb-phone and ox_target are detected at
-- runtime so we can print a friendly, specific error instead of a silent
-- start failure (see server/bridge/interface.lua).
dependencies {
    'ox_lib',
    'oxmysql',
}
