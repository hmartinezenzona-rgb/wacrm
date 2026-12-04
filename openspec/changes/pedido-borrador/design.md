# Design: Order draft (pedido en borrador) as the single source of truth

Inputs: `proposal.md`, `exploration.md`, specs `order-draft`, `order-draft-pairing`, `order-draft-materialization`, `order-draft-agent-surface` (amended 2026-12-03), owner decisions (Engram `sdd/pedido-borrador/owner-decisions` #1223 and `sdd/pedido-borrador/owner-decisions-2` #1226), test harness map (`sdd/pedido-borrador/test-harness-map`), decisions 419 (one writer), 420 (minimums are not amounts), 343 (saldo objective by amount), 435 (registrar_envio writes saldo), 436 (combo/visa join the planned split).

Privacy: synthetic data only (cards `9200 0000 0000 000N`, phones `599000NN`); conversation ids as 8-char prefixes.

Revision 2 (gatekeeper attempt 2): expiry by deposit attached; D1 for numbers that precede later cards; cited message id for duplicate confirmation; explicit pending items (surplus, ownerless number); English close codes, sum/deposit enforcement point, paid statuses; frozen amount unit contract; number roles; amount interpretation by service minimums; panel verification trigger; audio origin; combo/visa boundary; failure policy, lock and shadow health gate. Open questions of revision 1 are resolved by the owner decisions and removed.

Revision 3 (owner decisions round 3, Engram `sdd/pedido-borrador/owner-decisions-3` #1228): the panel path materializes even when the bot is silent and the silence flag is removed; single-writer guard for legacy recipient writers (new F1 migration 443; F2/F3/retirement renumbered 444/445/446+); activation by a stratified historical replay instead of a timed shadow window; spec alignments (oldest card for same-message phones, first deciding role signal wins, `correccion` item kind, removal phasing, doubtful-blocks-part derivation, old-operation and closing-trigger tests).

Revision 4 (owner amendment, 2026-12-04): a service part with no declared amount takes the remaining verified deposit (`monto_origen='total'`, new F1 migration 446); the surplus question is reserved for a customer-stated figure that leaves money over, or a deposit below the service minimum. Retirement shifts from 446+ to 447+.

Revision 5 (owner amendment, 2026-12-04): an amount with no service is the draft total, not a part; `_cerebro_borrador_asignar_total` pools the verified deposit when one exists (the deposit wins over the draft total), else the draft total; the render prints a pending amount line instead of the surplus line while a service part awaits its amount (new F1 migration 447). Retirement shifts from 447+ to 448+.

Revision 6 (owner amendment, 2026-12-04): a doubtful amount is never the draft total; an amount that resolves to one or more candidate service parts (or still spans more than one currency) stays doubtful, and only an amount no active service part can take, in a single currency, becomes the draft total. The remaining-deposit assigner waits while the draft has pending doubts (`{asignado:false, motivo:'dudas_pendientes'}`) and writes nothing (new F1 migration 448). Retirement shifts from 448+ to 449+.

Revision 7 (owner amendment, 2026-12-04): an explicit edit that sets a part's amount (`fijar_monto`, or `agregar_parte` with an amount) resolves the current doubtful `monto` whose `candidatos` name that part: the datum takes the model's resolved state `confirmed` (`cerebro_borrador_dato_estado_check` allows `given`/`confirmed`/`doubtful`), records `pareo='edit'`, and is superseded with `reemplazado_en` while keeping its value, candidates and `duda_motivo` as the audit trail. Doubts naming other parts stay active, and the 448 wait rule is unchanged for any unresolved doubt. New F1 migration 449, helper `_cerebro_borrador_resolver_duda_monto`. Retirement shifts from 449+ to 450+.

Revision 8 (owner amendment, 2026-12-04): amounts bind to the part of the card, Zelle account or phone they arrive next to; one amount never splits; no part is ever created from an amount (no candidate -> the draft total or a doubt); amounts and datums of one burst pair in the customer's order and the `monto` datum records `pareo` (`same_message` for a paired datum, `later_single` for the single/ordered candidate); an amount on a part that already carries one is rejected `amount_already_set`, and an amount whose candidate parts are all claimed by other amounts of the burst is rejected `amount_not_bound`. New F1 migration 450. Retirement shifts from 450+ to 451+.

Revision 9 (owner amendment, 2026-12-04): the amount reading follows the bound part's service — an explicit currency the customer wrote always wins; cards (`cuban_card`, `clasica`, `tropical`) prefer CUP, `zelle`/`efectivo_usd`/`mexico` prefer USD, `recarga`/`saldo`/`combo`/`visa` only GYD. A bare number written next to a card binds CUP only; when the CUP reading is not valid the amount stays doubtful (the pre-450 ASKS shape) and never takes a GYD reading that contradicts the service. The second pass pairs each datum with the amount written closest to it (ties go to the amount after the datum), so an earlier unpaired amount cannot claim a part before the adjacent one. A second Zelle part with an account already present is a data problem surfaced as a doubtful datum naming the existing part, never silently merged. New F1 migration 451. Retirement shifts from 451+ to 452+.

Revision 10 (owner amendment, 2026-12-04): `zelle_nombre`/`nombre` items are deferred like amounts — after the burst's datums have their parts, a name attaches to the part of the adjacent account (preceding or following); equal counts pair the i-th name with the i-th account in written order; an account in an earlier burst takes the oldest pending name; a name with no Zelle part stays a pending datum (`zelle_nombre_pending`), never attached to a card. When a `palabra` maps through `pedido_borrador_palabras_rol` to `recarga_target`/`saldo_target` and a loose number is present in the burst (or already registered with that role), the ingest creates the recarga/saldo part and attaches the number as `numero_recarga`; a number alone still creates nothing; the amount follows the existing adjacent-amount / remaining-deposit rules. New F1 migration 452. Retirement shifts from 452+ to 453+.

Revision 11 (owner amendment, 2026-12-04): a recarga/saldo `palabra` creates (or changes the service of) one empty waiting part, so the service intent survives across bursts and a phone in a later burst attaches through the waiting-part helpers. The later explicit word wins over the generic `card_contact` role and over an earlier recarga/saldo word: a loose number registered as `card_contact` moves to the part as `numero_recarga`, an empty waiting part of the other service is re-serviced, and any other empty waiting recarga/saldo part is removed. A number with no service word anywhere still creates nothing; the recarga/saldo amount rules are unchanged. Gate case `3567f3f1` has no `palabra` item at all (extractor/vocabulary gap: the word is not in the item stream and the vocabulary maps `recarga` singular), so it is outside the ingest's reach. New F1 migration 453. Retirement shifts from 453+ to 454+.

Revision 12 (owner amendment, 2026-12-04): the `3567f3f1` gap is the vocabulary, not the extractor. `itemsBorrador` matches the words of the vocabulary it receives; with the plural key added it emits `palabra 'recargas'` for the real text (the punctuation "a,su … recargas de 1 thausand para 360" does not swallow it). `pedido_borrador_palabras_rol` is extended, never replaced: `recargas` -> `saldo_target` (the plural in this real case means mobile saldo: three numbers, 1000 GYD each, approved part saldo 3000; mapping it to `recarga_target` would produce a recarga part and fail the approved saldo shape), `recargar` -> `recarga_target`, `saldo movil` -> `saldo_target`, `saldos` -> `saldo_target`, all current keys kept. The extractor's built-in default vocabulary carries the same variants and a vitest test covers the real punctuation. New F1 migration 454. Retirement shifts from 454+ to 455+.

Revision 13 (owner amendment, 2026-12-04): an amount reading whose `monto_gyd` exceeds the available money is impossible and is discarded, never clamped or scaled down. The available money is the verified deposit when one exists, else the draft's `total_gyd` (`_cerebro_borrador_disponible`). The reading helper takes the cap as an optional fourth argument and the ingestion passes it; a reading equal to the deposit is valid, one GYD over is not, the x1000 reading stays ("15" with a 20000 deposit is still 15000), and with no deposit and no total the behaviour is unchanged. If every reading is discarded, the amount follows today's rejection/pending path, never a silent zero. The edit appliers keep their existing `sum_exceeds_deposit` contract (they call the helper with the default NULL): capping them changed the established 440 assertion error code, so that is left for a separate slice. New F1 migration 455. Retirement shifts from 455+ to 456+.

Revision 14 (owner amendment, 2026-12-04): the second amount pass claims the nearest **free** datum part before rejecting `amount_already_set`; only when no free datum remains does it reject. This is the "the amount written next to the free datum wins" rule: a part already carrying an amount never stops an amount whose nearest datum is still free (301d615f: the 200 written next to the free account reaches it; the template amount that was bound first is the one rejected). A repeated card datum reuses its existing active part instead of creating a second `cuban_card` part (6a938693: four card datums for three cards, the extra part born at the repeated 0002). The missing 59900001 item in 6a938693 is an extractor gap (the phone is in the customer text but no `celular` item was emitted) and the D1 oldest-card rule is unchanged; the fix does not paper over the output. New F1 migration 456. Retirement shifts from 456+ to 457+. Observation from gate 10 (recorded, not fixed here): the 455 above-deposit cap does not act when the deposit is verified AFTER the amount arrives — 6f940adc still ends with a 360000 GYD part against a 1000 deposit because at ingest time there was neither a verified deposit nor a draft total, so the available money was NULL. Re-evaluating the cap when a deposit is attached is a separate slice.

Revision 15 (owner amendment, 2026-12-04): a declared amount that arrived before any datum travels to its later part. Amounts that belong to a Zelle contact template (more amount items than account items in the same message) never bind or displace a part and are rejected `template_amount`; after the burst's real amounts, when exactly one active service part has no amount and the draft has one current unbound doubtful monto (its candidatos name no part), that amount binds to the free part with its original figure and currency, the doubt is resolved, and the sum check still applies. Two free parts keep the amount pending (ambiguous); a part already carrying a customer amount is never overwritten. The remaining-deposit assigner keeps the draft total's original figure/currency when the assigned remainder equals the total. When a deposit becomes verified, `_cerebro_borrador_revalidar_montos` clears any part whose amount exceeds the available money (discard, never clamp; its current monto datum is superseded) and `_cerebro_borrador_tras_verificacion` calls it on the deposit-attachment path before the mode gate, so the invalidation also happens outside activo; a legitimate amount inside the deposit is untouched. New F1 migration 457. Retirement shifts from 457+ to 458+.

Revision 16 (owner amendment, 2026-12-04): an amount that became a part's amount is no longer the draft's total. `_cerebro_borrador_limpiar_total(borrador, monto)` clears `total_gyd`, `total_original`, `total_moneda`, `total_tasa` and `total_evento_id` when `total_gyd` equals the amount just bound; the ingestion calls it after a customer amount binds to a part and after the 457 deferred amount binds, and the remaining-deposit assigner calls it after filling a part with the remainder. A stated total that no part consumed (a different figure) keeps its total; a draft whose parts consume the deposit exactly ends with `total_gyd` null or the deposit, never a stale figure; the deposit is never invented as a total. New F1 migration 458. Retirement shifts from 458+ to 459+.

Revision 17 (owner amendment, 2026-12-04): when every active part is complete (amount plus required data) and their sum equals the available money (verified deposit, else the draft total), a `total_gyd` that differs from that sum is stale and is cleared with its original/tasa/event fields. `_cerebro_borrador_limpiar_total_coherente(borrador)` performs the check and reuses the 458 `_cerebro_borrador_limpiar_total`; it runs at the top and after the fill of `_cerebro_borrador_asignar_total`, which the ingestion and the edit path call, so the final state is checked even when no part waits for an amount. A draft with incomplete parts or a sum that differs from the available money is untouched (the real surplus stays visible); the deposit is never set as a total. New F1 migration 459. Retirement shifts from 459+ to 460+.

Revision 18 (owner amendment, 2026-12-04): the role vocabulary gains the card-variant words customers write — `clasica`, `clásica`, `tropical`, `efectivo`, `efectivo usd`, `efectivo en dolares` — mapped to `clasica_target`/`tropical_target`/`efectivo_usd_target` (the existing `_target` convention, no parallel vocabulary). When a card part is created in the same burst that carries one of those words, its `servicio` is that variant instead of `cuban_card`: the first variant word in the burst order decides; only at creation (a repeated card that reuses its part never overrides a service already set); the scan feeds only the `tarjeta` branch, so a variant word never retypes a Zelle account or another datum family; and a variant word with no card datum in its burst creates no part (the 453 waiting-part pattern stays recarga/saldo-only). The extractor's built-in default vocabulary mirrors the same keys for replays without the DB config. New F1 migration 460. Retirement shifts from 460+ to 461+.

Revision 19 (owner amendment, 2026-12-04): a card-variant word persists across bursts as a waiting intent part, the same mechanism 453 uses for recarga/saldo. The word creates or re-services an empty waiting card-variant part (`clasica`/`tropical`/`efectivo_usd`; a later explicit variant word wins); the datum the service requires names it later — the card for `clasica`/`tropical`, the phone for `efectivo_usd` — and that datum consumes the intent, which then does not leak onto a second card or phone unless the customer repeats the word. A repeated card still reuses its part (456); a part carrying data or an amount is never re-serviced (which also keeps an agent-edited named part untouched); and the 460 same-burst naming (word after the datum) consumes its word so no second intent is created. Because the word alone now leaves a waiting intent part with no datum, the 460 assertion is adjusted to check "no named datum part" instead of "zero parts". New F1 migration 461. Retirement shifts from 461+ to 462+.

Revision 20 (owner amendment, 2026-12-04): a waiting intent part is a placeholder for the datum that will arrive, not a separate order line. The datum of the family (card for `clasica`/`tropical`, phone for `efectivo_usd`) moves into the oldest waiting intent — which may already carry an amount — and the part keeps the intended service; any other waiting intent of that family is marked `removed`. A part that already carries its datum is never merged. An intent that never receives a datum stays a single incomplete part (the word does not duplicate it) and a later different variant re-services it, as 461 already did. New F1 migration 462. Retirement shifts from 462+ to 463+.

Revision 21 (owner amendment, 2026-12-04): a value already current in the draft is never inserted again. `_cerebro_borrador_registrar_dato` finds the existing current datum for `celular`/`tarjeta`/`zelle_cuenta`: on the intended part -> no-op; with no merge target -> it stays attached; with a different target -> the oldest part keeps it, otherwise the row moves to the target after the target's current datum of the same field is superseded (`cerebro_borrador_dato_actual`). The doubtful duplicates (the 451/452 Zelle doubt, the D1 duplicate-phone doubt) and a `duplicado_confirmado` phone keep their paths. The efectivo/celular search also accepts the intent that already carries the same phone, so the 462 merge keeps the oldest part and removes the extra intents. Covered indexes: `cerebro_borrador_celular_unico` (the crash) and `cerebro_borrador_dato_actual`; there are no card/account unique indexes on the datum table. New F1 migration 463. Retirement shifts from 463+ to 464+.

Revision 22 (owner amendment, 2026-12-04): a later explicitly stated amount supersedes the same part's earlier customer amount when it arrives in a later message. The target is the amount's own part (never across parts); the part keeps `monto_origen='customer'` with the later message provenance and the old monto datum is versioned. A template figure (457) or a same-message sibling amount cannot supersede; an invalid reading (below the service minimum, above the available money, impossible multiple) keeps the earlier figure and is reported; a sum-exceed restores the earlier figure instead of nulling the part. A standalone figure is unambiguous only when exactly one active part carries an amount; with several parts the adjacency/free-datum pairing (456) decides. The 456 §3 and 457 §3 assertions are adjusted: a later amount may bind the paid part or keep the old `amount_already_set` rejection, and no part loses its amount. New F1 migration 464. Retirement shifts from 464+ to 465+.

Revision 23 (owner decision, 2026-12-04): the 464 later-figure supersede is REVERTED after gate 19 (run 19), net-negative. `ROLLBACK-464` restored the pre-464 ingestion on staging (`cerebro_borrador_ingerir` hash back to `69fd6c77946d575c4be3f6a2ecd4e7f9`). Reasons: it regressed `eb1e2fcf` (RIGHT -> WRONG: the 150 bound instead of the 50/100 split) and `5ad0a395` (RIGHT -> WRONG: 13000 GYD read as 13000 USD -> 3185000), silently changed `4fb8c848`'s amount from 90000 to 6270126, and fixed neither target (`b93fe1c3` still 50000; `6eda4396` gained an unexpected `numero_recarga`). The 464 migration, rollback and assertion remain in the tree for the audit and must not be re-applied; the 456 §3 / 457 §3 assertions keep the lenient acceptance of both behaviors.

## Technical Approach

The draft lives in Postgres and owns every rule. n8n and the agent only PROPOSE edits; the database validates, logs and applies them, then renders the result.

1. `Snapshot final` keeps its single output item (every downstream node uses `.first()`) and adds one field `borrador_items`: an ordered array of `(evento_id, wamid, ts, orden, origen, tipo, valor, moneda?)` built per customer message (text, vision reading, audio transcript). Item kinds: `tarjeta`, `celular`, `zelle_cuenta`, `zelle_nombre`, `monto` (bare amounts with an optional currency word), `palabra` (role/service words) and `correccion` (correction hint: a card last-4 named next to a datum, spec agent-surface "correction hint"). Amounts, words and correction hints are SIGNALS; they never become data by themselves.
2. A new Postgres node `Pedido borrador` runs right before `Merge beneficiario` (inputs: `Comprobante nuevo?` false branch and `Cruzar deposito con MMG`). It calls `cerebro_borrador_ingerir(conv, items, exec)`, which, under the per-conversation lock, resolves number roles, applies D1 pairing in message order against the persisted draft, interprets amounts, and returns the rendered draft. Only in mode `activo` (global or canary) does it also call the writer for complete parts when a verified deposit exists (F1: not while the bot is silent; F2: also while silent). In `sombra` it OBSERVES only: it writes draft tables and events, never operations, recipients or recarga/saldo numbers. It sits upstream of the Decisor, so it runs on the agent route AND the silent route.
3. The Decisor reads `$('Pedido borrador')`; when the mode is `activo` it appends the rendered draft table plus one instruction line and skips the beneficiary/reparto prose chain. Otherwise it behaves exactly as today.
4. A new agent tool `editar_pedido` calls `cerebro_borrador_editar_texto(conv, ediciones, exec)` for semantic edits.
5. `cerebro_registrar_envio` stays the ONE writer. Its body becomes the internal `_cerebro_escribir_envio(conv, partes, actor, exec)`; the public function reads the draft (not the model's plan) when the mode is `activo`. The 3 positional slots of `cerebro_guardar_reparto` are replaced, on this path only, by an N-ary structured recipient writer.
6. A panel deposit verification (`crm_verificar_deposito`, `crm_forzar_verificacion`) and the late MMG re-cross trigger the same writer immediately through an audit trigger, under the same lock, EVEN WHEN THE BOT IS SILENT (a human verifying implies the bot could not).
7. Single writer per conversation (owner decision round 3): for a conversation in mode `activo` the draft (through `cerebro_registrar_envio`) is the ONLY writer of recipients and operations. Every legacy recipient writer (`Merge beneficiario` upsert into `cerebro_beneficiario_parcial`, `cerebro_guardar_beneficiario_auto`, `cerebro_guardar_beneficiario`, `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_zelle_auto`, `cerebro_capturar_en_silencio`) no-ops for that conversation (migration 443, decision "Single-writer guard"). In `sombra`/`off` only legacy writes.
8. A mode flag in `cerebro_config` (`off | sombra | activo`, plus a per-conversation canary list) drives a strangler rollout gated by a stratified historical replay on staging (see Migration / Rollout).

## Architecture Decisions

### Decision: Draft as normalized tables plus an append-only event log

**Choice**: `cerebro_borrador` (one row per draft, one OPEN per conversation by partial unique index), `cerebro_borrador_parte` (parts), `cerebro_borrador_dato` (one row per datum version, with state, role, provenance and supersede marker), `cerebro_borrador_evento` (edit log; unique idempotency key per conversation).
**Alternatives considered**: a jsonb document per conversation (like `cerebro_servicio_resuelto.partes`); arrays in `cerebro_beneficiario_parcial`.
**Rationale**: per-datum provenance, supersede history and the duplicate-phone backstop need row-level constraints and indexes; a jsonb blob cannot enforce "one current value per (part, field)". The event log gives replay safety (`duplicate_edit`) and traceability.

### Decision: Rules live in SQL; n8n and the agent only propose

**Choice**: all validation inside `SECURITY DEFINER` plpgsql functions. Every function that reads-then-writes the draft or materializes takes `pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || conv, 0))` first: ingestion, edit, writer, panel trigger (spec: per-conversation lock). The lock is transaction-scoped and re-entrant, so nested calls (ingest -> writer) do not self-block, and other conversations are never blocked.
**Alternatives considered**: pairing in the Snapshot Code node; pairing in the Decisor (tried twice, failed in production); a row lock on `cerebro_borrador` (does not cover the existing writers).
**Rationale**: the DB is the only component that sees the persisted draft across bursts; the shared key serializes the draft with the existing writers (resolver, registrar_envio, recipient writers), which already use it. Lock order is always advisory lock first, then row locks.

### Decision: `Snapshot final` adds a field instead of emitting several n8n items

**Choice**: one item, new field `borrador_items`. Existing `tarjeta`/`celular`/`multi_beneficiario`/`correccion` fields stay untouched until retirement.
**Alternatives considered**: one n8n item per datum.
**Rationale**: multiple items would execute the deposit and destination nodes N times; a field is backward compatible and lets shadow mode run with zero behaviour change.

### Decision: Ingestion node placed before `Merge beneficiario`; failure policy by mode

**Choice**: `Comprobante nuevo?` (false) and `Cruzar deposito con MMG` connect to `Pedido borrador`, which connects to `Merge beneficiario`. `alwaysOutputData: true`, `onError: continueErrorOutput`. The error output goes to a small branch `Fallo pedido borrador` (see Failure policy).
**Alternatives considered**: after `Merge beneficiario` (breaks `Beneficiario completo?`, which reads `$json`); inside `Contexto conversacion` (differs between environments and is very large).
**Rationale**: `Merge beneficiario` reads only named references, so inserting before it changes nothing downstream; after the deposit nodes the ingestion already sees a deposit registered in the same burst (owner decision 1).

### Decision: Failure policy — data oddities ask, only technical failure goes to a human

**Choice**:
- Data oddities never raise. Unreadable value, unexpected format, unknown item kind, contradictory signals: the item is logged and either rejected with a reason or stored as `doubtful` (shown in `dudas`), and the agent asks. No routing, no alert.
- Technical failure = an exception escaping `cerebro_borrador_ingerir` / `cerebro_borrador_editar` (DB unavailable, internal error, constraint violation). The function does not catch it, so the transaction rolls back and no partial draft change is persisted.
- n8n error branch `Fallo pedido borrador` (Code node, then Postgres node `Registrar fallo borrador`):
  - mode `sombra` / `off`: log only — `SELECT cerebro_borrador_registrar_fallo(conv, exec, 'ingesta', left(error,300), false)`; the flow continues to `Merge beneficiario` (legacy behaviour, zero change).
  - mode `activo`: `cerebro_borrador_registrar_fallo(..., true)`, which calls the existing hand-off `cerebro_registrar_derivacion(conv, 'Fallo tecnico del pedido en borrador', ...)` (the same function the `derivar_humano` tool uses; signature `(uuid, text, text, boolean)`, read live with `pg_get_functiondef` before WU9) and inserts a `notifications` row of new type `pedido_borrador_fallo` for owners/admins (same shape as `cup_alertar`). The agent is skipped for that execution.
  - If the DB itself is unreachable, the Postgres node also fails; the execution ends in error and the existing n8n execution-error monitoring applies (the customer is answered by a human). This is the only case without a DB alert row.
- `editar_pedido` (tool): the text wrapper catches nothing either; the n8n tool error reaches the agent as a tool failure and the prompt section says "si editar_pedido falla, deriva con derivar_humano".
**Alternatives considered**: fail-open in `activo` (the bot would answer with no recipient context once the legacy path is retired); routing on any rejection (floods operators with data questions the bot can ask).
**Rationale**: owner decision F; matches spec "Data oddities mark the datum, only real technical failure goes to a human".

### Decision: Number roles before D1

**Choice**: a loose Cuban mobile has role `null` until one is assigned: `card_contact`, `recarga_target`, `saldo_target`. `_cerebro_borrador_rol_numero(borrador, item, contexto)` evaluates, in order:
- (a) an active `recarga` part whose numbers are incomplete (fewer than `cerebro_recarga_unidades(monto_gyd)`, or none when the amount is unknown) or an active `saldo` part without its number: role = that service's target, owner = the OLDEST such part. If both a recarga and a saldo part wait -> `doubtful` (options: both parts).
- (b) role words (`palabra` items) in the same customer message or the adjacent ones (previous/next customer message by `(ts, evento_id)`): `recarga`, `promo`, `para recargar` -> recarga; `saldo` -> saldo; `tarjeta`, `telefono de la tarjeta`, `beneficiario` -> card_contact. Vocabulary lives in `cerebro_config` key `pedido_borrador_palabras_rol` (jsonb), not in code.
- (c) amounts (`monto` items) in the same/adjacent message: equal to a whole multiple of the live promo price (`cerebro_promo_vigente().precio_gyd`, else `cerebro_promo_proxima()`) -> recarga; a whole multiple of `cerebro_saldo_precio()` AND below the cuban_card minimum -> saldo (the 343 rule, generalized). An amount matching both -> contradictory.
- Conflicts between signals (owner decision 2026-12-03, spec order-draft-pairing as amended): all of (a)-(c) are evaluated; if they point to the SAME role, that role is applied; if any two point to DIFFERENT roles (e.g. the word "recarga" next to an amount that is a saldo multiple), the number is `doubtful`, nothing attaches, and the bot asks naming the options; the event `signal_conflict` is logged (visible in the replay and health reports). `doubtful` also arises from a contradiction inside one signal (words naming two roles; an amount matching both recarga and saldo) and from (e). Revision 3 briefly let the word win; that was superseded by the owner's rule "si las señales se contradicen, se pregunta".
- (d) only when (a)-(c) decide nothing: D1 card pairing (next decision).
- (e) a role from (b)/(c) is applied only if the draft has, or the same message creates through amount interpretation, a part of that service lacking its number. Otherwise: if there is a card candidate for D1 -> `doubtful` (options: the role and the candidate cards, spec "Contradictory signals"); if there is no candidate -> the number is held pending with that role and attaches when such a part appears.
A number NEVER creates a part, never creates an operation, and a recarga/saldo target never yields a `cuban_card` part (enforced again by the writer, 436 check 2 "a phone of a card recipient is never a recarga number" plus a new check: a part whose card datum is absent is never materialized as a card service).
**Alternatives considered**: D1 first, roles as corrections (recreates the production failure where a promo number became a CUP card); asking for every loose number (too many questions).
**Rationale**: owner decision A; spec "A loose number has no owner until a role is assigned".

### Decision: D1 card pairing in message order, with the later-card rule

**Choice**: items sorted by `(ts, evento_id, orden)`. For a number whose role is `card_contact` or undecided after (a)-(c):
1-2. Candidates = card parts lacking a phone whose card datum arrived before the number OR in the same message as the number (a card and a phone in one message count as "arrived before" for that phone). Attach to the OLDEST candidate by `(ts, evento_id, orden)` (spec order-draft-pairing "Oldest card lacking a phone wins"), never to the nearest: an older card still lacking a phone wins over the card in the same message. `pareo = 'same_message'` when the chosen card is in the number's message, else `earlier_oldest`. If the two oldest candidates come from ONE vision reading (several cards in one image, `orden` carries no reliable order) -> `doubtful` with both as candidates.
3. No earlier or same-message candidate: the number is stored loose (`parte_id NULL`, `rol NULL`, `pendiente = true`) and is shown as "phone N: owner pending". It is re-evaluated on every later ingestion:
   - exactly ONE card lacking a phone arrived after it and no other signal contradicts -> attach to that card, `pareo = 'later_single'`;
   - two or more cards lacking a phone arrived after it -> `doubtful`, candidates = those cards (plus the recarga/saldo option when one exists).
   - Burst invariance: a `later_single` attachment is provisional while its part is not materialized. When a second later card arrives, the provisional attachment is superseded and the number becomes `doubtful` — the same final state as when both cards came in one burst. If the part was already materialized (a verified deposit arrived in between), the attachment stands (materialized data changes only by explicit edits) and an event `later_card_after_materialization` is logged for the shadow report.
4. A card that already has a phone is never a candidate; a `confirmed` datum is never replaced by pairing; admin/agent recipients are never overwritten (`protected_recipient`).
**Alternatives considered**: "waits and attaches to the next card" (revision 1; silently guesses when the number precedes two cards, rejected by the owner); doubtful whenever 2+ candidates exist (contradicts D1 for earlier cards).
**Rationale**: reproduces c4606f95 (phone before photo B -> card A) and 4afda26a (pending phone -> older card) deterministically; matches amended spec "A phone with no earlier card waits" and "Number before two later cards is doubtful".

### Decision: Amount interpretation by service minimums as signals; frozen unit contract

**Choice**: the draft stores every amount in GYD (`monto_gyd`), plus the customer's original figure and unit for provenance. Interpretation in `_cerebro_borrador_lecturas_monto(p_valor numeric, p_moneda text, p_servicios text[])`:
1. Enumerate readings `(moneda, servicio, monto_gyd)`: currencies = the stated one, else `GYD`, `CUP`, `USD`; plus the x1000 reading in GYD for values below 1000 ("15" = 15,000). Services = the target part's service, else the services present in the draft, else all services. Invalid pairs are skipped (CUP only with `cuban_card`; USD only with `clasica`, `tropical`, `zelle`, `efectivo_usd`, `mexico`; recarga/saldo/combo/visa only GYD).
2. Convert with LIVE rates (same rules the system already uses forward, inverted):
   | Reading | `monto_gyd` | Source |
   |---|---|---|
   | GYD | value | - |
   | CUP (cuban_card) | `ceil(value / crm_tasa_vigente('gyd'))` | 224 forward is `round(gyd * rate)` |
   | USD clasica/tropical/mexico | `value * crm_tasa_vigente('usd')` | 224/277 forward `floor(gyd / rate)` |
   | USD efectivo_usd | `value * crm_tasa_vigente('efectivo')` | 188 |
   | USD zelle | `value * cerebro_tasa_zelle(value)` | 215 tiers |
   A missing rate makes the reading non-computable: the amount is kept in its original unit with `monto_gyd NULL` and the part lists "monto en GYD" as missing (never guessed).
3. Discard impossible readings: `monto_gyd < _cerebro_minimo_servicio(servicio)`; recarga requires a whole multiple of the promo price; saldo requires a whole multiple of `cerebro_saldo_precio()` (`cerebro_saldo_paquetes` not NULL).
4. Exactly one reading left -> apply. Several left with the SAME currency but different services and the part has no service -> apply the amount (currency is decided), service stays missing. Otherwise -> amount `doubtful`, `dudas` lists the readings, nothing changes.
5. None left -> rejected `below_service_minimum` (part keeps no amount; the bot asks).
Frozen per amount: `monto_original`, `moneda_original`, `tasa` (NULL for GYD), `tasa_at`, `monto_evento_id`, `monto_origen` (`customer` | `quote` | `total`). The GYD figure is what the writer uses (`quoted_source_amount` is GYD); destination amounts keep being recomputed by `crm_calcular_monto_destino` with live rates, so a rate change between edit and deposit only affects the destination figure, never the GYD the customer must deposit.
**Service minimum helper**: `_cerebro_minimo_servicio(p_servicio text, p_personas int DEFAULT 1) RETURNS numeric` reads the SAME config keys and fallbacks as `cerebro_minimo_gyd(op)` (307 shape): `minimo_gyd_cup` (cuban_card), `minimo_usd_clasica`/`minimo_usd_tropical`/`minimo_usd_zelle` x `crm_tasa_vigente('usd')` with `minimo_gyd_clasica`/`minimo_gyd_tropical`/`minimo_gyd_usd`/`zelle_minimo_gyd` fallbacks, `cerebro_minimo_efectivo_gyd()` (efectivo_usd), `minimo_gyd_mexico` (mexico), recarga = `coalesce(promo vigente price, promo proxima price, minimo_gyd_recarga)` (resolver 307 rule: a recarga needs a promo), saldo = `cerebro_saldo_precio()`, combo = 25000 x personas, visa = 5000 x personas (literals today in `cerebro_minimo_gyd`, no config key). `cerebro_minimo_gyd` is NOT redefined in this change (blast radius); a parity assertion compares both for every service on fixtures, so drift fails the suite. Follow-up after retirement: `cerebro_minimo_gyd` delegates to the helper.
**Where sum vs deposit is enforced**: `_cerebro_borrador_verificar_suma(p_borrador uuid) RETURNS jsonb` is called by `cerebro_borrador_editar` and `cerebro_borrador_ingerir` after each amount-changing op inside a per-op subtransaction (`BEGIN ... EXCEPTION`): if `sum(active parts monto_gyd) > deposit.monto_gyd` (verified deposit present) the op is undone and rejected `sum_exceeds_deposit`; if lower, the op is accepted and the difference is rendered as surplus (`sobrante_gyd`) and as an explicit pending item.
**Alternatives considered**: storing the customer's unit and converting at materialization (the amount the customer must deposit would move with the rate); asking whenever the unit is missing (owner: ask only if several readings remain).
**Rationale**: owner decision B; 420 (minimums are signals, never stored amounts); generalizes 343.

### Decision: A service part with no declared amount takes the remaining deposit (Revision 4)

**Choice**: `_cerebro_borrador_asignar_total(borrador)` (migration 446) fills the amount of the single active part that has a known service and no `monto_gyd` with the remaining verified deposit: `deposito_gyd - sum(monto_gyd of the other active parts)`, read through `_cerebro_borrador_tiene_deposito`. It writes `monto_origen='total'`, `monto_original`, `moneda_original='GYD'`, `tasa=1` and `monto_evento_id=NULL`, and only when the remainder is positive and reaches `_cerebro_minimo_servicio(servicio, personas)`. Otherwise it writes nothing and reports `sin_borrador` (no open draft), `nada_pendiente` (no amountless service part), `varias_partes_sin_monto` (a split with two or more amountless parts is genuinely ambiguous and is never guessed), `sin_deposito` (no verified deposit), or `below_service_minimum` (the deposit does not reach that service minimum). It is idempotent: a part carrying any amount, including `'customer'`, is never touched, so a second call changes nothing. `cerebro_borrador_ingerir`, `cerebro_borrador_editar` and the materializer entry (`cerebro_registrar_envio`, the panel/deposit path) call it once, after their item/edit loop and before the render / the materializable-parts list, in the same transaction. It never creates or closes a draft and never touches a part whose `estado <> 'active'`.
**Rationale**: owner's rule — "if the client sends 15,000 GYD and then a Zelle account, the whole 15,000 goes to that account: there is nothing to ask. The error case is when the deposit does not reach that service's minimum. The surplus question only exists when the client himself said a figure and money is left over." Asking is reserved for a stated figure that leaves money over, or a deposit below the service minimum.

### Decision: An amount with no service is the draft total; a pending amount is not a surplus (Revision 5)

**Choice**: an ingestion amount item that binds to no service (no service part to fill) writes the DRAFT total — `total_gyd`, `total_original`, `total_moneda`, `total_tasa`, `total_evento_id` — instead of creating a `cerebro_borrador_parte` with `servicio NULL`. An amount that binds to a part (the reading resolves to a service or updates an existing part) keeps the pre-447 behaviour byte for byte. `_cerebro_borrador_asignar_total` takes its pool from the verified deposit when there is one, otherwise from the draft total; when both exist the deposit wins for the assignment, and the disagreement follows today's rules — bound parts still pass through the existing surplus / `sum_exceeds_deposit` checks and no new reason code is introduced. The render (`cerebro_borrador_ver`) no longer prints `sobrante ...: destino pendiente` when the gap exists because an active service part is still waiting for its amount: it prints `parte N: monto pendiente, minimo <GYD>` (the service minimum) when the available amount does not reach that minimum, and keeps the existing `parte N: monto` line. It keeps the surplus line when no service part awaits an amount (the client stated the figures, the parts are complete, and money is genuinely unassigned).
**Rationale**: completes the owner's rule — the amount-first order ("15,000 GYD, then the Zelle account") ends as one part of 15,000 with nothing to ask, and a deposit that does not reach the service minimum asks for the missing amount, not for a surplus that belongs to a part waiting for its figure.

### Decision: Amounts bind to the part of the adjacent datum, in the customer's order (Revision 8)

**Choice**: `cerebro_borrador_ingerir` defers the amount items until every datum of the burst has its part. The part of an amount is chosen in this order: (1) when the burst has the same number of amounts and datum parts (a card, a Zelle account or a phone attached to a part), the i-th amount pairs with the i-th datum part in the order the customer wrote them; (2) otherwise each datum claims the first amount after it, else the nearest amount before it; (3) an amount with no datum of its own takes the nearest datum before it in the burst, and a datum with no part (a loose phone) blocks that scan. The amount then takes the first valid reading for that part's service, so the x1000 GYD reading next to a USD Zelle amount no longer forces a doubt. With no datum at all: one amount and one active part binds; several amounts with the same number of amount-less candidates bind in position order; otherwise the 448 rule applies (doubt when a candidate service part exists, draft total only when no active service part can take it in one currency). A bound amount writes the part (`monto_origen='customer'`) and a current `monto` datum with `pareo='same_message'` (paired datum) or `'later_single'` (single/ordered candidate without a datum). An amount that reaches a part already carrying an amount is rejected `amount_already_set`; an amount whose candidate parts are all claimed by other amounts of the burst is rejected `amount_not_bound`. No part is ever created from an amount.
**Rationale**: gate run 4 (`4e045d94`, `3a3dff61`, `f6e97f28`, `286ade26`, `cdfd8e18`): amounts next to an account or card must bind there, a single amount must never fill one part while the split stays doubtful, and an amount with no candidate must not create a phantom part. Doubtful amounts still block the assigner (448/449).

### Decision: The reading follows the part's service; duplicate accounts are surfaced (Revision 9)

**Choice**: the new helper `_cerebro_borrador_lectura_parte(valids, servicio, moneda)` selects the reading for a bound part: an explicit currency the customer wrote always wins; `cuban_card`/`clasica`/`tropical` prefer CUP then GYD; `zelle`/`efectivo_usd`/`mexico` prefer USD then GYD; `recarga`/`saldo`/`combo`/`visa` only GYD. The helper only chooses among the readings `_cerebro_borrador_lecturas_monto` already validated (every validity and minimum rule is unchanged). In ingestion, a bare number written next to a card binds only when the chosen reading is CUP; when the CUP reading is not valid the amount stays doubtful naming the card (the pre-450 ASKS shape, `0d806ebf`) instead of taking a GYD amount that contradicts the card's service. A no-adjacency card bind keeps the existing GYD fallback (447 case 5), and an explicit GYD always binds GYD. The second pass pairs each datum with the amount written closest to it (ties go to the amount after the datum), so the amount written next to a datum wins and an earlier unpaired amount cannot claim that part first (`3a3dff61`'s 200/50 shape). A `zelle_cuenta` item whose account is already present in a current datum is registered as a doubtful datum (`duplicate_zelle_account`) naming the existing part; the draft surfaces it and the assigner waits, and the two parts are never silently merged (`f6e97f28`).
**Rationale**: gate run 4 after 450: a card took a GYD reading when its destination was CUP (`0d806ebf`), an earlier unpaired amount claimed the part of the adjacent amount (`3a3dff61`), and duplicate Zelle accounts created extra parts without surfacing the data problem (`f6e97f28`).

### Decision: Deferred Zelle names and word+phone recarga/saldo parts (Revision 10)

**Choice**: `cerebro_borrador_ingerir` defers `zelle_nombre`/`nombre` items until every datum of the burst has its part. A name then attaches to the part of the adjacent account (preceding or following in the burst). When the burst has as many names as Zelle accounts, the i-th name pairs with the i-th account in written order; otherwise the closest account wins. A name whose account is in an earlier burst attaches to the oldest Zelle part still lacking a name. A name with no Zelle part in the burst or in the draft stays a pending `nombre` datum with `duda_motivo='zelle_nombre_pending'`; a `zelle_nombre` is never attached to a card, and a later Zelle account takes the oldest pending name. For recarga/saldo: when a `palabra` item maps through `pedido_borrador_palabras_rol` to `recarga_target`/`saldo_target` and the burst has a loose number (or one is already registered loose with that role), the ingest creates the part with `recarga`/`saldo` and attaches the number as a `numero_recarga` datum; the part joins the burst's datum map so an adjacent amount binds as usual, and with no amount the remaining-deposit assignment fills it when it is the only pending part. A number alone with no service word or role still creates nothing.
**Rationale**: gate run 6 (`ec4af808`, `1a080d1a`, `9ca1baf9`, `6fcdad25`, `14086649`): a holder name written before its account stayed loose and the part carried no name, and a recarga/saldo word plus a phone produced no service part at all.

### Decision: The recarga/saldo intent survives across bursts; the later explicit word wins (Revision 11)

**Choice**: when a `palabra` maps through `pedido_borrador_palabras_rol` to `recarga_target`/`saldo_target`, the ingest creates one empty waiting part for that service, or changes the service of an existing empty waiting recarga/saldo part when the word corrects it. Any other empty waiting recarga/saldo part is marked `removed`, so one request keeps one service and the later explicit word wins. A later phone in another burst finds the waiting part through `_cerebro_borrador_recarga_pendiente`/`saldo_pendiente` and attaches its number. A loose number already registered as generic `card_contact` (or with the same role) moves to the part as `numero_recarga`: the later explicit service word wins over the generic role. A number with no service word anywhere still creates no part, and the recarga/saldo amount rules are unchanged. Gate case `3567f3f1` carries no `palabra` item at all (the extractor emitted only amounts and phones), so the ingest cannot create the part; that is an extractor/vocabulary gap (the text word is not in the item stream and the vocabulary does not include the plural form), not an ingest defect.
**Rationale**: gate run 6 (`8345870a`, `6f940adc`, `3567f3f1`): the word and the phone arrived in different bursts, the phone's role helper only sees its own batch, and the 452 word branch required an already-loose number, so no recarga/saldo part was ever created.

### Decision: Extend the role vocabulary; the extractor already matches it (Revision 12)

**Choice**: `pedido_borrador_palabras_rol` gains `recargas` -> `saldo_target`, `recargar` -> `recarga_target`, `saldo movil` -> `saldo_target` and `saldos` -> `saldo_target` by merging into the existing JSON value; no current key is dropped or changed. The extractor is not changed in its matching logic: it scans the vocabulary it receives, and with the plural key it emits `palabra 'recargas'` for the real text. Its built-in default vocabulary is extended with the same variants for parity and covered by a vitest test on the real punctuation shape. Unknown words still map to nothing. The plural `recargas` maps to `saldo_target` because `3567f3f1` is the approved mobile-saldo shape (three numbers, 1000 GYD each); the coordinator's generic "plural -> recarga_target" wording and this real case conflict, and the real case wins. A plural Cuban-card recarga written as "recargas" would now be classified saldo; that is the risk of the mapping and is called out for the owner.
**Rationale**: gate run 6 `3567f3f1` had no `palabra` item because the extractor only emits words present in the vocabulary and the vocabulary had the singular `recarga` only; adding the plural key produces the item and the 453 cross-burst fix turns it into the saldo part with its number.

### Decision: A reading above the available money is impossible (Revision 13)

**Choice**: `_cerebro_borrador_lecturas_monto` accepts an optional fourth argument, the available money, and discards a candidate reading whose `monto_gyd` is above it with reason `exceeds_available` (never clamps or scales it). `_cerebro_borrador_disponible(borrador)` returns the verified deposit when one exists, else the draft's `total_gyd`, else NULL. The ingestion passes the available money; the x1000 reading is kept and also capped, so "15" with a 20000 deposit is still 15000 and a reading equal to the deposit is valid. When every reading is discarded, the ingestion follows today's path (the amount is rejected/pending and the part keeps its pending amount line), never a silent zero. With no deposit and no total, the argument is NULL and the behaviour is unchanged. The edit appliers keep their current 3-argument call (default NULL) and their `sum_exceeds_deposit` guard; capping them changed the established edit assertion's error code and is a separate decision.
**Rationale**: gate 8 (`6f940adc`, `83fccd19`, `0572853a`): the draft turned customer text and phone fragments into absurd GYD readings (360 -> 360000 against 1000; 2293445 against 12400) that the sum check either reverted with the wrong reason or could not stop against a draft total.

### Decision: Claim a free datum before amount_already_set; a repeated card reuses its part (Revision 14)

**Choice**: in the amount second pass, when the paired datum's part already carries an amount, the amount claims the nearest datum part of the burst that is still free (nearest by item position, ties to the following datum) and only rejects `amount_already_set` when no free datum remains. The free part's service drives the reading as usual. A `tarjeta` item whose normalized card value already exists as a current datum on an active part reuses that part; the new datum supersedes the old one there and no second `cuban_card` part is created. A `card_contact` phone is still paired by the unchanged D1 oldest-card rule; a missing phone item (6a938693's 59900001) is an extractor defect, not papered over by deduplicating the output.
**Rationale**: gate 10 `301d615f` (Zelle 200/50: the free account took the template 100/50 and the 200 was rejected) and `6a938693` (three cards/three phones: the repeated card 0002 created an extra part and the D1 rule paired the extracted phones to the wrong cards because 59900001 was not in the item stream).

### Decision: A declared amount travels to its later datum; the cap re-runs when the deposit is attached (Revision 15)

**Choice**: an amount that arrives before any datum stays a current doubtful monto (the 448 shape). Amounts that share a message with a Zelle account and outnumber the accounts in that message are the contact template's figures: they are rejected `template_amount` and never bind or displace. After a burst's real amounts, if exactly one active service part has no amount and the draft has exactly one current unbound doubtful monto (candidatos name no part), that amount binds to the free part with its original figure and currency, the doubt is resolved (`confirmed`, `later_single`, superseded) and the sum-vs-deposit check still applies; with two free parts the amount stays pending. A part already carrying a customer amount is never overwritten. The assigner keeps the draft total's original figure/currency when the remainder equals the total. When a deposit becomes verified, `_cerebro_borrador_revalidar_montos` clears every active part whose `monto_gyd` exceeds the available money (discard, never clamp) and supersedes its current monto datum; `_cerebro_borrador_tras_verificacion` calls it on the attachment path before the mode gate. A legitimate amount inside the deposit is untouched.
**Rationale**: gate 11 `e76fbebd` (the 200 arrived before the accounts and stayed unbound while the template 100/50 bound) and `ab8179b9` (the 360000 part was created before the 1000 deposit was verified, so 455's cap had nothing to compare against).

### Decision: A consumed total is cleared from the draft (Revision 16)

**Choice**: `_cerebro_borrador_limpiar_total(borrador, monto)` clears the five total fields when `total_gyd` equals the amount just bound to a part. The ingestion calls it after a customer amount binds (the amount post-pass) and after the 457 deferred amount binds; the remaining-deposit assigner calls it after filling a part with the remainder. A stated total whose figure no part consumed stays; a part binding a different amount does not clear it. Clearing never sets a total and never copies the deposit into it; a later ingest starts from a null total.
**Rationale**: gate 11 `4632d6be` and `0f204ada`: the parts and their sum were right, but `total_gyd` stayed 52000/26000 after the deferred amount became a part amount, so the comparator flagged a non-null total that differs from the deposit.

### Decision: A contradictory total is cleared from a completed, fully-consumed draft (Revision 17)

**Choice**: `_cerebro_borrador_limpiar_total_coherente(borrador)` returns 0 unless every active part is complete and their sum equals the available money (`_cerebro_borrador_disponible`: verified deposit, else the draft total). When that holds, a `total_gyd` that is not null and differs from the available money is cleared through the 458 `_cerebro_borrador_limpiar_total`. A total equal to the deposit is preserved; a sum below the deposit or an incomplete draft is untouched, so the real surplus remains visible. The check runs at the top and after the fill of the remaining-deposit assigner, which the ingestion and the edit path call; it therefore runs on the final state even when no part is waiting for an amount. The deposit is never written as a total.
**Rationale**: gate 13 `0f204ada`: four Zelle parts summing 65000 against a 65000 deposit, zero surplus, still carried `total_gyd` 26000 from two customer parts; 458 only cleared a total equal to the amount just bound, not one that contradicts the completed set.

### Decision: A card-variant word names the new card part's service (Revision 18)

**Choice**: the configured vocabulary adds `clasica`/`clásica` → `clasica_target`, `tropical` → `tropical_target`, and `efectivo`/`efectivo usd`/`efectivo en dolares` → `efectivo_usd_target`. At card-part creation, the burst's first variant word in item order sets `servicio` to `clasica`/`tropical`/`efectivo_usd` instead of `cuban_card`. The scan is confined to the `tarjeta` branch and to a new part: a repeated card reusing its part never overrides its service, a variant word never retypes a Zelle account, and a variant word with no card datum creates no part. The extractor's default vocabulary carries the same keys.
**Rationale**: triage of `24b8f9e5`: the customer wrote "Clásica", but no vocabulary key and no word→service path existed for card variants, so the card datum kept `cuban_card`.

### Decision: A card-variant word persists across bursts as a waiting intent (Revision 19)

**Choice**: a card-variant word creates or re-services an empty waiting card-variant part (`clasica`/`tropical`/`efectivo_usd`); the last explicit variant word wins. The datum the service requires consumes the intent: the card for `clasica`/`tropical`, the phone for `efectivo_usd`. A repeated card still reuses its part; a part with data or an amount is never re-serviced; the 460 same-burst naming consumes its word so it does not create a second intent; and after consumption a second card or phone stays the default (`cuban_card`/card_contact) unless the customer repeats the word. The 460 assertion now checks the word-alone case as "no named datum part" (the waiting intent part exists) instead of "zero parts".
**Rationale**: gate 15 `4fb8c848` and `b93fe1c3`: the word arrived in an earlier message than the card/phone, so 460's same-burst scan never named the part.

### Decision: The arriving datum merges into the waiting intent (Revision 20)

**Choice**: the waiting intent is a placeholder, not an order line. The datum of the family — the card for `clasica`/`tropical`, the phone for `efectivo_usd` — moves into the oldest waiting intent, which may already carry an amount; the part keeps the intended service and any other waiting intent of that family is marked `removed`. A part that already carries its datum is never merged; an intent with no datum stays a single incomplete part and a later different variant re-services it. The waiting searches no longer require `monto_gyd IS NULL`.
**Rationale**: gate 16: `4fb8c848` produced a `clasica 90000 GYD` sibling plus a `cuban_card` part, and `b93fe1c3` three `efectivo_usd` parts, because an intent that had received an amount was invisible to the waiting search.

### Decision: A repeated datum value never inserts a second current row (Revision 21)

**Choice**: `_cerebro_borrador_registrar_dato` looks up the existing current `celular`/`tarjeta`/`zelle_cuenta` with the same value. Same intended part -> no-op; no merge target -> the row stays attached; a different target -> the oldest part keeps the datum, otherwise the row moves to the target after superseding the target's current datum of that field (so `cerebro_borrador_dato_actual` still holds and `cerebro_borrador_celular_unico` never sees a second non-null row). Doubtful duplicates (451/452 Zelle, D1 duplicate phone) and `duplicado_confirmado` phones keep their paths. The efectivo/celular merge search accepts an intent that already has the same phone, so the oldest part keeps it and the extra intents are removed.
**Rationale**: gate 17, `b93fe1c3`: the merge put two 59900001 phones in one draft and the second insert violated `cerebro_borrador_celular_unico` (borrador_id, valor).

### Decision: A later figure supersedes the same part's earlier customer amount (Revision 22)

**Choice**: a later explicit amount supersedes the earlier customer amount of the same part. The target is the amount's part (the adjacency/free-datum pairing first; a standalone figure only when exactly one active part carries an amount). Templates (457) and same-message sibling amounts cannot supersede; an invalid reading (minimum/available/multiple) keeps the earlier figure and is reported; a sum-exceed restores the earlier figure. The part keeps `monto_origen='customer'` with the later provenance and the old monto datum is versioned. The 456 §3 and 457 §3 assertions now accept the later amount binding the paid part or the old `amount_already_set` rejection, without losing an amount.
**Rationale**: gate 18: `b93fe1c3` kept 50000 instead of the closing 58720, and `6eda4396` kept the "1" and never the later "3".

### Decision: Provenance validated against stored customer events

**Choice**: a datum is accepted only if its normalized value appears in a customer `session_events` row (`tipo='text'`, digits-normalized `contenido`) or a `cerebro_lecturas_vision` row of the same conversation within 24 h. Ingestion items carry `evento_id`/`wamid` and are checked directly. Agent edits carry values; the DB finds the newest matching event and stores it as provenance. Audio items are accepted from ingestion only, with `origen='audio'` (the transcript is not stored); the summary repeats them marked "(audio)" asking for confirmation, and a later customer text with the same value upgrades them to `confirmed`. Amount edits must match a number the customer wrote in 24 h (raw or x1000) or a quote the bot gave (`tool_execution_log`, 419 evidence).
**Duplicate-phone confirmation**: `confirmar_celular_duplicado` REQUIRES `mensaje_id` (a `session_events.id`). The render exposes `mensajes_cliente` (the customer messages of the current burst, max 5: id, time, first 80 chars) so the agent can cite one. The validator accepts only if that event is a customer message of the conversation (`text` or `audio`), at most 24 h old, and later than the moment the duplicate question was raised (`creado_at` of the `duplicate_phone_unconfirmed` datum). Missing id, foreign id, bot/operator message, or an event older than the question -> `not_customer_written`.
**Rationale**: prevents invented data and invented amounts (419 law, "no invented amount" fix); the agent never handles wamids, only the short ids the render gives it.

### Decision: `cerebro_registrar_envio` remains the single writer; plan input ignored in `activo`

**Choice**: extract the 436 body into `_cerebro_escribir_envio(p_conv, p_partes jsonb, p_actor, p_exec)`; `cerebro_registrar_envio(conv, plan, actor, exec)` keeps its signature, builds `partes` from the draft when the mode for the conversation is `activo` (a non-null plan is logged and ignored, `plan_ignorado: true`), and from `p_plan` otherwise. Ingestion, `editar_pedido` and the panel trigger call `cerebro_registrar_envio(conv, NULL, '<actor>', exec)`.
Recarga and saldo parts reuse the existing machinery unchanged: the part's `numero_recarga` data become `numeros_recarga` in the 436 part shape; `_cerebro_escribir_envio` calls `crm_registrar_numeros_recarga(conv, numbers, true, actor)` (recarga, 201/404) and `cerebro_registrar_numero_saldo(conv, number, actor)` (saldo, 435 / commit f6e1945c), and the 413 post-write checks stay. Combo and visa parts are tracked in the draft (service + amount) but are NOT materializable in F1 (the 416 refusal stays); their recipients keep `cerebro_combo_con_plan` / `cerebro_visa_con_plan`; their amounts join the split through 436's `cerebro_replanear_reparto` as today.
Materializable part = active, complete per service (436 per-service rules), no `doubtful` datum, `monto_gyd >= _cerebro_minimo_servicio(servicio)`, service not in (combo, visa), and its operation (if any) not locked.
**How a doubtful datum blocks its part (derivation, no extra column)**: a `doubtful` datum is always stored with `parte_id NULL` (DDL `CHECK (estado <> 'doubtful' OR parte_id IS NULL)`) and lists its target parts in `candidatos` (`[{"parte_id": ...}]`). `_cerebro_borrador_parte_completa(p_parte)` returns `completa = false` when (i) a required field of the service has no current non-doubtful datum ON the part (a doubtful phone is not on any part, so each candidate card part lacks its phone; `faltan` gets "celular (en duda)"), or (ii) any current (`reemplazado_en IS NULL`) doubtful datum of the draft has `candidatos @> jsonb_build_array(jsonb_build_object('parte_id', p_parte))` (this also covers a doubtful amount whose readings target the part; `faltan` gets "en duda: <campo>"). `_cerebro_borrador_partes_materializables` only returns parts with `completa = true`, so a doubtful datum can never be materialized nor make its candidate parts materializable; resolving it (`confirmar_dato`) supersedes the doubtful row and re-runs the writer.
**Alternatives considered**: a separate `cerebro_borrador_materializar` writer (two writers, against 419); rejecting the plan with `plan_input_not_supported` (would make the model loop).
**Rationale**: one writer, no signature change, behaviour parity for conversations not on the draft.

### Decision: Single-writer guard on legacy recipient writers (migration 443, F1)

**Choice**: helper `_cerebro_borrador_legacy_omitir(p_conv uuid) RETURNS boolean` = `_cerebro_borrador_modo(p_conv) = 'activo' AND coalesce(current_setting('cerebro.escritor_borrador', true), '') <> p_conv::text`. `_cerebro_escribir_envio` sets `set_config('cerebro.escritor_borrador', p_conv::text, true)` (transaction-local) on entry and clears it on exit, because the 436 body itself calls `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_beneficiario` and `cerebro_guardar_beneficiario_mexico` internally; the marker lets ONLY the draft writer through.
- Function guard: `cerebro_guardar_beneficiario_auto`, `cerebro_guardar_beneficiario`, `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_zelle_auto`, `cerebro_guardar_beneficiario_mexico` and `cerebro_capturar_en_silencio` are restated from `pg_get_functiondef` (same signature, owner, grants) with ONE added first statement: `IF _cerebro_borrador_legacy_omitir(p_conv) THEN` log a `signal` event `legacy_write_skipped` (key `leg:<function>:<exec>`) and return a no-op result of the function's own shape whose text is `legacy_skipped_order_draft`; `END IF`. Nothing else in the bodies changes.
- Table guard: `trg_parcial_borrador_guard` BEFORE INSERT OR UPDATE on `cerebro_beneficiario_parcial` returns NULL (row skipped, no error) when `_cerebro_borrador_legacy_omitir(NEW.conversation_id)`. This covers the inline upsert of the n8n `Merge beneficiario` node and the restore in `_cerebro_aplicar_servicio_base` (419) without editing them. `Merge beneficiario` then returns no row; WU11 verifies the node has `alwaysOutputData: true` (sets it if not) so `Beneficiario completo?` reads an empty item and takes its false branch.
- Shadow/off: the helper is false, legacy writers behave exactly as today, and the draft writes nothing to operations or recipients (Technical Approach 2; `cerebro_registrar_envio` in non-`activo` mode keeps the 436 plan path for the agent's call).
- `admin_locked_fields` stays respected: the guard only ADDS a no-op; the draft writer keeps the existing `admin_locked_fields ? 'beneficiaries'` suppression (`protected_recipient`).
- In F1, the bot silent route on an `activo` conversation therefore captures data only into the draft; operations are written by the panel hook (immediately on verification) or, from F2, by ingestion while silent.
**Alternatives considered**: skipping the legacy nodes in n8n by an IF on the mode (does not cover agent tool calls `gestionar_beneficiario` / `registrar_reparto_multiple` nor SQL callers, and leaves no DB-level test); a table trigger on the recipient tables (would also block the draft writer's own writes through the same tables); dropping the legacy functions now (no rollback window).
**Rationale**: owner decision round 3 (1): the draft is the ONLY writer for draft-handled conversations; the switch is per conversation because it reads the same mode helper as the canary list; a DB guard makes "legacy writes on a draft-handled conversation" a failing assertion.

### Decision: Deposit attached vs deposit verified

**Choice**: `_cerebro_borrador_tiene_deposito(p_conv uuid) RETURNS jsonb` returns `{adjunto, verificado, monto_gyd, holder_op}` over the conversation's operations with status not in (`completed`, `cancelled`) that are not linked to a part of an OTHER (closed) draft:
- `adjunto` (lifecycle) = any such operation with `_cerebro_op_tiene_dinero(op)` (281: `depositos_mmg` linked, not voided, not discarded; or a `remittance_operation_receipts` row).
- `verificado` (materialization) = any such operation with a `depositos_mmg` row `consumido_en IS NOT NULL AND anulado_en IS NULL AND descartado_en IS NULL`, or a `human_forced_verification` audit not superseded (352 rule).
- `monto_gyd` = sum of `quoted_source_amount` of the operations counted as verified (resolver 307 `dinero_gyd` rule).
**Rationale**: a receipt the customer sent keeps the draft alive (spec: deposit attached never expires), but operations are written only for a verified payment (spec scenario "deposit still unverified -> panel verifies -> writer runs").

### Decision: Panel verification triggers the writer immediately

**Choice** (migration 442):
- `crm_verificar_deposito(p_operation_id, p_items, p_notify)` (191) and `crm_forzar_verificacion(p_operation_id, p_reason, p_notify)` (192) are restated from `pg_get_functiondef` with ONE added first statement: take the conversation's advisory lock (`cerebro_servicio:<conv of the op>`) before any row lock. Lock order then matches the bot writers (advisory first, rows after), so no deadlock.
- `trg_borrador_deposito_verificado` AFTER INSERT on `remittance_admin_audit` WHEN `table_name = 'remittance_operations' AND action IN ('human_deposit_verification','human_forced_verification','automation_late_deposit_verification')` calls `_cerebro_borrador_tras_verificacion(op)`: resolves the conversation; returns if mode is not `activo` or no open draft exists. Bot silence (human pause, `Silencio admin`) does NOT gate this path: a human verifying the deposit implies the bot could not, so the hook materializes immediately even while the bot is silent (owner decision round 3 (2)). It takes the lock with `pg_try_advisory_xact_lock` (always true for the two panel functions, which already hold it; for the late re-cross, a busy lock logs `pending_materialization` and the next ingestion materializes); then calls `cerebro_registrar_envio(conv, NULL, 'automation:pedido_borrador_panel', NULL)` inside a subtransaction. Any exception is caught, logged as a `fallo` event and a `pedido_borrador_fallo` notification, and NEVER aborts the verification.
- No customer message is sent (the writer sends none; `customer_notice_muted_for` handling of the panel is untouched).
- Idempotency with bot calls: the writer compares part fingerprints (`huella`); whichever runs second reports `unchanged`.
**Alternatives considered**: wait for the next customer message (owner rejected); a panel (Next.js) second RPC call (misses other callers, needs a panel deploy); a trigger on `depositos_mmg` (misses forced verification and holds row locks before the advisory lock).
**Rationale**: owner decision C; spec "Deposit verified from the panel triggers materialization".

### Decision: N-ary recipient generation written structurally, full generation on change

**Choice**: card services with two or more parts go through `_cerebro_escribir_destinatarios(p_conv, p_op, p_filas jsonb, p_actor)`: same lock, same `_cerebro_servicio_verificar` gate, same `admin_locked_fields ? 'beneficiaries'` suppression and the same generation semantics as `cerebro_escribir_bloque_beneficiario` (new `block_index`, older generations `reemplazado`, the latest Zelle kept), but with structured rows (`position` 1..N, `source='order_draft'`). A new generation is written only when the fingerprint (`md5` of service, amount, card, phone, name per position) changes; unchanged -> no write, `unchanged`.
**Alternatives considered**: extending `cerebro_guardar_reparto` to N slots; per-row diff inside one generation.
**Rationale**: removes the 3-slot cap without breaking readers of "one vigente generation"; idempotent.

### Decision: Operation statuses that block draft edits ("paid")

**Choice**: an edit touching a part whose operation status is `transferring` (money is being paid out), `completed` or `incident` is rejected with `operation_completed` (the spec's single code for "no longer editable by the draft"); the reply routes to `modificar_operacion` or a human. `cancelled` operations unlink from the part (`operacion_id NULL`) and the part becomes materializable again. Editable: `collecting_information`, `awaiting_deposit`, `deposit_received`, `deposit_verification`, `ready_to_transfer`. An operation with `admin_locked_fields ? 'beneficiaries'` rejects recipient edits with `protected_recipient`. Same statuses as the resolver's R3 (`transferring`, `incident`) plus `completed`.
**Rationale**: owner decision 4 ("while not paid/completed").

### Decision: Part removal phasing (F1 vs F3)

**Choice**: one invariant in every phase: the draft never removes a part whose operation holds the deposit (`_cerebro_borrador_tiene_deposito(...)->>'holder_op'` = the part's `operacion_id`) -> `part_holds_deposit` (the deposit is moved by `modificar_operacion` or a human).
- F1: `quitar_parte` on a part WITHOUT operation -> part `removed`, its amount leaves the sum and appears as surplus (`sobrante_gyd` and the pending line "sobrante N GYD: destino pendiente"); never redistributed. On a materialized part whose operation does not hold the deposit -> `use_modificar_operacion` (F1 never cancels an operation from the draft).
- F3 (migration 445, spec "Removing a part leaves surplus (F3)"): a materialized part whose operation does not hold the deposit and is in an editable status -> the writer cancels that operation through the existing cancel path and the amount becomes surplus; statuses `transferring`/`completed`/`incident` keep `operation_completed`.
**Rationale**: F1 keeps the surplus behaviour (needed anyway for sum < deposit) without granting the draft a new power over operations; F3 adds the cancellation the spec requires, under the same deposit-holder invariant.

### Decision: Mode flag in `cerebro_config` with canary list

**Choice**: keys `pedido_borrador_modo` (`off` | `sombra` | `activo`, default `off`), `pedido_borrador_canario` (comma list of conversation ids, `activo` for them while global is `sombra`), `pedido_borrador_palabras_rol` (jsonb vocabulary). Helper `_cerebro_borrador_modo(p_conv) RETURNS text`. No silence flag: the panel path ignores silence (F1), and ingestion-triggered materialization while silent (human attending) is ON by deployment of F2 migration 444 (owner decision round 1 (2): F2 materializes during human attention); its rollback is ROLLBACK-444, not a key.
**Rationale**: data, not code; flipping the mode is one audited UPDATE, instant rollback, no n8n write.

### Decision: Lazy lifecycle, closing trigger on operations

**Choice**: `_cerebro_borrador_abierto(p_conv, p_crear boolean)` closes an open draft with `motivo_cierre = 'expired'` when `actividad_at < now() - 24 h` AND `(_cerebro_borrador_tiene_deposito(p_conv) ->> 'adjunto')::boolean IS NOT TRUE`. A draft with a deposit attached never expires, even with no complete part (spec). An AFTER UPDATE OF status trigger on `remittance_operations` closes the draft with `completed` / `cancelled` when every linked operation is terminal (`completed` if at least one completed, else `cancelled`). `cancelar_pedido` closes with `cancelled` when nothing materialized. Close codes are English: `completed`, `cancelled`, `expired`.
**Rationale**: no scheduler; expiry is evaluated when it matters (next message, next render).

### Decision: F3 projects the draft into `cerebro_servicio_resuelto.partes`

**Choice**: in F3, for `activo` conversations, the materializer writes `cerebro_servicio_resuelto.partes` and `cerebro_reparto_planeado` FROM the draft; combo/visa recipients join the single writer. Amount precedence: the newer of (draft amount provenance, latest quote) wins; F1 keeps the 419 quote law.
**Rationale**: smallest change that makes the draft the only producer while every existing consumer and gate keeps working.

## Data Flow

```
session_events --(Reclamar lote)--> Armar snapshot --> vision/audio --> Snapshot final
                                                                  | borrador_items[] (ordered; data + signals)
           Comprobante nuevo? --true--> Registrar deposito auto ... Cruzar deposito con MMG
                   |false                                                  |
                   v                                                       v
           +--------------------- Pedido borrador (NEW) -------------------+
           | cerebro_borrador_ingerir(conv, items, exec)
           |   advisory lock -> open/expire draft -> provenance + format per item
           |   -> amount readings (signals) -> number roles (a)(b)(c)(e) -> D1 (d)
           |   -> sum vs deposit -> if activo AND verified deposit (F1: not silent; F2: also silent):
           |        cerebro_registrar_envio(conv, NULL)          [single writer]
           |      (sombra: observe only, no writer call)
           |   -> cerebro_borrador_ver(conv)  (table, pending items, customer summary)
           |   error output --> Fallo pedido borrador --> log (sombra) | derivacion + alert (activo)
           v
    Merge beneficiario (legacy; no-op on activo via 443 guard) -> ... -> Decisor --(activo: table + note)--> Agente Remesas
                                                            |                                 | editar_pedido
                                                            | silent route                    v
                                                            v                cerebro_borrador_editar_texto
                                                     Captura en silencio      -> lock -> validate -> log
                                                     (no-op on activo, 443;   -> apply -> materialize -> render
                                                      retired after F2)

Panel: crm_verificar_deposito / crm_forzar_verificacion (lock first) --> audit row
       --> trg_borrador_deposito_verificado --> cerebro_registrar_envio(conv, NULL)  (no customer message;
           runs even while the bot is silent)

Legacy writers (Merge beneficiario upsert, guardar_beneficiario[_auto|_mexico], guardar_reparto, guardar_zelle[_auto],
capturar_en_silencio) --> _cerebro_borrador_legacy_omitir(conv)? --yes (activo, not draft writer)--> no-op + signal event
                                                                 --no (sombra/off, or called by _cerebro_escribir_envio)--> as today

cerebro_registrar_envio (single writer)
   activo: partes := _cerebro_borrador_partes_materializables(conv)   else: p_plan
   -> _cerebro_escribir_envio: declare services, N-ary card recipients, recarga numbers (crm_registrar_numeros_recarga),
      saldo number (cerebro_registrar_numero_saldo), Zelle/cash/Mexico writers, planned split / mixed_group_id
   -> stamps cerebro_borrador_parte.operacion_id / beneficiario_block / huella
remittance_operations status -> trg_borrador_cerrar -> draft closed (completed/cancelled)
```

## File Changes

| File | Action | Description |
|------|--------|-------------|
| `supabase/migrations/437_pedido_borrador_modelo.sql` | Create | Tables, indexes, RLS/grants, config keys, mode helper, deposit helper, open/expire helper, close trigger, renderer `cerebro_borrador_ver`, health/compare reports, `cerebro_borrador_registrar_fallo`, notification type `pedido_borrador_fallo` |
| `supabase/migrations/ROLLBACK-437-pedido-borrador-modelo.sql` | Create | Drop trigger, functions, tables, config keys; restore notifications type check |
| `supabase/migrations/438_pedido_borrador_montos.sql` | Create | `_cerebro_minimo_servicio`, `_cerebro_borrador_monto_gyd`, `_cerebro_borrador_lecturas_monto`, `_cerebro_borrador_verificar_suma` |
| `supabase/migrations/ROLLBACK-438-pedido-borrador-montos.sql` | Create | Drop 438 functions |
| `supabase/migrations/439_pedido_borrador_ingesta.sql` | Create | `cerebro_borrador_ingerir`, provenance validator, role resolver, D1 pairing incl. later-card re-evaluation |
| `supabase/migrations/ROLLBACK-439-pedido-borrador-ingesta.sql` | Create | Drop 439 functions |
| `supabase/migrations/440_pedido_borrador_edicion.sql` | Create | `cerebro_borrador_editar`, `cerebro_borrador_editar_texto` |
| `supabase/migrations/ROLLBACK-440-pedido-borrador-edicion.sql` | Create | Drop 440 functions |
| `supabase/migrations/441_pedido_borrador_materializar.sql` | Create | `_cerebro_escribir_envio` (436 body + N-ary writer), `_cerebro_escribir_destinatarios`, `_cerebro_borrador_partes_materializables`, new `cerebro_registrar_envio` body |
| `supabase/migrations/ROLLBACK-441-pedido-borrador-materializar.sql` | Create | Restore 436 `cerebro_registrar_envio`, drop new helpers |
| `supabase/migrations/442_pedido_borrador_panel.sql` | Create | Lock-first restatement of `crm_verificar_deposito` and `crm_forzar_verificacion`; audit trigger `trg_borrador_deposito_verificado` |
| `supabase/migrations/ROLLBACK-442-pedido-borrador-panel.sql` | Create | Restore 191/192 bodies (captured with `pg_get_functiondef` before apply), drop trigger |
| `supabase/migrations/443_pedido_borrador_escritor_unico.sql` | Create (F1) | `_cerebro_borrador_legacy_omitir`; lock-free first-statement guard restated into `cerebro_guardar_beneficiario_auto`, `cerebro_guardar_beneficiario`, `cerebro_guardar_beneficiario_mexico`, `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_zelle_auto`, `cerebro_capturar_en_silencio`; trigger `trg_parcial_borrador_guard` on `cerebro_beneficiario_parcial`; `_cerebro_escribir_envio` writer marker (`cerebro.escritor_borrador`) |
| `supabase/migrations/ROLLBACK-443-pedido-borrador-escritor-unico.sql` | Create | Restore the seven bodies captured with `pg_get_functiondef` before apply; drop trigger and helper |
| `supabase/migrations/444_pedido_borrador_silencio.sql` (+ROLLBACK) | Create (F2) | Ingestion-triggered materialization while the bot is silent (human attending), no flag |
| `supabase/migrations/445_pedido_borrador_mixto.sql` (+ROLLBACK) | Create (F3) | Draft -> `servicio_resuelto.partes`, combo/visa recipients, amount precedence, stale-quote source, post-deposit part removal (cancel path) |
| `supabase/staging/assertions/pedido-borrador-escritor-unico.sql` | Create | Legacy writers no-op on `activo`, write on `sombra`/`off`; draft writer passes through the marker; `cerebro_beneficiario_parcial` untouched on `activo`; `admin_locked_fields` respected |
| `pruebas/replay/exportar.ts` | Create | Production read-only export of the stratified sample: ordered item stream via `itemsBorrador` in process memory, pseudonymised; expected final recipients pseudonymised with the same map |
| `pruebas/replay/reproducir.ts` | Create | Staging replay: synthetic conversations, synthetic `session_events`, ingest per original burst, scripted edits, verified deposit fixture, comparison report, cleanup |
| `pruebas/replay/comparar.test.ts` | Create | Vitest for the pseudonymiser (deterministic, no raw value survives) and the comparator (right / wrong / doubtful classification) |
| `supabase/staging/assertions/pedido-borrador-modelo.sql` | Create | Constraints, one open draft, expiry by `adjunto` (incl. deposit with only incomplete parts), close codes, render pending items, RLS |
| `supabase/staging/assertions/pedido-borrador-montos.sql` | Create | Readings, conversions, minimum parity vs `cerebro_minimo_gyd`, config change without code change, `below_service_minimum`, sum vs deposit |
| `supabase/staging/assertions/pedido-borrador-pareo.sql` | Create | Roles (a)-(e), D1, later-card rule, burst invariance, replays c4606f95 / 4afda26a |
| `supabase/staging/assertions/pedido-borrador-edicion.sql` | Create | Every edit op, rejections, duplicate confirmation with/without `mensaje_id` |
| `supabase/staging/assertions/pedido-borrador-materializar.sql` | Create | 5 cards, recarga/saldo numbers, unchanged second call, deposit gate, admin lock, atomic failure |
| `supabase/staging/assertions/pedido-borrador-panel.sql` | Create | Panel verification materializes, idempotent with bot call, failure does not abort verification |
| `pruebas/snapshot/items-borrador.jscode` | Create | Pure extractor `itemsBorrador(eventos, lecturas, transcripciones)` (data + `monto` + `palabra` items) |
| `pruebas/snapshot/items-borrador.test.ts` | Create | Vitest: ordering, per-message extraction, vision mapping, audio origin, amounts/words, normalization parity |
| `infra/n8n/cerebro_n8n.py` | Modify | Subcommand `publicar-bloque <env> --nodo --marcador --archivo --esperado` |
| `infra/n8n/tests/test_cerebro_n8n.py` | Modify | Tests for `publicar-bloque` |
| `pruebas/decisor/decisor.jscode` | Modify | One isolated block reading `$('Pedido borrador')`; guard around the beneficiary/reparto note chain |
| `pruebas/decisor/correr.ts` | Modify | Stub `'Pedido borrador'`, md5 pin |
| `pruebas/decisor/decisor-borrador.test.ts` | Create | Draft-mode notes incl. pending items; off/sombra parity |
| n8n workflow (staging, then production) | Modify | `Snapshot final` block, `Pedido borrador` node + error branch, `editar_pedido` tool, `registrar_envio` description |
| `~/cerebro-fase1/pruebas/evals` (local, not pushed) | Modify | New cases (below) |
| Agent prompt (via `desplegar_prompt.py`) | Modify | Section "PEDIDO EN BORRADOR" naming `editar_pedido`, `registrar_envio`, `derivar_humano` |

Not touched in F1: `cerebro_minimo_gyd`; the `Merge beneficiario` node SQL and the `cerebro_beneficiario_parcial` table structure (both retired after the rollback window, migration 465+). The legacy writers listed in 443 only gain the single-writer guard statement; their logic is unchanged.

## Interfaces / Contracts

### DDL (437)

```sql
CREATE TABLE public.cerebro_borrador (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id  uuid NOT NULL REFERENCES public.conversations (id) ON DELETE CASCADE,
  estado           text NOT NULL DEFAULT 'open' CHECK (estado IN ('open', 'closed')),
  motivo_cierre    text CHECK (motivo_cierre IN ('completed', 'cancelled', 'expired')),
  total_gyd        numeric CHECK (total_gyd IS NULL OR total_gyd > 0),
  total_original   numeric, total_moneda text CHECK (total_moneda IN ('GYD','CUP','USD')),
  total_tasa       numeric, total_evento_id bigint,
  ultima_parte_id  uuid,
  version          bigint NOT NULL DEFAULT 1 CHECK (version > 0),
  creado_at        timestamptz NOT NULL DEFAULT now(),
  actividad_at     timestamptz NOT NULL DEFAULT now(),
  cerrado_at       timestamptz,
  CHECK ((estado = 'closed') = (cerrado_at IS NOT NULL AND motivo_cierre IS NOT NULL))
);
CREATE UNIQUE INDEX cerebro_borrador_uno_abierto ON public.cerebro_borrador (conversation_id) WHERE estado = 'open';

CREATE TABLE public.cerebro_borrador_parte (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  borrador_id       uuid NOT NULL REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  posicion          int  NOT NULL CHECK (posicion > 0),          -- display order, never reused
  servicio          text CHECK (servicio IS NULL OR servicio IN ('cuban_card','clasica','tropical','zelle','efectivo_usd',
                                                                  'recarga','saldo','combo','visa','mexico')),
  personas          int  NOT NULL DEFAULT 1 CHECK (personas > 0),  -- combo/visa minimum
  monto_gyd         numeric CHECK (monto_gyd IS NULL OR monto_gyd > 0),
  monto_original    numeric, moneda_original text CHECK (moneda_original IN ('GYD','CUP','USD')),
  tasa              numeric, tasa_at timestamptz,
  monto_origen      text CHECK (monto_origen IN ('customer','quote','total')),
  monto_evento_id   bigint,
  estado            text NOT NULL DEFAULT 'active' CHECK (estado IN ('active', 'removed')),
  operacion_id      uuid REFERENCES public.remittance_operations (id) ON DELETE SET NULL,
  beneficiario_block int, huella text, materializada_at timestamptz,
  creada_at timestamptz NOT NULL DEFAULT now(), actualizada_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (borrador_id, posicion)
);

CREATE TABLE public.cerebro_borrador_dato (
  id                  bigserial PRIMARY KEY,
  borrador_id         uuid NOT NULL REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  parte_id            uuid REFERENCES public.cerebro_borrador_parte (id) ON DELETE CASCADE,  -- NULL = loose
  campo               text NOT NULL CHECK (campo IN ('tarjeta','celular','nombre','zelle_cuenta','zelle_nombre',
                                                     'clabe','banco','direccion','tipo_mexico','numero_recarga','monto')),
  valor               text NOT NULL,                  -- normalized
  estado              text NOT NULL CHECK (estado IN ('given', 'confirmed', 'doubtful')),
  rol                 text CHECK (rol IN ('card_contact','recarga_target','saldo_target')),  -- numbers only
  pareo               text CHECK (pareo IN ('same_message','earlier_oldest','later_single','role','edit')),
  candidatos          jsonb,                          -- doubtful: [{parte_id}|{rol}|{lectura}]
  duda_motivo         text,                           -- e.g. later_cards, tie, role_conflict, amount_readings
  origen              text NOT NULL CHECK (origen IN ('text', 'vision', 'audio', 'agent', 'human')),
  evento_id bigint, wamid text, mensaje_ts timestamptz, orden int NOT NULL DEFAULT 0,
  duplicado_confirmado boolean NOT NULL DEFAULT false,
  confirmacion_evento_id bigint,                      -- customer message that confirmed a duplicate
  reemplazado_en timestamptz, reemplazado_por bigint REFERENCES public.cerebro_borrador_dato (id),
  creado_at timestamptz NOT NULL DEFAULT now(),
  CHECK (estado <> 'doubtful' OR parte_id IS NULL),
  CHECK (NOT duplicado_confirmado OR confirmacion_evento_id IS NOT NULL)
);
CREATE UNIQUE INDEX cerebro_borrador_dato_actual ON public.cerebro_borrador_dato (parte_id, campo)
  WHERE reemplazado_en IS NULL AND parte_id IS NOT NULL AND campo <> 'numero_recarga';
CREATE UNIQUE INDEX cerebro_borrador_celular_unico ON public.cerebro_borrador_dato (borrador_id, valor)
  WHERE campo = 'celular' AND reemplazado_en IS NULL AND parte_id IS NOT NULL AND NOT duplicado_confirmado;

CREATE TABLE public.cerebro_borrador_evento (
  id bigserial PRIMARY KEY, conversation_id uuid NOT NULL,
  borrador_id uuid REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  clave text NOT NULL,
  tipo text NOT NULL CHECK (tipo IN ('ingest','edit','materialize','close','expire','shadow','failure','signal')),
  actor text NOT NULL, ejecucion text, entrada jsonb NOT NULL, resultado jsonb,
  creado_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (conversation_id, clave)
);
-- RLS on, no policies; REVOKE ALL FROM PUBLIC, anon, authenticated; service_role: DML (evento: SELECT, INSERT only)
```

Idempotency keys: ingestion `ing:<wamid or evento_id>:<orden>:<tipo>:<valor>`; agent edit `ed:<exec>:<md5(edit json)>`; panel `pan:<audit id>`; materialization is idempotent by `huella`. A conflicting key is reported as `duplicate_edit`. Later-card re-evaluation is a derived state change keyed `rev:<dato id>:<card dato id>`.

### Functions (all `SECURITY DEFINER`, `SET search_path TO 'public'`, EXECUTE only `service_role`, advisory lock when writing)

| Function | Mig | Semantics |
|---|---|---|
| `_cerebro_borrador_modo(p_conv) RETURNS text` | 437 | canary -> `activo`; else global; default `off` |
| `_cerebro_borrador_tiene_deposito(p_conv) RETURNS jsonb` | 437 | `{adjunto, verificado, monto_gyd, holder_op}` (decision above) |
| `_cerebro_borrador_abierto(p_conv, p_crear) RETURNS uuid` | 437 | expire `expired` when idle 24 h and NOT `adjunto`; optional create |
| `_cerebro_borrador_parte_completa(p_parte) RETURNS jsonb` | 437 | `{completa, faltan[]}` per service (436 rules; recarga numbers = `cerebro_recarga_unidades`, saldo exactly 1); any `doubtful` blocks: required field absent on the part, or the part listed in `candidatos` of a current doubtful datum (decision above) |
| `cerebro_borrador_ver(p_conv, p_exec DEFAULT NULL) RETURNS jsonb` | 437 | read-only render (contract below) |
| `cerebro_borrador_comparar(p_desde) RETURNS TABLE(...)` | 437 | shadow report: draft card->phone map vs vigente recipients |
| `cerebro_borrador_salud(p_desde) RETURNS jsonb` | 437 | shadow health counts (rollout gate) |
| `cerebro_borrador_registrar_fallo(p_conv, p_exec, p_donde, p_error, p_derivar) RETURNS jsonb` | 437 | `failure` event; if `p_derivar`: `cerebro_registrar_derivacion` + notification |
| `trg_borrador_cerrar()` on `remittance_operations` | 437 | close `completed`/`cancelled` |
| `_cerebro_minimo_servicio(p_servicio, p_personas DEFAULT 1) RETURNS numeric` | 438 | service-keyed minimum (decision above) |
| `_cerebro_borrador_monto_gyd(p_valor, p_moneda, p_servicio) RETURNS jsonb` | 438 | `{monto_gyd, tasa, tasa_at}` or `{monto_gyd: null, reason: 'rate_unavailable'}` |
| `_cerebro_borrador_lecturas_monto(p_valor, p_moneda, p_servicios text[]) RETURNS jsonb` | 438 | `{validas: [...], descartadas: [...]}` |
| `_cerebro_borrador_verificar_suma(p_borrador) RETURNS jsonb` | 438 | `{suma_gyd, deposito_gyd, sobrante_gyd, excede}` |
| `_cerebro_borrador_dato_del_cliente(p_conv, p_campo, p_valor, p_evento_id) RETURNS jsonb` | 439 | provenance; `not_customer_written` / `datum_too_old` |
| `_cerebro_borrador_rol_numero(p_borrador, p_item jsonb, p_items jsonb) RETURNS jsonb` | 439 | `{rol, parte_id}` or `{doubtful, candidatos, motivo}` or `{pendiente}` |
| `cerebro_borrador_ingerir(p_conv, p_items jsonb, p_exec) RETURNS jsonb` | 439 | lock, sort, validate, log, amounts, roles, D1, re-evaluate loose numbers, materialize (441 onward), render |
| `cerebro_borrador_editar(p_conv, p_ediciones jsonb, p_exec, p_actor DEFAULT 'agent:editar_pedido') RETURNS jsonb` | 440 | lock; edits in order, each in a subtransaction; one version bump; materialize |
| `cerebro_borrador_editar_texto(p_conv, p_ediciones text, p_exec) RETURNS text` | 440 | tool wrapper; bad JSON -> instruction text (data oddity, no raise) |
| `_cerebro_borrador_partes_materializables(p_conv) RETURNS jsonb` | 441 | materializable parts in the 436 `partes` shape plus `parte_id` |
| `_cerebro_escribir_destinatarios(p_conv, p_op, p_filas, p_actor) RETURNS jsonb` | 441 | N-ary structured generation writer |
| `_cerebro_escribir_envio(p_conv, p_partes, p_actor, p_exec) RETURNS jsonb` | 441 | 436 body; N-ary cards; stamps draft parts |
| `cerebro_registrar_envio(p_conv, p_plan, p_actor, p_exec) RETURNS jsonb` | 441 | `activo`: from draft, `unchanged` / `waiting_deposit` / `written`; else 436 behaviour |
| `_cerebro_borrador_tras_verificacion(p_op) RETURNS jsonb` + trigger | 442 | panel/late verification hook (decision above); not gated by bot silence |
| `_cerebro_borrador_legacy_omitir(p_conv) RETURNS boolean` + guard statements + `trg_parcial_borrador_guard` | 443 | single-writer guard (decision above) |

### Ingestion item contract (Snapshot -> `cerebro_borrador_ingerir`)

```json
[{"evento_id": 123, "wamid": "wamid.X", "ts": "2026-12-03T14:20:01Z", "orden": 0,
  "origen": "text|vision|audio",
  "tipo": "tarjeta|celular|zelle_cuenta|zelle_nombre|monto|palabra|correccion",
  "valor": "9200000000000001", "moneda": "GYD|CUP|USD|null",
  "ref_ultimos4": "0002|null"}]
```
`correccion` (correction hint): emitted when a customer message names a card last-4 ("la que termina en 0002", "la 0002") together with a datum; `valor` = the datum value (normalized), `ref_ultimos4` = the named last-4. Ingestion never moves data from it: it is logged as a `signal` event and rendered in `pistas_correccion` (`[{"ultimos4": "0002", "campo": "celular", "valor": "59900003", "mensaje_id": 9101}]`) so the agent applies it with `mover_dato` (provenance validated as any edit). The datum the hint names is NOT paired by D1 in that ingestion (it would risk a provisional attachment to the wrong card): it is held loose and pending (`pendiente = true`, `duda_motivo = 'correction_hint'`) until the edit lands; the named card keeps its previous state until then.
Normalization identical to today's Snapshot rules (16 digits card; 8 digits starting 5 or 63 after stripping 53/0053; US phone or e-mail for Zelle). `monto`: digits with optional thousands separators and an optional currency word in the same token span (`cup`, `pesos`, `usd`, `dolares`, `gyd`). `palabra`: lowercase role/service word from the configured vocabulary. Vision items use the image event's ids. Unknown `tipo` -> logged `unknown_item`, ignored (data oddity). Cuban mobiles go through the role resolver; they are never classified as recarga numbers by the snapshot.

### Edit contract (`editar_pedido` -> `cerebro_borrador_editar`)

`ref` is one of `{"ultimos4":"0002"}`, `{"posicion":2}`, `{"ultima":true}`, `{"celular":"59900001"}`, `{"servicio":"zelle"}` (must resolve to exactly one active part, else `ambiguous_part` / `no_card_with_last4`).

| `op` | Fields | Notes |
|---|---|---|
| `agregar_parte` | `servicio?`, `monto?`, `moneda?`, `personas?` | amount through the interpretation; becomes last mentioned |
| `quitar_parte` | `ref` | phased, see decision "Part removal phasing": F1 unmaterialized part -> `removed`, amount becomes surplus; F1 materialized part -> `part_holds_deposit` if its op holds the deposit, else `use_modificar_operacion`; F3 (445) materialized part whose op does not hold the deposit -> op cancelled via the existing cancel path, amount becomes surplus |
| `fijar_monto` | `ref`, `monto`, `moneda?` | provenance; readings restricted to the part's service; `below_service_minimum`; `sum_exceeds_deposit` |
| `fijar_total` | `monto`, `moneda?` | "voy a mandar 15" shape; stored as `total_gyd` |
| `cambiar_servicio` | `ref`, `servicio` | re-checks the amount against the new minimum |
| `fijar_dato` | `ref`, `campo`, `valor` | provenance; supersedes |
| `mover_dato` | `campo`, `valor`, `a` (ref) | correction by last-4; `confirmed` |
| `confirmar_dato` | `campo`, `valor`, `ref` or `rol` | resolves a doubtful item (card or role) |
| `confirmar_celular_duplicado` | `celular`, `ref`, `mensaje_id` | `mensaje_id` REQUIRED; validation above; else `not_customer_written` |
| `cancelar_pedido` | - | closes `cancelled` when nothing materialized; else `use_modificar_operacion` |

Rejection reasons (English, shared with specs): `not_customer_written`, `datum_too_old`, `bad_card_format`, `bad_phone_format`, `bad_zelle_format`, `sum_exceeds_deposit`, `below_service_minimum`, `duplicate_phone_unconfirmed`, `no_card_with_last4`, `ambiguous_part`, `operation_completed`, `protected_recipient`, `duplicate_edit`, `amount_not_stated`, `part_holds_deposit`, `use_modificar_operacion`, `unknown_item`, `bad_edit`.

### Render contract (`cerebro_borrador_ver`, also returned by ingest/edit)

```json
{"ok": true, "modo": "activo", "borrador_id": "uuid", "version": 7, "estado": "open", "cambio": true,
 "deposito": {"adjunto": true, "verificado": true, "monto_gyd": 12000},
 "total": {"total_gyd": 12000, "suma_partes_gyd": 10000, "sobrante_gyd": 2000},
 "ultima_parte": 2,
 "partes": [{"n": 1, "servicio": "cuban_card", "monto_gyd": 5000, "monto_original": "5000 GYD",
             "datos": {"tarjeta": {"ult4": "0001", "estado": "given"},
                       "celular": {"valor": "59900001", "estado": "given", "origen": "audio"}},
             "faltan": [], "estado": "materialized|complete|incomplete", "operacion_id": "uuid|null"}],
 "sueltos": [{"campo": "celular", "valor": "59900002", "estado": "given", "rol": null, "pendiente": true}],
 "faltantes": ["parte 2: celular", "sobrante 2000 GYD: destino pendiente", "celular 59900002: dueno pendiente"],
 "dudas": ["celular 59900003: tarjeta ...0002, tarjeta ...0003 o recarga", "monto 5200: recarga o tarjeta CUP"],
 "mensajes_cliente": [{"id": 9101, "hora": "14:20", "texto": "si, el mismo para las dos"}],
 "pistas_correccion": [{"ultimos4": "0002", "campo": "celular", "valor": "59900003", "mensaje_id": 9101}],
 "aplicados": [], "rechazados": [{"op": "fijar_monto", "reason": "below_service_minimum", "minimo_gyd": 5000}],
 "materializacion": {"resultado": "unchanged|written|waiting_deposit|paused|blocked", "detalle": {}},
 "tabla": "PEDIDO (v7) ...",
 "resumen_cliente": "Tu pedido: ..."}
```
Cards by last-4; phones in full; audio-origin values marked "(audio, confirma)". `faltantes` ALWAYS includes the surplus line when `sobrante_gyd > 0` and one line per loose pending number; `dudas` lists every doubtful datum with its options. The Decisor note names both: "PEDIDO EN BORRADOR: es la verdad. Pide SOLO lo que esta en FALTANTES y DUDAS, nombrando los ultimos 4 de la tarjeta; pregunta a donde va el sobrante y para que es cada numero sin dueno; numeros de audio: pide confirmacion. Cambios del cliente -> editar_pedido. Para confirmar un celular repetido cita el id del mensaje del cliente (mensajes_cliente). PISTAS_CORRECCION -> aplica mover_dato con esos ultimos 4. Si cambio=true muestra resumen_cliente tal cual."

### n8n changes

| Node | Change |
|---|---|
| `Snapshot final` | marked block `// <pedido-borrador:items> ... // </pedido-borrador:items>` computing `borrador_items` from `$('Reclamar lote').all()`, `$('Parsear vision').all()` and audio transcripts |
| `Pedido borrador` (new Postgres, cloned for its credential) | `SELECT cerebro_borrador_ingerir($1::uuid, $2::jsonb, $3) AS borrador;`; `alwaysOutputData`, `onError: continueErrorOutput`; main output -> `Merge beneficiario` |
| `Merge beneficiario` | SQL unchanged; ensure `alwaysOutputData: true` (its upsert returns no row on `activo` because of `trg_parcial_borrador_guard`) |
| `Fallo pedido borrador` + `Registrar fallo borrador` (new) | error output: `SELECT cerebro_borrador_registrar_fallo($1::uuid, $2, 'ingesta', $3, _cerebro_borrador_modo($1::uuid) = 'activo')`; then IF mode `activo` -> stop the agent route; else -> `Merge beneficiario` |
| `editar_pedido` (new postgresTool, cloned from `registrar_envio`) | `SELECT cerebro_borrador_editar_texto($1::uuid, $2::text, $3) AS resultado;` |
| `registrar_envio` tool | toolDescription only |
| `Decisor` | isolated block below |
| Retirement | remove `Merge beneficiario`, `Beneficiario completo?`, `Zelle completo?`, `gestionar_beneficiario`, `registrar_reparto_multiple`; F2: `Captura en silencio` |

Decisor edit: next to the block that reads `$('Merge beneficiario')`, add a guarded read of `$('Pedido borrador').first().json.borrador` (set only when `ok && modo === 'activo'`); when set, push `borrador.tabla` and the instruction note, and wrap the existing beneficiary/reparto/registrar_envio note chain in `if (!borrador) { ... }`. Harness: `correr.ts` stubs `'Pedido borrador'` (absent -> `{}`).

## Testing Strategy

Strict TDD: every work unit starts with a failing assertion/test (RED observed), then GREEN.

| Layer | What to Test | Approach |
|-------|-------------|----------|
| SQL 437 | one open draft; expiry `expired` at 25 h without deposit; deposit attached (receipt only) keeps it alive; deposit attached and only incomplete parts at 72 h stays open; close `completed`/`cancelled`; render: surplus and ownerless number in `faltantes`; RLS denied to anon/authenticated | `pedido-borrador-modelo.sql`, fixtures `PRUEBA 437` |
| SQL 437 closing-trigger boundary | draft with two linked ops: first `completed` -> draft stays open; second `cancelled` -> closes `completed`; all linked ops `cancelled` -> `cancelled`; a non-terminal status change (`awaiting_deposit` -> `deposit_verification`) -> no close; status change of an operation NOT linked to the draft (older op of the same conversation) -> draft unchanged; draft already `closed` -> trigger no-op (no second close, `cerrado_at` unchanged) | `pedido-borrador-modelo.sql` |
| SQL 437/441 old operations not touched implicitly | fixture: a `completed` op from "yesterday" with its recipient generation, plus a new draft today; open, edit, materialize, close the new draft -> row hash (`md5(row_to_json)`) of the old op, its recipients and its `remittance_admin_audit` count unchanged; `_cerebro_borrador_tiene_deposito` ignores the old op (terminal, or linked to another closed draft); an edit `ref` that could only match the old op -> `no_card_with_last4` (never resolves to it) | `pedido-borrador-modelo.sql`, `pedido-borrador-materializar.sql` |
| SQL 438 | "5000" -> GYD (CUP reading discarded); "2000" -> saldo; "5200" with promo 5200 -> recarga, plus doubtful when another reading stays valid; CUP/USD/Zelle/cash conversions equal the forward functions; missing rate -> `monto_gyd NULL`; `below_service_minimum`; config change 5000->6000 changes outcome; parity `_cerebro_minimo_servicio` = `cerebro_minimo_gyd` per service; sum > deposit -> `sum_exceeds_deposit`, < deposit -> surplus | `pedido-borrador-montos.sql` |
| SQL 439 | roles (a)-(e) incl. promo recarga + card mix, open recarga part wins, saldo amount + number, number alone creates nothing, word vs amount disagreement -> doubtful, nothing attaches, `signal_conflict` logged, words naming two roles -> doubtful, amount matching recarga AND saldo -> doubtful, word recarga vs earlier card -> doubtful; card + phone in one message while an older card lacks a phone -> phone to the OLDER card (`earlier_oldest`), same-message card stays without phone; two cards from one vision reading + phone, no earlier card -> doubtful; phone with a `correccion` hint -> held pending, not paired, listed in `pistas_correccion`; doubtful phone -> each candidate part `completa = false` and not in `_cerebro_borrador_partes_materializables`, `confirmar_dato` -> part becomes complete; D1 c4606f95 and 4afda26a replays; number before ONE later card -> attaches; before TWO later cards (same burst AND split bursts) -> doubtful, identical final drafts; provisional attachment kept after materialization (event logged); audio origin; replays -> `duplicate_edit` | `pedido-borrador-pareo.sql` |
| SQL 440 | every edit op; `quitar_parte` F1: unmaterialized part -> `removed` + surplus line, materialized part holding the deposit -> `part_holds_deposit`, materialized part not holding it -> `use_modificar_operacion` (op untouched); duplicate confirmation: no `mensaje_id`, bot message id, message older than the question -> `not_customer_written`; valid -> `confirmed`; `operation_completed` for `transferring`/`completed`/`incident` | `pedido-borrador-edicion.sql` |
| SQL 441 | 5 cards + verified deposit -> 5 recipients one generation; unchanged second call; receipt-only deposit -> `waiting_deposit`; recarga numbers via `crm_registrar_numeros_recarga`, saldo number via `cerebro_registrar_numero_saldo`; loose number + deposit -> nothing written; combo part not materialized; part below minimum not materialized; admin lock; atomic failure; plan ignored in `activo`; `off` identical to 436 | `pedido-borrador-materializar.sql` + `staging-migracion.sh relacionadas 441 'registrar-envio\|reparto\|writer-gates\|silent-capture\|beneficiario-parcial\|saldo\|recarga'` |
| SQL 442 | panel verification materializes with no customer message; panel verification while the bot is SILENT (human pause active) still materializes immediately; bot call afterwards `unchanged`; writer exception does not roll back the verification; mode `off` and `sombra` -> no-op (zero writes); existing panel assertions unchanged | `pedido-borrador-panel.sql` + `relacionadas 442 'verificar\|forzar\|deposit'` |
| SQL 443 "No writes to the single slot" (spec agent-surface, Retired single-slot path) | `activo` conversation receives card + phone: ingestion runs AND the `Merge beneficiario` upsert SQL (copied verbatim from the node) is executed -> `cerebro_beneficiario_parcial` row count and row hash for that conversation unchanged; same on a `sombra` conversation -> the row is written as today | `pedido-borrador-escritor-unico.sql` |
| SQL 443 "legacy writer no-ops on draft-handled conversation" | on an `activo` (canary) conversation each of `cerebro_guardar_beneficiario_auto`, `cerebro_guardar_beneficiario`, `cerebro_guardar_beneficiario_mexico`, `cerebro_guardar_reparto`, `cerebro_guardar_zelle`, `cerebro_guardar_zelle_auto`, `cerebro_capturar_en_silencio` returns `legacy_skipped_order_draft` and the operations/recipients/parcial row hashes are unchanged (the assertion FAILS if any legacy writer writes); on `sombra`/`off` each writes exactly as before (`relacionadas 443 'beneficiario\|reparto\|zelle\|silent-capture\|writer-gates'`); the draft writer `_cerebro_escribir_envio` on the same `activo` conversation still writes through those functions (marker); the marker does not leak to another conversation in the same transaction; an op with `admin_locked_fields ? 'beneficiaries'` -> draft writer reports `protected_recipient`, recipients unchanged | `pedido-borrador-escritor-unico.sql` |
| SQL shadow observes only | `sombra` conversation with card + phone + verified deposit: ingestion writes draft rows and events only; row hashes of `remittance_operations`, recipient tables and recarga/saldo numbers for the conversation unchanged | `pedido-borrador-escritor-unico.sql` |
| Concurrency | two writer calls, panel + bot | same transaction after taking the lock; second reports `unchanged`; a two-session check on staging with `pg_sleep` for the panel path |
| JS unit | Snapshot items incl. `monto`, `palabra`, audio | `npx vitest run pruebas/snapshot` |
| Decisor | absent/off/sombra parity; activo: table + note naming pending items | `npx vitest run pruebas/decisor` |
| n8n tooling | `publicar-bloque` | `python3 -m unittest discover -s infra/n8n/tests` |
| Evals | disorder, number before two cards, promo number + card, last-4 correction, amount "15", "5000" unit, remove part (surplus question), duplicate phone with cited id, audio number confirmation | `evaluar.py --solo <ID> --reps 5`, >= 4/5; full battery only with owner go-ahead |
| Staging E2E | panel shows N recipients from a PRUEBA draft; panel verification materializes | `wacrm-probar-staging`, test number wiped first |
| Replay harness | pseudonymiser deterministic and leak-free; comparator classification | `npx vitest run pruebas/replay` |
| Historical replay (activation gate) | stratified sample replayed on staging; see Migration / Rollout | `pruebas/replay/reproducir.ts` report |
| Production shadow | technical-failure monitor and informational comparison (not a timed gate) | `cerebro_borrador_salud`, `cerebro_borrador_comparar` |

## Threat Matrix

N/A — no routing, shell, subprocess, VCS/PR automation, executable-file classification, or process-integration boundary is introduced. Security notes: all new functions are `SECURITY DEFINER` with fixed `search_path`, EXECUTE only for `service_role`; agent input is parameter-bound jsonb validated field by field; tables are RLS-on without policies. The two restated panel functions keep their signature, owner, grants and `is_account_member` check; only the lock statement is added. The seven legacy writers restated in 443 keep signature, owner and grants; only the guard statement is added. The `cerebro.escritor_borrador` marker is a transaction-local GUC: any session could set it, but every function that reads it is EXECUTE-only for `service_role`, and setting it can only re-enable legacy writing (today's behaviour), never bypass the writer gates. The replay export is read-only on production and persists no raw customer value (see Migration / Rollout).

## Migration / Rollout

Numbers: 437 model, 438 amounts, 439 ingest, 440 edit, 441 materializer, 442 panel hook, 443 single-writer guard (F1); 444 (F2); 445 (F3); 446 amount provenance `total` (Revision 4, F1); 447 draft total and surplus line (Revision 5, F1); 448 doubtful amount and pending-doubt assigner (Revision 6, F1); 449 an explicit part amount resolves the doubtful monto naming it (Revision 7, F1); 450 amounts bind to the adjacent datum (Revision 8, F1); 451 service-aware reading, proximity pairing, duplicate accounts (Revision 9, F1); 452 deferred Zelle names and word+phone recarga/saldo parts (Revision 10, F1); 453 cross-burst recarga/saldo intent and later-word precedence (Revision 11, F1); 454 role vocabulary plurals and variants (Revision 12, F1); 455 readings capped by the available money (Revision 13, F1); 456 free-datum claim and repeated-card reuse (Revision 14, F1); 457 deferred amount travel and deposit re-validation (Revision 15, F1); 458 consumed total cleared from the draft (Revision 16, F1); 459 coherent total check on a completed set (Revision 17, F1); 460 card-variant service word (Revision 18, F1); 461 card-variant intent across bursts (Revision 19, F1); 462 datum merges into the waiting intent (Revision 20, F1); 463 repeated datum value reuse (Revision 21, F1); 464 later figure supersedes the same part (Revision 22, F1; reverted after gate 19, Revision 23); 465+ retirement. 437 is the next free number in this repo (highest present 436; 431-434 used in other worktrees). Re-check branches and production `schema_migrations` before writing and reserve the seven F1 names in the first commit.

| Step | Environment | Action | Gate | Rollback |
|---|---|---|---|---|
| 1 | staging | apply 437 -> 443 in order, `relacionadas` after each | each ALL PASS; no new DIFF | ROLLBACK files in reverse |
| 2 | staging n8n | `respaldo`; Snapshot block, `Pedido borrador` + error branch, `Merge beneficiario` `alwaysOutputData`, `editar_pedido`, description; Decisor publish; `verificar-prompt staging` OK | owner informed | `restaurar staging <backup>` |
| 3 | staging | mode `sombra`, then `activo`; SQL-driven E2E, browser check incl. panel verification while silent | assertions + browser OK | mode `off` |
| 4 | staging | historical replay (activation gate below), prompt section candidate in place | replay gate met; owner reviews the report | fix, re-run the full sample |
| 5 | production DB | `previa`, owner go-ahead, apply 437..443, `verificar` | owner go-ahead | ROLLBACK in reverse |
| 6 | production n8n | same changes; mode `sombra` (zero behaviour change: guard inactive, draft observes only) | owner go-ahead | `restaurar produccion <backup>` |
| 7 | production | canary: owner's test conversation first (prod test number wiped, receipt freed), then the conversations the owner names; prompt section deployed (battery green) | owner go-ahead + test pass + `fallos_tecnicos = 0` since step 6 | remove from canary (instant: legacy writers resume); previous prompt |
| 8 | production | `activo` for all | owner go-ahead | mode `sombra` (instant) |
| 9 | F2 | 444 (materialization while silent, no flag) | same cycle | ROLLBACK-444 |
| 10 | F3 | 445 + Decisor stale-quote edit + evals | same cycle | ROLLBACK-445 |
| 11 | retirement | remove legacy nodes; migration 465+ dropping `cerebro_beneficiario_parcial` (export first) | owner go-ahead | backup + ROLLBACK recreates the table empty |

**Activation gate: stratified historical replay (owner decision round 3 (3); replaces the 7-day / 50-conversation shadow window).**
- Sample (read-only selection on production, settled against the live schema in WU15): for each operation type `cuban_card`, `clasica`, `tropical`, `zelle`, `mexico`, `recarga`, `saldo`, `efectivo_usd`, `combo`, `visa` and `mixed` (operations sharing a `mixed_group_id`), at least 1 historically WRONG conversation if one exists and at least 1 historically RIGHT one, plus c4606f95 and 4afda26a (always included). WRONG = a completed operation whose recipients (card/phone/Zelle/recarga/saldo number) were changed by a human or admin after the bot's first write (`remittance_admin_audit` human actions on recipients, or a later recipient generation not written by the bot). RIGHT = a completed operation whose bot-written recipients were never changed. A type with no WRONG case in history is reported as "no wrong case found" (not silently skipped). Prefer the most recent cases (current rates, promo and vocabulary).
- Export and anonymisation (`pruebas/replay/exportar.ts`, run by the operator with the same read-only production access the investigation skill uses): it reads, per sampled conversation, the ordered customer `session_events`, `cerebro_lecturas_vision` and audio transcripts, plus the FINAL human-corrected recipients of its completed operations. Raw content exists only in process memory: the script runs the same `itemsBorrador` extractor as the Snapshot (WU7 code, imported, not copied) and then pseudonymises every value with a per-conversation deterministic map in order of first appearance: cards -> `920000000000NNNN`, Cuban phones -> `599000NN`, Zelle accounts -> `clienteN@example.com`, Zelle/recipient names -> `Nombre N`; amounts, currency and role words are kept (not personal data); timestamps become offsets from the first event; conversation and operation ids become synthetic UUIDs with a separate key file mapping only to the 8-char prefixes (kept local, never committed). The expected result is pseudonymised with the SAME map, so expected card->phone pairs stay comparable. Only the pseudonymised case files (items, burst boundaries from the original `Reclamar lote` grouping, verified-deposit amount, expected parts) are written, under a local gitignored directory; no free text, no raw value, no customer id leaves production. A unit test asserts that no input card/phone/e-mail/name appears in any output file.
- Replay (`pruebas/replay/reproducir.ts`, staging only): per case it creates a `PRUEBA replay` contact and conversation, adds the conversation to `pedido_borrador_canario`, inserts synthetic customer `session_events` whose text carries the pseudonymised values (so provenance validation passes exactly as in production), then calls `cerebro_borrador_ingerir` once per original burst in order. Customer corrections that historically needed the agent are applied as scripted `cerebro_borrador_editar` calls written in the case file from the customer's correction message (owner reviews these scripts; they are the only non-ingest input). A verified deposit fixture of the historical amount is attached at its original position, so the writer runs as in `activo`. Cleanup deletes every replay row afterwards (test number rules unchanged).
- Comparison: per part, service, GYD amount, card->phone map, Zelle account, recarga/saldo numbers, against the expected final recipients. Classification: RIGHT (exact match), WRONG (any mismatch, any datum attached to the wrong owner, any operation of the wrong service), ASKS (the draft left a `doubtful` item whose candidates include the expected answer and wrote nothing for it).
- Gate (all required): every historically WRONG case comes out RIGHT; every historically RIGHT case stays RIGHT; zero technical failures (`failure` events, exceptions in the harness calls); ASKS is accepted only where the owner judges the historical conversation genuinely ambiguous, case by case. Any fix re-runs the WHOLE sample, not only the failing case.
- After the gate: canary activation with owner go-ahead (step 7), then all (step 8).

Production shadow (step 6 onward) is a monitor, not a timed gate: `cerebro_borrador_salud(p_desde)` reports `fallos_tecnicos` (`failure` events, cross-checked against n8n executions where `Pedido borrador` errored, via `cerebro_n8n.py` execution listing) which must be 0 before canary and before `activo` for all; `cerebro_borrador_comparar` disagreements, rejections by reason, doubtful items by `duda_motivo`, `signal_overridden`, `legacy_write_skipped` and `later_card_after_materialization` counts are informational and reviewed with the owner.

Mode flip is the first-line rollback; SQL rollback drops draft objects only after the n8n nodes that call them are restored. Operations materialized from a draft are ordinary rows and stay valid after any rollback.

## Workstream Plan (parallel subagents)

Contract first: DDL, signatures, item/edit/render contracts and reason codes in this document are frozen for F1; changes go back through the design owner.

| WU | Scope | Owns (files) | Depends on | Serialization points | Est. authored lines |
|---|---|---|---|---|---|
| WU1 | 437 model, lifecycle, deposit helper, render, health/compare, failure logger | `437_*`, `ROLLBACK-437-*`, `assertions/pedido-borrador-modelo.sql` | design | staging apply #1 | ~450 |
| WU2 | 438 amounts: minimum helper, conversions, readings, sum check | `438_*`, `ROLLBACK-438-*`, `assertions/pedido-borrador-montos.sql` | DDL (parallel with WU1) | apply after 437 | ~300 |
| WU3 | 439 ingest: provenance, roles, D1 + later-card rule | `439_*`, `ROLLBACK-439-*`, `assertions/pedido-borrador-pareo.sql` | DDL, 438 signatures | apply after 438 | ~450 (split 439a roles / 439b D1 if review needs) |
| WU4 | 440 edits + text wrapper | `440_*`, `ROLLBACK-440-*`, `assertions/pedido-borrador-edicion.sql` | DDL, 438/439 signatures | apply after 439 | ~400 |
| WU5 | 441 materializer | `441_*`, `ROLLBACK-441-*`, `assertions/pedido-borrador-materializar.sql` | DDL; live `cerebro_registrar_envio` via `pg_get_functiondef` | apply after 440; `relacionadas` sequential | ~300 new + restated 436 body |
| WU6 | 442 panel hook | `442_*`, `ROLLBACK-442-*`, `assertions/pedido-borrador-panel.sql` | WU5 signature; live 191/192 bodies | apply after 441 | ~120 new + restated panel bodies |
| WU7 | Snapshot items extractor + vitest | `pruebas/snapshot/*` | item contract | none | ~300 |
| WU8 | `publicar-bloque` + tests | `infra/n8n/cerebro_n8n.py`, `infra/n8n/tests/test_cerebro_n8n.py` | none | none | ~200 |
| WU9 | Decisor block, harness stub, tests, md5 pin | `pruebas/decisor/decisor.jscode`, `correr.ts`, `decisor-borrador.test.ts` | render contract | one Decisor writer at a time (bot-brevedad session); publish serialized | ~170 |
| WU10 | Eval cases + baseline | `~/cerebro-fase1/pruebas/evals` (local) | render/edit texts | battery runs need owner go-ahead | n/a |
| WU11 | n8n staging integration (incl. error branch, `Merge beneficiario` `alwaysOutputData`) + prompt section | workflow (staging), prompt candidate (local) | WU1-WU9, WU14 applied on staging | single n8n writer; backup before every write | ~80 config |
| WU12 | F2 (444) | `444_*`, assertion | WU5, WU6, WU14 | staging DB | ~200 |
| WU13 | F3 (445) + Decisor stale-quote | `445_*`, assertion, Decisor | WU5, WU9 | staging DB, Decisor md5 | ~350 |
| WU14 | 443 single-writer guard | `443_*`, `ROLLBACK-443-*`, `assertions/pedido-borrador-escritor-unico.sql` | WU5 (writer marker in `_cerebro_escribir_envio`); live bodies of the seven writers via `pg_get_functiondef` | apply after 442; `relacionadas` sequential | ~120 new + restated bodies |
| WU15 | Historical replay harness + sample selection + report | `pruebas/replay/*` | WU7 extractor; WU1-WU6, WU14 applied on staging for the run | production read access is read-only and needs owner go-ahead; one staging replay run at a time | ~400 |

Parallel now: WU1, WU2, WU3, WU4, WU5, WU6, WU14 (coding against the frozen DDL), WU7, WU8, WU10, WU15 (harness code and its vitest; the staging run waits for step 3). Serialized: staging applies 437 -> 443 in order, Decisor publishes (WU9 then WU13, interleaved with bot-brevedad), every n8n write (WU11 only), production steps (owner go-ahead each).

## Open Questions

- [ ] Technical, settle in WU5 (not product): readers that assume recipient positions 1..3 (`cerebro_reparto_cuadre`/`cerebro_reparto_sumas` 359, 358, 366, 284 and the panel read model) must be verified with 4- and 5-card fixtures; any that truncate are fixed in 441 or flagged before `activo`.
- [ ] Technical: in F1 `_cerebro_servicio_verificar` still reads the resolver; a draft part whose service differs from the resolved one is refused by the writer until F3. Measure in the historical replay (writer refusals by reason; `mixed` cases) and in the production shadow monitor before `activo`.
- [ ] Technical, settle in WU6: confirm that the late MMG re-cross (`automation_late_deposit_verification`, 168) runs outside any advisory lock; if it holds row locks first, its hook stays try-lock only (current design) and materialization waits for the next ingestion.
