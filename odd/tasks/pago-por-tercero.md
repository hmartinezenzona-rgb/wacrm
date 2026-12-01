# Paid through a third party (CUP / Clasica / Tropical) + cash USD home-delivery note

## Objective
1. When the admin pays a CUP, Clasica or Tropical delivery through a third party (no card balance, the admin did not invest), the panel lets them mark the delivery "Pagado por tercero", enter the real GYD cost paid to the third party, and complete or manually close the operation without an inventory balance block.
2. The bot tells every cash USD customer that delivery is normally at the cash rate (today 290 GYD/USD) and that a far place can cost more because of home delivery.

## Problem / why
- `usd_verificar_saldo` (356:292) raises `usd_inventory_insufficient` in `crm_entregar_operacion` (356:1262) and `crm_cerrar_operacion_manual` (356:1351) when Clasica/Tropical cards lack balance; the panel disables confirm (`complete-transfer-container.tsx:702`). CUP only warns, but still consumes lots / costs the shortfall at the global rate.
- No "third party" concept exists: the ledger always assumes the money left the admin's cards, so the cost and the inventory are wrong for a third-party payment.

## Decisions (owner, 2026-12-01)
- Option chosen: explicit "Pagado por tercero" mark (not just removing the block). With it: no balance check, no CUP/USD inventory consumption, the admin's GYD cost becomes the line's `invertido_gyd`.
- Cash USD sentence lives in `cerebro_servicios.hechos` (efectivo_usd), rate stays the live `{tasa_efectivo}` placeholder.

- 2026-12-01 (after the staging browser test, where a rate 230 was typed into the GYD-total cost field and the ledger showed a false 25,770 profit): owner wants it MINIMAL. The mark only, no cost or rate at completion. The calculator line stays pending "Sin tasa" and is completed later with the existing rate edit (e.g. CUP third parties are paid in USDT, 1 USDT = 1200 CUP -> type 1200). Clasica/Tropical third-party pricing is unknown to the owner (other admins handle it), to be decided later. Migrations 428/429 (staging only) are edited in place; cost removed everywhere.

- Minimal version done: commits 472d9f99 (db, 428/429 edited in place, re-applied on staging 4/4 OK each) + 97f1920b (panel). Pending line = `verified_pending` + `missing_inputs {tasaTercero}`, shown under "Pendientes" with a "tercero" tag; the finanzas pencil (rate edit) completes it without touching inventory. npm test 4576 passed, typecheck clean, lint 0 errors; parent reran both assertions: ALL PASS.
- Follow-up (not reachable from the UI): `crm_resolve_pending_entry` would consume inventory on a third-party pending line if called directly; guard it before or with production.
- Owner staging browser test (minimal version) OK: op 994f631f completed with the mark, no USD/CUP consumption, line `verified_pending` `{tasaTercero}`, audit `por_tercero: true`. Staging cleaned (completed entry voided first, then limpieza.sql for both conversations, PRUEBA usd_card deleted); every count 0.
- Production previa 427+428+429: the five functions are EQUAL; verdict REVISAR (2) only for `remittance_operations.deposit_account_id` + its FK, which exist on staging only, are created by no migration file, and are not referenced by 427-429.
- The panel publish would also ship a3a43d1a (inbox group/filter by operation status), which is not released yet.
- 2026-12-01 PRODUCTION (owner go-ahead): aplicar OK 427_efectivo_costo_domicilio 20261201160443, 428_pago_por_tercero 20261201160444, 429_feed_pago_por_tercero 20261201160512. verificar 428+429: VERIFICADO 5/5 iguales. 427 hechos md5 prod == staging (c6d1ad94). Panel NOT yet published (separate go-ahead).
- Panel release prepared (not published): served sha d3e27377 has 12 commits this branch lacks (media egress, auth context RPC) and already includes a3a43d1a, so publishing this branch's HEAD would have reverted them. Branch `release/prod-pago-por-tercero` in prod-build = d3e27377 + cherry-picks (-x) of 5a638255 a3461863 ea013057 5cc14ce4 97f1920b, no conflicts. vitest 342 files / 4671 passed, tsc clean, no lockfile change. compilar: sha 432f6594, build_id TtMp3cVjj5HQSsJ-tge9W. Rollback target: d3e27377. PUBLISHED 2026-12-01 with the owner's go-ahead: wacrm.onlinefreedom.site serves TtMp3cVjj5HQSsJ-tge9W, servido = 432f6594, anterior = d3e27377 (rollback with rollback-wacrm-produccion.sh). Release branch pushed to privado.
- Owner decision: delete `crm_resolve_pending_entry` instead of guarding it. It is dead: no client calls the resolve route, "Poner tasa" only edits global rates, and production audit shows 0 `calculator_pending_resolved` ever. Commits 9adc9fe8 (migration 430 drop + ROLLBACK + assertion; route and tests removed; RPC-only assertion cases cut) and 7ba96418. Staging aplicar 4/4 OK, relacionadas 59 total with only expected DIFFs, npm test 4554 passed, typecheck/lint clean. Production previa 430: SEGURO. PRODUCTION 2026-12-01 (owner go-ahead): `OK 430_drop_resolve_pending_entry 20261201164842`; pg_proc count 0. Panel release built, not published: `release/prod-drop-resolve` = 432f6594 + cherry-picks 9adc9fe8 7ba96418; vitest 341 files / 4649 passed, tsc clean; compilar sha c58e99bb, build_id V7WT6SBUKOHBPApy1VzD2; rollback target 432f6594. PUBLISHED 2026-12-01 (owner go-ahead): site serves V7WT6SBUKOHBPApy1VzD2, servido c58e99bb, anterior 432f6594; branch pushed to privado. Only open item: Clasica/Tropical third-party pricing (owner will ask the other admins).
- Remaining follow-ups (old list): (1) ~~guard `crm_resolve_pending_entry`~~ replaced by the deletion above against third-party pending lines (not reachable from the UI); (2) how Clasica/Tropical third parties are priced, which the owner will ask the other admins about; (3) an owner check of the mark in the production panel.
- (done) Staging fixtures that were cleaned: conversations 3b642ed6-d92e-4d94-a4af-baf9bac0a052 (0428) and a5ccd82f-9dfb-4091-aace-24113e2c6541 (0429, op 994f631f), plus usd_card 29015f13-3b18-4af8-b0d9-f1d17f99e34c.

