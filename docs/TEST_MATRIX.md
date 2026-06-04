# Live test matrix

Run this on a real server before cutting 1.0.0. Do the **full matrix on Qbox** and
**again on QBCore** (column F = framework). Everything is static-validated; this proves
the runtime behaviour and the concurrency guarantees.

Legend: ✅ = pass criteria. Record actual result + `resmon`/`txAdmin` notes.

## A. Install & boot
| # | Scenario | Steps | Expected |
|---|---|---|---|
| A1 | Fresh DB | Import `sql/install.sql` on an empty schema, start the server | `nexus_ledger` + `nexus_loans` created; no errors; bridge logs "ready on framework: …". |
| A2 | Existing cars | Start on a DB that already has `player_vehicles` rows | Garage app lists the player's real cars with correct state. |
| A3 | resmon | `resmon 1` idle, then open each app, store/retrieve | Idle ~0.00ms; active < 0.5ms; **no spikes**. |

## B. Banking
| # | Scenario | Steps | Expected |
|---|---|---|---|
| B1 | Balance truth | Open Bank; compare to `/cash` `/bank` | Matches framework exactly. |
| B2 | Transfer happy path | Send $X to an online citizenid | Sender −X, recipient +X, both see ledger rows, recipient notified. |
| B3 | Transfer insufficient | Send more than bank balance | Rejected "Not enough in your bank"; no money moves. |
| B4 | Honest feed | Buy something at a shop, then open Bank | The shop spend appears in the feed (source = framework), not double-logged. |
| B5 | Transfer spam | Fire transfers rapidly | Rate-limited after the bucket; no negative balance. |

## C. Garage
| # | Scenario | Steps | Expected |
|---|---|---|---|
| C1 | Store/retrieve | Drive in, store; walk to garage, take out | State flips 1↔0; props/fuel/damage restored on retrieve. |
| C2 | Distance | Try to retrieve while far from any garage | Rejected "too far". |
| C3 | Impound pay (phone) | Impound a car, pay fee from Bank in the phone | Fee debited once; car released to impound lot; ledger row written. |
| **C4** | **Retrieve dupe attempt** | Tap "Take out" twice as fast as possible (or two clients on a shared car) | **Exactly one vehicle spawns.** The second attempt returns "already out". |
| **C5** | **Impound double-tap** | Spam the "Pay impound" button | **Charged exactly once.** Extra taps refund / no-op. |

## D. Finance (the hero loop)
| # | Scenario | Steps | Expected |
|---|---|---|---|
| D1 | Apply | Finance a catalog car (set a short `intervalSeconds`, e.g. 60, for testing) | Down payment debited; car appears in Garage as Financed; loan row created with `next_due_at` ~ now + interval. |
| D2 | Auto-payment | Wait one interval (online) | Payment auto-pulled from bank; loan balance drops; ledger row; phone notification. |
| D3 | Payoff | Pay until balance 0 (use "Pay now" to speed up) | Status → `paid`; "owned outright"; no more charges; payoff notification. |
| **D4** | **Concurrent pay race** | Hit "Pay now" right as the scheduler tick fires (tiny `tickSeconds`) | **Charged once.** The loser refunds; balance is correct; no drift. |
| D5 | Missed payment | Let a payment come due with an empty bank | `missed_count` +1; grace applied; strike notification. |
| **D6** | **Repossession — stored** | Miss to the strike threshold while the car is garaged | Loan → repossessed; car removed from the player's garage. |
| **D7** | **Repossession — mid-drive** | Reach the threshold while actively driving the financed car | **Car is NOT deleted under you.** It's flagged; seized the next time you store it (or routed to impound). |
| D8 | Cross-app pay | Open the Garage app, pay the note from there | Works identically to paying in Bank (shared loan/ledger). |

## E. Durability
| # | Scenario | Steps | Expected |
|---|---|---|---|
| **E1** | **Restart mid-cycle** | Create loans, `restart driveline` with payments overdue | Reconcile-on-start processes each overdue payment exactly once; nothing skipped or double-charged. |
| **E2** | **Offline charge** | Set a loan due, log the owner off, let the tick run | If `chargeOfflinePlayers = true`: bank charged at DB level (or strike if insufficient). If `false`: deferred one interval, no strike. |
| E3 | Crash recovery | Hard-kill the server with a car "out", restart | Reconcile returns out-cars to storage (`state` 0→1). |

## F. Security probes
| # | Scenario | Steps | Expected |
|---|---|---|---|
| F1 | Forged amount | From DevTools, call the transfer NUI event with a negative/huge amount | Rejected by `sanitizeAmount`/range checks; no effect. |
| F2 | Other player's car | Try to retrieve/store a `rowId` you don't own | Rejected "you don't own that". |
| F3 | SQLi probe | Put SQL metacharacters in the transfer recipient field | Treated as literal; no injection (parameterized). |

Mark 1.0.0 only when A–F pass on **both** Qbox and QBCore.
