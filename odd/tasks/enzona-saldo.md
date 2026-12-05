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
- [ ] T2 `src/lib/enzona/client.ts`: `fetchSaldos(account)` over `GET /saldo`
      (per card: uuid, moneda, balance, balance_available, error). Vitest.
- [ ] T3 `src/lib/enzona/sync-balances.ts`: read linked cards, group by EnZona
      account, fetch, match uuid+currency, call the RPC per card, aggregate
      `{synced, lowered, raised, skipped, errors}`. Never throws per card. Vitest.
- [ ] T4 Route `POST /api/enzona/sincronizar-saldos`: admin session or
      `x-cerebro-secret` (constant-time vs `cerebro_config.notify_secret`).
      Vitest.
- [ ] T5 Hook in `transferir/route.ts` after `state=sent`: best-effort sync of
      that attempt's source card, never failing the transfer. Vitest.
- [ ] T6 Panel: "Sincronizar con EnZona" in the inventory header (admin) with a
      toast summary; sync lots marked and their rate editable even after
      consumption. Vitest.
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
| T1 | done | pending | `474_enzona_saldo_sync.sql` + `ROLLBACK-474-enzona-saldo-sync.sql` + `supabase/staging/assertions/474_enzona_saldo_sync.sql` written. Staging `staging-migracion.sh aplicar`: dry-run OK, apply OK, assertion OK, rollback OK (md5 igual al previo). Assertion re-run on the applied state: 43 PASS, 0 FAIL, ends `ALL PASS (rolled back on purpose)`. ACLs verified: `crm_enzona_aplicar_saldo` only postgres/service_role; `authenticated` gets 42501. Production untouched. |

## Next step

T2: `src/lib/enzona/client.ts` with `fetchSaldos(account)` over `GET /saldo`; Vitest.
