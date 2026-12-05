# Feature: pay remittances through EnZona from the operations panel

## Objective

An admin presses "Transferir por EnZona" on a beneficiary of an operation that
is ready to transfer (CUP, Clásica, Tropical). The panel sends the money through
the EnZona API (one service per EnZona account on VPS `72.62.165.225`), fetches
the EnZona capture and leaves it ready as the proof draft. The admin still sends
the usual confirmation (photo + text), which closes the operation as today.
Later: inventory reconciliation against real EnZona balances.

## Problem

Payouts are done by hand outside the CRM, then the admin uploads a screenshot.
The CUP/USD inventory is filled by hand and is wrong (2026-12-04: Eliaba BPA
6118 holds 252,072.50 CUP in EnZona and 0 in the CRM; Osmany BPA 2 9554 is 9,600
below the CRM).

## Scope (authorized 2026-12-04, staging first)

- Branch `feat/enzona-payouts` from `feat/tema-neutro` @ 7fea266f (production
  has migrations up to 436; 437–449 are reserved by other branches → this
  feature starts at **450**).
- Services: `cuban_card` (CUP), `clasica`, `tropical`. MLC is out of scope.
- Admin only (`requireRole("admin")`, `is_account_member(…, 'admin')`).
- EnZona API contract (repo `enzona-api`, branch `feat/crm-payouts`):
  `POST /transferir/validar`, `POST /transferir` with `ref` (idempotent),
  `GET /verificar-envio?ref=`, `GET /saldo`, `GET /tarjetas`,
  `POST /captura/test` + `GET /captura/imagen`.

## Constraints

- Never move real money from tests or staging fixtures. Staging uses PRUEBA
  data and validate-only calls; a real transfer happens only with the owner's
  explicit OK, one per service.
- A transfer is created as an attempt BEFORE calling EnZona (unique per
  operation + beneficiary). Timeout/ambiguous = `uncertain`; never retried
  blindly; resolved only through `/verificar-envio?ref=`.
- Real send stops on any EnZona validation warning (no silent USD→CUP).
- BIN guard: destination prefix must match the service (`9760` Clásica,
  `9240` Tropical, `9225`/`9235` MLC blocked).
- Hidden/blocked when the operation is marked "pagado por tercero".
- Secrets server-side only; the browser never sees EnZona URLs or keys.
- Migrations: staging first via `wacrm-migraciones`; production apply only with
  the owner's go-ahead. Panel releases via `wacrm-publicar-panel`.
- Advisory ~400 changed lines per task.

## TDD

- Mode: **strict, enabled** — source: owner's global agent configuration.
- Runner: `npx vitest run` (baseline 2026-12-04: 338 files, 4673 tests, 0 failed).
  SQL: self-reverting assertion per migration (`supabase/staging/assertions/`,
  must end `ALL PASS (rolled back on purpose)`).

## Tasks

- [x] T1 Migration 450: link inventory cards to EnZona (`enzona_account`,
      `enzona_card_uuid` on `cup_cards` / `usd_cards`) and table
      `enzona_transfer_attempts` (operation, beneficiary, source card, ref,
      amount, currency, service, state pending/sent/uncertain/failed, error,
      capture state/path, actor, timestamps) with admin-only RLS, plus RPCs to
      create an attempt (all guards) and record its result. ROLLBACK + assertion;
      staging apply.
- [x] T2 `src/lib/enzona/`: pure BIN/service guard and the server client
      (per-account URL + key from env, timeouts, error mapping, no secrets in
      logs). Vitest.
- [x] T3 `POST /api/remittance-operations/[operationId]/transferir`:
      admin, beta flag, create attempt → EnZona `/transferir` with `ref` →
      record result; `uncertain` path and a verify action. Vitest.
- [x] T4 Capture: after `sent`, fetch the EnZona capture, store it in a private
      Storage bucket linked to the attempt; the complete-transfer section loads
      it as the proof draft. Vitest for capture-to-draft isolation.
