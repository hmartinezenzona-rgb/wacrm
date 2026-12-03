# Tasks: Order draft (pedido en borrador) as the single source of truth

Inputs: `proposal.md`, specs (`order-draft` OD, `order-draft-pairing` OP, `order-draft-materialization` OM, `order-draft-agent-surface` AS), `design.md` (Workstream Plan WU1-WU15, Testing Strategy), owner decisions (Engram `sdd/pedido-borrador/owner-decisions` through `-4`), test harness map. Synthetic data only; conversation ids as 8-char prefixes; no customer data in this file.

## Review Workload Forecast

| Field | Value |
|-------|-------|
| Estimated changed lines | F1 ~6,000-7,500 authored (design says ~3,800; restated live bodies of 436 / 191 / 192 / seven legacy writers and the assertion files count as additions); F2+F3 ~1,100; retirement deferred; SDD docs ~1,800 (docs-only) |
| 400-line budget risk | High |
| Chained PRs recommended | Yes |
| Suggested split | 28 PRs (P01-P28) plus docs PR P00 and deferred P29; SQL chain P03-P19 strictly ordered, the rest independent roots |
| Delivery strategy | auto-chain |
| Chain strategy | stacked-to-main |

Decision needed before apply: No
Chained PRs recommended: Yes
Chain strategy: stacked-to-main
400-line budget risk: High

### Suggested Work Units

| Unit | Goal | Likely PR | Focused test command | Runtime harness | Rollback boundary |
|------|------|-----------|----------------------|-----------------|-------------------|
| WU0 | Reserve numbers, worktrees, baseline | P00 (docs) | `git diff --shortstat` | N/A (no runtime) | delete reservation branch |
| WU1 | 437a-d model, lifecycle, render, reports | P03-P06 | `DRY 437x` (macro below) | `APPLY` + `REL` on staging | `ROLLBACK-437d..a` reverse |
| WU2 | 438 amounts | P07 | `DRY 438` | staging apply + replay of amount shapes | `ROLLBACK-438` |
| WU3 | 439a-d provenance, roles, D1, ingest | P08-P11 | `DRY 439x` | staging apply; c4606f95/4afda26a replays | `ROLLBACK-439d..a` |
| WU4 | 440a-b edits | P12-P13 | `DRY 440x` | staging apply; edit tool via `cerebro_borrador_editar_texto` | `ROLLBACK-440b..a` |
| WU5 | 441a-c single writer from draft | P14-P16 | `DRY 441x` | `REL 441x` (registrar-envio, reparto, writer-gates, silent-capture, saldo, recarga) | `ROLLBACK-441c..a` restores 436 |
| WU6 | 442 panel hook | P17 | `DRY 442` | two-session `pg_sleep` check on staging | `ROLLBACK-442` |
| WU7 | Snapshot items extractor | P02 | `npx vitest run pruebas/snapshot` | extractor against a staging `respaldo` Snapshot sample | delete `pruebas/snapshot/` |
| WU8 | `publicar-bloque` | P01 | `python3 -m unittest discover -s infra/n8n/tests` | N/A until WU11 uses it | revert one subcommand |
| WU9 | Decisor block | P20, P23 | `npx vitest run pruebas/decisor` | `publicar-decisor staging` (WU11) | revert block + pin |
| WU10 | Eval cases and runs (local H) | none (local) | `python3 -u evaluar.py --solo <ID> --reps 5` | same | delete dated case file |
| WU11 | n8n staging integration + prompt candidate | P24 (docs) | `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging` | SQL-driven E2E + browser | `restaurar staging <backup>` |
| WU12 | F2 444 silent materialization | P25 | `DRY 444` | staging E2E with human pause | `ROLLBACK-444` |
| WU13 | F3 445 mixed + stale-quote | P26-P28 | `DRY 445x`, decisor vitest | staging E2E mixed | `ROLLBACK-445b..a`, revert Decisor |
| WU14 | 443a-b single-writer guard | P18-P19 | `DRY 443x` | `REL 443x` (beneficiario, reparto, zelle, silent-capture, writer-gates) | `ROLLBACK-443b..a` |
| WU15 | Replay harness + activation gate run | P21-P22 | `npx vitest run pruebas/replay` | staging replay report | delete `pruebas/replay/` |
| WU16 | Retirement (deferred) | P29 | n/a now | n/a now | n/a now |

## Conventions (apply to every task)

- Strict TDD: every task names its RED first; evidence in the commit body is the observed RED failure line, then the GREEN line. A RED observed against a stub is the only accepted RED for SQL (see WU-common).
- Macros (not tasks): `Q` = `flock $HOME/.cache/wacrm-staging.lock` prefix for EVERY staging command from ANY worktree (single staging DB; the lock is the serialization point). `DRY <m>` = `Q env DRY_ONLY=1 infra/db/staging-migracion.sh aplicar supabase/migrations/<m>.sql supabase/staging/assertions/<a>.sql supabase/migrations/ROLLBACK-<n>-<name>.sql <fns>`. `APPLY <m>` = same without `DRY_ONLY`. `REL <m> '<pattern>'` = `Q infra/db/staging-migracion.sh relacionadas <m> '<pattern>' --ya-aplicada <ROLLBACK>` after apply. `BUNDLE-DRY` = `DRY` where the migration argument is a scratch concatenation (under `$TMPDIR`, never committed) of the still-unapplied earlier slices plus the slice under test, so a writer reaches GREEN before its parents are applied.
- SQL RED recipe: first commit of a slice = stub `supabase/migrations/<slice>.sql` (header comment only) + its `ROLLBACK-*.sql` stub + the assertion cases. `DRY` must FAIL inside the assertion (missing function/table). GREEN = same command ends `ALL PASS (rolled back on purpose)`.
- Migration slices use letter suffixes (`437a`...). The production scripts derive the number as the text before the first `_` and require exactly one `ROLLBACK-<same>-*.sql`, so each slice has its own rollback. Every function restated from a live body is read with `pg_get_functiondef` on staging first (read-only) and re-checked by `previa` against production.
- Work-unit commits: one commit per task group with tests and docs inside, Conventional Commits, no AI attribution lines beyond what the session reminder requires. `git diff --shortstat` before opening each PR; a slice over 400 authored lines is re-split ONCE by function group, else reported with a `size:exception` recommendation.
- Edit authority: writers work in per-WU worktrees `/home/onlinefreedom/wacrm-worktrees/pedido-borrador-<wu>` (new, outside this worktree). WU10 and WU15 also write outside the repo (`~/cerebro-fase1/pruebas/evals`, `~/wacrm-replay/pedido-borrador/`); these roots must be granted before apply.
- Cross-WU facts fixed here (design-owner notes): (D-1) the 437c renderer reads the surplus from `_cerebro_borrador_verificar_suma` (438, resolved at run time); the surplus render assertion therefore lives in WU2.5, not WU1.7. (D-2) the writer marker `cerebro.escritor_borrador` is set/cleared inside `_cerebro_escribir_envio` already in 441b (inert without the guard); 443 only adds the guards, so 443 does not restate that body a second time. (D-3) `cerebro_borrador_ingerir` calls the writer only when mode is `activo` and a verified deposit exists; those wiring cases are asserted in 441c, not in 439d (the 436 body ignores a NULL plan).

## WU0 - Foundation (serial, orchestrator, ~30 min)

