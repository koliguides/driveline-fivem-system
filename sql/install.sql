-- ============================================================================
-- DRIVELINE — install.sql
-- NEW TABLES ONLY. This script NEVER alters player_vehicles, players, or any
-- framework table. Your balances and your players' cars are untouched.
-- Safe to re-run (IF NOT EXISTS). Ships outside escrow.
-- ============================================================================

-- Tracks installed schema version so future updates can migrate cleanly.
CREATE TABLE IF NOT EXISTS `nexus_schema` (
    `k` VARCHAR(32) NOT NULL,
    `v` VARCHAR(32) NOT NULL,
    PRIMARY KEY (`k`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

INSERT INTO `nexus_schema` (`k`, `v`) VALUES ('version', '0.1.0')
    ON DUPLICATE KEY UPDATE `v` = VALUES(`v`);

-- ----------------------------------------------------------------------------
-- nexus_ledger — the ONE activity history.
-- Holds our own transactions AND mirrors of framework money-change events, so
-- the Banking app's feed never contradicts the player's real balance.
-- `source` distinguishes 'nexus' (we moved the money) from 'framework'
-- (a shop/job/drug script moved it and we mirrored the event).
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `nexus_ledger` (
    `id`            BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    `owner_id`      VARCHAR(64)  NOT NULL,                 -- citizenid
    `framework`     VARCHAR(16)  NOT NULL DEFAULT 'qbox',
    `account`       VARCHAR(16)  NULL,                     -- 'bank' | 'cash' | 'crypto' | NULL
    `direction`     ENUM('credit','debit') NOT NULL,
    `amount`        BIGINT UNSIGNED NOT NULL,              -- always positive; direction carries sign
    `category`      VARCHAR(32)  NOT NULL,                 -- transfer_out, impound_fee, loan_payment, external, ...
    `title`         VARCHAR(96)  NULL,                     -- short label for the feed row
    `description`   VARCHAR(255) NULL,
    `counterparty`  VARCHAR(64)  NULL,                     -- other citizenid / display name
    `reference_id`  VARCHAR(64)  NULL,                     -- loan id, plate, transfer id, ...
    `balance_after` BIGINT       NULL,                     -- snapshot if known
    `source`        ENUM('nexus','framework') NOT NULL DEFAULT 'nexus',
    `created_at`    TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (`id`),
    KEY `idx_owner_time` (`owner_id`, `created_at`),
    KEY `idx_owner_cat`  (`owner_id`, `category`),
    KEY `idx_reference`  (`reference_id`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- nexus_loans — car financing state. The shared brain between Bank and Garage.
-- Bound to an opaque vehicle_ref: the player_vehicles.id on QB (survives plate
-- edits) or the plate on ESX (whose owned_vehicles has no numeric row id).
-- The scheduler is DB-timestamp driven: it queries WHERE status='active' AND
-- next_due_at <= NOW(). `cycle` is an optimistic-lock counter incremented on
-- every processed due-cycle, which makes payment processing idempotent (a
-- replayed/overlapping tick updates WHERE cycle = <old> and affects 0 rows).
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `nexus_loans` (
    `id`               BIGINT UNSIGNED NOT NULL AUTO_INCREMENT,
    `owner_id`         VARCHAR(64) NOT NULL,               -- citizenid (QB) / identifier (ESX) at origination
    `framework`        VARCHAR(16) NOT NULL DEFAULT 'qbox',
    `vehicle_ref`      VARCHAR(64) NOT NULL,               -- opaque vehicle key: player_vehicles.id (QB) or plate (ESX)
    `plate`            VARCHAR(15) NULL,                   -- display only
    `vehicle`          VARCHAR(50) NULL,                   -- model name, display only
    `principal`        BIGINT UNSIGNED NOT NULL,           -- financed amount (after down payment)
    `balance_remaining`BIGINT NOT NULL,
    `payment_amount`   BIGINT UNSIGNED NOT NULL,
    `interest_rate`    DECIMAL(6,4) NOT NULL DEFAULT 0,    -- per-interval rate actually applied
    `term_payments`    INT NOT NULL,
    `payments_made`    INT NOT NULL DEFAULT 0,
    `interval_seconds` INT NOT NULL,
    `next_due_at`      DATETIME NOT NULL,
    `last_payment_at`  DATETIME NULL,
    `missed_count`     INT NOT NULL DEFAULT 0,
    `cycle`            INT NOT NULL DEFAULT 0,             -- optimistic lock / idempotency key
    `status`           ENUM('active','paid','defaulted','repo_pending','repossessed','cancelled')
                           NOT NULL DEFAULT 'active',
    `created_at`       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
    `updated_at`       TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`id`),
    KEY `idx_due`      (`status`, `next_due_at`),          -- the scheduler's hot query
    KEY `idx_owner`    (`owner_id`),
    KEY `idx_vehicle`  (`vehicle_ref`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;

-- ----------------------------------------------------------------------------
-- nexus_config — live-editable settings overlay. config.lua provides DEFAULTS;
-- rows here OVERRIDE a whole section (e.g. 'garages', 'catalog') as JSON. The
-- in-game creator writes these and the server hot-reloads — no restart. Owners
-- who never use the creator never get a row here and run pure config.lua.
-- ----------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS `nexus_config` (
    `k`          VARCHAR(48) NOT NULL,
    `v`          LONGTEXT    NOT NULL,
    `updated_at` TIMESTAMP   NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP,
    PRIMARY KEY (`k`)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