- [x] T5 Panel UI: button per beneficiary, confirmation dialog, states
      (sending, sent, uncertain → Verificar, failed), hidden for non-admins and
      third-party payouts.
- [x] T6 Private link CRM host ↔ EnZona VPS (per-account loopback ports on the
      VPS + tunnel from the CRM host); env wiring on staging.
- [ ] T7 Staging end-to-end with PRUEBA fixtures (validate-only), then the
      owner-approved first real transfer per service, then production.
- [ ] T8 (later) Inventory reconciliation: compare `/saldo` with lots; alerts
      for positive (unregistered top-up, needs rate) and negative gaps; never
      overwrite silently.

## Acceptance criteria

- A beneficiary can be paid at most once: double click, two admins or a retry
  never produce a second EnZona send.
- Wrong service/BIN, MLC, non-admin, third-party, wrong operation state → no
  EnZona call.
- The capture reaches only its own operation.
- vitest green; every migration has ROLLBACK + passing staging assertion.

## Progress

| Task | Status | Commit | Checks |
|---|---|---|---|
| — | started | — | baseline vitest 4673 passed |
| T1 | done (staging) | 58dcae97 | `staging-migracion.sh aplicar` 450: dry-run OK, apply OK, assertion OK (ALL PASS), rollback OK; vitest 338 files / 4673 tests passed. Not applied to production. |
| T2 | done | 16407a4e | RED: 4 test files failed (modules missing) before implementation; `npx vitest run src/lib/enzona` 46 passed; tsc and eslint clean. |
| T3 | done | cadf429a | RED: transferir route tests failed (route missing), lock/rpc tests failed (modules missing); full `npx vitest run` 346 files / 4754 tests passed; `npx tsc --noEmit` clean; eslint on src/lib/enzona + src/app/api/remittance-operations clean. No network: fetch and Supabase mocked. |
| T3 fix | done | 9aa9e15c | Review found a missing phone marked the attempt `failed` without sending; the API treats the phone as optional. RED 1 failed → GREEN transferir routes 29 passed; tsc clean. Parent spot check: enzona + remittance-operations 475 passed; staging assertion 450 re-run ALL PASS. |
| T4 | done | d830a847 | RED: client tests (6 failed) and the capture route tests (20 failed, route missing) before implementation. Bucket `chat-media`, path `account-<account_id>/enzona/<attempt_id>.png`: existing member write policies (023) allow the admin session; no migration needed. Capture serialized per EnZona account (`capture:<account>` lock). |
| T5 | done | 7fdd4cdc | RED: block tests failed (module missing); container integration tests failed 2/6 without the wiring. Full `npx vitest run` 350 files / 4819 tests passed; `npx tsc --noEmit` clean; eslint on src/lib/enzona + src/app/api/remittance-operations + src/components/inbox/operations 0 errors (1 pre-existing warning). Added GET `/transferir` (attempts list) and `messages/{en,es}.json` keys. |
| T4/T5 fix 1 | done | f985ddc1 | Review: the capture (latest operation of the EnZona account) could show another customer's transfer because sends locked per card. Send and capture now share one per-account lock; POST /transferir captures right after `sent` (capture failure never changes the transfer); /captura is manual retry only and refuses 409 `captura_desactualizada` when a later attempt of the account was sent. RED: 14 transferir tests failed, then guard test failed with the guard disabled. enzona + remittance-operations 525 passed. |
| T4/T5 fix 2 | done | 6e27cd26 | Review: proxies cut long requests. The block no longer auto-captures; after send / Verificar / Reintentar captura it polls GET /transferir every 5 s (max 96 polls, ~8 min) regardless of the HTTP result, never re-POSTs, and ends in uncertain + Verificar. Handlers never use `request.signal`. RED: 10 block tests failed (fake timers). Full `npx vitest run` 350 files / 4840 tests passed; tsc clean; eslint 0 errors (1 pre-existing warning). |
| Fail-safe mode | done | 4dae8de4, dce898ed | Staging and production share real EnZona accounts: only `ENZONA_MODE=enviar` moves money; anything else validates via `/transferir/validar`, records failed/`modo_validacion`, never sends nor captures (captura -> 409 `modo_validacion`); GET exposes `mode`; UI badge, "Validar con EnZona" and result lines. `.env.local.example` documents it (staging must not set it). RED: config/client/outcome (17) + routes (21) + block (25 incl. shape change) failed before implementation. Full `npx vitest run` 350 files / 4888 tests passed; tsc clean; eslint 0 errors (1 pre-existing warning). |
| Wait UX item 1 | done | b01eaa87, 90f76cbb | Elapsed time per beneficiary row, anchored to the attempt's server `created_at`: live ascending seconds/minutes/hours ("30 seg", "2 min 10 seg", "1 h 5 min") while pending or while sent with the capture pending (or with `none` while its action is in flight), frozen at `updated_at - created_at` once the capture is `ok`, no timer for failed/uncertain/timed-out/terminal capture rows. Format localized with new i18n keys (`elapsedSeconds` … `elapsedHoursOnly`); GET list adds `created_at, updated_at`. RED (timer): 5 of 90 targeted tests failed (4 block: elapsed missing; 1 route: select without the timestamps). RED (seconds format): 5 of 46 block tests failed. GREEN: block 46 passed, block + lib/enzona + transferir routes 221 passed; `npx tsc --noEmit` clean; eslint 0 errors; full `npx vitest run` 350 files / 4900 tests passed. |

