# Service resolution: one persisted state and one gate

## Objective

Resolve the service of an open shipment once, persist it with a version, and make
every writer consume that state instead of re-resolving on its own.

## Current state (verified)

- Production and staging DBs already have the resolver functions (96 functions,
  20 tables checked by the promotion dry run).
- Production's workflow is half-promoted: the Decisor expects `servicio_resuelto`,
  the live `Contexto conversacion` does not produce it, and `declarar_servicio`,
  `agregar_servicio` and `modificar_operacion` are missing. Staging has them.
- The approved redesign (2026-10-22) persists intent in
  `cerebro_servicio_declarado`, but there is no persisted resolved value. Five
  stores of intent remain: the declaration, `cerebro_destino_pendiente`, the
  operation rail, `cerebro_reparto_planeado`, `cerebro_declaracion_duda`.
- Cash writer: `crm_registrar_datos_entrega_efectivo` already requires an open
  `efectivo_usd` operation, but it is callable from a non-cash service.
- 392 still infers a recarga from the customer's text.

## Design

- New table `cerebro_servicio_resuelto` (do not extend the declaration table: the
  declaration is an input; the resolved state is a versioned fact a writer
  consumes).
- Producer `cerebro_resolver_servicio_fijar(conv, declarado, intencion, monto, exec)`:
  advisory lock, calls the pure resolver, persists, increments `version`, returns
  the resolver output plus `version`/`guardado`.
- Reader `cerebro_servicio_estado(conv)`: the persisted state or a default.
- Gate `_cerebro_servicio_verificar(conv, servicio, partes, version)`: bootstrap
  when there is no state and no open operation; doute blocks; a mixed resolution
  accepts only its persisted parts; otherwise the service must equal the persisted
  one.
- Trigger `cerebro_limpiar_servicio_declarado` also deletes the resolved row when
  the conversation's last open operation closes.
- Writer integration is a second migration: `_cambiar_servicio_core`,
  `_repartir_envio_core`, `_cerebro_aplicar_servicio_base`, `_cerebro_op_parte`,
  `_cerebro_operacion_declarada`, `cerebro_registrar_deposito`,
  `crm_registrar_numeros_recarga`, `cerebro_marcar_destino_usd` and the recipient
  writer. Panel/human paths are not gated.

## Tasks

- [x] M2 Migration 402: gate integration in the priority writers; assertion;
      staging cycle. Applied on staging: dry-run, apply, assertion and rollback
      OK (both function md5 equal to the previous bodies). The gate rejects a
      bot change to a service different from the persisted one and maps it to
      `aplicado=false`; human/panel actors bypass.
- [x] M3 Migration 403: mixed-send parts gate (`_repartir_envio_core`); assertion;
      staging cycle. Applied on staging: dry-run, apply, assertion and rollback
      OK. The gate was corrected before applying: the persisted state stores the
      holder in `servicio` and only the additional services in `partes`, so the
      expected set is their union and a subset (partial split) is allowed.
- [x] M4 Migration 404: deposit, recarga, recipient and cash gates; assertion;
      staging cycle. Applied on staging: dry-run, apply, assertion and rollback
      OK over 12 functions. The deposit uses the real rail (a first Zelle
      deposit and a Zelle sum are accepted); marcar_destino persists the new
      rail through the producer and gates the fresh state; the recarga gate runs
      before the declaration; the cash writer returns `servicio_no_efectivo` and
      writes nothing; the beneficiary/reparto/zelle callers map
      `servicio_gate:`. Pending mapping in n8n: `Registrar deposito auto` and
      the partial `repartir_envio` path.
