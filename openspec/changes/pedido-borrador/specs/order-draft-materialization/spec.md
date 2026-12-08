# Order Draft Materialization Specification

## Purpose

The single writer that turns the draft into `remittance_operations` and `remittance_beneficiaries`. The agent no longer types the plan; the writer reads the draft. Phase tags: F1 recipients and single-service sends; F2 materialization during human attention; F3 mixed sends and post-deposit changes.

Synthetic data: cards `9200 0000 0000 0001..0005`, phones `59900001..59900005`.

## Requirements

### Requirement: One writer reads the draft (F1)

`cerebro_registrar_envio` MUST be the only path that materializes operations and recipients from a draft. It MUST read the draft, not a positional plan supplied by the model. Any plan-like input from the model MUST be ignored or rejected.

#### Scenario: Materialize from draft state (F1)

- GIVEN a draft with part 1 complete (card, phone, amount) and a deposit attached
- WHEN the writer is called with only the conversation reference
- THEN operations and recipients reflect the draft exactly

#### Scenario: Model-supplied plan is not trusted (F1)

- GIVEN a draft with part 1 amount 5000
- WHEN the writer is called with a plan stating amount 9000
- THEN the written amount is 5000 or the call is rejected with `plan_input_not_supported`

### Requirement: Materialization moment (F1)

The writer MUST materialize an operation when its part is complete AND a deposit exists. It MUST NOT require an additional customer confirmation. A part is complete when all required fields of its service are `given` or `confirmed` and none is `doubtful`. Parts that are incomplete MUST wait and MUST NOT block completed parts.

#### Scenario: Complete part with deposit (F1)

- GIVEN part 1 is complete and a deposit exists
- WHEN the writer runs
- THEN an operation is written for part 1 without asking the customer to confirm

#### Scenario: Complete part, no deposit (F1)

- GIVEN part 1 is complete and no deposit exists
- WHEN the writer runs
- THEN nothing is materialized

#### Scenario: Incomplete part waits, complete part proceeds (F1)

- GIVEN part 1 complete and part 2 lacking a phone, with a deposit
- WHEN the writer runs
- THEN part 1 is materialized and part 2 is not
- AND the render lists part 2's phone as missing

#### Scenario: Doubtful field blocks its part (F1)

- GIVEN part 2 has a `doubtful` phone
- WHEN the writer runs
- THEN part 2 is not materialized until the doubt is resolved

### Requirement: Deposit verified from the panel triggers materialization (F1)

When a human verifies a deposit from the panel, the system MUST trigger materialization immediately through the same single writer, under the same rules (complete part + deposit), without waiting for a customer message and without sending any customer message. The call MUST be idempotent with bot-triggered calls: whichever path runs first materializes, the other reports `unchanged`. It MUST run under the per-conversation lock.

#### Scenario: Panel verification materializes without a customer message (F1)

- GIVEN part 1 is complete and the deposit is still unverified
- WHEN a human verifies the deposit from the panel
- THEN the writer runs at once and writes the operation and recipient for part 1
- AND no message is sent to the customer

#### Scenario: Panel and bot trigger together (F1)

- GIVEN the panel verification and a bot turn call the writer concurrently
- WHEN both complete
- THEN exactly one set of operations and recipients exists and the second call reports `unchanged`

#### Scenario: Panel verification with no complete part (F1)

- GIVEN a deposit is verified from the panel and no part is complete
- WHEN the writer runs
- THEN nothing is materialized and the draft stays active (a draft with a deposit never expires)

### Requirement: Never materialize a part below its service minimum or from a bare number (F1)

The writer MUST NOT materialize a part whose amount is below its service minimum (see order-draft amount interpretation), and MUST NOT materialize anything from a loose number alone. A recarga or saldo target number MUST NOT yield a Cuban-card operation.

#### Scenario: Recarga number never becomes a CUP operation (F1)

- GIVEN a draft holding only a pending loose number `59900004` with a deposit
- WHEN the writer runs
- THEN no operation is written

### Requirement: Customer sees the full summary (F1)

Whenever the draft changes or the writer materializes, the customer MUST be shown the complete draft summary so they can correct it. The summary MUST list every part with service, amount, card last-4, phone and state, plus any surplus and missing items.

