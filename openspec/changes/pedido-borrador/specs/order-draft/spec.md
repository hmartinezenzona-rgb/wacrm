# Order Draft Specification

## Purpose

One active draft per conversation is the single source of truth of what the customer is asking for. It holds parts (service, amount, position), fields per part with state and provenance, and an append-only edit log. Every change is a validated edit through one entry point. Phase tags: F1 = draft model, validation; F2 = silent capture; F3 = mixed services, changes of mind, lifecycle.

Synthetic conventions used in scenarios: cards `9200 0000 0000 0001` (last-4 `0001`), `...0002`, `...0003`; phones `59900001`, `59900002`, `59900003`; amounts in GYD; "deposit" is a verified customer payment on the conversation.

## Requirements

### Requirement: One active draft per conversation (F1)

The system MUST keep at most one active draft per conversation. A draft MUST own an ordered list of parts. Each part MUST carry a service, an amount in GYD (nullable until known) and a position. Each part MUST carry fields (card, phone, name, Zelle account, recarga number, etc.) whose state is one of `missing`, `given`, `confirmed`, `doubtful`. A superseded field value MUST be kept, marked superseded, never deleted.

#### Scenario: First edit opens the draft (F1)

- GIVEN a conversation with no active draft
- WHEN an edit adds a part `cuban_card` of 5000 GYD
- THEN exactly one active draft exists for the conversation
- AND it holds one part at position 1 with the card field `missing`

#### Scenario: Second draft is never created while one is active (F1)

- GIVEN a conversation with an active draft
- WHEN any further edit arrives
- THEN the edit applies to the same draft
- AND the conversation still has exactly one active draft

#### Scenario: Superseded value is retained (F1)

- GIVEN part 1 has phone `59900001` in state `given`
- WHEN an edit sets phone `59900002` on part 1 with a later customer message
- THEN the part shows `59900002` as current
- AND `59900001` remains stored, marked superseded, with its original provenance

### Requirement: Provenance and append-only edit log (F1)

Every field value MUST record provenance: source message id and message timestamp. Every edit, accepted or rejected, MUST be appended to an edit log with actor (deterministic node, agent, human), source message id, edit kind, payload and outcome. The log MUST NOT be updated or deleted by application paths.

#### Scenario: Accepted edit is logged with provenance (F1)

- GIVEN message M1 from the customer contains card `9200 0000 0000 0001`
- WHEN the ingestion applies a set-datum edit from M1
- THEN the field stores M1's id and timestamp as provenance
- AND the log has one entry with outcome `accepted`

#### Scenario: Rejected edit is logged with reason (F1)

- GIVEN an edit proposes a phone no customer message contains
- WHEN the entry point evaluates it
- THEN the draft is unchanged
- AND the log has one entry with outcome `rejected` and a machine-readable reason

### Requirement: Single validated edit entry point (F1)

All draft changes MUST go through one SQL entry point. It MUST support at least: add part, remove part, change amount, change service, set datum, move datum between parts, correct by card last-4, confirm duplicate phone. It MUST return the rendered draft, the list of missing and doubtful items, and the list of rejected edits with reasons. Neither n8n nodes nor the agent MAY write draft tables directly.

#### Scenario: Return contract (F1)

- GIVEN an active draft with one part lacking a phone
- WHEN any edit is submitted
- THEN the response contains the rendered draft, `missing` including the phone of that part, and `rejected` (empty when all edits applied)

#### Scenario: Batch with mixed outcomes (F1)

- GIVEN a batch of two edits where the first is valid and the second malformed
- WHEN the entry point processes the batch
- THEN the first is applied and the second is rejected with a reason
- AND the response lists both outcomes in submission order

### Requirement: Customer-written datum within 24 hours (F1)