## Next step

T6: private link CRM host <-> EnZona VPS (per-account loopback ports + tunnel) and env wiring on staging (`ENZONA_API_<ACCOUNT>_URL/KEY`, documented in `.env.local.example`; not set anywhere yet). Then T7 staging end-to-end. The capture runs inside the request (up to ~150 s): check the host's request timeout when wiring T6. Production apply of 450 waits for the owner's go-ahead.

Parent check after the race/timeout fixes (2026-12-04): full `npx vitest run` twice → 350 files / 4840 passed each; EnZona-related suites (lib/enzona, remittance-operations routes, inbox/operations components) 5 consecutive runs → 1424 passed each; `npx tsc --noEmit` clean. The writer reported one unidentified file failing once (9 tests) while commits ran concurrently; not reproduced in 7 parent runs — noted, not hidden.

T6 done on STAGING (2026-12-04, owner OK): enzona-api 56bad43 pushed (each Coolify resource publishes
127.0.0.1:${API_HOST_PORT}, 8101 osmany … 8106 lisy; set via Coolify, compose reloaded, all 6 redeployed
healthy). oracle2: key ~/.ssh/enzona_api_tunnel, authorized on the VPS as
from="132.145.163.159",restrict,port-forwarding,command="/bin/false",permitopen 127.0.0.1:8101-8106;
systemd `enzona-api-tunnel.service` (enabled, Restart=always). Checks: shell attempt with the key → nothing;
forward to VPS :22 → "administratively prohibited"; public 8101/8106 closed; from oracle2 all 6 /health 200,
401 without key; with the staging env keys all 6 session=ok and card lists returned.
Staging env `/etc/wacrm-hermes/wacrm.env` now has ENZONA_API_<ACC>_URL/KEY (12 lines, keys piped from the
containers, never displayed; backup .bak-<timestamp>). nginx on oracle2: proxy_read_timeout 120s (UI polling covers it).
The staging app still runs the old release: it picks the env up when T7 deploys this branch.
Production (oracle) untouched.