#### Scenario: Summary after materialization (F1)

- GIVEN the writer materialized part 1 of a three-part draft
- WHEN the bot replies
- THEN the reply includes all three parts, marking the materialized one and the missing items of the others

### Requirement: N recipients without a cap (F1)

The writer MUST support any number of recipients in one request. There MUST NOT be a 3-recipient limit nor positional slots.

#### Scenario: Five cards (F1)

- GIVEN a draft of five complete card parts and a deposit equal to their sum
- WHEN the writer runs
- THEN five recipient rows are written, each with its own card, phone and amount

#### Scenario: Fourth recipient added later (F1)

- GIVEN three recipients are materialized and not completed
- WHEN the customer adds a fourth complete card part within the deposit
- THEN a fourth recipient is written and the first three are unchanged

### Requirement: Idempotency (F1)

Calling the writer repeatedly with an unchanged draft MUST produce no additional rows and no modifications. A replayed customer message MUST NOT create a second operation or recipient.

#### Scenario: Second call is a no-op (F1)

- GIVEN a draft already materialized
- WHEN the writer is called again
- THEN no row is inserted or updated and the result reports `unchanged`

#### Scenario: Concurrent duplicate calls (F1)

- GIVEN two writer calls for the same draft at the same time
- WHEN both complete
- THEN exactly one set of operations and recipients exists

### Requirement: Mixed services as one mixed send (F3)

A draft with parts of different services MUST be materialized as one mixed send sharing a `mixed_group_id`, each part as its own operation of the right service. For new requests the planned-split source MUST NOT be used.

#### Scenario: Recarga + card + Zelle (F3)

- GIVEN a complete draft with a recarga part (3000), a cuban_card part (10000) and a zelle part (7000) and a deposit of 20000
- WHEN the writer runs
- THEN three operations of the three services exist sharing one `mixed_group_id`
- AND the sum of operation amounts is 20000

#### Scenario: Single-service draft has no mixed group (F3)

- GIVEN a draft with one service only
- WHEN the writer runs
- THEN no `mixed_group_id` is assigned unless the existing single-service multi-recipient representation requires none

### Requirement: Draft changes propagate while not paid or completed (F3)

After materialization, accepted draft edits MUST update the corresponding operations and recipients while the operation is not paid or completed. After completion the writer MUST leave the operation untouched, and the edit MUST be rejected with `operation_completed`.

#### Scenario: Change of card before payment completes (F3)

- GIVEN an operation materialized and not completed
- WHEN an accepted edit changes the part's card
- THEN the writer updates that operation's recipient to the new card

#### Scenario: Change after completion (F3)

- GIVEN a completed operation
- WHEN an edit changes its part
- THEN the operation is untouched and the edit is rejected

#### Scenario: Removed part before payment (F3)

- GIVEN a part materialized as an operation not completed
- WHEN the customer removes the part and the edit is accepted
- THEN that operation is cancelled by the writer and the amount appears as surplus in the draft

### Requirement: Materialization while a human attends (F2)

When a human attends the conversation, the writer MUST still materialize operations and recipients from the draft under the same rules (complete part + deposit). It MUST NOT overwrite recipients registered by an admin or the agent, and it MUST NOT send any customer message.

#### Scenario: Human attending, complete part, deposit exists (F2)

- GIVEN the bot is silent because a human attends, a part is complete and a deposit exists
- WHEN the silent ingestion triggers the writer
- THEN the operation and recipient are written
- AND no message is sent to the customer

#### Scenario: Admin recipient present (F2)

- GIVEN an admin registered recipient X for part 1
- WHEN the writer runs for the same part
- THEN recipient X is kept unchanged

### Requirement: Atomic and auditable writes (F1)

The writer MUST write operations and recipients of one request atomically: either all rows for the call are written or none. Each written row MUST be traceable to the draft part and the edit-log entries that produced it.

#### Scenario: Failure mid-way leaves nothing (F1)

- GIVEN a draft with two complete parts where the second violates a constraint
- WHEN the writer runs
- THEN no operation or recipient is written and the error is reported

#### Scenario: Traceability (F1)

- GIVEN a materialized recipient
- WHEN auditing it
- THEN the draft part id and source message ids of its card and phone are retrievable