- [x] WU0.1 Commit the SDD artifacts `openspec/changes/pedido-borrador/` (proposal, exploration, specs, design, tasks) as docs-only PR P00. RED: n/a (docs). GREEN: `git diff --shortstat` shows markdown only. Recommend `size:exception` (pure documentation) or keep local; not on the critical path. ~1,800
- [x] WU0.2 Reserve migration numbers 437-446 (suffixes included). Depends: none. RED: scan finds a clash on any number. GREEN: scan clean: `git for-each-ref --format='%(refname)' refs/heads | while read r; do git ls-tree --name-only "$r" supabase/migrations/; done | grep -oE '[0-9]{3}[a-z]?_' | sort -u | tail -20` plus `git worktree list`; production names are re-checked by `previa` at the gate. ~0
- [x] WU0.3 Create the local reservation branch `feat/pedido-borrador-reserva` holding header-only `supabase/migrations/437_reservado_pedido_borrador.sql` ... `446_reservado_pedido_borrador.sql` (plain `NNN_` names so other sessions' scanners see the numbers). Keep the branch until the last F3 PR merges (the letter-suffixed names are invisible to the documented `[0-9]{3}_` scan). Never PR it. ~20
- [x] WU0.4 Create the 11 writer worktrees `git worktree add /home/onlinefreedom/wacrm-worktrees/pedido-borrador-wuN -b feat/pedido-borrador-wuN origin/master` (N = 1,2,3,4,5,6,7,8,9,14,15; WU12/13 later). Verify each is clean and on `origin/master` (`git -C <wt> status -sb`). ~0
- [x] WU0.5 Capture the staging baseline of related assertions BEFORE any apply: run every assertion matching `'registrar-envio\|reparto\|writer-gates\|silent-capture\|beneficiario-parcial\|saldo\|recarga\|verificar\|forzar\|deposit\|zelle'` once through `Q`, keep the list of pre-existing failures in `$TMPDIR/baseline-related.txt` (outside the repo) so later `DIFF` lines are judged against it. ~0
- [x] WU0.6 Freeze the contract: DDL, function signatures, item / edit / render contracts and reason codes in `design.md` are the single source; a change request goes back to the design owner. Record the decision in the apply progress note. ~0

## Apply Progress

### WU0 foundation - 2026-12-03 (owner-approved base change)
- Base: writers and the PR chain branch from `feat/tema-neutro` (7fea266f), not `origin/master` (772e8397, frozen 2026-08-25 and 1,856 commits behind). Owner approved the change.
- WU0.1: local docs-only commit `1818afb8` on `feat/pedido-borrador-p00-docs` (8 markdown files, 2,043 insertions). Not pushed and no PR yet; push/PR is the owner's decision.
- WU0.2: number scan clean. Highest used numbers are 435/436; 437-446 are free across every local branch and the filesystem.
- WU0.3: reservation branch `feat/pedido-borrador-reserva` at `c52c8f29`, ten header-only files `437_reservado_pedido_borrador.sql` through `446_reservado_pedido_borrador.sql`.
- WU0.4: 11 writer worktrees created at `/home/onlinefreedom/wacrm-worktrees/pedido-borrador-wu{1..9,14,15}` on branches `feat/pedido-borrador-wuN`, all clean at 7fea266f.
- WU0.5: staging baseline captured under `flock ~/.cache/wacrm-staging.lock`: 228 related assertions, 185 PASS, 43 FAIL. List: `/tmp/baseline-related.txt` (copy in `~/.cache/wacrm-pedido-borrador/baseline-related.txt`). The 43 are pre-existing and are the reference for later DIFFs; `live-baseline-parity.sql` prints a CAPTURE-mode notice instead of an ALL PASS marker and is informational.
- WU0.6: contract frozen as design.md states (DDL, signatures, item/edit/render contracts, reason codes); changes go back to the design owner.
- WU8.1 done 2026-12-03: commit `07d47278` on `feat/pedido-borrador-wu8` (2 files, 308 insertions). RED: 7 new tests failed on the missing subcommand; GREEN: `python3 -I -m unittest discover -s infra/n8n/tests` Ran 81 tests OK (parent re-run). P01 local only; no push/PR.
- WU7.1-WU7.4 done 2026-12-03: commit `9943f0c6` on `feat/pedido-borrador-wu7` (3 files, 1,006 insertions). RED: 19 parity/ordering tests failed without the extractor; GREEN: `npx vitest run pruebas/snapshot` 21/21 (parent re-run) and `npx tsc --noEmit` exit 0. Slice is 1,006 authored lines: one cohesive unit, so P02 needs an owner-approved `size:exception` or a P02a/P02b stacked split. Gap reported: text-origin Zelle holder names are not extracted (only vision `cuenta_zelle.nombre`); WU15 replay may surface it.
- WU1 in progress 2026-12-03: commits `c6130c79`..`e8b2810b` (8 commits, 9 files, 1,505 insertions) on `feat/pedido-borrador-wu1`. `DRY 437a` re-run OK by the parent. Q01-Q04 applied on staging with rollback md5 checks OK. REL 437b (`operation|status|cierre`, 258 assertions) and REL 437d (`notif|derivacion`, 52) running under the staging lock. P04/P05 size:exception recommendation (427/504 lines including the shared assertion). ROLLBACK-437d restores the old notifications CHECK unconditionally; a production rollback with existing `pedido_borrador_fallo` rows would need them cleared first.
- WU1 REL verdict 2026-12-03: REL 437b 258 assertions, 255 SAME, 3 DIFF: (a) `pedido-borrador-modelo` expected (new assertion passes only with 437b); (b) `delivery-feed-evidence` is a reporting artifact (both runs fail at fixture setup with different random deal UUIDs, truncated mid-id by primer_error); (c) `contexto-envio-mixto` is pre-existing flakiness: its ORDER BY `created_at, id` ties inside one transaction and the random UUID decides; reproduced 1/6 failures WITHOUT 437b applied. REL 437d: 52 assertions, 51 SAME, 1 DIFF (the same delivery-feed UUID artifact). No new real DIFF. Follow-up: make the mixed-group assertion deterministic (explicit created_at offsets or a stable key).
- WU2 in progress 2026-12-03: commits `b75f132f`, `7379a494`, `c26ef27a` on `feat/pedido-borrador-wu2` (438 helpers + assertion + cross-slice 437c render fix). Q05 applied 438 on staging with rollback md5 OK; assertion §E (render surplus) executed and passed. The 437c fix was carried to P05 as commit `7710af40` on `feat/pedido-borrador-wu1` so the P07 rebase drops it. Re-applying 437c during the refresh reported rollback FAIL because the tool compares against the previously applied old body, not absence; the apply itself committed and the assertion passed. P07 is 711 authored lines (429 the shared assertion): size:exception or an honest split. REL 438 (178 assertions) running.
- WU2 REL verdict 2026-12-03: 178 assertions, 176 SAME, 2 DIFF. `pedido-borrador-montos` is the expected new-assertion DIFF; `delivery-feed-evidence` is the known random-UUID reporting artifact. No new real DIFF.
- WU3 done 2026-12-03: commits `a7afa3c8`..`d9c4b992` (4 slices, 9 files, 1,937 insertions) on `feat/pedido-borrador-wu3`. Q06-Q09 applied with rollback md5 OK. REL 439d (`beneficiario-parcial|silent-capture`): 1 assertion, SAME. Size exceptions: P08/P09/P11 (502/510/525); P10 is exactly 400. Added `_cerebro_borrador_registrar_dato` as the single insert path; role adjacency only sees the current batch (cross-burst role assignment is not retro-evaluated).
- WU5 partial 2026-12-03: commits `ce67d368`..`7eb7f334` (6 commits, 7 files, 2,182 insertions) on `feat/pedido-borrador-wu5`. Q12-Q14 applied with rollback md5 OK. WU5.1-WU5.5 and WU5.7 marked; WU5.6 REOPENED: section F used `cerebro_borrador_ingrir` (typo) and was a placeholder, and the 439 suite does not assert D-3 either; the WU5 author is adding the real cases. WU5.8 REL 441c waits for that commit. P15 size exception (581). Open question 1 risk: legacy readers cap positions 1..3, so >3-card reparto readers must be settled before `activo`.
- WU5.6 closed 2026-12-03: commit `29f7dc7e` on `feat/pedido-borrador-wu5` (assertion only, +106/-6). RED: ROLLBACK-439d inside the dry transaction -> `cerebro_borrador_ingerir` does not exist. GREEN: DRY 441c ALL PASS with section F executing: activo writes and stamps, sombra leaves the part unwritten and unstamped, replay reports unchanged with no new rows. WU5.8 REL 441c running with the full pattern.
- WU5.8 REL 441c verdict 2026-12-03: 139 assertions, 138 SAME, 1 DIFF = the new materialization assertion (base with ROLLBACK-441c: "F1: the writer must write one card recipient, got 0"; mig: ALL PASS). That DIFF is the intended proof that 441c changes `activo` behavior; no other DIFF and no regression. WU5 is fully complete.
- WU14 done 2026-12-03: commits `bc79719c`..`4d52ea85` (5 files, 2,980 insertions) on `feat/pedido-borrador-wu14`; `DRY 443a` re-run OK by the parent. Rollback parity: all seven legacy writer md5+ACL restored and the trigger absent before/after. Q16-Q17 wait for 442 (Q15) per the queue order. Size exceptions: P18/P19 (674/661 lines). Note: the live marker `cerebro.escritor_borrador` is set/cleared in `cerebro_registrar_envio` (441c), not `_cerebro_escribir_envio`; 443 reads the same GUC and does not restate it.
- WU4 implemented 2026-12-03, NOT closed: commits `054582f3`, `7ed44cdf` (5 files, 1,608 insertions) on `feat/pedido-borrador-wu4`; `DRY 440a` re-run OK. WU4.3/WU4.4 discovered a real 439a defect: `_cerebro_borrador_registrar_dato` inserts before superseding, so a second set of the same (parte_id, campo) violates the partial unique index `cerebro_borrador_dato_actual`. 440b contains a temporary pre-supersede workaround. WU3 was resumed to fix 439a at the root and add the regression case; after the corrected 439a is re-applied on staging, WU4 must remove the workaround and re-verify before Q10-Q11. P12/P13 size exceptions (980/628).
- WU4 root fix 2026-12-03: 439a corrected at the root in `b551c783` (supersede before insert, `reemplazado_por` back-filled, audio->confirmed preserved; regression case added). Corrected 439a re-applied on staging (apply+assertion OK; rollback FAIL is the re-apply artifact). WU4 removed its workaround in `7cd82647` (440b only, +2/-39) and re-verified BUNDLE-DRY GREEN. Q10/Q11 applied with rollback md5 OK; REL 440b (`beneficiario|reparto`, 119 assertions) running.
- WU4 REL 440b verdict 2026-12-03: 119 assertions, 118 SAME, 1 DIFF = the known `delivery-feed-evidence` random-UUID reporting artifact. No real DIFF; WU4 is fully complete.
- WU6 implemented 2026-12-03: commits `078a6dbf`..`48952a87` (7 files, 1,575 insertions) on `feat/pedido-borrador-wu6`, split 442a lock-first restatement + 442b hook. Lock-first proven with the two-session pg_sleep harness (panel waited ~3s, no deadlock); panel verification materializes, silent mode materializes, mode off/sombra writes nothing, busy lock defers `pending_materialization`. Design open question 3 answered: the late re-cross holds the operation row first and takes no advisory lock, so the hook is try-lock only. Operational note: an ad-hoc prototype committed test rows on staging; the agent reports cleanup (mode off, empty canary, zero p442 artifacts) — to be verified read-only by the orchestrator. P17 size exception (1,517 measured lines). Q15 queued after REL 440b.
- WU6 done 2026-12-03: Q15a/Q15b applied (442a lock-first, 442b hook) with rollback md5 OK. REL 442b: 165 assertions, 163 SAME, 2 DIFF = the known `delivery-feed-evidence` UUID artifact + the expected new assertion (`pedido-borrador-panel`: base without 442b fails case a, mig passes). Staging cleanup check: cerebro_borrador/parte/dato/evento all 0 and zero p442 contact residue; the config-mode query is re-run in the next job. P17 size exception (1,517 measured lines).
- WU14 REL clean 2026-12-03: REL 443b 184 assertions, 183 SAME, 1 DIFF = known UUID artifact. REL 443a re-run with a combined rollback (443b then 443a): 184 assertions, 183 SAME, 1 DIFF = same artifact. The first 443a run showed 38 DIFFs only because the base rolled back 443a while 443b stayed applied (invalid state); resolved with the combined rollback. Q16/Q17 applied with rollback md5 OK.
- WU12.1 done 2026-12-03: commits `a5c11760`, `60f9632b` on `feat/pedido-borrador-wu12` (3 files, 410 lines). `DRY 444` re-run OK by the parent; rollback restores `_cerebro_conversacion_pausada` md5 exactly (PRE = POST). Q18 APPLY/REL stays blocked until the replay gate, per plan. P25 size exception (410, 349 assertion).
- WU9.1/WU9.2 done 2026-12-03: commit `cb6cb672` on `feat/pedido-borrador-wu9` (3 files, 233 authored lines). RED: 6 new activo tests failed (no tabla, no note, legacy chain emitted); GREEN: `npx vitest run pruebas/decisor` 296/296 (parent re-run) and `tsc --noEmit` clean. File md5 `6fbb93d8f61ee38db0a9a7e3336521bc` matches the updated pin. Absent node/off/sombra/ok:false remain byte-identical; the chain skip includes the Zelle-mix note (revertible). WU9.3 stays out of scope until the production gate. P20 within budget.
- WU10.1 done 2026-12-03: new battery `~/cerebro-fase1/pruebas/evals/casos/casos-pedido-borrador-2026-12-03.json` (9 cases, 27,204 bytes) + schema test `tests/test_casos_borrador.py`. RED: 8 errors with the case file absent; GREEN: 116 tests OK (parent re-run). Gold `casos-conversaciones.json` untouched (2026-10-28). Capture used one rolled-back staging transaction with synthetic rows, mode off; no eval tokens spent. WU10.2/WU10.3 await the owner token go-ahead. Local only: the battery is gitignored and nothing was committed.
- WU15.1-WU15.3 done 2026-12-03: commits `16e63ea9` (WU7 extractor cherry-pick) and `d060df4a` on `feat/pedido-borrador-wu15` (4 replay files, 2,722 insertions). RED: module-missing and empty-report-schema failures; GREEN: `npx vitest run pruebas/replay` 32/32 (parent re-run), snapshot 21/21 intact, `tsc --noEmit` and eslint clean. The production export (WU15.2) and the staging replay (WU15.3) runs are deliberately blocked behind `--autorizado-por-dueno`/`--aprobacion-dueno`; no production connection was opened. Size exception: P21/P22 measured 2,722 lines versus ~550 forecast; one cohesive harness. WU15.4-WU15.6 remain, pending the owner go-ahead.
- WU11.1-WU11.6/WU11.8 done 2026-12-03: commits `e3fae65b` (WU8), `a16cb1dc` (WU9), `f28a5fc5` on `feat/pedido-borrador-wu11`. Staging workflow `2d857b43-315b-4a6a-95bd-a5185edbd5d0` == activeVersionId, 138 nodes, Decisor md5 `6fbb93d8` (repo match), `verificar-prompt staging` OK; 6 backups under `~/cerebro-fase1/respaldos-n8n/`. Parent re-ran `python3 -I -m unittest discover -s infra/n8n/tests`: 81 OK. Staging inert: mode `off`, canary empty, 0 drafts/events. Candidate prompt `~/cerebro-fase1/pruebas/evals/candidato-pedido-borrador-2026-12-03.txt` (29,008 chars) NOT deployed. WU11.7 remains owner-gated (test number 529622896918 wiped first, canary, chaotic order, panel + silent verification, cleanup). Risk: the block body duplicates WU7's `itemsBorrador` until WU7 is merged; keep in sync.
- WU13.1/WU13.2 done 2026-12-03: commits `e2fa936b`..`ecf83347` on `feat/pedido-borrador-wu13` (445a 998 lines + rollback, 445b 243; assertion 339). `DRY 445a` re-run OK by the parent; rollback md5 parity for the five restated functions proven in one explicit BEGIN/ROLLBACK. Size exception P26 (998+885). Q19/Q20 apply after the replay gate. Known limit: `cerebro_modificar_operacion 'cancelar'` refuses a mixed-group op, so 445b reports `use_modificar_operacion` there. WU13.3 code done (`8ded4763`, 299 Decisor tests, md5 `fd4fc85e`); its staging `publicar-decisor` stays OPEN behind the replay gate/WU11 ownership.


## WU1 - 437a-d model, lifecycle, render, reports (critical path)

Owns: `supabase/migrations/437a_pedido_borrador_modelo.sql`, `437b_pedido_borrador_ciclo.sql`, `437c_pedido_borrador_ver.sql`, `437d_pedido_borrador_reportes.sql`, matching `supabase/migrations/ROLLBACK-437a-pedido-borrador-modelo.sql` (b, c, d likewise), `supabase/staging/assertions/pedido-borrador-modelo.sql`. Depends: WU0. Serialization: staging queue Q01-Q04.

- [x] WU1.1 [437a] Tables, indexes, RLS, grants. RED: modelo.sql §A: second OPEN draft for one conversation -> unique violation; closed row without `cerrado_at`/`motivo_cierre` -> CHECK; `doubtful` datum with `parte_id` -> CHECK; `duplicado_confirmado` without `confirmacion_evento_id` -> CHECK; second current datum per (parte, campo) -> unique; same phone twice unconfirmed -> unique; repeated event key -> unique; anon/authenticated denied on all four tables, `service_role` DML (event table SELECT/INSERT only). GREEN: DDL from design + ROLLBACK-437a. Verify `DRY 437a`. Spec: OD One active draft; Provenance and append-only log; Idempotent edits. ~230
- [x] WU1.2 [437a] Mode flag and vocabulary. RED: default `off`; global `sombra`; canary conversation -> `activo` while global `sombra`; canary list tolerant of spaces; config change flips the outcome with no code change. GREEN: config keys `pedido_borrador_modo`, `pedido_borrador_canario`, `pedido_borrador_palabras_rol` (jsonb: recarga / promo / para recargar -> recarga; saldo -> saldo; tarjeta / telefono de la tarjeta / beneficiario -> card_contact) + `_cerebro_borrador_modo(uuid)`; EXECUTE only `service_role`. Verify `DRY 437a`. Spec: AS Deterministic ingestion; OP roles vocabulary. ~110
- [x] WU1.3 [437b] Deposit helper. RED: receipt-only -> `adjunto` true, `verificado` false; consumed MMG -> `verificado` with summed `monto_gyd` and `holder_op`; voided / discarded MMG excluded; forced verification counts until superseded (352); completed or cancelled ops and ops linked to another closed draft are ignored. GREEN: `_cerebro_borrador_tiene_deposito(uuid)` per design. Verify `DRY 437b`. Spec: OD Draft lifecycle; OM Materialization moment. ~120
- [x] WU1.4 [437b] Lazy open / expire. RED: idle 25 h without deposit -> closed `expired` and (with `p_crear`) a clean draft; idle 23 h stays; receipt-only deposit stays at 72 h; deposit attached with only incomplete parts stays at 72 h; closed draft -> new open one. GREEN: `_cerebro_borrador_abierto(uuid, boolean)`. Verify `DRY 437b`. Spec: OD Draft lifecycle. ~110
- [x] WU1.5 [437b] Closing trigger + old operations untouched. RED: two linked ops, first `completed` -> draft stays open; second `cancelled` -> closes `completed`; all `cancelled` -> `cancelled`; non-terminal status change -> no close; op NOT linked to the draft -> unchanged; already closed draft -> `cerrado_at` unchanged; fixture of a completed op from yesterday: `md5(row_to_json)` of op, its recipients and its audit count identical after open / edit / close of today's draft. GREEN: `trg_borrador_cerrar()` AFTER UPDATE OF status on `remittance_operations`. Verify `DRY 437b`, `APPLY 437b`, `REL 437b 'operation\|status\|cierre'` (pattern confirmed with `grep -l remittance_operations supabase/staging/assertions/*.sql`). Spec: OD Draft lifecycle; Old operations are not touched implicitly. ~150
- [x] WU1.6 [437c] Part completeness. RED: per service (436 per-service rules read live; recarga numbers = `cerebro_recarga_unidades`, saldo exactly 1); a `doubtful` datum never sits on a part: required field absent -> `faltan` "celular (en duda)"; any current doubtful datum whose `candidatos @>` the part -> `completa=false`, `faltan` "en duda: <campo>"; resolving the doubt supersedes it and completes the part. GREEN: `_cerebro_borrador_parte_completa(uuid)`. Verify `DRY 437c`. Spec: OD Format validation; OP Genuine ambiguity is doubtful. ~180
- [x] WU1.7 [437c] Renderer. RED: `cerebro_borrador_ver` returns the contract: `partes`, `sueltos`, `faltantes` (one line per loose pending number), `dudas`, `mensajes_cliente` (max 5, 80 chars), `pistas_correccion`, `tabla`, `resumen_cliente`; cards by last-4 only, phones in full, audio origin "(audio, confirma)"; read-only (row hashes unchanged); the surplus line case is deferred to WU2.5 (D-1). GREEN: `cerebro_borrador_ver(uuid, text)`. Verify `DRY 437c`, `APPLY 437c`. Spec: AS Draft rendered as a table; Customer-facing summary. ~220
- [x] WU1.8 [437d] Failure logger. RED: `cerebro_borrador_registrar_fallo(..., false)` writes one `failure` event only; `true` also calls `cerebro_registrar_derivacion` (live signature read first) and inserts a `notifications` row type `pedido_borrador_fallo` for owners/admins (same shape as `cup_alertar`); the type CHECK accepts it. GREEN: function + restated notifications type CHECK; ROLLBACK-437d restores the old CHECK. Verify `DRY 437d`. Spec: OD Data oddities mark the datum, only real technical failure goes to a human. ~150
- [x] WU1.9 [437d] Reports. RED: `cerebro_borrador_comparar(p_desde)` lists draft card->phone vs vigente recipients with disagreements; `cerebro_borrador_salud(p_desde)` counts `fallos_tecnicos`, rejections by reason, doubtful by `duda_motivo`, `signal_conflict`, `legacy_write_skipped`, `later_card_after_materialization`. GREEN: both functions. Verify `DRY 437d`, `APPLY 437d`, `REL 437d 'notif\|derivacion'`. Spec: design Migration / Rollout (monitor). ~110

## WU2 - 438 amounts (signals, never amounts)

Owns: `supabase/migrations/438_pedido_borrador_montos.sql`, `ROLLBACK-438-pedido-borrador-montos.sql`, `supabase/staging/assertions/pedido-borrador-montos.sql`. Depends: DDL (parallel with WU1); applies after 437d. Serialization: Q05.

- [x] WU2.1 `_cerebro_minimo_servicio(text, int)`. RED: parity with `cerebro_minimo_gyd` for cuban_card, clasica, tropical, zelle, efectivo_usd, mexico, recarga (promo vigente price, else proxima, else `minimo_gyd_recarga`), saldo (`cerebro_saldo_precio()`), combo 25000 x personas, visa 5000 x personas; changing `minimo_gyd_cup` 5000 -> 6000 changes the result with no code change; `cerebro_minimo_gyd` NOT redefined. GREEN: helper reading the same keys and fallbacks. Verify `DRY 438`. Spec: OD Amount interpretation uses service minimums as signals. ~110
- [x] WU2.2 `_cerebro_borrador_monto_gyd`. RED: CUP `ceil(v / crm_tasa_vigente('gyd'))` is the inverse of the forward `round(gyd*rate)`; USD clasica/tropical/mexico `v * tasa usd` inverse of `floor`; efectivo uses the 188 rate; zelle uses `cerebro_tasa_zelle(value)` tiers; missing rate -> `{monto_gyd: null, reason: 'rate_unavailable'}`. GREEN: function returning `{monto_gyd, tasa, tasa_at}`. Verify `DRY 438`. ~90
- [x] WU2.3 `_cerebro_borrador_lecturas_monto`. RED: "5000" -> GYD (CUP reading below minimum discarded); "2000" -> saldo; "5200" with promo 5200 -> recarga AND doubtful if another reading survives; same currency, several services, part without service -> amount applied, service missing; "15" -> x1000 reading; nothing left -> `below_service_minimum`; invalid pairs skipped (CUP only cuban_card; recarga/saldo/combo/visa only GYD). GREEN: `{validas, descartadas}`. Verify `DRY 438`. Spec: OD Amount interpretation; Combo and visa tracked as service and amount. ~140
- [x] WU2.4 `_cerebro_borrador_verificar_suma`. RED: sum > verified deposit -> `excede`, op later rejected `sum_exceeds_deposit`; sum < deposit -> `sobrante_gyd`; no deposit -> no check. GREEN: `{suma_gyd, deposito_gyd, sobrante_gyd, excede}`. Verify `DRY 438`. Spec: OD Sum of parts against total and deposit. ~70
- [x] WU2.5 Render surplus (D-1). RED: `cerebro_borrador_ver` lists "sobrante N GYD: destino pendiente" in `faltantes` and `total.sobrante_gyd` when sum < deposit. GREEN: wiring verified; fix 437c in a follow-up commit if the call is missing. Verify `DRY 438`, `APPLY 438`, `REL 438 'tasa\|minimo\|zelle\|efectivo'`. ~30

## WU3 - 439a-d provenance, roles, D1 pairing, ingest (hardest logic)

Owns: `supabase/migrations/439a_pedido_borrador_proveniencia.sql`, `439b_pedido_borrador_roles.sql`, `439c_pedido_borrador_pareo.sql`, `439d_pedido_borrador_ingesta.sql`, matching `ROLLBACK-439a..d-*.sql`, `supabase/staging/assertions/pedido-borrador-pareo.sql`. Depends: DDL, 438 signatures. Serialization: Q06-Q09.

- [x] WU3.1 [439a] Provenance + formats. RED: datum absent from customer events -> `not_customer_written`; older than 24 h -> `datum_too_old`; vision value accepted with the image event id; audio item accepted from ingestion only, `origen='audio'`, later customer text with the same value upgrades to `confirmed`; card not 16 digits -> `bad_card_format`; phone not `5xxxxxxx`/`63xxxxxx` after stripping 53/0053 -> `bad_phone_format`; Zelle not US phone/e-mail -> `bad_zelle_format`; amount must match a customer number (raw or x1000) or a quote in `tool_execution_log`. GREEN: `_cerebro_borrador_dato_del_cliente` + format guards. Verify `DRY 439a`. Spec: OD Customer-written datum within 24 hours; Format validation. ~260
- [x] WU3.2 [439b] Number roles (a)(b)(c)(e). RED: promo recarga + card mix; open recarga part waiting wins (OLDEST part); recarga + saldo both waiting -> doubtful naming both; saldo amount + number; number alone creates nothing; word "recarga" next to a saldo-multiple amount -> doubtful, nothing attaches, `signal_conflict` event; words naming two roles -> doubtful; amount matching recarga AND saldo -> doubtful; role without a part lacking its number and no card candidate -> held pending; with a card candidate -> doubtful; vocabulary read from config. GREEN: `_cerebro_borrador_rol_numero`. Verify `DRY 439b`. Spec: OP A loose number has no owner until a role is assigned. ~380
- [x] WU3.3 [439c] D1 pairing, burst invariance. RED: card + phone in one message while an OLDER card lacks a phone -> phone to the older card (`earlier_oldest`), same-message card stays without phone; card + phone same message, no older card -> `same_message`; two cards from one vision reading + phone -> doubtful; phone before ONE later card -> attaches `later_single`; before TWO later cards -> doubtful, identical final draft for one burst and for split bursts; provisional attachment kept after materialization + `later_card_after_materialization` event; same phone on second card unconfirmed -> `duplicate_phone_unconfirmed`; `confirmed` datum and admin/agent recipients never overwritten (`protected_recipient`). GREEN: pairing + later-card re-evaluation (key `rev:<dato>:<card>`). Verify `DRY 439c`. Spec: OP Pairing is by message order; Oldest card lacking a phone wins; A phone with no earlier card waits; Pairing never overwrites confirmed data. ~380
- [x] WU3.4 [439d] `cerebro_borrador_ingerir`. RED: replays of c4606f95 (phone before photo B -> card A) and 4afda26a (pending phone -> older card), synthetic; `correccion` hint held pending, not paired, listed in `pistas_correccion`; unknown `tipo` -> `unknown_item` ignored; idempotent replay -> `duplicate_edit`; rejected items surfaced in the render; sombra writes draft rows and events ONLY (row hashes of operations, recipients, recarga/saldo numbers unchanged); lock re-entrancy (nested call does not self-block). GREEN: orchestration (lock, sort by `(ts, evento_id, orden)`, validate, log, amounts, roles, D1, re-evaluate, render); writer call guarded by `activo` + verified deposit (D-3, asserted in WU5.8). Verify `DRY 439d`, `APPLY 439d`, `REL 439d 'beneficiario-parcial\|silent-capture'`. Spec: AS Deterministic ingestion; Replay safety of the surface and of pairing. ~360

## WU4 - 440a-b edits and tool wrapper

Owns: `supabase/migrations/440a_pedido_borrador_edicion_partes.sql`, `440b_pedido_borrador_edicion_datos.sql`, matching `ROLLBACK-440a..b-*.sql`, `supabase/staging/assertions/pedido-borrador-edicion.sql`. Depends: DDL, 438/439 signatures. Serialization: Q10-Q11.

- [x] WU4.1 [440a] `cerebro_borrador_editar` core + `ref` resolution. RED: `ref` forms ultimos4 / posicion / ultima / celular / servicio; no match -> `no_card_with_last4`; several -> `ambiguous_part`; a ref matching only an old operation never resolves to it; one version bump per call; each op in its own subtransaction; `duplicate_edit` on key `ed:<exec>:<md5>`. GREEN: skeleton + resolver. Verify `DRY 440a`. Spec: OD Single validated edit entry point; Idempotent edits; AS last mentioned part. ~150
- [x] WU4.2 [440a] Part / amount ops. RED: `agregar_parte`, `fijar_monto` (readings restricted to the part service; `below_service_minimum`; `sum_exceeds_deposit`; `amount_not_stated`), `fijar_total` ("voy a mandar 15" shape), `cambiar_servicio` re-checks the minimum; `quitar_parte` F1: unmaterialized -> `removed` + surplus line, materialized and holding the deposit -> `part_holds_deposit`, materialized not holding -> `use_modificar_operacion` (op untouched); `operation_completed` for `transferring` / `completed` / `incident`. GREEN. Verify `DRY 440a`, `APPLY 440a`. Spec: OD Sum of parts; Amount change edits the draft total; Removing a part leaves surplus. ~250
- [x] WU4.3 [440b] Datum ops. RED: `fijar_dato` supersedes with provenance; `mover_dato` by last-4 -> `confirmed`; `confirmar_dato` resolves a doubtful card or role and the part becomes complete; admin lock -> `protected_recipient`. GREEN. Verify `DRY 440b`. Spec: OP Correction by card last-4; OD Customer-written datum. ~200
- [x] WU4.4 [440b] Duplicate phone confirmation + cancel + text wrapper. RED: `confirmar_celular_duplicado` without `mensaje_id`, with a bot message id, with a message older than the question -> `not_customer_written`; valid cited customer message -> `confirmed`; `cancelar_pedido` closes `cancelled` when nothing materialized else `use_modificar_operacion`; `cerebro_borrador_editar_texto` with bad JSON returns instruction text (no raise, `bad_edit`). GREEN. Verify `DRY 440b`, `APPLY 440b`, `REL 440b 'beneficiario\|reparto'`. Spec: OD Duplicate phone guard with customer confirmation; AS Single agent edit tool. ~200

## WU5 - 441a-c single writer reads the draft

Owns: `supabase/migrations/441a_pedido_borrador_destinatarios.sql`, `441b_pedido_borrador_escribir_envio.sql`, `441c_pedido_borrador_registrar_envio.sql`, matching `ROLLBACK-441a..c-*.sql`, `supabase/staging/assertions/pedido-borrador-materializar.sql`. Depends: DDL; live `cerebro_registrar_envio` (436) read with `pg_get_functiondef`. Serialization: Q12-Q14; `REL` runs sequentially.

- [x] WU5.1 [441a] `_cerebro_borrador_partes_materializables`. RED: returns only active, complete, non-doubtful parts with `monto_gyd >= _cerebro_minimo_servicio`, service not combo/visa, operation not locked; doubtful candidate parts excluded; part with no card datum never a card service; loose number never yields a part. GREEN: function in the 436 `partes` shape plus `parte_id`. Verify `DRY 441a`. Spec: OM Never materialize a part below its service minimum or from a bare number. ~170
- [x] WU5.2 [441a] `_cerebro_escribir_destinatarios` N-ary. RED: 5 cards -> 5 recipients in ONE generation (`position` 1..5, `source='order_draft'`); unchanged fingerprint -> `unchanged`, no write; change -> new `block_index`, older `reemplazado`, latest Zelle kept; `admin_locked_fields ? 'beneficiaries'` -> `protected_recipient`; `_cerebro_servicio_verificar` gate respected; readers that assume positions 1..3 (359, 358, 366, 284, panel read model) tested with 4 and 5 cards, truncating ones fixed here or listed (design open question 1). GREEN. Verify `DRY 441a`, `APPLY 441a`. Spec: OM N recipients without a cap; Idempotency. ~210
- [x] WU5.3 [441b] `_cerebro_escribir_envio` extraction. RED: parity: with mode `off` and a plan, results and written rows identical to the live 436 `cerebro_registrar_envio` (same fixtures run against the pre-migration body captured first); writer marker `cerebro.escritor_borrador` set on entry and cleared on exit, not leaking to another conversation in the same transaction (D-2). GREEN: 436 body moved to `_cerebro_escribir_envio(conv, partes, actor, exec)` verbatim plus marker; public function still takes the plan. Verify `DRY 441b`. Spec: OM One writer reads the draft. ~250 (measure the restated body first; if > 350 lines of body, split the marker + stamping into 441c)
- [x] WU5.4 [441b] Card N-ary, recarga / saldo hooks, stamping. RED: recarga part numbers go through `crm_registrar_numeros_recarga(conv, numbers, true, actor)`; saldo number through `cerebro_registrar_numero_saldo`; 413 post-write checks stay; stamps `operacion_id`, `beneficiario_block`, `huella`; atomic failure (a failing part leaves no partial write); a phone of a card recipient is never a recarga number (436 check 2). GREEN. Verify `DRY 441b`, `APPLY 441b`. Spec: OM Atomic and auditable writes. ~150
- [x] WU5.5 [441c] Public `cerebro_registrar_envio`. RED: mode `activo` builds parts from the draft, a non-null plan is ignored (`plan_ignorado: true`); results `unchanged` / `waiting_deposit` (receipt-only deposit) / `written`; loose number + deposit -> nothing written; combo part not materialized (416 refusal stays); part below minimum not materialized; second call `unchanged`; `off` identical to 436. GREEN. Verify `DRY 441c`. Spec: OM One writer reads the draft; Materialization moment; Idempotency. ~200
- [x] WU5.6 [441c] Ingest wiring (D-3). RED: `activo` + verified deposit + complete part -> `cerebro_borrador_ingerir` materializes in the same call; `sombra` -> never calls the writer; audit key idempotent. GREEN: wiring asserted. Verify `DRY 441c`. ~60
- [x] WU5.7 [441c] Old operation untouched. RED: `md5` row hashes of yesterday's completed op, recipients and audit unchanged after materializing today's draft. GREEN. Verify `DRY 441c`. Spec: OD Old operations are not touched implicitly. ~40
- [x] WU5.8 [441c] Staging close. Verify `APPLY 441c`, `REL 441c 'registrar-envio\|reparto\|writer-gates\|silent-capture\|beneficiario-parcial\|saldo\|recarga' --ya-aplicada ROLLBACK-441c`: no new DIFF against `$TMPDIR/baseline-related.txt`. ~0

## WU6 - 442 panel hook

Owns: `supabase/migrations/442_pedido_borrador_panel.sql`, `ROLLBACK-442-pedido-borrador-panel.sql`, `supabase/staging/assertions/pedido-borrador-panel.sql`. Depends: WU5 signature; live 191 / 192 bodies read first. Serialization: Q15. Split to 442a (lock-first restatement) / 442b (hook) only if the measured diff passes 400.

- [x] WU6.1 Measure the live `crm_verificar_deposito` and `crm_forzar_verificacion` bodies (`pg_get_functiondef`, line counts) and write the ROLLBACK from them before editing. RED: ROLLBACK restores both md5 exactly (the staging script's md5 step). ~40
- [x] WU6.2 Lock-first restatement. RED: assertion proves the advisory lock `cerebro_servicio:<conv>` is taken before the first row lock (two sessions with `pg_sleep`: panel verify vs bot writer on the same conversation, no deadlock). GREEN: ONE added first statement in each body; signature, owner, grants, `is_account_member` unchanged. ~80 (+ restated bodies)
- [x] WU6.3 Hook `trg_borrador_deposito_verificado` + `_cerebro_borrador_tras_verificacion`. RED: panel verification of a complete part materializes with NO customer message; same while the bot is SILENT (human pause active); a later bot call reports `unchanged`; writer exception is logged as `fallo` event + notification and does NOT roll back the verification; mode `off` / `sombra` -> zero writes; late MMG re-cross (`automation_late_deposit_verification`) with a busy lock logs `pending_materialization`; confirm whether 168 holds row locks first (design open question 3). GREEN. Verify `DRY 442`, `APPLY 442`, `REL 442 'verificar\|forzar\|deposit'`. Spec: OM Deposit verified from the panel triggers materialization. ~200

## WU7 - Snapshot extractor

Owns: `pruebas/snapshot/items-borrador.jscode`, `pruebas/snapshot/items-borrador.test.ts`, `pruebas/snapshot/correr.ts`. Depends: item contract only. Serialization: none. PR: P02.

- [x] WU7.1 Read today's `Snapshot final` normalization from the newest `respaldo` of staging (read-only; never print workflow JSON to logs) into a parity table. RED: parity tests fail (extractor absent): 16-digit card; 8 digits starting 5 or 63 after stripping 53/0053; US phone / e-mail for Zelle. GREEN: pure `itemsBorrador(eventos, lecturas, transcripciones)`. Verify `npx vitest run pruebas/snapshot`. Spec: AS Snapshot emits all extracted items. ~110
- [x] WU7.2 Ordering and per-message extraction. RED: text phone, photo of card ...0001, photo of card ...0002 -> three items in message order with ids and kinds; two phones in one message -> two items in text order. GREEN. ~80
- [x] WU7.3 Vision and audio. RED: vision items carry the image event id; audio transcript items carry `origen='audio'`; missing wamid tolerated. GREEN. ~50
- [x] WU7.4 Signals. RED: `monto` with thousands separators and optional currency word (`cup`, `pesos`, `usd`, `dolares`, `gyd`); `palabra` only from the configured vocabulary; `correccion` hint ("la que termina en 0002" + datum) with `ref_ultimos4`; Cuban mobiles never classified as recarga numbers. GREEN. Verify `npx vitest run pruebas/snapshot`. ~100

## WU8 - `publicar-bloque`

Owns: `infra/n8n/cerebro_n8n.py`, `infra/n8n/tests/test_cerebro_n8n.py`. Depends: none. PR: P01. Model on the existing `publicar-decisor`.

- [x] WU8.1 RED tests: replaces only text between `// <pedido-borrador:items>` markers; refuses when a marker is missing or duplicated; refuses when `--esperado` does not match a fresh live md5; idempotent when unchanged; never executes a workflow; requires an existing `respaldo` path argument. GREEN: subcommand `publicar-bloque <env> --nodo --marcador --archivo --esperado`. Verify `python3 -m unittest discover -s infra/n8n/tests`. ~200

## WU9 - Decisor block (single writer at a time)

Owns: `pruebas/decisor/decisor.jscode`, `pruebas/decisor/correr.ts`, `pruebas/decisor/decisor-borrador.test.ts`; production port `pruebas/decisor/produccion/decisor.jscode`, `pruebas/decisor/produccion/correr.ts`, `pruebas/decisor/produccion/decisor-produccion.test.ts`. Depends: render contract. Serialization: another session (bot-brevedad) edits the same Decisor; publishes serialized with `flock $HOME/.cache/wacrm-decisor.lock`.

- [x] WU9.1 Coordination: read `odd/tasks/bot-brevedad.md` (read-only) and `git log origin/master -3 -- pruebas/decisor/decisor.jscode`; agree the order of the md5 pin; rebase on `origin/master` immediately before commit. ~0
- [x] WU9.2 RED: `decisor-borrador.test.ts`: `'Pedido borrador'` stub absent -> `{}` -> output byte-equal to today for `off` and `sombra`; `activo` -> `borrador.tabla` plus the instruction note naming pending items (FALTANTES, DUDAS, sobrante, numeros sin dueno, audio confirmation, `editar_pedido`, cited `mensajes_cliente`, `pistas_correccion`) and `if (!borrador) { ... }` skips the beneficiary / reparto / registrar_envio note chain. GREEN: isolated block + `correr.ts` stub + md5 pin. Verify `npx vitest run pruebas/decisor`. Spec: AS Draft rendered as a table (no prose notes for draft-handled conversations). ~170
- [ ] WU9.3 Production port (executed in the production-gate window, PR P23): same block in `pruebas/decisor/produccion/decisor.jscode`, pin and test updated; the vendored production copy differs from staging, never copy blindly. RED: production vitest parity for `off`. Verify `npx vitest run pruebas/decisor`. ~120

## WU10 - Eval cases (local, never pushed)

Owns (outside repo): `~/cerebro-fase1/pruebas/evals` dated case file (new file only, never overwrite gold). Depends: render and edit texts. Serialization: runs need the owner's go-ahead.

- [x] WU10.1 Build fresh `[CONTEXTO]` from the real render output (old gold freezes pre-draft Decisor notes): 9 cases: disorder, phone before two cards, promo number + card, last-4 correction, amount "15", "5000" unit, remove part (surplus question), duplicate phone with cited id, audio number confirmation. RED: harness unittests for the new case schema fail first (`python3 -m unittest discover -s tests` in H). ~0 repo
- [ ] WU10.2 RED baseline: `python3 -u evaluar.py --solo <ID> --reps 5` on the CURRENT prompt: expect < 4/5 on behaviors the draft prompt introduces. Forecast ~0.15M tokens and ~2 min per case (~1.4M, ~20 min for 9); owner go-ahead first. Check a stable red against the expected draft state before blaming the model (mocks freeze August).
- [ ] WU10.3 GREEN: same cases with `--prompt <candidate>` >= 4/5 each; then full battery with Fisher per case vs baseline (`agregar_informes.py --a --b`), forecast ~16M tokens / ~2.6 h, owner go-ahead; no significant per-case regression.

## WU11 - n8n staging integration (single writer, staging first)

Depends: WU1-WU9 and WU14 applied on staging; WU7 and WU8 merged or local. Serialization: one n8n write at a time; `respaldo` before every write; never execute the workflow. PR: P24 (docs).

- [x] WU11.1 `python3 infra/n8n/cerebro_n8n.py estado staging` then `respaldo staging`; record versionId, backup path, Decisor md5.
- [x] WU11.2 RED: GET shows no `borrador_items` and `Merge beneficiario` without `alwaysOutputData`. GREEN: `publicar-bloque staging` for `Snapshot final` with `--esperado` from the fresh `estado`; set `alwaysOutputData: true` on `Merge beneficiario`.
- [x] WU11.3 `Pedido borrador` Postgres node cloned from the SAME environment node (credential), `SELECT cerebro_borrador_ingerir($1::uuid, $2::jsonb, $3) AS borrador;`, `alwaysOutputData`, `onError: continueErrorOutput`, wired from `Comprobante nuevo?` (false) and `Cruzar deposito con MMG` into `Merge beneficiario`; error branch `Fallo pedido borrador` + `Registrar fallo borrador` (sombra/off -> continue; activo -> stop agent route). RED: before wiring `estado` shows the nodes absent. Spec: AS Deterministic ingestion before the agent.
- [x] WU11.4 `editar_pedido` postgresTool cloned from `registrar_envio` (`SELECT cerebro_borrador_editar_texto($1::uuid, $2::text, $3) AS resultado;`); `registrar_envio` toolDescription only. RED: prompt section added before the tool is connected makes `verificar-prompt staging` not print OK (dead tool name loops the agent); GREEN after connecting.
- [x] WU11.5 `publicar-decisor staging --esperado <live md5>` (Decisor from WU9, under the Decisor lock). Verify versionId == activeVersionId.
- [x] WU11.6 Prompt candidate section "PEDIDO EN BORRADOR" naming only `editar_pedido`, `registrar_envio`, `derivar_humano` (candidate file in H, not deployed). `verificar-prompt staging` prints OK. Deploy only after WU10.3 is green and the owner agrees.
- [ ] WU11.7 Staging E2E with `wacrm-probar-staging` (test number wiped first): SQL-driven chaotic order; panel shows N recipients from a PRUEBA draft; panel verification while the bot is silent materializes; legacy `Merge beneficiario` writes nothing on an `activo` conversation. Cleanup after.
- [x] WU11.8 Docs: update `.claude/skills/wacrm-cerebro-n8n/references/cerebro.md` with the new nodes, the tool and the error branch. ~60

## WU12 - F2 444 silent materialization

Owns: `supabase/migrations/444_pedido_borrador_silencio.sql`, `ROLLBACK-444-pedido-borrador-silencio.sql`, `supabase/staging/assertions/pedido-borrador-silencio.sql`. Depends: WU5, WU6, WU14. Serialization: Q16 AFTER the replay gate run (see plan).

- [x] WU12.1 RED: with a human pause active and `activo`, a burst carrying data + verified deposit materializes complete parts through the single writer; data captured while silent never overwrites admin/agent recipients; mode `off`/`sombra` unchanged; the rollback is `ROLLBACK-444`, no flag. GREEN: ingestion path enables materialization while silent. Verify `DRY 444`, `APPLY 444`, `REL 444 'silent-capture\|writer-gates'`. Spec: OM Materialization while a human attends; AS Silent capture while a human attends. ~200

## WU13 - F3 445a-b mixed + stale-quote

Owns: `supabase/migrations/445a_pedido_borrador_mixto.sql`, `445b_pedido_borrador_mixto_quitar.sql`, matching rollbacks, `supabase/staging/assertions/pedido-borrador-mixto.sql`, `pruebas/decisor/decisor.jscode`, `pruebas/decisor/correr.ts`, `pruebas/decisor/decisor-borrador.test.ts`. Depends: WU5, WU9. Serialization: staging DB; Decisor lock and md5 pin.

- [x] WU13.1 [445a] RED: parts of different services in one draft materialize as one mixed send (`mixed_group_id`); draft projects into `cerebro_servicio_resuelto.partes` and `cerebro_reparto_planeado`; combo/visa recipients join the single writer; amount precedence = newer of draft provenance and latest quote; a part whose service differs from the resolved one is no longer refused (design open question 2). GREEN. Verify `DRY 445a`. Spec: OM Mixed services as one mixed send; OD Mixed services in one draft. ~400
- [x] WU13.2 [445b] RED: part removal after materialization cancels the op through the existing cancel path when it does not hold the deposit and is editable, amount becomes surplus; `transferring`/`completed`/`incident` keep `operation_completed`; holder keeps `part_holds_deposit`; edits propagate to non-paid ops; after completion only via `modificar_operacion`. GREEN. Verify `DRY 445b`, `APPLY 445b`, `REL 445b 'cancel\|modificar'`. Spec: OD Removing a part leaves surplus; Changes after the deposit; OM Draft changes propagate. ~300
- [ ] WU13.3 Decisor stale-quote reads the draft total. RED: "voy a mandar 15" edits the draft total and no stale-quote alarm fires; baseline 2 of 7 false alarms. GREEN. Verify `npx vitest run pruebas/decisor`, re-pin md5, `publicar-decisor staging` under the lock. Spec: AS Draft total feeds the stale-quote check. ~100

## WU14 - 443a-b single-writer guard

Owns: `supabase/migrations/443a_pedido_borrador_escritor_unico.sql`, `443b_pedido_borrador_escritor_unico_resto.sql`, matching `ROLLBACK-443a..b-*.sql`, `supabase/staging/assertions/pedido-borrador-escritor-unico.sql`. Depends: WU5 (441b marker, D-2); live bodies of the seven writers read first. Serialization: Q17-Q18 (applies after 442).

- [x] WU14.1 Measure the seven live bodies (`cerebro_guardar_beneficiario_auto`, `cerebro_guardar_beneficiario`, `cerebro_guardar_beneficiario_mexico`, `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_zelle_auto`, `cerebro_capturar_en_silencio`); write ROLLBACK-443a/b from them first; assign three to 443a and four to 443b by size (<= 400 lines each, else report). ~0
- [x] WU14.2 [443a] RED: `_cerebro_borrador_legacy_omitir` true only for `activo` and no marker for that conversation; `trg_parcial_borrador_guard` skips the upsert silently on `activo` (row count and hash of `cerebro_beneficiario_parcial` unchanged; same SQL as the `Merge beneficiario` node, copied verbatim) and writes on `sombra`; the marker does not leak. GREEN: helper + trigger. Verify `DRY 443a`. Spec: AS Retired single-slot path. ~150
- [x] WU14.3 [443a/b] RED: each of the seven writers on an `activo` conversation returns `legacy_skipped_order_draft`, logs `legacy_write_skipped` (`leg:<function>:<exec>`), and operations / recipients / parcial hashes are unchanged (the assertion FAILS if any writes); on `sombra`/`off` each writes as before; the draft writer still writes through them (marker); `admin_locked_fields` respected. GREEN: ONE first statement per body, same signature, owner, grants. Verify `DRY 443a`, `DRY 443b`, `APPLY` both, `REL 443x 'beneficiario\|reparto\|zelle\|silent-capture\|writer-gates'`. ~350 each slice including restated bodies
- [x] WU14.4 Shadow observes only. RED: `sombra` conversation with card + phone + verified deposit: draft rows and events only; hashes of `remittance_operations`, recipient tables and recarga / saldo numbers unchanged. GREEN. ~60

## WU15 - Historical replay harness and activation gate

Owns: `pruebas/replay/exportar.ts`, `pruebas/replay/reproducir.ts`, `pruebas/replay/comparar.ts`, `pruebas/replay/comparar.test.ts`. Reads (read-only): `/home/onlinefreedom/wacrm-replay/pedido-borrador/sample.tsv`, `/home/onlinefreedom/wacrm-replay/pedido-borrador/candidates.sql`. Output (local, gitignored): `/home/onlinefreedom/wacrm-replay/pedido-borrador/casos/`. Depends: WU7 extractor (imported, not copied); WU1-WU6 and WU14 applied on staging for the run. Production access read-only and needs the owner's go-ahead.

- [x] WU15.1 Pseudonymiser + comparator. RED: `comparar.test.ts`: deterministic map per conversation; cards -> `920000000000NNNN`, phones -> `599000NN`, Zelle -> `clienteN@example.com`, names -> `Nombre N`; no input card/phone/e-mail/name survives in any output file; classifier RIGHT (exact) / WRONG (any mismatch, wrong owner, wrong service) / ASKS (a `doubtful` item whose candidates include the expected answer and nothing written for it). GREEN. Verify `npx vitest run pruebas/replay`. ~250
- [x] WU15.2 `exportar.ts` (production read-only): per sampled conversation the ordered customer events, vision readings, audio transcripts and the FINAL human-corrected recipients, run through `itemsBorrador` in memory, pseudonymised; timestamps as offsets; ids as synthetic UUIDs plus a local key file mapping to 8-char prefixes (never committed). RED: leak test over the output directory. ~150
- [x] WU15.3 `reproducir.ts` (staging only): per case a `PRUEBA replay` contact and conversation added to `pedido_borrador_canario`; synthetic `session_events`; `cerebro_borrador_ingerir` once per original burst; scripted `cerebro_borrador_editar` for corrections the customer made (owner reviews the scripts); verified-deposit fixture at its original position; classification report; cleanup of every replay row. RED: dry run against an empty case set fails the report schema check. ~250
- [ ] WU15.4 Owner review of the two weak rows (see Activation Gate) and of every scripted edit; settle each row as keep / replace from `candidates.sql` / synthetic equivalent; record the decision. ~0
- [ ] WU15.5 Early-signal run right after Q14 (441c applied): mixed rows R15 / R16 and synthetic combo / visa, to surface the F1 resolver-mismatch refusal (design open question 2) before the full gate. ~0
- [ ] WU15.6 Full gate run (staging, one at a time, after WU11 is green and before 444/445 are applied): any fix re-runs the WHOLE sample. Evidence: report path, per-case class, `failure` event count = 0.

## WU16 - Retirement (deferred; after the agreed production window and owner go-ahead)

- [ ] WU16.1 Remove `Merge beneficiario`, `Beneficiario completo?`, `Zelle completo?`, `gestionar_beneficiario`, `registrar_reparto_multiple` (and, after F2, `Captura en silencio`) from n8n; backup first. Spec: AS Retired single-slot path.
- [ ] WU16.2 Migration 446+ dropping `cerebro_beneficiario_parcial` (export first) with a ROLLBACK that recreates it empty; follow-up: `cerebro_minimo_gyd` delegates to `_cerebro_minimo_servicio`. P29.
- [ ] WU16.3 Remove the single-value `tarjeta`/`celular` outputs of `Snapshot final` and the Decisor per-burst pairing heuristics.

## PARALLEL EXECUTION PLAN

Serialization points: (S1) single staging DB: ALL staging commands go through `Q` (`flock`), so writers author and run `BUNDLE-DRY` in parallel while applies are queued; (S2) staging applies in migration order only; (S3) Decisor file + md5 pin: WU9 then WU13.3, interleaved with the bot-brevedad session, one writer at a time, publish under `$HOME/.cache/wacrm-decisor.lock`; (S4) one n8n writer (WU11 only), staging first, `respaldo` before every write; (S5) migration numbers 437-446 fixed (WU0.3 reservation); (S6) every production step needs its own owner go-ahead.

| Wave | Who (separate worktrees) | Starts when | Gate to leave the wave |
|---|---|---|---|
| 0 | Orchestrator: WU0.1-WU0.6 | now | worktrees and baseline ready |
| 1 | Writers in parallel: WU1, WU2, WU3, WU4, WU5, WU7, WU8, WU15.1-15.3 (code only), WU10.1 | after WU0 | each SQL slice GREEN by `BUNDLE-DRY`; each JS/Python unit GREEN locally |
| 1b | WU6, WU14, WU9 (start when WU5 has pushed the `_cerebro_escribir_envio` shape; the contract is already frozen) | ~1 h into wave 1 | same |
| Q | Staging queue, orchestrator-owned, strictly in order: Q01 437a, Q02 437b, Q03 437c, Q04 437d, Q05 438, Q06 439a, Q07 439b, Q08 439c, Q09 439d, Q10 440a, Q11 440b, Q12 441a, Q13 441b, Q14 441c, Q15 442, Q16 443a, Q17 443b. Each slot = `APPLY` + `REL`; a failed slot blocks the queue and returns to its writer | as each slice is GREEN and committed | all 17 applied, no new DIFF |
| 2 | WU11 (n8n staging, single writer) then WU15.4-15.6 (replay; its own queue slots) and WU10.2-10.3 (owner go-ahead for tokens) | after Q17 | E2E OK, `verificar-prompt staging` OK, replay gate met, evals green |
| 3 | Production gates (below) | after wave 2 and owner go-ahead | per gate |
| F | WU12 and WU13 authored in wave 1b/2; staging applies Q18 444, Q19 445a, Q20 445b only AFTER the replay gate run (or re-run the whole sample) | after WU15.6 | F2/F3 cycle repeats the gates for 444/445 |

Not parallelizable: WU3 roles and D1 depend on each other's semantics (same writer owns 439a-d); WU5 441a-c by one writer; the assertion file of a WU is appended by its single writer.

## PR SLICING (stacked-to-main, ~400 authored lines each)

Branch naming `feat/pedido-borrador-pNN-<slug>`. SQL chain PRs P03-P19 merge in this exact order; each is inert while mode is `off` (default). Branches touch disjoint files, so each is cut from `master`; after a parent merges, rebase the child so GitHub shows only its slice (Chain Context section and a dependency diagram with the current PR marked in every body). Independent roots (P01, P02, P20-P24) can merge any time after review.

| PR | Content | Est lines | Merge after |
|---|---|---|---|
| P00 | SDD artifacts (docs only; `size:exception` or keep local) | ~1,800 | none |
| P01 | WU8 `publicar-bloque` | ~200 | none |
| P02 | WU7 Snapshot extractor | ~320 | none |
| P03 | WU1 437a model DDL + mode | ~330 | none |
| P04 | WU1 437b deposit, expiry, closing trigger | ~380 | P03 |
| P05 | WU1 437c completeness + renderer | ~400 | P04 |
| P06 | WU1 437d failure logger + reports | ~260 | P05 |
| P07 | WU2 438 amounts | ~380 | P06 |
| P08 | WU3 439a provenance + formats | ~260 | P07 |
| P09 | WU3 439b roles | ~380 | P08 |
| P10 | WU3 439c D1 + later-card | ~380 | P09 |
| P11 | WU3 439d ingest | ~360 | P10 |
| P12 | WU4 440a part / amount edits | ~400 | P11 |
| P13 | WU4 440b datum edits + wrapper | ~400 | P12 |
| P14 | WU5 441a materializable parts + N-ary recipients | ~380 | P13 |
| P15 | WU5 441b `_cerebro_escribir_envio` extraction (measure; 436 body restated) | ~400 | P14 |
| P16 | WU5 441c public writer + wiring | ~330 | P15 |
| P17 | WU6 442 panel hook (contingent 442a/442b split if measured over 400) | ~300-450 | P16 |
| P18 | WU14 443a helper + trigger + three writers | ~350 | P17 |
| P19 | WU14 443b four writers | ~300 | P18 |
| P20 | WU9 Decisor block + tests + pin | ~250 | none (coordinate with bot-brevedad) |
| P21 | WU15 pseudonymiser + comparator + exportar | ~300 | none |
| P22 | WU15 reproducir | ~250 | P21 |
| P23 | WU9.3 production Decisor port | ~120 | at the production gate |
| P24 | WU11.8 skill reference docs | ~60 | after WU11 |
| P25 | WU12 444 | ~250 | P19 |
| P26 | WU13 445a | ~400 | P25 |
| P27 | WU13 445b | ~300 | P26 |
| P28 | WU13.3 Decisor stale-quote | ~100 | P20 |
| P29 | WU16 retirement (deferred) | n/a | window + owner |

Rule: a measured slice over 400 gets ONE honest re-split by function group; if none is cohesive, report the count with a `size:exception` recommendation. Never trim comments, tests or blank lines to fit.

## PRODUCTION GATES (owner go-ahead for EACH step; approvals do not carry over)

- [ ] G0 Staging complete: Q01-Q17 `ALL PASS`, `REL` no new DIFF vs baseline; `npx vitest run pruebas/decisor pruebas/snapshot pruebas/replay`; `python3 -m unittest discover -s infra/n8n/tests`; `verificar-prompt staging` OK; staging E2E and browser check incl. panel verification while silent.
- [ ] G1 Activation gate met on staging and the owner reviewed the replay report (section below).
- [ ] G2 Evals: 9 new cases >= 4/5 (owner go-ahead for ~1.4M tokens); full battery with per-case Fisher vs baseline, no significant regression (owner go-ahead for ~16M tokens / ~2.6 h). Prompt deploys only with the battery green.
- [ ] G3 Production DB: `infra/db/produccion-migracion.sh previa 437a 437b 437c 437d 438 439a 439b 439c 439d 440a 440b 441a 441b 441c 442 443a 443b` (every pending file, in order) -> `VEREDICTO: SEGURO` or each difference explained; owner go-ahead; `aplicar`; `verificar` prints `VERIFICADO: n/n`. Production mode stays `off`.
- [ ] G4 Production n8n: `estado produccion`, `respaldo produccion`; clone nodes from production's own nodes (its `Contexto conversacion` differs); port Decisor to `pruebas/decisor/produccion/` (WU9.3, separate pin) and `publicar-decisor produccion --esperado`; `verificar-prompt produccion` OK; versionId == activeVersionId; owner go-ahead before the write.
- [ ] G5 Mode `sombra` (one audited `UPDATE` of `pedido_borrador_modo`, owner go-ahead): zero behaviour change; monitor `cerebro_borrador_salud(p_desde)` with `fallos_tecnicos = 0` (cross-check n8n executions where `Pedido borrador` errored); `cerebro_borrador_comparar` reviewed with the owner (informational).
- [ ] G6 Canary: owner's production test conversation first (prod test number wiped and receipt freed per the production-test rules), then the conversations the owner names; prompt section deployed (battery green); test pass; `fallos_tecnicos = 0` since G5. Rollback: remove from the canary list (legacy writers resume instantly).
- [ ] G7 `activo` for all (owner go-ahead); rollback = mode `sombra`.
- [ ] G8 F2 (444) and F3 (445a/b, Decisor) repeat G0-G7 on their own cycle; staging applies only after the replay gate run.
- [ ] G9 Retirement (WU16) only after the agreed window; export before drop.

## ACTIVATION GATE (owner decision: stratified historical replay, replaces the timed shadow window)

Sample: `/home/onlinefreedom/wacrm-replay/pedido-borrador/sample.tsv`, 16 data rows (R1-R16 in file order), ids only. R3 = c4606f95 and R4 = 4afda26a (always included).

| Rows | Type | Historical result |
|---|---|---|
| R1, R2 | cuban_card | R1 WRONG (nothing captured), R2 RIGHT |
| R3, R4, R5, R6 | cuban_card_multi | R3 WRONG, R4 WRONG, R5 WRONG (zelle differs, weak), R6 RIGHT |
| R7 | clasica | RIGHT |
| R8, R9 | zelle | R8 WRONG, R9 RIGHT |
| R10, R11 | recarga | R10 WRONG (extra recipient missing), R11 RIGHT |
| R12, R13 | saldo | R12 WRONG (0 customer messages, weak), R13 RIGHT |
| R14 | efectivo_usd | RIGHT |
| R15, R16 | mixed | R15 WRONG, R16 RIGHT |
| S1-S4 | tropical, mexico, combo, visa | no real case: one synthetic case each, expected result scripted and reviewed by the owner; combo and visa expect the draft to track service + amount and write no operation in F1 |

Classification per case: RIGHT (exact match on parts, service, GYD amount, card->phone map, Zelle, recarga / saldo numbers), WRONG (any mismatch), ASKS (doubtful item whose candidates include the correct answer, nothing written for it).

Gate (all required):
- [ ] Every historically WRONG case (R1, R3, R4, R5, R8, R10, R12, R15 unless replaced) comes out RIGHT or ASKS.
- [ ] Every historically RIGHT case and every synthetic case stays RIGHT; ASKS counts as a failure there.
- [ ] Zero technical failures (`failure` events and harness exceptions = 0).
- [ ] Any fix re-runs the whole sample.
- [ ] Weak rows settled (WU15.4): R12 (no customer message in the window, so the data did not come from the customer text and may not be replayable): keep as informational, or replace with another saldo WRONG that has customer messages, or report "no replayable wrong case". R5 (Zelle differs inside a card operation): confirm from the final recipients whether the Zelle datum was customer-written; else reclassify as not replayable.
- Known risk: mixed rows (R15, R16) may fail in F1 because the writer refuses a part whose service differs from the resolved one until F3; WU15.5 gives an early signal. If it fails, the owner decides between pulling the F3 fix into F1 or accepting the case as out of scope.

Then canary with the owner's go-ahead (G6), then all (G7).
