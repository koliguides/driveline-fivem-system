# Client-Side Test Plan (run on a live FiveM client)

The headless harness (`drivelinetest`, Config.Debug on) verifies the **server brain** —
money, transfers, the loan lifecycle, the auto-pay scheduler, the anti-dupe cycle-lock,
repossession, atomic claims, and rate-limiting — against a real database, and it passes
**59/59 on ESX and Qbox**. What it **cannot** reach is the client layer and runtime
performance. Run the checks below on a connected game client before production.

> Targets are the fivem-script-builder bar: **idle < 0.10 ms, active < 0.50 ms, no spikes.**

---

## 1. Performance (resmon) — confirming a code-determined result

This resource has **no per-frame work**, verified in the source: zero `DrawMarker`/
`DrawText`, zero `Wait(0)` loops, no recurring client-side thread (proximity is offloaded
to `lib.points`; interaction to `ox_target`). The only sustained loop in the whole
resource is the server finance scheduler, which **sleeps 60 s** between ticks. So the
numbers below are *predictions from the code* — resmon should simply **confirm** them. A
higher reading is a **regression** (a per-frame thread or draw call crept in) — hunt it.

1. Open the monitor: F8 → `resmon` (or `resmon 1`).
2. **Idle, away from any garage, phone closed** (~30 s):
   - Expected: **0.00–0.01 ms.** Nothing of ours runs per frame.
   - 🚩 `> 0.05 ms` idle ⇒ a per-frame `CreateThread`/`Wait(0)` was introduced — find it.
3. **Standing in a garage's range** (target zone live, ~30 s):
   - Expected: **0.00–0.01 ms for `driveline`.** (The zone's raycast cost shows under
     `ox_target`, not us.)
   - 🚩 Our line rising here ⇒ a marker draw or a distance tick was added.
4. **Phone Bank/Garage app open**, interacting:
   - Expected: Lua side **negligible**; total active **< 0.50 ms**. UI is lightweight
     CSS/JS and messages are on-demand (no per-frame NUI traffic).
   - 🚩 Sustained cost while just *sitting* in the UI ⇒ a render/poll loop in the page.
5. **Store / retrieve a vehicle**:
   - Expected: a **brief one-time blip** while the model streams (a bounded `Wait(50)`
     poll that exits the instant it loads), then straight back to idle.
   - 🚩 A *sustained* spike, or ms that stays elevated after ⇒ a thread that didn't exit
     or an entity that wasn't cleaned up.
6. **Idle 5–10 min**: ms must not creep and memory must be flat (no leak).

> resmon here is a **confirmation** that the shipped build matches a code that contains no
> slow path — not a discovery of unknown behavior. If the numbers match, the performance
> gate is met; if they don't, the code regressed and the diff tells you where.

## 2. Entity cleanup

1. Retrieve a vehicle, then store it → confirm the entity is **deleted** (no ghost car),
   and the world vehicle count does not grow across repeat store/retrieve cycles.
2. Retrieve a vehicle, then `restart driveline` → on restart the crash-recovery
   reconcile should return "out" vehicles to storage; confirm no orphaned entities.

## 3. Server authority / NUI boundary (forge test)

The client is hostile — the server must re-validate every intent.
1. With the Bank app open, forge a `bankTransfer` NUI callback (devtools / NUI-forge tool)
   with a **huge amount** and/or **someone else's identity**.
   - PASS: server rejects (resolves identity from `source`, re-checks amount/limits);
     **no money moves**, response is an error.
2. Forge a `garageRetrieve` for a plate you **do not own**.
   - PASS: returns `not_owner`; nothing spawns.
3. Forge a `loanApply` with a negative / non-catalog / oversized value.
   - PASS: server clamps or rejects (`invalid_amount` / `generic`); no car, no debit.

## 4. Rate limiting (in-game confirmation)

1. Spam the **transfer** action > 5 times within 30 s.
   - PASS: the 6th is `rate_limited` (matches the headless `bank:transfer` = {5,30}).
2. Spam **finance apply** > 3 times within 60 s → 4th is `rate_limited` ({3,60}).

## 5. Concurrency / anti-dupe (needs two clients or two test connections)

1. Two players retrieve the **same** financed/garaged car at the same instant.
   - PASS: exactly **one** vehicle spawns; the other gets `vehicle_out` (atomic claim).
2. One player taps "Pay now" while a scheduler tick fires on the **same** loan.
   - PASS: exactly **one** payment applies; no double charge (cycle-lock + refund-on-race).
3. Two players pay the **same** impounded car's fee simultaneously.
   - PASS: charged once; the loser is refunded (atomic impound release).

## 6. Keys & target

1. Retrieve a car → confirm you receive **keys** on your keys system (engine starts).
2. Confirm the `ox_target` / `qb-target` option appears **only** when in range, and the
   store option only shows while seated in a vehicle.

## 7. Display names (ESX especially)

1. On ESX, open the Garage app → confirm vehicles show **real labels** (e.g. "Sultan RS"),
   not model hashes. (Resolved client-side via `GetDisplayNameFromVehicleModel` + `GetLabelText`.)

---

## Pass criteria for production

- [ ] resmon idle < 0.10 ms, active < 0.50 ms, no sustained spikes
- [ ] entities cleaned up on store + restart
- [ ] forged NUI intents all rejected server-side
- [ ] rate limits trigger in-game
- [ ] concurrent retrieve/pay/impound never duplicate or double-charge
- [ ] keys handed over; target only in range
- [ ] vehicle names render as labels on every framework

> Until every box is checked on a live client, treat the resource as **server-verified,
> client-pending** — do not advertise it as fully tested.
