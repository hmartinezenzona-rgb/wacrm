# Feature: sync inventory card balances from EnZona

## Objective

Keep the CRM's per-card inventory balance aligned with the real EnZona balance for
the cards used to pay CUP, Clásica and Tropical transfers, at all times.

## Problem

Today the CRM balance per card is derived from `cup_lots`/`usd_lots`
(`sum(remaining_*)`) and nothing reads EnZona. Funding a card or moving money from
the EnZona app leaves the CRM stale; an EnZona payout itself consumes no lot, and
completion later may charge a different card than the one that actually sent.

## Owner decisions (2026-12-05)

- EnZona is the source of truth; the CRM adjusts automatically.
- Lower balance: apply an audited `ajuste` (existing semantics).
- Higher balance (card funded outside the CRM): create a "sincronización EnZona"
  lot for the difference using the last known rate of that card, marked
  "revisar tasa"; an admin corrects the rate afterwards.
- Sync must cover CUP (`cup_cards`), Clásica and Tropical (`usd_cards`), matching
  by `enzona_card_uuid`.

## Scope (authorized 2026-12-05, staging first)

- Worktree `enzona-payouts`, branch `feat/enzona-payouts`. Migration **474**
  (451–473 are taken by the pedido-borrador branch; 450 is applied in production).
- Server-side sync only; no money moves and no EnZona transfer is issued.
- Triggers: after a successful EnZona send (best effort), an admin button on the
  inventory page, and a periodic call from the scheduler.
- Never invent a rate: if the card has no previous lot, the increase is logged as
  an error and the balance is left untouched.

## Constraints

- `crm_enzona_aplicar_saldo` is system-only: executable by `service_role`, never
  by `authenticated`/`anon`; it does not use `auth.uid()`.
- API errors, null balances or a card error never zero a balance: skip and log.
- One advisory lock per account and inventory kind, as the existing RPCs do.
- Lot rate edits are allowed only on sync lots and never change amounts.
  (Amounts follow the real balance; only the cost basis is corrected.)
- TDD strict; runner `npx vitest run`. SQL assertion must end
  `ALL PASS (rolled back on purpose)`.
- Staging first; production apply only with the owner's explicit go-ahead.

## Tasks

- [x] T1 Migration 474: `source` on `cup_lots`/`usd_lots`; log table
      `enzona_balance_sync`; RPC `crm_enzona_aplicar_saldo` (service role);
      RPCs `crm_editar_tasa_lote_cup/usd` (admin, sync lots only); ROLLBACK and
      self-reverting assertion; staging apply.
- [x] T2 `src/lib/enzona/client.ts`: `fetchSaldos(account)` over `GET /saldo`
      (per card: uuid, moneda, balance, balance_available, error). Vitest.
- [x] T3 `src/lib/enzona/sync-balances.ts`: read linked cards, group by EnZona
      account, fetch, match uuid+currency, call the RPC per card, aggregate
      `{synced, lowered, raised, skipped, errors}`. Never throws per card. Vitest.
- [x] T4 Route `POST /api/enzona/sincronizar-saldos`: admin session or
      `x-cerebro-secret` (constant-time vs `cerebro_config.notify_secret`).
      Vitest.
- [x] T5 Hook in `transferir/route.ts` after `state=sent`: best-effort sync of
      that attempt's source card, never failing the transfer. Vitest.
- [x] T6a Migration 475: expose `source` and `rate_editable` in the `lots` array
      of `crm_inventario_cup`/`crm_inventario_usd` (existing keys untouched,
      `editable` keeps its untouched-only meaning); ROLLBACK and self-reverting
      assertion; staging apply.
- [x] T6b Panel: "Sincronizar con EnZona" in the inventory header (admin) with a
      toast summary; sync lots marked "Sincronización EnZona · revisar tasa".
      `source` and `rate_editable` reach the UI model. Vitest.
- [x] T6c Panel: correct the cost rate of a sync lot, even after consumption.
      Vitest.
- [ ] T7 Staging e2e: run the sync against the staging PRUEBA cards, verify log
      rows and adjustments, correct a sync lot rate, cleanup.
- [ ] T8 Scheduler + production: periodic call (5 min) and deploy, each with the
      owner's go-ahead.

## Acceptance criteria

- A linked card whose EnZona balance is lower ends with the exact real balance and
  one `ajuste` movement per affected lot.
- A higher balance creates one sync lot with the previous rate, `source =
  'enzona_sync'`, note marking the review, and a log row.
- No previous rate → no lot, an error log row, balance unchanged.
- An unauthenticated or authenticated caller cannot execute the system RPC.
- Card-level EnZona errors leave the CRM untouched and are logged.
- `npx vitest run` green; migration applied on staging with its assertion.