## Scope
- In: migration (columns on `remittance_operations`, both RPCs, feed, rates-recost guard), API routes + commands, completion and manual-close UI, tests.
- Out: legacy single-row operations with several beneficiary services (one flag per operation row; mixed groups have one service per row).

## Tasks
- [x] T0 Migration 427: efectivo_usd home-delivery sentence. Staging OK (dry-run/apply/assertion/rollback). Commit fbd8d42c. Production: pending owner go-ahead.
- [x] T1 Commits 4f20e891 + 30cea32c (tri-state: `p_por_tercero` DEFAULT NULL = keep stored, false = clear, true = set; cost with NULL only on a marked op). Second staging aplicar 4/4 OK; relacionadas same 3 known DIFFs; parent rerun ALL PASS; RDD off (default) -> no review. First commit: staging aplicar dry-run/apply/assertion/rollback OK; relacionadas 36 total, 33 SAME, 3 DIFF (cup-source-card grants check fixed to new signatures; combo-deposit-calculator and delivery-feed-evidence fail in their own fixtures on base too). Parent rerun of the assertion: ALL PASS. Follow-up: p_por_tercero tri-state (NULL keep, false clear, true set) so a mistaken mark can be undone. Plan RPCs `crm_inventario_usd_operacion`/`crm_inventario_cup_operacion` still report blocked for a marked op: T3 handles it in the UI. Migration 428: `pagado_por_tercero boolean`, `costo_tercero_gyd numeric` on `remittance_operations`; `crm_entregar_operacion` / `crm_cerrar_operacion_manual` gain `p_por_tercero`, `p_costo_tercero_gyd` (skip `usd_verificar_saldo`, validate cost > 0, audit); `calculator_feed_operation` skips `cup_consumir`/`usd_consumir` and sets `invertido_gyd = costo_tercero_gyd`, `cost_gyd` marker; `crm_corregir_tasas_entrada_calculadora` refuses third-party entries. ROLLBACK + assertion.
- [x] T2+T3 Commits 5a638255 (api), a3461863 (read model), ea013057 (panel). Writer: npm test 332 files / 4578 passed, typecheck clean, lint 0 errors; parent rerun of api/lib/operations dirs: 83 files / 1348 passed.
- [x] T3b Commits dffdc127 (migration 429 `429_feed_pago_por_tercero`, staging aplicar 4/4 OK, relacionadas 13 total, only DIFF = new assertion; 4 pre-existing base failures unchanged) + 5cc14ce4 (semana-tab maps por_tercero_sin_tasas). npm test 332 files / 4579 passed, typecheck clean, lint 0 errors. The `/correct` manual-figures path is not refused for third-party lines by design, so it needs no mapping. Migration 429: `crm_operaciones_de_conversacion` returns `operation_pagado_por_tercero`, `operation_costo_tercero_gyd` (panel mapper already reads them, defaults false/null); map `por_tercero_sin_tasas` in `src/components/finanzas/semana-tab.tsx`.
- (original plan) T2 API + commands: deliver and close-manual routes parse `porTercero` + `costoTerceroGyd`; commands pass them; refusal mapping. Vitest.
- [ ] T3 UI: "Pagado por tercero" toggle + cost input in completion (single, multi, mixed) and manual close; when on, USD plan block does not lock confirm and CUP plan is hidden. Vitest.
- [ ] T4 Staging browser check (wacrm-probar-staging), then production migration + panel publish after go-ahead.

## Acceptance criteria
- Clasica/Tropical with zero card balance + "Pagado por tercero" + cost completes; no `usd_lot_consumptions`/`cup_lot_consumptions` rows; ledger `invertido_gyd` = cost; `retorno = facturado - cost`.
- Without the mark, current behaviour is unchanged (block for USD, warning for CUP).
- Mark without a positive cost is refused.
- Revert + re-complete keeps the third-party cost and consumes nothing.

## Checks
- TDD: strict (global CLAUDE.md "Strict TDD Mode: enabled"); runner `npx vitest run` (`npm test`); SQL via `infra/db/staging-migracion.sh aplicar` assertions.
- `npm run typecheck`, `npm run lint`.

## Delivery
- Forecast > 400 authored lines (migration redefines three long functions). Strategy: ask-on-risk; branch `feat/pago-por-tercero` from `fix/service-resolution`.

## Progress
- 2026-12-01: T0 done on staging. Mapping of feed/RPC/UI paths done (see task T1-T3 references).

## Next step
- Owner go-ahead for 427 in production; start T1 (RED assertion first).