A set-datum edit MUST be accepted only if the value was written by the customer, either in message text or extracted from a customer image (vision-read values included, with the image's message id as provenance), in a message at most 24 hours old. Values originating from the bot, from a human operator, or from the model's memory MUST be rejected.

#### Scenario: Value present in a recent customer text (F1)

- GIVEN the customer wrote card `9200 0000 0000 0001` 2 hours ago
- WHEN a set-datum edit cites that message
- THEN the edit is accepted

#### Scenario: Value read from a customer image (F1)

- GIVEN the customer sent a photo 1 hour ago from which vision extracted card `9200 0000 0000 0002`
- WHEN a set-datum edit cites that image message and value
- THEN the edit is accepted with the image message id as provenance

#### Scenario: Value older than 24 hours (F1)

- GIVEN the only customer message containing a phone is 30 hours old
- WHEN a set-datum edit cites it
- THEN the edit is rejected with reason `datum_too_old`

#### Scenario: Value not written by the customer (F1)

- GIVEN the bot wrote phone `59900001` in a reply and the customer never did
- WHEN an edit sets that phone citing the bot message
- THEN the edit is rejected with reason `not_customer_written`

#### Scenario: Operator-written value (F2)

- GIVEN a human operator typed a phone while attending and the customer never wrote it
- WHEN the silent ingestion proposes that phone
- THEN it is rejected with reason `not_customer_written`

### Requirement: Format validation (F1)

The entry point MUST validate formats: card is 16 digits (spaces tolerated, stored normalized); Cuban mobile is 8 digits starting with `5` or `63`; Zelle account is a US phone or a valid e-mail. A malformed value MUST be rejected with reason; the bot MUST ask the customer for it instead of storing it.

#### Scenario: Card with 15 digits (F1)

- GIVEN an edit sets card `9200 0000 0000 001`
- WHEN validated
- THEN it is rejected with reason `bad_card_format`

#### Scenario: Cuban mobile prefixes (F1)

- GIVEN edits set phones `59900001`, `63000001` and `41000001`
- WHEN validated
- THEN the first two are accepted and the third is rejected with reason `bad_phone_format`

#### Scenario: Zelle e-mail (F1)

- GIVEN an edit sets a Zelle account `cliente@example.com`
- WHEN validated
- THEN it is accepted; and `cliente@` is rejected with `bad_zelle_format`

### Requirement: Sum of parts against total and deposit (F1)

When parts carry amounts and a total or deposit exists, the entry point MUST compute the sum of part amounts and report the difference. A sum above the deposit MUST be rejected for the edit that causes it. A sum below the deposit MUST be accepted and reported as surplus.

#### Scenario: Parts equal deposit (F1)

- GIVEN a deposit of 10000 GYD and parts 5000 + 5000
- WHEN the draft is rendered
- THEN the difference is 0 and no surplus is shown

#### Scenario: Surplus is an explicit pending item (F1)

- GIVEN a deposit of 12000 and parts 5000 + 5000
- WHEN the draft is rendered for the agent
- THEN surplus 2000 appears as an explicit pending item "surplus 2000: destination pending", not only as a number

#### Scenario: Edit pushes sum above deposit (F1)

- GIVEN a deposit of 10000 and parts 5000 + 5000
- WHEN an edit raises part 2 to 7000
- THEN the edit is rejected with reason `sum_exceeds_deposit` and the draft is unchanged

### Requirement: Amount interpretation uses service minimums and prices as signals (F1)

When the customer gives an amount without unit or service, the system MUST interpret it using per-service minimums and prices as SIGNALS only, never as stored amounts. The signals MUST be read live from configuration (`cerebro_minimo_gyd` and `cerebro_config` keys, `cerebro_promo_vigente`, `cerebro_saldo_precio`), never hardcoded, so a configuration change alters behaviour without a code change. The interpretation MUST proceed as: (1) enumerate readings (currency and service); (2) discard impossible readings, that is, those whose amount in GYD is below the minimum of the reading's service; (3) if exactly one reading remains, apply it and compute the draft total and current quote; (4) if several readings remain valid, mark the amount `doubtful` and the bot MUST ask, naming the readings; (5) a part below its service minimum MUST be rejected with reason `below_service_minimum` and asked about, and MUST NOT be materialized. Phone numbers never contribute amounts.

Reference configuration for scenarios (values are read live, not fixed by this spec): CUP-card minimum 5000 GYD, promo recarga price 5200, saldo package 1000, USD-card minimum 13000.

#### Scenario: Bare 5000 below the CUP minimum in its own currency (F1)

- GIVEN the CUP-card minimum is 5000 GYD and the customer writes "5000" with no currency
- AND reading it as 5000 CUP is impossible because it is below the CUP-card minimum when converted to GYD
- WHEN the amount is interpreted
- THEN the impossible reading is discarded and the amount is read as 5000 GYD
- AND the draft total and current quote are computed from it

#### Scenario: 2000 below the CUP minimum and a multiple of the saldo package (F1)

- GIVEN the CUP-card minimum is 5000 GYD and the saldo package is 1000
- WHEN the customer writes "2000"
- THEN the cuban-card reading is discarded as below its minimum
- AND the saldo reading (multiple of the package) remains and is applied

#### Scenario: 5200 equal to the promo price (F1)

- GIVEN the current promo recarga price is 5200
- WHEN the customer writes "5200"
- THEN the recarga reading matches the promo price and is applied
- AND if another valid reading also remains, the amount is `doubtful` and the bot asks naming both readings

#### Scenario: Several valid readings force a question (F1)

- GIVEN an amount for which two service readings both satisfy their minimums
- WHEN interpreted
- THEN no part is created or changed
- AND the bot asks which reading is meant

#### Scenario: Part below its service minimum is not materialized (F1)

- GIVEN a card part of 3000 GYD with the CUP minimum at 5000 and a deposit exists
- WHEN the writer runs
- THEN the edit is rejected or flagged `below_service_minimum`, the bot asks, and no operation is written

#### Scenario: Configuration change changes behaviour without code change (F1)

- GIVEN the CUP-card minimum configuration value is changed from 5000 to 6000 GYD
- WHEN the amount "5000" is interpreted again
- THEN the CUP-card reading is no longer valid at 5000 and the outcome follows the new value
- AND no code deploy was needed

### Requirement: Combo and visa tracked as service and amount (F1)

In F1 the draft MUST track combo and visa parts as service plus amount only. Their recipients MUST keep being written by their own existing tools; the draft MUST NOT materialize combo or visa recipients in F1. Integration of their recipients into the draft is F3.

#### Scenario: Combo part is tracked, recipients elsewhere (F1)

- GIVEN a combo part of 25000 for one recipient
- WHEN the draft is rendered
- THEN it shows service `combo` and amount 25000
- AND the combo recipient is written only by the combo tool, not by the draft writer

#### Scenario: Integration of combo and visa recipients (F3)

- GIVEN F3 is active
- WHEN a combo or visa part is complete with a deposit
- THEN its recipients are materialized through the single writer like other services

### Requirement: Data oddities mark the datum, only real technical failure goes to a human (F1)

A data oddity (unreadable value, unexpected format, contradiction, unknown shape) MUST mark the datum as not understood (`doubtful` or rejected with reason) and the bot MUST ask the customer. Only a real technical failure of the entry point or ingestion (database unavailable, internal error) MUST route the conversation to a human with an alert. A data oddity MUST NOT route to a human nor raise that alert.

#### Scenario: Odd datum asks the customer (F1)

- GIVEN a customer message yields a value the validator cannot classify
- WHEN ingestion runs
- THEN the datum is marked not understood and the bot asks
- AND no human routing or alert occurs

#### Scenario: Database unavailable routes to a human (F1)

- GIVEN the entry point fails because the database is unavailable
- WHEN ingestion runs
- THEN the conversation is routed to a human and an alert is raised
- AND no partial draft change is persisted

### Requirement: Per-conversation lock against interleaved edits (F1)

Edits to a conversation's draft MUST be serialized per conversation, so that concurrent executions (ingestion, agent tool, writer, panel deposit verification) MUST NOT interleave. Two concurrent executions on the same conversation MUST produce the same result as running them one after the other.

#### Scenario: Two concurrent executions (F1)

- GIVEN two executions edit the same conversation's draft at the same time
- WHEN both run
- THEN their edits apply one after the other with no interleaved partial state
- AND executions on other conversations are not blocked

### Requirement: Duplicate phone guard with customer confirmation (F1)

The same phone MUST NOT be stored on two cards unless the customer confirmed it in reply to the bot's question asking whether the same phone serves both cards. The confirm-duplicate edit MUST cite the id of the customer message that confirms; without a cited customer-written message it MUST be rejected with reason `not_customer_written`. Approval by a human MUST NOT be required. Without confirmation the edit MUST be rejected with reason `duplicate_phone_unconfirmed`, and the bot MUST ask.
(Previously: the confirmation did not have to cite a customer message id.)

#### Scenario: Duplicate without confirmation (F1)

- GIVEN part 1 has phone `59900001`
- WHEN an edit sets `59900001` on part 2
- THEN it is rejected with `duplicate_phone_unconfirmed`
- AND the render marks part 2's phone `doubtful` with a pending question

#### Scenario: Duplicate after customer confirmation (F1)

- GIVEN the bot asked "Is 59900001 also the phone for the card ending 0002?" and the customer answered yes
- WHEN the confirm-duplicate edit cites the customer's reply
- THEN `59900001` is stored on part 2 in state `confirmed`

#### Scenario: Confirmation cited from a non-customer source (F1)

- GIVEN no customer reply confirming exists
- WHEN a confirm-duplicate edit is submitted
- THEN it is rejected with `not_customer_written`

#### Scenario: Confirmation without a cited message id (F1)

- GIVEN the customer did answer yes
- WHEN a confirm-duplicate edit is submitted without the customer message id
- THEN it is rejected with `not_customer_written` and the phone is not stored on part 2

### Requirement: Idempotent edits (F1)

Replaying the same source message through the entry point MUST NOT change the draft nor create new accepted log entries. Replays MUST be reported as `duplicate_edit`, not as errors.

#### Scenario: Same message ingested twice (F1)

- GIVEN message M1 already produced an accepted set-datum edit
- WHEN M1 is ingested again
- THEN the draft is byte-for-byte unchanged
- AND the log records the replay as `duplicate_edit` with no state change

### Requirement: Amount change edits the draft total (F3)

A change of intended amount ("I will send 15 instead of 8") MUST be applied as an edit to the draft's part amounts or total. The stale-quote check MUST read the draft total. A deposit matching the draft total MUST NOT trigger the "sent more than agreed" alarm.

#### Scenario: Customer raises the amount before depositing (F3)

- GIVEN the bot quoted 8000 and the draft total is 8000
- WHEN the customer says the send will be 15000 and the edit sets the total to 15000
- THEN the draft total is 15000
- AND a later deposit of 15000 raises no "sent more than agreed" alarm

#### Scenario: Genuinely higher deposit still alarms (F3)

- GIVEN the draft total is 8000 with no amount change
- WHEN a deposit of 15000 arrives
- THEN the stale-quote alarm may fire

### Requirement: Removing a part leaves surplus (F3)

Removing a part MUST NOT redistribute its amount. The removed amount MUST appear as surplus (deposit minus parts), and the bot MUST ask the customer where it goes. Until resolved the surplus MUST stay visible in the render.

#### Scenario: Remove one of two parts (F3)

- GIVEN a deposit of 10000 and parts 5000 + 5000
- WHEN the customer says to drop the second card and the edit removes part 2
- THEN the draft has one part of 5000 and surplus 5000
- AND the render lists "surplus 5000: destination pending"

#### Scenario: Customer assigns the surplus (F3)

- GIVEN surplus 5000 pending
- WHEN the customer says to add it to the first card and an edit changes part 1 to 10000
- THEN surplus is 0

### Requirement: Mixed services in one draft (F3)

One draft MUST hold parts of different services (cuban_card, clasica, tropical, zelle, mexico, recarga, saldo, efectivo_usd, combo, ...). Each service MUST enforce its own required fields (a recarga needs a phone number and no card; Zelle needs an account; a card needs 16 digits).

#### Scenario: Recarga + card + Zelle (F3)

- GIVEN a deposit of 20000 GYD
- WHEN edits add part 1 `recarga` 3000 with number `59900001`, part 2 `cuban_card` 10000 with card `9200 0000 0000 0001`, part 3 `zelle` 7000 with `cliente@example.com`
- THEN the draft holds three parts of different services, sum 20000, difference 0
- AND each part is evaluated against its own required fields

#### Scenario: Card requirement not imposed on recarga (F3)

- GIVEN a `recarga` part with a valid number
- WHEN the render computes `missing`
- THEN no card is listed as missing for that part

### Requirement: Draft lifecycle (F3)

An active draft MUST close on completion of all its operations, on cancel, or on expiry. A draft with no activity for 24 hours and no deposit attached MUST expire, and the close reason MUST be the English code `expired`. A draft with a deposit attached MUST stay active until its operations complete or are cancelled, even if no part is complete, and MUST NOT expire. After a draft closes, the next customer request MUST open a new clean draft with no inherited parts or fields.

#### Scenario: Idle draft without deposit expires (F3)

- GIVEN an active draft with no deposit, last edit 25 hours ago
- WHEN lifecycle evaluation runs or a new message arrives
- THEN the draft is closed with reason `expired`
- AND the next request opens a clean draft

#### Scenario: Draft with deposit does not expire (F3)

- GIVEN an active draft with a deposit attached, last edit 40 hours ago, operations not completed
- WHEN lifecycle evaluation runs
- THEN the draft remains active

#### Scenario: Deposit attached but no part complete never expires (F3)

- GIVEN an active draft with a deposit attached and no complete part, last edit 72 hours ago
- WHEN lifecycle evaluation runs
- THEN the draft remains active and is not closed as `expired`

#### Scenario: New clean draft after completion (F3)

- GIVEN a draft closed because its operations completed
- WHEN the customer asks for a new send
- THEN a new draft opens with no parts from the previous one

### Requirement: Old operations are not touched implicitly (F3)

Opening, editing or closing a draft MUST NOT change existing operations that were not materialized from it. Changing an existing operation MUST require an explicit reference by the customer to that operation and MUST go through the explicit correction path (`modificar_operacion`) or a human.

#### Scenario: New request does not alter an earlier operation (F3)

- GIVEN a completed operation from yesterday and a new draft opened today
- WHEN the new draft is edited and materialized
- THEN yesterday's operation and recipients are unchanged

#### Scenario: Explicit reference to old operation (F3)

- GIVEN a completed operation and the customer writes that the amount of that earlier send was wrong
- WHEN the agent handles it
- THEN the change goes through the correction path, not a draft edit

### Requirement: Changes after the deposit (F3)

While an operation materialized from the draft is not paid or completed, draft edits MAY update that operation without a human. After the operation is completed, the draft MUST NOT modify it; only the explicit correction path or a human MAY.

#### Scenario: Edit after deposit, before completion (F3)

- GIVEN a deposit verified and an operation in progress, not completed
- WHEN the customer changes the card of part 1 and the edit is accepted
- THEN the operation's recipient is updated from the draft

#### Scenario: Edit after completion (F3)

- GIVEN the operation of part 1 is completed
- WHEN the customer asks to change its card
- THEN the draft edit is rejected with reason `operation_completed`
- AND the bot routes via the correction path or a human