T7 (part 1) 2026-12-04 — branch deployed to STAGING (oracle2, crm.onlinefreedom.site), owner OK:
- Brought back `infra/deployment/deploy-wacrm-staging.sh` and `rollback-wacrm-staging.sh` (only in the monorepo copy; build-wacrm.sh already pointed to them).
- Build with the local Node 20 (`~/.local/share/wacrm-node20`) and `~/.config/wacrm/staging-build.env` (project kolppplawzdsjfydwejr = staging DB with migration 450): artifact c7f9fc26, money-path tests 114 passed.
- First deploy rolled back by itself: the staging smoke test checked `/api/remesas/deliver` (remesas-core era, 404 in this repo) — fixed in 17864a48 to check POST `/api/remittance-operations/<id>/deliver` and `force-verify` (401 expected). Second deploy OK: login 200 (loopback and domain), both doors 401, build id served; previous release kept.
- New routes without session: POST/GET transferir, POST transferir/verificar, POST transferir/captura → 401.
- OPEN RISK before any e2e: staging and production share the same 6 EnZona APIs (real accounts). Once a payment password is set, the STAGING button can move real money. Needs a staging guard (e.g. validate-only mode) before e2e.

Fail-safe send mode (owner-approved 2026-12-04): only `ENZONA_MODE=enviar` sends real money; anything else
validates only (4dae8de4, dce898ed). Parent review found the validation mapping ignored the real enzona-api
shape (avisos as an object, blocking reasons in `detalle`) — fixed with RED→GREEN in fcdbe53c. Full vitest
350 files / 4891 passed; tsc clean. Redeployed to STAGING (fcdbe53c, money-path tests 114 passed, smoke OK);
staging env has NO `ENZONA_MODE` → validate-only. Next: T7 e2e in the browser with PRUEBA fixtures (owner logs in).