- [x] M5a Migration 405 (producer wiring): `cerebro_declarar_servicio` persists
      the resolved state right after the declaration, so a declared change
      reaches `_cambiar_servicio_core` already agreeing with the persisted
      state; `_cerebro_aplicar_servicio_base` re-produces with the intent of
      the call (a mixed send resolved as a plain change lost its holder); the
      doubt set narrows to the money-attribution motives (grupo_mixto,
      depositos_separados) - a business state (below minimum, no promo, moving
      operation) and several empty operations must never freeze the writers;
      the state keeps the declared service when the money is not there yet and
      the other open services as parts; `_cerebro_servicio_verificar` accepts
      the holder or any persisted part for a single-service writer; new
      `cerebro_registrar_deposito_auto` maps `servicio_gate:` to a refused row
      so the vision branch never dies. Applied on staging: dry-run, apply,
      assertion and rollback OK over 5 functions. Related assertions: 28 SAME,
      1 DIFF (this migration's own guard, RED before / PASS after).
- [x] M5b n8n staging: `Contexto conversacion` calls
      `cerebro_resolver_servicio_fijar(v.id, NULL, NULL, NULL, $3)` ($3 =
      `$execution.id`) instead of the pure resolver, and `Registrar deposito
      auto` calls `cerebro_registrar_deposito_auto`. Staging: versionId ==
      activeVersionId after the write, 133 nodes, Decisor md5 unchanged. The
      query was smoke-tested against staging inside a rolled-back transaction
      (empty conversation: version 1, no service; open zelle operation plus a
      declaration: version 2, servicio zelle, permitido). The agent tools
      `declarar_servicio`/`agregar_servicio`/`modificar_operacion` were already
      present in staging.
- [ ] M5c Contract note: a service that joins a send is declared before its
      writer runs. Five older assertions encoded the previous opener behaviour
      (a recarga opened by its numbers writer, a split adding an undeclared
      service); they now declare the recarga first. Production behaviour change
      to confirm at M7: with a resolved state, `crm_registrar_numeros_recarga`
      no longer opens a recarga that was never declared, and
      `cerebro_repartir_envio` no longer introduces a service the state does
      not hold.
- [x] M6 Remove the 392 text branch (recarga only by declaration or open op).
      Migration 406: `cerebro_guardar_beneficiario_auto` no longer declares a
      recarga from the batch text nor registers the mobiles it carries; the
      268 branch (open or declared recarga) and the multi-mobile refusal stay.
      The protection stays too: when the text asks for a recarga and there is
      neither a declaration nor an open recarga, a bare Cuban mobile is not
      written as a `cuban_card` recipient. Applied on staging: dry-run, apply,
      assertion and rollback OK. Related assertions: 11 SAME, 1 DIFF (this
      migration's own guard). `recarga-text-intent.sql` was deleted: it guarded
      the removed behaviour and the new assertion supersedes it.
- [x] M7 Staging replay of the real cases (1232671b, 4afda26a, the cash
      rejections, a mixed send): `supabase/staging/assertions/replay-m7.sql`.
      The staging workflow is never executed (shared WhatsApp token), so the
      replay reproduces the tool sequences against the staging functions in a
      rolled-back transaction. Findings:
      - 1232671b: the recarga text no longer becomes a cuban_card recipient; once
        declared, the number lands on a recarga. Green after 406.
      - 4afda26a: the replay reproduced the live defect - the card data landed on
        the cash operation. Migration 407 (`cerebro_guardar_beneficiario` refuses
        a card on a definite non-card rail; a rail-less operation still takes it)
        closes it. Applied: dry-run, apply, assertion and rollback OK; related
        assertions 33 SAME, 1 DIFF (the replay guard, RED before / PASS after).
      - the cash rejections: the cash writer refuses a card operation with no
        cash operation to write to, and after declaring cash the rail changes and
        the recipient is accepted.
      Not covered: an end-to-end n8n execution (forbidden on staging) and the
      agent prompt guidance to declare before writing - both belong to M8.
- [x] M8a Production DB: 401-407 applied with the owner's go-ahead on
      2026-11-28 22:35 UTC (`OK` per migration, versions 20261128223522-30).
      `verificar`: 23/23 functions equal to staging. `previa` was SEGURO: 18
      functions EQUAL, 5 NEW, no DIFFERENT/MISSING/EXTRA.
- [x] M8b Production n8n (applied 2026-11-28, owner go-ahead). Production
      is half-promoted: 126 nodes, its `Contexto conversacion` exposes neither
      `servicio_resuelto` nor `envio_mixto`/`monto_recibe_*` while the Decisor
      (same md5 as the repo) reads them, it has no
      `declarar_servicio`/`agregar_servicio`/`modificar_operacion`, and
      `Registrar deposito auto` calls the untolerant wrapper. Its
      `registrar_numeros_recarga` already passes `p_abrir => true`, so recargas
      can still be opened by the agent. Prepared change (+3 nodes, 129):
      Contexto gains the four fields and `cerebro_resolver_servicio_fijar`
      ($3 = `$execution.id`), the deposit node calls
      `cerebro_registrar_deposito_auto`, and the three tools are cloned from
      staging with the production credential. Structural checks pass and the
      prepared Contexto query runs on staging in a rolled-back transaction;
      backup `produccion-jEzlVLCLUaJhVwzs-f05eabd8-...-20261128-164223.json`.
      Applied: live versionId == activeVersionId
      (b2f23807-0bc9-4257-b12a-3c36a0ee97ce), 126 -> 129 nodes, Decisor md5
      d6cf190e unchanged, the three tools wired with `Supabase Account`, and a
      read-only check confirms every function the new Contexto calls exists in
      production (cerebro_monto_recibe, cerebro_riel_op, cerebro_reparto_cuadre,
      cerebro_declaracion_pendiente, cerebro_resolver_servicio_fijar,
      cerebro_servicio_estado, cerebro_registrar_deposito_auto). No
      deactivate/activate was needed.

## Acceptance

- Two consecutive reads of the state return the same version; a new resolution
  increments it.
- A writer that targets a different service writes nothing and gets
  `servicio_distinto`.
- The cash writer on a non-cash resolution writes nothing and gets
  `servicio_no_efectivo`.
- A recarga text with no declaration opens nothing.
- A mixed send still creates linked operations with the exact persisted parts.
- A doubt blocks every write until it is cleared.

## Status

Branch `fix/service-resolution`. Migrations 401-407 applied on staging, all
cycles green. The gates are live there: the producer runs from
`Contexto conversacion` and from every declaration, no customer text opens a
recarga, and a card is never written on a non-card operation. Next: M8
(production promotion, each step with the owner's go-ahead). Production
untouched.

## Production test number (2026-11-28)

- Removed the `Modo prueba sin Decisor` Code node from production (it stripped the
  Decisor's context block for the owner's number 5219624564224 and forced the agent
  route). Production is now 128 nodes, versionId a60b9551 (== activeVersionId).
- Wiped the memory of that number with an audited block: conversation
  6e5efa18-... (contact e7d813ce-...), its messages, every conversation-scoped row
  and `cerebro_memoria`; the contact row stays. Verified 0 conversations, 0 memory
  rows, 0 state rows.
- Replay chosen for the first test: 1232671b shape - "Quiero una recarga para el
  55501234". Before: the mobile became a cuban_card recipient on a remesa. After:
  no cuban_card, and the recarga must be declared.
- RESULT (2026-11-28 23:19 UTC, execution 882550, conversation dd713970-...):
  the Decisor's `[CONTEXTO DEL SISTEMA]` block reached the agent (bypass gone);
  the agent declared recarga; the state persisted (version 2, servicio recarga);
  one operation recarga/recarga 6200 GYD; one beneficiary of type `recarga` with
  the mobile; no cuban_card anywhere. The bot answered asking for the receipt.
  The defect of 1232671b did not reproduce.

## Receipt replay result (2026-11-28 23:32 UTC)

- Receipt TransID 10406868935111 (6,200 GYD, previously consumed by a completed recarga)
  was freed for the test: `depositos_mmg` consumido_en/operation_id/deal_id null, its
  case link and its image-dedupe row removed. The audit row keeps the full original
  state for restoration (operation 484ec75d, case fadf0922, hash row).
- The capture arrived at 23:32:25, execution 882642: no node error.
  `Registrar deposito auto` -> accion `movido`; `Cruzar deposito con MMG` ->
  `verificado`, metodo `exacto`, 6,200 GYD, saldo 0. The deposit landed on the open
  recarga operation c87a355a (recarga/recarga, ready_to_transfer, 1 receipt, 1
  recipient). Contexto version 4, servicio recarga, no doubt. No gate refusal.
- The bot answered confirming the verified deposit.
- Pending owner decision: restore the receipt to the original operation (and wipe the
  test conversation) or keep the test result.

## Second replay (Zelle) - prepared 2026-11-28 23:45 UTC

- First replay closed: receipt 10406868935111 restored to its original operation
  484ec75d (case fadf0922, original consumido_en), its image-dedupe row restored,
  and the test conversation dd713970 wiped. Verified: deposit back on the completed
  recarga, 0 conversations for the test number.
- Second receipt freed for the next replay: 10406951819248, 28,600 GYD (110 USD at
  260), received 2026-11-27 13:39 (34 h, inside the 72 h cruce window), from a
  completed remesa; case link and image hash removed, original state in the audit.
- Replay chosen: first Zelle deposit (writer-gates case i). Before the redesign the
  deposit gate compared the declared service instead of the operation's rail and a
  first Zelle deposit could be refused. Script: "Quiero enviar 110 USD por Zelle",
  the name/email it asks for, then the receipt image.

## Second replay result (Zelle) - 2026-11-28 23:45 UTC

- The agent declared zelle with the new tool (state v3, later v5, no doubt).
- Recipient: one partial `zelle` row replaced by the complete one (PRUEBA Zelle,
  prueba.zelle@example.com, 110 USD) - one vigente row, correct.
- Receipt 10406951819248 (28,600 GYD) consumed at 23:45:50 by operation 0d921d30
  (remesa / rail zelle). `Registrar deposito auto` -> accion `movido`, no refusal;
  `Cruzar deposito con MMG` -> `verificado`, metodo `exacto`, saldo 0. Operation
  ready_to_transfer. No node error in 882744/882745.
- Before the redesign the deposit gate compared the declared service instead of the
  operation's rail and could refuse a first Zelle deposit (writer-gates case i).
- Pending: restore receipt 10406951819248 to operation 613fb09b (case 79ee1d95) and
  wipe conversation eddde816, on the owner's word.

## M9 mixed send: the plan must be written (2026-11-29)

Production replay 2026-11-29 00:00 UTC (test number, mixed send) failed: the agent
quoted 86 USD + 600 CUP and told the customer "queda cubierto todo", but no tool
call carried 22,400: the clasica operation stayed at 0, the whole 28,600 landed on
the recarga, the cross saw saldo < 0 and marked it `incident`, the loop guard paused
the chat and the bot never got the turn that would have called repartir_envio.

- 408 (`cerebro_cruzar_depositos`): an over-deposit on a conversation whose
  persisted state has parts stays in `deposit_verification` instead of incident.
  Applied on staging: dry-run, apply, assertion and rollback OK; related 48 SAME,
  1 DIFF (the new guard).
- Decisor (409 note `PARTES SIN MONTO`): when the state declares parts and one of
  them is a real part (it has recipient data) without an amount, the model is told
  to register the amount with `modificar_operacion`/`agregar_servicio` BEFORE asking
  for the receipt, and forbidden from saying the deposit covers everything. An abandoned
  service (no data) does not trigger it. Published to staging (md5 3c227cd5).
  Tests: 275 pass, including two new cases (fires / does not fire).
- Production (2026-11-29 00:41 UTC, owner go-ahead): 408 applied
  (20261129004131, `verificar` 1/1 equal to staging) and the Decisor published
  (md5 3c227cd5, versionId == activeVersionId, 128 nodes). The failed mixed test
  was wiped and receipt 10406951819248 left unclaimed for the retest; its original
  operation 613fb09b is still pending restoration when testing closes.

## M10 mixed send: a bare mobile is not a recarga number (409)

Production retest 2026-11-29 00:47-00:52 UTC passed the core case: agregar_servicio,
the clasica amount recorded, repartir_envio split the deposit (ops 56a38dd7 recarga
6,200 and 180542c3 clasica 22,400, one mixed_group_id, both ready_to_transfer, no
incident, chat not paused). Residual: the recarga operation held TWO numbers, the
customer's (53456789) and the clasica recipient's phone (53821204), both written by
`cerebro_guardar_beneficiario_auto` (268).

- 409 adds one guard: when the conversation has two or more open operations with
  different rails (a real mixed send), a bare mobile is not registered as a recarga
  number; the tool answers that the agent decides the part. A single recarga -
  including one replacing an open remesa (1232671b replay) - keeps the old path.
  The first draft used `partes` and broke replay-m7; the rail count is the precise
  signal.
- Staging: dry-run, apply, assertion and rollback OK; related 13 SAME, 1 DIFF.
- Production: applied 20261129005914, verificar 1/1 equal.

## M10b mixed retest: the split came out inverted (2026-11-29 01:16 UTC)

Second mixed retest: the plan was recorded (agregar_servicio, clasica 22,400 via
modificar_operacion) and 409 held on its path, but the split was called inverted
(`recarga 22,400, clasica 6,200`) and the recarga ended with a second number.

- Cause 1: the single conversation objective (22,400, the clasica quote) was attached
  to the recarga holder by the deposit; the resolver's reparto_pendiente takes the
  holder's part from that objective, so the 325 note handed the agent the swapped parts.
- Cause 2: the deposit itself (`cerebro_registrar_deposito`) harvests recarga numbers
  from the customer's recent text when the operation is a recarga; 409 only guards
  `cerebro_guardar_beneficiario_auto`.
- Fix A (Decisor, 410 note): the split parts come from each open operation's
  `monto_acordado_gyd` when all are positive and sum to the deposit; the objective is
  the fallback. Two new tests.
- Fix B (migration 410): the deposit skips the text harvest when the conversation has
  two or more open rails (same signal as 409), in both the movido and the creado branch.
- Staging: 410 dry-run/apply/assertion/rollback OK; related 48 SAME, 1 DIFF. Decisor
  published (md5 1d9072e3).
- Observation: the loop guard paused the conversation again ("bucle") after ~10
  messages in 12 minutes; the tests must be spaced.
- Production (2026-11-29 01:34 UTC, owner go-ahead): 410 applied
  (20261129013433, verificar 1/1 equal) and the Decisor published (md5
  1d9072e3, versionId == activeVersionId, 128 nodes). Test conversation
  d4e2c81f wiped; receipt 10406951819248 free again for the retest.

## Bucle guard fix (2026-11-29)

The test chats kept pausing (`ai_handoff_reason='bucle'`). The node `Control de
abuso` counted BOT messages with a question mark containing the word "clasica"
(or "app"+"agente") in the last hour and handed off at 4. Any clasica send repeats
the word in confirmations, so a normal customer could be paused. Fix: the clasica
branch now requires "tropical" in the same message, like the app+agente branch.
Applied to staging (920b34da) and production (6122e8a9); versionId ==
activeVersionId in both, Decisor unchanged.

## M11 one write of the confirmed plan (staging, 2026-11-29)

- Migration 411: `cerebro_registrar_envio(conv, plan, actor, exec)` validates the
  whole plan (known services, positive amounts, a recarga with no card and with its
  number, a 16-digit card, a card phone never used as a recarga number, parts
  summing to the total) and writes it in one transaction; an incomplete plan returns
  ok=false with `faltantes` and writes nothing. Applied on staging: dry-run, apply,
  assertion and rollback OK. Assertion covers the complete mixed plan, the card-phone
  rejection and the incomplete plan.
- n8n staging: tool node `registrar_envio` cloned from `agregar_servicio` with the
  staging credential, wired to `Agente Remesas` (134 nodes, versionId ==
  activeVersionId, Decisor unchanged).
- Pending: a Decisor note ordering its use (one call with the complete plan before
  asking for the receipt), and a staging test of the mixed case.

## M12 a late deposit opened a second recarga (417, staging) - 2026-11-29

Production case (Mirialis, conversation 566b3200): the recarga was opened on
11-28 with an AGREED 6,200 GYD (no money) and its number 59139012. The deposit
arrived 22 h later; the writer opened a second recarga beside it (876d553c, the
deposit and the number) and left the first one (fc64d2d4) empty until it was
cancelled by hand on 11-30.

- Reproduced on staging in a rolled-back transaction with the real functions:
  one open recarga (agreed amount, one number, backdated 22 h) + a 6,200 GYD
  deposit -> three open operations became two, the receipt on the new one.
- Cause: 391's freshness window (`completar_ventana_horas`, 6 h) refused the
  day-old operation as a deposit target even though it was the conversation's
  only operation of that rail and carried the agreed amount. The resolver
  already named recarga; the writer reacted by creating a new one.
- Migration 417 (`cerebro_registrar_deposito`, live body + one eligibility
  clause): past the window an operation is still this deposit's target when
  `cerebro_riel_op(ro.id)` equals the service the resolver named and it holds
  an AGREED amount or is completely empty (no amount, no current recipient).
  391's protection stays: an operation with a recipient of its own, or another
  rail, is not reused.
- Assertion `deposito-reutiliza-acordado.sql`: A stale agreed reused; B foreign
  rail not reused; C fresh reused; D with money reused; E recipient-only not
  reused; F empty reused. RED before applying (A and F), green after.
- Staging cycle: dry-run, apply, assertion, rollback OK (md5 restored);
  related assertions 49 SAME, 0 DIFF.
- Production: applied 2026-11-30 (version `20261130020652`), `verificar` 1/1
  EQUAL to staging (md5 `ea54c4ce`). `previa` was SEGURO (one EQUAL function,
  no DIFFERENT/MISSING/EXTRA). 414 is not used; 417 is used.

## M13 Zelle+tarjeta goes to the bot, not to a human (Decisor) - 2026-11-30

First end-to-end try (production, conversation 95888d5a, execution 893900): the
customer asked 110 USD as 50 Zelle + 60 clasica, gave the data and the receipt,
and the bot stopped. The Decisor's `MEZCLA DE VIAS` note
(`pruebas/decisor/decisor.jscode:821`) ordered `derivar_humano` for any send
that mixes Zelle with Cuban data: it predates `registrar_envio` and blocked
exactly the combination 412 writes. The deposit landed anyway (operation
06d7b662, 28,600 GYD, `ready_to_transfer`, 1 receipt, 0 recipients) and the
conversation was handed off with `solicitud_cliente`.

- Fix (owner decision: the bot handles it): the note now orders ONE
  `registrar_envio` call with the complete plan (Zelle part + Cuban part with
  card, phone and amounts), reads `faltantes` on refusal, and forbids
  `derivar_humano` for this mix. Two tests in `decisor-notas.test.ts`
  (fires / does not fire); 278 green; md5 `706bdd01`.
- Staging: published (versionId 43d456de == activeVersionId, repo match yes).
  Production: published (versionId bc8de7ec == activeVersionId, 129 nodes,
  Decisor md5 `706bdd01`, repo match yes). Backups in
  `~/cerebro-fase1/respaldos-n8n/` for both.
- Note for the retest: the 19-digit number the customer sent is not a card;
  412 requires 16 digits. Use `4111111111111111` with celular `52902365`.
- Failed-test cleanup (one audited correction, 2026-11-30): receipt
  10406951819248 returned to operation 613fb09b (`consumido_en`
  2026-11-27 13:41:02.753138), case link restored to 79ee1d95, original image
  hash row restored, conversation 95888d5a wiped (messages, operations,
  receipts, case, telemetry). Verified: deposit on 613fb09b, link 79ee1d95,
  hash `7b574c9d…`, 0 rows left for the conversation.
- Second try (conversation 2540b84e): the note did not fire. With a 16-digit
  card AND the phone, the beneficiary chain took its `tarjeta+celular` branch
  and the ZELLE block (where the note lived) is inside the chain's last `else`,
  so it never ran; the agent used `gestionar_beneficiario` and
  `registrar_beneficiario_zelle`. The receipt also went to `incident`
  (`ya_reclamado`) because the previous cleanup had restored it to its original
  operation, and the classica part kept 0 GYD (no split without a verified
  deposit).
- Fix (owner design, 2026-11-30): the send is filled PART BY PART. The part is
  created when the customer asks for it (`agregar_servicio`, with its GYD amount
  as soon as it is known); each recipient is registered when its data arrives
  (`registrar_beneficiario_zelle`, `gestionar_beneficiario`); once BOTH parts
  have their amount, ONE `repartir_envio` with both parts leaves the planned
  split, and the deposit applies it (the 277/369 mixed-send path). The MEZCLA
  note runs BEFORE the beneficiary chain so a 16-digit card or several cards no
  longer skip it, and for this mix it suppresses the multi-beneficiary note
  (which ordered `registrar_reparto_multiple`). Tests: fires with phone only,
  with card+phone, and with several cards (multi note absent); 280 green, md5
  `27f1720d`; staging published (versionId b101e037 == activeVersionId).
- New test rule (owner, 2026-11-30): before every test that uses a receipt,
  free it in the MMG book (remove case link and image hashes) and wipe the
  number's history (`conversations` + `cerebro_memoria`) to start from zero.
  Restore the receipt to 613fb09b / case 79ee1d95 only when the whole test
  series closes. Applied now: receipt free, hashes and case link removed,
  conversation 2540b84e and its 10 memory rows wiped.

## M14 the law: the amount of each part comes from the quote, in SQL (418)

Third try (conversation 1db1e725): the bot followed the new note, registered
both recipients and called `repartir_envio`, but with `zelle 23400, clasica
5200` — the clasica minimum. The split was accepted and the clasica part kept
20 USD. The amount of a part still lived in a sentence the model could ignore.

Owner law (2026-11-30): no patches. If something must happen, it happens in SQL
or in the data, and the fix must serve the other problems we already have.

- Migration 418 `_cerebro_sembrar_montos_cotizados(conv)`: reads the quotes the
  bot itself gave (the `tool_execution_log` rows `cerebro_registrar_via_cotizada`
  leaves) and writes the GYD amount onto each open, money-less operation of
  that rail with `_cerebro_fijar_monto_acordado` (an agreed amount, never
  money). Quotes older than the last closed send do not count. Idempotent.
  Called from `cerebro_repartir_envio`, `cerebro_registrar_deposito` and
  `cerebro_verificar_coherencia_servicio` (after every turn, so the panel sees
  it).
- `cerebro_repartir_envio`: a part takes the amount recorded on its operation,
  never the caller's number; and when no plan exists and the caller gives the
  deposit holder more than the remainder of the recorded parts, the holder
  takes the remainder. An under-assigned holder is left alone (deliberate
  partial split). The plan-existence and under-assignment exceptions keep the
  facts-not-a-refusal behaviour of 369/370.
- Assertion `montos-cotizados.sql`: A (no deposit: the plan carries 13,000 /
  15,600 despite the caller's wrong numbers), D (verified deposit on the Zelle
  holder: the same correction, one mixed group), B (a person's amount is never
  overwritten), C (old quotes ignored).
- Staging: dry-run, apply, assertion, rollback OK (md5 restored). Related:
  18 with 17 SAME and 1 DIFF by design (`partial-deposit-split` case 4: the
  cup part's recorded 15,000 replaces the caller's 3,000, so the refusal is the
  sum-over-deposit one; RED on base, PASS with 418); deposit set 50 with 50/49
  and the same intentional DIFF.
- Production (owner go-ahead, 2026-11-30): applied version `20261130034041`,
  `verificar` 4/4 EQUAL to staging.

## M15 one writer: registrar_envio leaves the plan (419, staging) - 2026-11-30

Owner's rule applied: the confirmed plan is written by ONE writer, and no
number comes from the model. `registrar_envio` (411/412) already wrote the parts
and recipients; `repartir_envio` was a second writer the agent called with
numbers it computed itself, and the declaration path could split on its own with
the resolver's minimums.

- Migration 419: `cerebro_registrar_envio` takes each part's amount from the
  latest quote for its rail (any number in the model's plan is replaced; quotes
  before the last closed send do not count; the incoming total is ignored), and
  with two or more parts it calls `_cerebro_reparto_planear` itself. If a
  deposit was already verified before the plan, it applies it in the same
  transaction. It sets `wacrm.registrar_envio=1` for its transaction, and
  `_cerebro_aplicar_servicio_base`'s mixto branch, with that flag, records the
  part but does NOT split (the single writer owns the split). Response carries
  `plan` and `plan_aplicado`.
- Decisor: the MEZCLA note orders ONE `registrar_envio` with both parts and each
  recipient (amounts from the quote, no numbers); the 325/deposit notes order
  `registrar_envio` instead of `repartir_envio`; the ENVIO MIXTO note forbids
  changing the split. 280 tests green, md5 `edbb5d61`; staging published
  (versionId f1a1c33e == activeVersionId).
- n8n staging: the `repartir_envio` tool node removed from the agent (133
  nodes, versionId 18b1269d == activeVersionId). The function stays in the
  database for the panel and for a person.
- Assertion `registrar-envio-unico.sql`: A (wrong numbers in the plan, quotes
  win, plan left), B (deposit verified before the plan, the same call applies
  it), C (single part, no plan), D (no quote and no amount, faltantes).
  Related: 3 SAME (registrar-envio*) and 15 SAME (aplicar-servicio path).
- Production (owner go-ahead, 2026-11-30): 419 applied (version
  `20261130044604`, `verificar` 2/2 EQUAL); Decisor published (md5 `edbb5d61`,
  versionId 44f7318d == activeVersionId, 129 nodes); then the `repartir_envio`
  tool node removed (128 nodes, versionId 2390d184 == activeVersionId, active;
  the deactivate/activate was the authorized brief stop). Staging stays at 133
  nodes with the same Decisor.

## M16 the minimums are information, not an amount (420) - 2026-11-30

Owner's clarification: the minimums exist so the bot does not create operations
with senseless amounts (1,000 CUP, 10 USD clasica); they are reference
information, NOT a value to store. The resolved state
(`cerebro_servicio_resuelto.partes`) kept the resolver's minimum as the part's
amount (`clasica: 5200`) while the operations and the split said 15,600.

- Migration 420: `_cerebro_partes_con_monto_real(conv, partes)` gives each part
  the amount recorded on the open operation of its rail (the quote the
  conversation agreed); the minimum stays only as the fallback when no
  operation carries an amount yet. `cerebro_resolver_servicio_fijar` persists
  the producer's parts through it, and `cerebro_registrar_envio` re-applies it
  to the state after the plan and the operations are written (version +1 only
  when the value changes).
- Assertion `registrar-envio-unico.sql` case E: after the single writer, the
  state carries 15,600, not the 5,200 minimum.
- Staging: dry-run, apply, assertion, rollback OK (md5 restored); related
  `cerebro_resolver_servicio_fijar`: 3 SAME (producer-wiring, servicio-resuelto,
  writer-gates).
- Production (owner go-ahead, 2026-11-30): applied version `20261130050814`,
  `verificar` 3/3 EQUAL to staging. The single-writer test conversation
  0016fe64 was closed and cleaned (receipt free, case/hash removed, number
  history wiped) for the state retest.

## M17 clasica / tropical take card and phone, never a name (421) - 2026-11-30

Owner, after the state retest: the bot wrote and read back a name on the
clasica part ("Nombre: Seli Peres"). The clasica (and tropical) service has only
the card and the phone; the name and the email belong to the Zelle part. The
phone is always asked, but it is not required to register the send.

- Migration 421: `cerebro_registrar_envio` drops the name for the clasica /
  tropical part before the recipient writer runs, so a name the model sends is
  never stored nor confirmed. The confusion came from the single writer taking
  the customer's Zelle name into both parts.
- Decisor MEZCLA note: the card part goes with card and phone only (NUNCA
  nombre); the phone is always asked but if the customer does not give it the
  send is registered anyway. 280 tests green, md5 `c49e5d82`.
- Assertion `registrar-envio-unico.sql` case F: a name on the clasica part is
  not stored.
- Staging: dry-run, apply, assertion, rollback OK; related 3 SAME. Decisor
  published (md5 `c49e5d82`).
- Production (owner go-ahead, 2026-11-30): 421 applied (version
  `20261130052242`, `verificar` 1/1 EQUAL); Decisor published (md5 `c49e5d82`,
  versionId c8373b5d == activeVersionId, 128 nodes).

## M18 the parts' amounts survive the post-turn producer (422) - 2026-11-30

State retest (conversation 8afdffb9): the split was right (13,000 / 15,600,
one group) and the clasica went with card and phone, no name. But the resolved
state ended as `partes: [{servicio: zelle}]` with no amount: 420 applied the
helper before the 'ninguna' branch of `cerebro_resolver_servicio_fijar`, and
that branch rebuilds the parts with only the service; the post-turn producer
(`Verificar coherencia servicio`) then wrote the state without the amount.

- Migration 422: the helper call moves after every parts shape is built, so the
  state keeps the amount recorded on each operation.
- Assertion `registrar-envio-unico.sql` case E2: after
  `cerebro_verificar_coherencia_servicio`, the state still carries 15,600.
- Staging: dry-run, apply, assertion, rollback OK; related 3 SAME.
- Production (owner go-ahead, 2026-11-30): applied version `20261130053648`,
  `verificar` 1/1 EQUAL. Test conversation 8afdffb9 closed and cleaned for the
  final retest.

## Series closed - 2026-11-30

Final retest (conversation 353f9bd6) passed all four points: split 13,000 /
15,600 in one group, Zelle with name, clasica without name, and the state
keeping the part amounts after the post-turn producer. The series was then
closed with one audited correction: receipt 10406951819248 returned to
operation 613fb09b (consumido_en 2026-11-27 13:41:02.753138), case link
79ee1d95 and the original image hash `7b574c9d…` restored, and the test
conversation plus the number memory wiped (0 rows). Verified.
