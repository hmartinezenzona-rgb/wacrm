# Proposal: Order draft (pedido en borrador) as the single source of truth of a customer request

## Intent

Customers write in disorder: data arrives in any order, split across bursts, text and photos mixed; one request can be a single remittance or a mix (top-up, Cuban card transfer, Zelle, Mexico, ...); and customers change their mind (amounts, add or remove parts, which phone belongs to which card, names). Today the bot has no single owner of "what this customer is asking for": the state is spread across a one-card/one-phone table (`cerebro_beneficiario_parcial`), Decisor prose notes, the model's memory and a whole plan the model re-types on every `registrar_envio` call. Pairing is decided per burst in Decisor prose, so a phone sent next to a different card's photo is glued to the wrong card (production 2026-12-03: c4606f95, 4afda26a), corrections produce the same phone on two cards, and an amount change is not seen by the stale-quote alarm.

60-day baseline (2026-10-04 .. 2026-12-03, see `exploration.md`): 537 completed operations, 71 with human-added beneficiaries, ~19 clear bot recipient errors (3.5%), 13 batches with data not captured while a human attended, 2 confirmed stale-quote false alarms.

Owner goal (binding): root-cause solution, no patches; follow chaotic customers; ship today without cutting scope or quality (staging first, tests, eval battery and the owner's go-ahead per production step stay mandatory).

Success: the bot holds one draft per conversation that always reflects the customer's latest intent, built from validated edits with provenance; operations and recipients are materialized from it by one writer; the clear recipient error class goes to ~0.

## Scope

### In Scope
Phasing on ONE data model (no throwaway between phases):

- **F1 - Draft model, recipients, per-message pairing, correction by last-4**
  - Draft tables: one active draft per conversation; parts (service, amount GYD, position, state); fields per part (kind, value, state `missing | given | confirmed | doubtful`, provenance = message id + timestamp, superseded marker); append-only edit log.
  - One SQL edit entry point that validates every edit and returns the rendered draft, what is missing and rejected edits with reasons. Edits: add part, remove part, change amount, change service, set datum, move datum between parts, correct by card last-4.
  - DB validation: datum must be written by the customer (text or extracted from a customer image) in the last 24 h; formats (card 16 digits, Cuban mobile `5xxxxxxx`/`63xxxxxx`, Zelle US phone or e-mail); sum of parts vs total/deposit; no same phone on two cards unless the customer confirmed it.
  - Deterministic pairing (owner rule D1, 2026-10-01) applied in MESSAGE ORDER, not per burst: a loose phone attaches to the OLDEST card lacking a phone that arrived BEFORE the phone; if none, it waits for the next card; if genuinely ambiguous it is marked `doubtful` and the bot asks naming the card last-4. Never glued silently.
  - `Snapshot final` emits all extracted cards/phones/Zelle data with message id and order (not `[0]`); a deterministic ingestion node feeds the draft before the agent runs.
  - Decisor/`Contexto conversacion` render the draft to the agent as a table (parts, fields, state, missing, last mentioned part) instead of beneficiary/reparto prose notes; "esa tarjeta" resolves against the last mentioned part; ambiguity -> ask with last-4.
  - One agent tool to edit the draft (semantic edits the deterministic node cannot infer: corrections, moves, names).
  - The customer sees the full draft summary whenever it changes.
  - `cerebro_registrar_envio` evolves into the single materializer: it reads the draft (no positional model input), writes `remittance_operations` + `remittance_beneficiaries` for N recipients (no 3-slot limit), idempotently.
  - Retire the single-slot partial path (see Retired).
- **F2 - Silent capture while a human attends**: the same deterministic ingestion runs on the silence route, so the draft (and, per the open question below, the operations) is ready for the operator; never overwrites recipients registered by an admin or the agent.
- **F3 - Mixed services, changes of mind, lifecycle**
  - Parts of different services in one draft (cuban_card, clasica, tropical, zelle, mexico, recarga, saldo, efectivo_usd, combo, ...) materialized as one mixed send (`mixed_group_id`), superseding the planned-split source for new requests.
  - Amount and opinion changes edit the draft ("voy a mandar 15" edits the draft total); the stale-quote check reads the draft total.
  - Lifecycle: one active draft; closes on completion, cancel or expiry; anything after opens a clean draft; existing operations are never touched implicitly, only by explicit reference through the correction path (`modificar_operacion`).
- Migrations with ROLLBACK and self-reverting staging assertions per phase; Decisor vitest; n8n changes via `cerebro_n8n.py` (staging first, backups); prompt changes only with the eval battery green; new eval cases for disorder, mixed requests and changes of mind (synthetic, derived from the evidence shapes).

### Out of Scope
- Reply timing window (the bot answers before the customer finishes a burst): separate later change; measure first.
- Retiring the legacy `source = 'notes_parse'` writers (042/043, 162, 210, 213, 283, 098): listed as a follow-up unless design proves they are dead and touched by the draft path.
- Panel UI to display the draft itself (the panel keeps reading operations/recipients). Revisit if the owner wants the pre-materialization draft visible.
- Deposit matching, MMG cross, calculator and pricing logic (consumers of the draft total only).
- Rewriting historical operations or backfilling drafts for past conversations.

## Capabilities

### New Capabilities
- `order-draft`: the draft model (one active draft per conversation, parts, fields, field states, provenance, edit log), the edit entry point and its validation rules (customer-written datum within 24 h, formats, sums, duplicate-phone guard), and the lifecycle (open, close on completion/cancel/expiry, new clean draft, no implicit edits to old operations).
- `order-draft-pairing`: deterministic per-message-order pairing of loose phones to cards (D1), doubtful marking, correction by card last-4 and "last mentioned part" resolution.
- `order-draft-materialization`: the single writer that materializes operations and recipients (N recipients, mixed services as one mixed send) from the draft, idempotently, replacing positional plan input.
- `order-draft-agent-surface`: draft ingestion from the snapshot (all extracted data with message order), the table rendering given to the agent, the agent edit tool, the customer-facing summary on change, and silent ingestion while a human attends.

### Modified Capabilities
- None. (`openspec/specs/` is empty; no existing capability spec changes.)

## Approach

- **Data first, model last.** The draft lives in Postgres and owns the rules; deterministic nodes and the agent only propose edits. Every edit is validated by the DB and logged with its source message, so a hallucinated datum or a stale amount is rejected, not stored.
- **Order-aware ingestion.** `Snapshot final` stops collapsing to `[0]`; it emits an ordered list of `(message_id, ts, kind, value)` items. A deterministic node calls the edit entry point with those items, which applies D1 against the persisted draft in message order across bursts. This is the fix for the c4606f95/4afda26a class: pairing no longer depends on burst boundaries or Decisor prose.
- **Agent sees state, not notes.** The Decisor renders the draft as a compact table and drops the beneficiary/reparto prose notes; the agent's job reduces to semantic edits (corrections, moves, service and amount changes) and asking for exactly what the draft marks missing or doubtful.
- **One writer.** `cerebro_registrar_envio` reads the draft and materializes; the agent no longer re-types the plan. N recipients replace the 3 positional slots of `cerebro_guardar_reparto`.
- **Strangler rollout.** F1 runs the draft alongside the current path on staging (shadow compare against the existing outputs on replayed shapes), then switches the Decisor and the writer, then retires the single slot. Each phase is independently deployable and reversible.
- **Parallel workstreams, chained PRs (auto-chain, ~400 authored lines per PR):**
  1. SQL draft model + edit entry point + pairing + assertions (critical path, starts first).
  2. Snapshot/ingestion node + Decisor/context rendering + vitest (starts against the agreed edit/return contract).
  3. Agent tool + prompt changes + `verificar-prompt` (after 1's contract is fixed).
  4. Eval cases (disorder, mixed, changes of mind) + baseline run (starts immediately; independent).
  5. Materializer evolution of `cerebro_registrar_envio` (after 1).
  Rejected alternatives: more Decisor pairing shapes (same failing layer); arrays in `cerebro_beneficiario_parcial` (no parts, amounts, provenance or lifecycle).

## Retired (by end of F1, unless noted)
- `cerebro_beneficiario_parcial` table, `Merge beneficiario` node and `trg_reset_beneficiario_parcial_al_cerrar` (after the draft feeds the auto nodes; table kept read-only until rollback window closes).
- Single-value `tarjeta`/`celular` outputs of `Snapshot final` as a source of truth.
- Decisor per-burst pairing heuristics (position/adjacency) and the beneficiary/reparto prose notes it emits.
- Positional plan input of `cerebro_registrar_envio` and the 3-slot positional `cerebro_guardar_reparto` path.
- Disconnected `gestionar_beneficiario` / `registrar_reparto_multiple` nodes.
- F3: the planned-split source (`cerebro_servicio_resuelto.partes`, planned reparto) for new requests; existing rows untouched.

## Affected Areas

| Area | Impact | Description |
|------|--------|-------------|
| `supabase/migrations/4NN_pedido_borrador*.sql` (next free number at apply time, 437+; one per phase) + `ROLLBACK-4NN-*.sql` | New | Draft tables, edit entry point, pairing, validation, lifecycle |
| `supabase/staging/assertions/pedido-borrador-*.sql` | New | Self-reverting assertions incl. replayed shapes of c4606f95 and 4afda26a (synthetic data) |
| `cerebro_registrar_envio` (436:126), `cerebro_guardar_reparto` | Modified | Read the draft; N recipients; idempotent |
| `cerebro_beneficiario_parcial` (037:147), reset trigger (037:155), `cerebro_guardar_beneficiario_auto` (404:2279) | Removed/Modified | Single slot retired; auto registration fed by the draft |
| n8n `Snapshot final`, `Merge beneficiario`, `Beneficiario completo?`, `Contexto conversacion`, silence route (`Captura en silencio`) | Modified/Removed/New | Ordered extraction, ingestion node, draft in context, silent ingestion |
| `pruebas/decisor/decisor.jscode`, `pruebas/decisor/produccion/`, `pruebas/decisor/*.test.ts`, md5 pin `pruebas/decisor/correr.ts` | Modified | Draft table rendering; prose notes removed |
| Agent prompt + tools (n8n) | Modified/New | Draft edit tool; prompt names only connected tools |
| `~/cerebro-fase1/pruebas/evals` (local, not pushed) | New cases | Disorder, mixed, change-of-mind cases |
| Stale-quote check (Decisor/context) | Modified | Reads the draft total |

## Risks

| Risk | Likelihood | Mitigation |
|------|------------|------------|
| Core of the bot: a defect blocks or misroutes every remittance conversation | High | Strangler rollout with shadow compare on staging; each phase reversible; materializer idempotent; existing registrar/reparto/silent-capture assertions must stay green (`relacionadas`) |
| Prompt/Decisor change regresses unrelated behavior | High | Eval battery per case, 5 reps, Fisher comparison vs baseline; prompt deployed only with the battery green; `verificar-prompt` OK |
| Eval mocks freeze tool results and context, so a correct draft-based fix can measure as a failure | Med | New cases mock the draft edit tool's real contract; stable reds are checked against expected draft state before blaming the model |
| n8n is one shared workflow: changes serialize, and another session edits `pruebas/decisor/decisor.jscode` (bot-brevedad, currently modified in this worktree) | High | Coordinate Decisor edits with that session; one n8n write at a time with fresh `estado`/`--esperado`; backups before every write |
| "Show the full summary on every change" (owner-settled) conflicts with the brevity work | Med | Compact summary format; eval cases check both completeness and length; escalate to the owner only if the battery shows a real conflict |
| Shipping all of F1-F3 to production today is at risk given mandatory gates (staging, assertions, 5-rep battery ~18 s/run, owner go-ahead per step) | High | Parallel workstreams and chained PRs; F1 is the production priority; F2/F3 follow on the same model without rework; no gate is skipped |
| Validation "datum written by the customer in 24 h" rejects legitimate data (vision OCR variants, data older than 24 h in a long conversation) | Med | Provenance accepts vision-extracted values with their message id; rejected edits are returned with a reason so the bot asks instead of failing silently; measured in shadow mode |
| Silent capture conflicts with what a human operator registers | Med | Never overwrite admin/agent-registered recipients (existing rule); open question on materialization while a human attends |
| PR size beyond 400 lines for the SQL core | Med | Split model / pairing / materializer into separate chained PRs |

## Rollback Plan

- **Per phase, reverse order of deployment.** n8n first: restore the pre-change workflow backup taken by `cerebro_n8n.py respaldo` (Decisor, ingestion node, context query, tool, prompt), then the SQL: apply `ROLLBACK-4NN-*.sql` (production only with the owner's go-ahead). The ROLLBACK restores the previous bodies of `cerebro_registrar_envio` / `cerebro_guardar_reparto` / `cerebro_guardar_beneficiario_auto` (read with `pg_get_functiondef` before redefining) and drops the draft objects (export draft and edit-log rows first if needed for diagnosis).
- **Single slot kept until stable.** `cerebro_beneficiario_parcial` and `Merge beneficiario` are retired only after F1 runs in production for an agreed window; until then rollback restores them with the workflow backup and no data loss.
- Operations materialized from a draft are ordinary `remittance_operations`/`remittance_beneficiaries` rows; they stay valid after rollback.
- Prompt: redeploy the previous prompt version through `wacrm-cerebro-n8n`.

## Dependencies

- Owner answers to the open questions below before the dependent parts (F1 materialization moment and duplicate-phone rule; F2 materialization while a human attends; F3 expiry and post-deposit changes). Independent work proceeds meanwhile.
- Coordination with the session that owns `pruebas/decisor/decisor.jscode` / bot-brevedad.
- Live function bodies read on staging and production before redefinition; next free migration number confirmed at apply time.
- Eval baseline run (owner go-ahead for the token cost) before prompt comparison.

## Success Criteria

- [ ] Staging assertions: replayed synthetic shapes of c4606f95 and 4afda26a pair every phone to the right card deterministically (no model involved), mark the genuinely ambiguous case `doubtful`, and never store the same phone on two cards without confirmation.
- [ ] Draft rejects an edit whose datum was not written by the customer in the last 24 h, and every malformed card/phone/Zelle value, with a reason.
- [ ] Materializer writes N recipients (tested with 4+ cards) and a mixed send from one draft, idempotently (second call = no change).
- [ ] An amount change in the draft ("voy a mandar 15" shape) updates the draft total and produces no stale-quote alarm.
- [ ] Eval battery: new cases for disorder, mixed requests and changes of mind pass in >= 4/5 reps each; no existing case shows a significant regression (per-case Fisher vs baseline).
- [ ] `verificar-prompt` OK on staging and production; Decisor vitest green with the updated md5 pin; existing related assertions show no new DIFF.
- [ ] Single writer: on a draft-handled (`activo`/canary) conversation no legacy recipient writer (`Merge beneficiario` / `cerebro_beneficiario_parcial`, `cerebro_guardar_beneficiario_auto`, and the other legacy recipient writers) writes, and the staging assertion fails if one does; in shadow mode only the legacy path writes and the draft writes nothing to operations or recipients.
- [ ] Activation gate (replaces a timed shadow window): stratified historical replay on staging with pseudonymised synthetic copies (no raw customer data leaves production) — per operation type (cuban_card, clasica, tropical, zelle, mexico, recarga, saldo, efectivo_usd, combo, visa, mixed) at least 1 historically wrong conversation (when one exists) and 1 historically right one, plus c4606f95 and 4afda26a; every wrong case comes out right, every right case stays right, zero technical failures; only then canary activation with owner go-ahead, then all conversations.
- [ ] A deposit verified from the panel materializes the complete parts immediately, also while the bot is silent.
- [ ] Production, 14-day window after F1: clear recipient errors (card right / phone wrong or missing, missing extra recipient) per completed operations from 3.5% to <= 0.5%; share of completed operations with human-added beneficiaries below the 71/537 baseline.
- [ ] Production, after F2: batches with data that capture nothing while a human attends: 13 per 60 days -> 0 in the window.
- [ ] Production, after F3: 0 confirmed stale-quote false alarms in the window (baseline 2 of 7).

## Resolved owner decisions (accepted 2026-12-03)

1. **Materialization moment:** an operation is materialized when a part is complete AND a deposit exists; no extra customer confirmation; the customer sees the full summary to correct it.
2. **Silent route (F2):** while a human attends, operations ARE materialized, not only the draft.
3. **Draft expiry:** an idle draft expires after 24 h; with a deposit attached it stays alive until its operations complete or are cancelled.
4. **Changes after the deposit:** the draft may change its own operations while they are not paid/completed; after completion only via the explicit correction path or a human.
5. **Same phone on two cards:** allowed when the customer confirms it in reply to the bot's question; no human approval.

Settled (not reopened): the customer sees the full summary whenever something changes. Its interaction with the brevity work is tracked as a risk; the summary format is kept compact.
