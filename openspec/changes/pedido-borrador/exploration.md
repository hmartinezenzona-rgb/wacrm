# Exploration: pedido-borrador (order draft as the single source of truth)

Privacy: conversation, operation and execution ids only (8-char prefixes or n8n execution numbers). No names, phones, card digits or message text.

## Current state (mapped, 2026-12-03)

### Capture path (n8n Cerebro workflow, one shared workflow)
- `Snapshot final` (Code node) extracts `tarjetas[]` (16 digits) and `celulares[]` from text and vision, but emits only `tarjeta = tarjetas[0]`, `celular = celulares[0]`, a `multi_beneficiario` flag and a `correccion` regex hit. Message order and per-message provenance are lost here.
- `Merge beneficiario` (Postgres) upserts `cerebro_beneficiario_parcial` (`supabase/migrations/037_cerebro_schema.sql:147`), PK `conversation_id`: ONE card + ONE phone per conversation, `COALESCE(new, old)` across batches, wiped on `correccion`/multi or after 24 h; also `zelle_nombre`/`zelle_cuenta`. Reset trigger `trg_reset_beneficiario_parcial_al_cerrar` (037:155). Returns `tarjeta_final`/`celular_final` -> `Beneficiario completo?` -> `Contexto conversacion` -> Decisor.
- `Registrar beneficiario auto` -> `cerebro_guardar_beneficiario_auto` (`404_writer_gates.sql:2279`; rules from 180). `Registrar destino auto` -> `cerebro_registrar_destino` (157), deterministic rail choice.
- `Contexto conversacion` (large SQL) exposes `tiene_beneficiario`, `beneficiarios_registrados` jsonb, `servicio_pendiente`, `declaracion_pendiente`.

### Decision path
- Decisor Code node; source `pruebas/decisor/decisor.jscode` (~137k chars), tests `pruebas/decisor/*.test.ts`, md5 pin in `pruebas/decisor/correr.ts`, production copy `pruebas/decisor/produccion/`. It emits prose `notas` ("Beneficiario YA REGISTRADO...", "ENVIO A VARIOS BENEFICIARIOS...", "TOOL OBLIGATORIA... registrar_envio...") and `hechos`.
- Pairing of phones to cards today lives in Decisor prose (silent-capture-and-reparto-pairing T1/T7: position for block shapes, adjacency otherwise, per burst). The model then re-types the pairing into a tool call.

### Write path
- Agent tool `registrar_envio` -> `cerebro_registrar_envio(conv, plan jsonb {partes:[{servicio, monto_gyd, tarjeta, celular, ...}], total_gyd}, actor, exec)`; latest definition `supabase/migrations/436_combo_visa_en_reparto.sql:126`. Re-applies the whole plan on every call. Card services with >= 2 parts go to `cerebro_guardar_reparto` with 3 POSITIONAL slots max; verification by card number.
- Other connected tools: `registrar_destinatario_mexico`, `registrar_destinatario_combo`, `registrar_beneficiario_zelle`, `modificar_operacion` (monto, cancelar, unir, mover_deposito), `agregar_servicio`, `cambiar_servicio`, `declarar_servicio`, `registrar_numeros_recarga`, `abrir_extension_visa`, `calcular_envio`. `gestionar_beneficiario` and `registrar_reparto_multiple` nodes exist but are disconnected (426).
- Representation: several cards = one operation with N `remittance_beneficiaries` rows, rail `multiple_distribution`; mixed services = planned split `cerebro_servicio_resuelto.partes` + `mixed_group_id` across operations.
- Legacy `source = 'notes_parse'` writers still exist (042/043 trigger `trg_sync_z_benef_desde_deal`; 162, 210, 213, 283, 098).

