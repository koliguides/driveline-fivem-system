# Driveline

Your bank and your garage in one phone — and they share one brain.

Finance a car in the bank app and it shows up in your garage. The weekly payment pulls from your bank on its own. Miss the payments and the car gets repossessed. Pay your loan or your impound fee from either app. One balance, one list of cars, one history.

Works on **ESX, Qbox, and QBCore**. It uses your existing money and your existing owned vehicles — it doesn't replace them or wipe anything.

## Requirements
- ox_lib and oxmysql
- A framework: qbx_core, qb-core, or es_extended
- Optional: a phone (lb-phone, qs-smartphone, or qb-phone). With no phone it runs standalone — `/bank` and `/garage`.
- Optional: ox_target or qb-target for the in-world garages

## Install
1. Put the `driveline` folder in your `resources`.
2. Import `sql/install.sql` into your database. It adds its own tables and never touches your framework's tables.
3. Add `ensure driveline` to `server.cfg`, after ox_lib, oxmysql, and your framework.
4. Open `config.lua` and set your garage locations and the cars players can finance.
5. Restart. The Bank and Garage apps install into the phone automatically.

## How it works for players
- Open the phone → **Bank** and **Garage** apps (or `/bank` and `/garage` with no phone).
- Finance a car in Bank → drive it out of the Garage → the payment auto-pulls each week → miss it → the car is repossessed.
- Pay your loan or your impound fee from either app.

## Config
Everything is in `config.lua` — name, accounts, garages, financeable cars, fees, limits. Admins can also add garages and cars in-game with `/drivelinecreator`, no restart needed.

## Status — please read
The **server side is tested** on ESX and Qbox (money, transfers, loans, auto-payments, repossession). The **client side — the in-game UI, spawning and storing cars, keys, and targets — has NOT been tested on a live game client yet.** See `docs/CLIENT_TEST_PLAN.md`.

So treat this as early and open. I'd genuinely appreciate **feedback, bug reports, and pull requests** — open an issue and tell me what breaks.

## License
MIT — free and open source. © 2026 koli.dev.
