# Order Draft Agent Surface Specification

## Purpose

How data enters the draft and how the agent sees and edits it: ordered extraction from the snapshot, a deterministic ingestion node that runs before the agent, a table rendering in the context given to the agent, one agent edit tool, the customer-facing summary, and silent ingestion while a human attends. Phase tags: F1 core path, F2 silent route, F3 changes of mind.

Synthetic data: cards `9200 0000 0000 0001/0002`, phones `59900001/59900002`.

## Requirements

### Requirement: Snapshot emits all extracted items with order (F1)

The snapshot step MUST emit every extracted card, phone, Zelle datum and correction hint as an ordered list of items `(message id, timestamp, kind, value)`. It MUST NOT collapse to the first value. Values read by vision from customer images MUST be included with the image message id.

#### Scenario: Two cards and one phone in a burst (F1)

- GIVEN a burst with a text containing phone `59900001`, then a photo of card `...0001`, then a photo of card `...0002`
- WHEN the snapshot is built
- THEN it lists three items in message order with their message ids and kinds

#### Scenario: Several phones in one message (F1)

- GIVEN one message contains `59900001` and `59900002`
- WHEN the snapshot is built
- THEN both appear as separate items, in text order

### Requirement: Deterministic ingestion before the agent (F1)

A deterministic node MUST feed the snapshot items to the draft edit entry point before the agent runs, applying them in message order against the persisted draft. The agent MUST see the post-ingestion draft.

#### Scenario: Ingestion precedes the agent (F1)

- GIVEN a new burst arrives
- WHEN the workflow runs
- THEN the draft already contains the burst's accepted items when the agent context is built

#### Scenario: Rejected items are surfaced (F1)

- GIVEN an item fails validation (malformed card)
- WHEN the agent context is built
- THEN it includes the rejection reason so the bot asks the customer for the value

### Requirement: Draft rendered as a table to the agent (F1)

The conversation context MUST render the draft as a compact table: parts (position, service, amount), fields with state, missing items, doubtful items, surplus and any ownerless pending phone as explicit pending items, and the last mentioned part.
(Previously: surplus and ownerless pending phones were not required as explicit pending items.) Beneficiary and reparto prose notes MUST NOT be emitted for conversations handled by the draft.

#### Scenario: Render contents (F1)

- GIVEN a draft with two card parts, one missing a phone
- WHEN the context is built
- THEN the table shows both parts, the missing phone of the second, and the last mentioned part

#### Scenario: Surplus and ownerless phone are explicit pending items (F1)

- GIVEN a draft with surplus 2000 and a pending loose phone `59900002` with no owner
- WHEN the context is built
- THEN the table lists "surplus 2000: destination pending" and "phone 59900002: owner pending" as explicit pending items

#### Scenario: Audio-origin number is flagged in the summary (F1)

- GIVEN a phone was dictated by audio and accepted with origin `audio`
- WHEN the customer summary is produced
- THEN the summary repeats the number marked as heard by audio, asking the customer to confirm it

#### Scenario: No legacy prose notes (F1)

- GIVEN a draft-handled conversation
- WHEN the decision notes are produced
- THEN no "beneficiary already registered" or multi-recipient prose notes are emitted

### Requirement: Single agent edit tool for semantic edits (F1)

The agent MUST have one tool to edit the draft for semantic edits that the deterministic node cannot infer (correct by last-4, move datum, set name, change service, add/remove part, change amount, confirm duplicate). The tool MUST call the same entry point and return the rendered draft and rejections. The agent prompt MUST name only connected tools.

#### Scenario: Agent applies a correction (F1)

- GIVEN the customer says "the phone is for the one ending 0002"
- WHEN the agent calls the edit tool with a correct-by-last-4 edit
- THEN the draft moves the phone and the response returns the updated table

#### Scenario: Rejected edit returned to the agent (F1)

- GIVEN the agent proposes a value no customer message contains
- WHEN the tool is called
- THEN the response lists the rejection with reason and the draft is unchanged

#### Scenario: Prompt references only connected tools (F1)

- GIVEN the prompt is verified for an environment
- WHEN `verificar-prompt` runs
- THEN it reports OK and every tool named in the prompt is connected

### Requirement: Customer-facing summary on every change (F1)

Whenever the draft changes, the bot MUST show the customer the complete draft summary in a compact format. The summary MUST list parts, amounts, last-4, phones, what is missing, any doubt as a question naming the last-4, and surplus.

#### Scenario: Summary after a change of amount (F3)

- GIVEN the customer changed the total from 8000 to 15000
- WHEN the bot replies
- THEN the reply shows the new total and all parts and missing items

#### Scenario: Ambiguity asked with last-4 (F1)

- GIVEN a phone is `doubtful` between `...0001` and `...0002`
- WHEN the bot replies
- THEN it asks which card by naming the last-4 of both

#### Scenario: Compactness (F1)

- GIVEN a draft of four parts
- WHEN the summary is produced
- THEN it uses one line per part and does not repeat information

### Requirement: Silent capture while a human attends (F2)

When the bot is silent because a human attends, the same deterministic ingestion MUST run on the silence route, so the draft is updated and the operator sees it. The bot MUST NOT send any message to the customer. Recipients registered by an admin or the agent MUST NOT be overwritten.

#### Scenario: Data arrives while a human attends (F2)

- GIVEN a human attends the conversation and the bot is silent
- WHEN the customer sends card `...0001` and phone `59900001`
- THEN the draft holds both paired, and no bot message is sent

#### Scenario: Batch that previously captured nothing (F2)

- GIVEN a burst of two cards and two phones arrives during human attention
- WHEN ingested silently
- THEN the draft contains two parts with their phones paired by message order

#### Scenario: Handover back to the bot (F2)

- GIVEN the draft was filled silently
- WHEN the bot resumes
- THEN it sees the draft table and asks only for what is missing

### Requirement: Draft total feeds the stale-quote check (F3)

The stale-quote check MUST read the draft total. An amount change expressed by the customer MUST be applied to the draft before the check runs.

#### Scenario: Amount change in same burst (F3)

- GIVEN the bot quoted 8000 and the customer wrote "I will send 15" then deposited 15000
- WHEN the check runs
- THEN the draft total is 15000 and no "sent more than agreed" message is produced

### Requirement: Retired single-slot path (F1)

For draft-handled conversations, the single-slot partial beneficiary path, the single-value snapshot outputs as source of truth, and per-burst pairing heuristics MUST NOT be a source of truth. The single-slot table MAY remain read-only during the rollback window.

#### Scenario: No writes to the single slot (F1)

- GIVEN a draft-handled conversation receives a card and phone
- WHEN ingestion runs
- THEN the single-slot table is not written

### Requirement: Replay safety of the surface (F1)

Re-processing the same inbound messages through ingestion, the agent tool, or the writer MUST NOT change the draft nor create new operations.

#### Scenario: Workflow re-execution (F1)

- GIVEN a workflow execution is repeated for the same burst
- WHEN ingestion runs again
- THEN the draft is unchanged and no operation is duplicated