## Progress

| Task | Status | Commit | Checks |
|---|---|---|---|
| T1 | done | de4b7abe | `474_enzona_saldo_sync.sql` + `ROLLBACK-474-enzona-saldo-sync.sql` + `supabase/staging/assertions/474_enzona_saldo_sync.sql` written. Staging `staging-migracion.sh aplicar`: dry-run OK, apply OK, assertion OK, rollback OK (md5 igual al previo). Assertion re-run on the applied state: 43 PASS, 0 FAIL, ends `ALL PASS (rolled back on purpose)`. ACLs verified: `crm_enzona_aplicar_saldo` only postgres/service_role; `authenticated` gets 42501. Production untouched. |
| T2 | done | 3f6663ac | RED: 4 of 18 client tests failed (fetchSaldos missing). GREEN: 18/18; tsc clean; eslint 0 errors. `fetchSaldos` clamps malformed numbers to null, keeps card-level `error` rows, treats a 200 without `saldos` as an http error. |
| T3 | done | 29fe838f | RED: `sync-balances.test.ts` failed to resolve `./sync-balances` (0 tests collected). GREEN: 24/24. One fetch per EnZona account in parallel, uuid match case-insensitive, skips `sin_saldo`/`saldo_no_disponible`/`moneda_no_coincide`/`http_<status>`/timeout/network/not_configured, uses `balance` not `balanceAvailable`, maps `equal`/`lowered`/`lot_created`/`error`/`respuesta_invalida`, isolates `rpc_error`. tsc clean; eslint 0 errors. |
| T4 | done | 29fe838f, 858cd360 (auth fix) | RED: route tests failed with `Cannot find module .../sincronizar-saldos/route` (11/11 failed). GREEN: 11/11. Cron secret (constant-time) bypasses the session; missing/wrong secret without a session -> 401; admin session runs with source `manual`; RPC errors map to a per-card error; load/sync failures -> generic 500 with a code-only log. Targeted T3+T4: 35/35; full suite 352 files / 4939 tests green; tsc clean; eslint 0 errors. |

| T5 | done | a6e04bc0 | RED: 1 route test failed (`syncCardAfterSend` not called). GREEN: transferir route + lib/enzona 166 passed; full suite 352 files / 4944 passed; tsc clean; eslint 0. A failed/uncertain send never syncs; a rejecting sync never changes the sent answer. |
| T6a | done | f42c2f34 | Migration 475 replaces `crm_inventario_cup`/`crm_inventario_usd`, replicating the live staging bodies exactly (pg_get_functiondef) and adding `source` and `rate_editable` to every `lots` entry; existing keys untouched. RED first: the assertion against the pre-475 state failed 4 expectations (keys absent). `staging-migracion.sh aplicar`: dry-run OK, apply OK, assertion OK, rollback OK (md5 igual al previo). Related assertions: 7 SAME, 0 DIFF. Production untouched. |
| T6b | done | a8d64bce | RED: 6 test files / 10 tests failed (lot `source`/`rateEditable` missing, `sync-client` module absent, header button absent, no sync badge). GREEN: targeted 6 files / 83 tests. `source`/`rate_editable` flow from both reports through `unify`; the header button POSTs the sync route, disables and spins while running, toasts the counts and reloads; failures toast without crashing; sync lots show the review-rate badge. tsc clean; eslint 0. Full suite 355 files / 4961 tests. |
| T6c | done | pending | RED: both rate route tests failed (`Cannot find module .../rate/route`), both dialog tests failed (no rate-only mode: `rateOnlyHelp` absent, `onSaveRate` never called), the two CardRow tests failed (no edit action on a consumed sync lot), and the new form/payload helpers did not exist (40 failed / 110 passed across 9 files). GREEN: targeted 9 files / 150 tests; page + related 6 files / 94 tests. `PATCH .../lots/{id}/rate` on both inventories (admin, finite rate >0 and <1e9 CUP / <1e12 USD, `invalid_rate` 400, RPC errors mapped 42501/22023/P0002/500); the edit action shows when `editable || rateEditable`, delete only when `editable`; a consumed sync lot opens rate-only (amount and note disabled, rate enabled, `rateOnlyHelp`), submits to the rate route and toasts `rateUpdated`; untouched lots keep the normal PATCH. tsc clean; eslint 0. Full suite 359 files / 5007 tests. |

## Next step

T7 staging e2e: run the sync against the staging PRUEBA cards, verify log
rows and adjustments, correct a sync lot rate, cleanup.