T7 browser e2e on STAGING (2026-12-04, validate-only): PRUEBA fixture n=0451 (op 3c0b550d…, CUP 100, fake card
9200…0000); staging card "PRUEBA Tarjeta A" linked to Osmany 9554 for the test. In the panel the block showed the
"STAGING · solo validación" badge; "Validar con EnZona" → dialog → result "EnZona rechazaría este envío:
contrasena_pago_no_configurada" (account without payment password: the API stops before EnZona). DB: attempt
failed/modo_validacion, source osmany/cup, capture none, 2 audit rows, operation still ready_to_transfer. API log:
only POST /transferir/validar. A second validation arrived at 16:49:07 UTC on the operation's other beneficiary
(the fixture leaves two), most likely pressed by the owner in the open tab; the dry-run cleanup ran before it (1
attempt), the real cleanup deleted 2 attempts + 4 audit rows. Cleanup: PRUEBA contact/conversation/operation/2
beneficiaries removed, test card unlinked; check = 0/0/0/0. Pending: a validation EnZona ACCEPTS (needs the
account's payment password and a real destination card).

T7 accepted validation (2026-12-05 01:39 UTC, staging, validate-only): payment password now set in all 6
EnZona resources (owner, same value, verified by fingerprint inside containers). PRUEBA fixture n=0452 (op
1b197059…, CUP 100), source "PRUEBA Tarjeta A" → Osmany 9554. The owner put HIS OWN card on the beneficiary in
the panel (Editar); "Validar con EnZona" → attempt destination ****4918, EnZona answer `valido`; API received only
POST /transferir/validar; operation stayed ready_to_transfer. Finding: EnZona's validation step also answered
`valido` for the fake card 9200…0000 → it checks password/format/card type, not that the destination exists.
"Validación OK" ≠ guaranteed delivery; a non-existent card would be rejected only on the real send (mapped to a
safe `failed`). Cleanup dry run: 2 attempts, 4 audit rows, contact/conversation/op, 2 beneficiaries, card unlink.
Cleanup of fixture n=0452 (owner OK): 2 attempts + 4 audit rows, contact/conversation/op, 2 beneficiaries (incl.
the owner's card), test card unlinked — identical to the dry run; checks 0/0/0/0/0. No copy of the owner's card
left in staging (audit before/after, deals.notes, beneficiaries: 0). T7 staging part DONE. Next: production
rollout (migration 450 → panel release → oracle tunnel → ENZONA_MODE=enviar → first real transfer per service),
each step with the owner's explicit OK.

T7 production step 1 DONE (2026-12-05, owner OK): migration 450 applied to production through
`produccion-migracion.sh`. `previa` = REVISAR with one expected difference (staging-only trigger
`trg_borrador_deposito_verificado` from the pedido-borrador branches 437–449; 450 does not mention it),
everything else equal. `aplicar` → `OK 450_enzona_payouts 20261205015013`; `verificar` → `VERIFICADO: 5/5
iguales`. Production still has no EnZona env keys, no tunnel and no `ENZONA_MODE`, so nothing can send yet.

T7 production step 2 DONE (2026-12-05, owner OK): panel release. The enzona branch head was NOT shippable:
its base (7fea266f) predates the served line, which carries features absent from the feature branch (media
thumbs/retention/signed URLs, third-party ratios, auth-context RPC); a release from that head would have
reverted them. Created `release/prod-enzona` from the served sha 0da42b00 and cherry-picked the 11 EnZona
commits; one conflict in `remittance-operation-card.tsx` (2-line integration over a rewritten card) resolved
by keeping the served card and re-adding the import + `enzona` prop. Release diff: 35 files, +4328/-3, only
EnZona. Checks: vitest 353 files / 4958 tests passed, tsc clean, manifest production + project
hqztotshnlzaiziwjyzh. Built sha 4532eafa, BUILD_ID X26eIowJaiObBgCXKiTjj; pushed to `privado`. Published:
production serves X26eIowJaiObBgCXKiTjj; rollback target `anterior` = 0da42b00. Smoke: POST transferir,
transferir/verificar and transferir/captura without session → 401; GET on verificar/captura → 405. Production
still has no EnZona env keys, no tunnel and no `ENZONA_MODE`: nothing can send yet.

T7 production step 3 DONE (2026-12-05, owner OK): private link and keys on PRODUCTION (oracle,
129.159.93.221). New key `/home/ubuntu/.ssh/enzona_api_tunnel` (ed25519, "wacrm-production"); VPS
72.62.165.225 authorized it with `from="129.159.93.221",restrict,port-forwarding,command="/bin/false"` and
`permitopen` 127.0.0.1:8101-8106 only. systemd `enzona-api-tunnel.service` (User=ubuntu, Restart=always,
six -L forwards) enabled and active; from oracle all six /health = 200. Copied the 12 `ENZONA_API_<ACC>_URL/KEY`
lines from `/etc/wacrm-hermes/wacrm.env` (staging) into `/home/ubuntu/wacrm.env` (backup
`wacrm.env.bak-enzona-<timestamp>`, mode 600, never printed); the releases link `.env.local` to that file, and
`pm2 restart wacrm --update-env` reloaded it (status online, restarts 44). Checks from oracle: each of the six
APIs answers /health 200 and /saldo 200 with its key, 401 without. Production still serves
X26eIowJaiObBgCXKiTjj (ssgManifest 200, login 200), `anterior` = 0da42b00. Still NO `ENZONA_MODE`: every send
from the panel validates only.

T7 production step 4 DONE (2026-12-05, owner OK): `ENZONA_MODE=enviar` added to `/home/ubuntu/wacrm.env`
(backup `.bak-mode-<timestamp>`, count 1), `pm2 restart wacrm --update-env` (online, restarts 45); production
still serves X26eIowJaiObBgCXKiTjj, ssgManifest and login 200. Real sends are now possible. BLOCKER verified
for the first send: production has NO inventory card linked to EnZona (`cup_cards` 0 linked of 4, `usd_cards`
0 of 1; `enzona_account`/`enzona_card_uuid` null), and the panel has no linking UI — only the admin RPC
`crm_enzona_vincular_tarjeta(kind, card_id, enzona_account, enzona_card_uuid)`. Next: map each inventory card
to its EnZona account and card uuid (GET /tarjetas per account), link at least one per service, then the first
real transfer per service. T8 (inventory reconciliation) is still open and the CRM balances are known wrong.

T7 production card links (2026-12-05, owner OK): 5 inventory cards linked through `crm_enzona_vincular_tarjeta`
(5 audit rows `human_enzona_card_link`): Eliaba Bandec 2878 -> eliaba/fe0e405b…; Eliaba BPA 6118 ->
eliaba/40b5960f…; Osmany BPA 1 1066 -> osmany/2f825713…; Osmany BPA 2 9554 -> osmany/c8c2cca7…; Lisy
(service CLASICA) -> lisy/5515e056… (USD card ending 1971). The CRM row said 1820, which in EnZona is Lisy's
CUP card; corrected with an audited `human_correction` (usd_cards aef2d13d…, last4 1820 -> 1971). Still open:
there is NO `usd_cards` row for service TROPICAL, so a Tropical send would fail `sin_tarjeta_origen`; needs a
row and an EnZona USD card chosen by the owner.

T7 first real-transfer test setup (2026-12-05, owner request): test operation created in PRODUCTION on the
owner's test number 5219624564224 (contact "onlinebussines", conversation 529de785…): op cb0700be…,
status ready_to_transfer, beneficiary 0637f05b… "Prueba EnZona", cuban_card, 100 CUP, placeholder card
9200000000000001 (the owner edits it in the panel to his real card before pressing). Created through
crm_crear_operacion + crm_agregar_beneficiario + crm_cambiar_estado as owner. ENZONA_MODE=enviar is active, so
that press is a REAL 100 CUP send. Cleanup of the test operation is pending after the test. Older PRUEBA
operations exist in the same conversation (8e196cba…, 8a731462…, 2026-12-03); untouched.

FIRST REAL TRANSFER IN PRODUCTION (2026-12-05, owner did it): operation cb0700be…, beneficiary edited to the
owner's real card 9238…4918. Attempt 05133fd1… state `sent`, 100.00 CUP, source account osmany (cup), destination
****4918, attempts 1, no error; capture state `ok` at
`account-465fb4ce-33b6-4473-ad2c-42818772f587/enzona/05133fd1-032a-4e5d-9954-7192b7cfda09.png` (proposed proof
in the panel). End-to-end EnZona payout confirmed in production for `cuban_card`. The operation stays
`ready_to_transfer` until the admin sends the usual confirmation. Note: the attempt's FKs are NO ACTION, so the
test operation's row cannot be deleted while the attempt exists (money moved); decide whether to close it
normally with the capture as proof.

DEFECT found by the owner after the test (2026-12-05): with the completion bell ("avisar al cliente") OFF, the
proof image still reached the customer. Verified: two panel-action image messages at 04:22:54Z and 04:26:50Z
(`is_panel_action=true`, media `…/1796444572192-prueba-entrega.png` and `…/1796444807737-prueba-entrega.png`).
Root cause in code: `sendProofImage` sends the image BEFORE `moveToDelivered`, and the `notify` flag only reaches
the deliver RPC (`p_notify`); it never gates the image send. The operation did NOT close: it has 0 GYD of
verified funding against 100 GYD quoted, so `crm_entregar_operacion` refused after the image was already sent
(test fixture lacks a deposit; inferred from the RPC guards, no audit row). Owner's rule: bell off = NOTHING
reaches the customer, including manual panel sends. Open design question: per-action gate vs. a persisted
conversation mute that also blocks the composer.

Decision (2026-12-05): the current behaviour stands — to send nothing, the operator uses "completar sin
captura" (only the text notice goes, and only with the bell on). No code change for the bell.

BACKLOG requested by the owner 2026-12-05 ("no apura"; nothing started):
1. Better waiting experience while a transfer is in flight through EnZona (today the block polls GET
   /transferir every 5 s up to ~8 min; states are sending/sent/uncertain).
2. Automatic balance sync for the inventory cards, sourced from EnZona: update when the card is funded
   (deposit) or when an admin uses it outside a client operation (e.g. a manual transfer), and after an
   EnZona payout. The CRM allocates by priority order using the balances, so they must be current. Relates to
   T8 (reconciliation) and needs a design pass: /saldo is per account, cards are per account.
3. Simplify the operations panel: too many options, hard for some admins.
