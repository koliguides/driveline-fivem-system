# Migration guide — swapping in Driveline

The promise: **swap the scripts, keep the data.** You remove your old banking-UI and
garage scripts; you keep your framework money and every player's cars. This guide is the
honest, step-by-step version — including what can break and how to check.

## The mental model

| Layer | Who owns it | What Nexus does |
|---|---|---|
| Money (cash / bank) | Your framework (`qbx_core` / `qb-core`) | Reads & writes via the framework API. Never stores its own balance. |
| Owned vehicles | `player_vehicles` table | Reads your existing rows; manages `state`/`garage`/`mods` as the garage. |
| Identity | `citizenid` | Resolves it server-side from the player's `source`. |
| Loans / financing / ledger | **Nexus** (`nexus_loans`, `nexus_ledger`) | New tables. Created by `sql/install.sql`. |

You are replacing **UI + features**, not the spine.

## Step-by-step

1. **Inventory your dependents first (do this before removing anything).**
   Search your `resources` folder for scripts that call the exports/events of the
   banking and garage resources you intend to remove. On Linux:
   ```
   grep -rl "qb-banking" resources/ | grep -v qb-banking/
   grep -rl "qb-garages" resources/ | grep -v qb-garages/
   ```
   Anything that shows up here calls those scripts directly and may break when you
   remove them (see "What can break" below).

2. **Install Driveline** (see the README): drop in the resource, import
   `sql/install.sql`, set the `ensure` order, configure `config.lua`.

3. **Disable your old banking-UI script** (the front end — e.g. `qb-banking` /
   `Renewed-Banking`). Your framework's money system stays running; only the UI/features
   layer is being replaced.

4. **Disable your old garage script** (e.g. `qb-garages`). Players' cars are in
   `player_vehicles` and are untouched.

5. **Set your garage coordinates** in `Config.Garage.locations` (the old script's garage
   blips are gone; define yours).

6. **Restart and verify** with the test matrix in `TEST_MATRIX.md`.

## What can break (and what to do)

Other resources sometimes call the *exports* of the scripts you're removing. Nexus v1
does **not** yet ship shims for these (roadmap). Common cases:

- **A bank-access resource** (ATM props, business tills) that calls
  `exports['qb-banking']:...` or triggers `qb-banking:server:*` events. → It will error
  when `qb-banking` is gone. Fix: point it at the framework money API
  (`Player.Functions.AddMoney/RemoveMoney`), or wait for the Nexus shim layer (v1.1).
- **A job/boss-menu resource** that opened the old garage via a `qb-garages` event. → Re-point
  it at an in-world Nexus garage or remove the call.
- **Vehicle shops** that wrote the legacy finance columns
  (`balance/paymentamount/paymentsleft/financetime` on `player_vehicles`). → Nexus does
  **not** use those columns (its loans live in `nexus_loans`), so they won't conflict, but
  the old shop's own financing UI won't be aware of Nexus loans. Decide which system owns
  financing.

If a dependent can't be re-pointed yet, keep the old script running alongside Nexus
temporarily (money still works), and disable only the old script's UI/command so the two
don't both bind the phone/garage.

## Rollback

Because Nexus never alters framework tables, rollback is clean: stop `driveline`,
re-enable your old scripts. The only Nexus-owned data is in `nexus_ledger` / `nexus_loans`
— dropping those two tables fully reverses the install. (Note: cars created via financing
are real `player_vehicles` rows and remain owned by the player after rollback.)