### Tests and gates
- SQL: `supabase/staging/assertions/*.sql` (registrar-envio*, partial-beneficiary-*, reparto-*, beneficiario-parcial-reset, silent-capture ...), self-reverting, run through `infra/db/staging-migracion.sh`.
- n8n tooling tests: `infra/n8n/tests`. Decisor: `npx vitest run pruebas/decisor` (+ `pruebas/decisor/produccion`).
- Eval battery: `~/cerebro-fase1/pruebas/evals` (replicated, per-case Fisher comparison; mocks freeze tool results and context).
- Hard rules: never execute staging/production workflows; staging first; owner go-ahead per production step; the prompt may only name connected tools (`verificar-prompt <env>` must print OK); migrations through staging-migracion.sh then produccion-migracion.sh with ROLLBACK; Strict TDD.

## History (what was tried; do not redo)
- 179/180 (partial-beneficiary-tools): PATCH-style merge functions with owner rule D1 (arrival order). Worked for single card/phone; the per-conversation single slot (`cerebro_beneficiario_parcial`) stayed as the feeder of the auto nodes.
- silent-capture-and-reparto-pairing (2026-11-15): pairing moved into Decisor prose per burst (position/adjacency) and capture turns while a human attends (`captura: true`). Production evidence below shows per-burst pairing still glues phones to the wrong card when a burst mixes "phone for card A" with "photo of card B".
- registrar-envio-varios-beneficiarios (423-425) and 435/436: one writer `cerebro_registrar_envio` with a plan; positional slots for card repartos.
- planned-split-as-mixed-send: planned split sets agreed amounts per part before the deposit.
- Common failure pattern: the bot's state of "what the customer is asking" is spread over a single-slot table, Decisor prose, the model's memory and a whole-plan re-typed by the model on each call. No component owns per-message ordering or the customer's latest intent.

## Evidence (production)

### Cases 2026-12-03
- Conversation c4606f95 (operation 3057275c): 10000 GYD split 5000 + 5000 to two cards. The phone for card A arrived in the same burst as the photo of card B and was glued to card B (exec 929956). Card A was never confirmed; a human fixed the recipients 14:47-14:48 UTC. The bot also asked for the phone while it was in flight (exec 929947).
- Conversation 4afda26a (operation 87b775c5; cancelled 4eb01a17): 15000 GYD to 3 cards (C1, C2, C3). At 14:24 a phone the bot itself listed as pending for C1 was glued to the last card C3 (exec 929838). Later corrections flipped names/cards and put the same phone on two cards (execs 929856, 929867, 929886, 929901). Stale quote: the bot said the customer "sent more than the 8000 we discussed" although the customer had said one minute earlier that the send would be 15 (exec 929534). A human took over.

### 60-day measurement (2026-10-04 .. 2026-12-03)
| Metric | Value |
|---|---|
| Bot conversations | 200 |
| Operations | 590 |
| Deposits | 922 |
| Completed operations | 537 |
| Completed operations with human-added beneficiaries | 71 |
| Clear bot recipient errors | ~19 (3.5% of completed): 9 card right but phone wrong/missing, 7 bot attended alone and captured nothing, 2 missing extra recipient, 1 wrong Zelle account |
| Uncertain | ~17: 14 no capture with bot and human both talking, 3 recarga/multiple re-registered |
| Same recipient re-registered (likely name/amount/type fix, unverified) | ~22 |
| No capture while the bot was silent (human attending) | 13 |
| Stale-quote alarms | 7, of which 2 confirmed false alarms |
| Deposits landing on an operation > 24 h old | 3 (0 > 72 h) |
| Old open operations left behind | 0 |
| Cancelled operations within 6 h of another live operation | 18 (unclassified) |

Reading: the dominant failure is recipient assembly (pairing, missing capture, corrections), not stale state. Stale state is small but real (false stale-quote alarms).

## Approaches considered
1. Patch the per-burst pairing in Decisor again (more shapes). Rejected: same layer that failed twice; prose cannot hold per-message order or corrections.
2. Extend `cerebro_beneficiario_parcial` to arrays. Rejected: keeps a per-conversation blob with COALESCE semantics; no parts, amounts, provenance or lifecycle.
3. Order draft (owner-approved direction): one active draft per conversation with parts, per-field state and provenance; messages become validated edits; operations are materialized from the draft by one writer. Recommended.
