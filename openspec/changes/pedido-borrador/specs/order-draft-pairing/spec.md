# Order Draft Pairing Specification

## Purpose

Deterministic attachment of loose data (phones, names) to the right card, in MESSAGE ORDER across bursts, following owner rule D1: a loose phone attaches to the OLDEST card lacking a phone that arrived BEFORE the phone; if none exists it waits for the next card; if genuinely ambiguous it is marked `doubtful` and the bot asks naming the card last-4. No model is involved in this decision. Phase tags: F1 unless stated.

D1 card pairing applies only AFTER number roles are resolved: a loose number has no owner until a role is assigned (card-contact phone, recarga/promo target number, or saldo target). D1 is step (d) of the role signal order. A phone that arrives BEFORE two or more later cards, with no other signal, is `doubtful` and asked; it does not wait and attach silently.

Synthetic data: cards `9200 0000 0000 0001/0002/0003` (last-4 `0001`, `0002`, `0003`); phones `59900001`, `59900002`, `59900003`; promo recarga target number `59900004`.

## Requirements

### Requirement: A loose number has no owner until a role is assigned (F1)

A loose number MUST NOT be attached to any part until a role is assigned: card-contact phone, recarga/promo target number, or saldo target. The role MUST be decided deterministically by the following signals, evaluated in this order; the first signal that decides wins only when no other signal (a)-(d) points to a different role — if two signals point to different roles, rule (e) applies and the number is `doubtful` (owner decision 2026-12-03: "si las señales se contradicen, se pregunta"):

- (a) an open recarga or saldo part is waiting for a number: the number is its target;
- (b) words in the same or the adjacent customer message that name a role (recarga, saldo, promo, "para recargar", and equivalents): the number takes that role;
- (c) an amount in the same or adjacent customer message that matches the current promo price or a multiple of the saldo package (values read live from configuration, see order-draft amount interpretation): the number takes the recarga or saldo role respectively;
- (d) only when none of (a) to (c) applies, D1 card pairing by message order assigns the card-contact role;
- (e) if signals contradict each other or are insufficient, the number MUST be marked `doubtful`, MUST NOT attach, and the bot MUST ask naming the options (for example "is 59900001 for the top-up or for the phone of the card ending 0002?").

A loose number alone MUST NEVER create a part and MUST NEVER create any operation. In particular, a recarga or saldo target number MUST NEVER produce a Cuban-card (CUP) operation.

#### Scenario: Promo recarga plus card mixed with loose numbers (F1)

- GIVEN the customer sent, in message order: M1 "the 5200 promo recarga" with phone `59900004`, M2 photo of card `...0001`, M3 phone `59900001`
- AND the current promo price is 5200
- WHEN the ingestion applies the items
- THEN `59900004` takes the recarga target role of a `recarga` part by signal (b)/(c)
- AND `59900001` attaches to card `...0001` by D1 as card-contact phone
- AND no `cuban_card` part or CUP operation is created from `59900004`

#### Scenario: Open recarga part waiting for a number wins over D1 (F1)

- GIVEN an open `recarga` part lacks its number and card `...0001` also lacks a phone and arrived earlier
- WHEN a loose phone `59900004` arrives with no other words
- THEN it becomes the recarga part's number by signal (a)
- AND card `...0001` stays without phone

#### Scenario: Saldo amount plus loose number (F1)

- GIVEN the saldo package price is 1000
- AND the customer writes "3000 for 59900005" (a multiple of the package, no card present)
- WHEN the ingestion applies the items
- THEN the number takes the saldo target role by signal (c)
- AND a `saldo` part of 3000 is only created from the amount and service reading, never from the number itself

#### Scenario: Number alone creates nothing (F1)

- GIVEN an empty draft
- WHEN the customer sends only phone `59900001`
- THEN no part and no operation is created
- AND the number is held pending without owner and the bot asks what it is for

#### Scenario: Number before two later cards is doubtful (F1)

- GIVEN an empty draft and no other role signal
- WHEN the customer sends phone `59900001`, and then in later messages cards `...0002` and `...0003`
- THEN the phone is marked `doubtful`, attaches to neither card, and the bot asks "is 59900001 for the top-up, or for the phone of the card ending 0002 or 0003?"

#### Scenario: Contradictory signals (F1)

- GIVEN a loose phone arrives next to the word "recarga" while a card lacking a phone arrived earlier and an open card-only draft has no recarga part
- WHEN roles are evaluated and signals disagree
- THEN the number is `doubtful`, nothing attaches, and the bot asks naming both options with the card last-4

#### Scenario: Audio-dictated number (F1)

- GIVEN the customer dictates a phone in a voice message and the transcription yields `59900001`
- WHEN the ingestion applies it
- THEN the number is accepted with origin `audio`
- AND the customer-facing summary repeats the number so the customer can confirm or correct it

### Requirement: Pairing is by message order, not by burst (F1)

Pairing MUST order all items by `(message timestamp, message id)` regardless of the burst or batch that carried them. Burst boundaries MUST NOT influence which card a phone attaches to.

#### Scenario: Production failure (a) reproduced: phone for A arrives in the same burst as photo of B (F1)

- GIVEN a draft with two parts of 5000 + 5000 and card A (`...0001`) already stored without phone
- AND one burst contains, in message order: M1 phone `59900001`, M2 photo of card B (`...0002`)
- WHEN the ingestion applies the items in message order
- THEN phone `59900001` attaches to card A (the oldest card lacking a phone that arrived before M1)
- AND card B is stored without phone
- AND the render lists the phone of card B as missing

#### Scenario: Same data split across two bursts gives the same result (F1)

- GIVEN the same items as above delivered as burst 1 = M1 and burst 2 = M2
- WHEN ingested
- THEN the final draft equals the one from the single burst

#### Scenario: Reverse message order inside the burst (F1)

- GIVEN a burst with, in message order: M1 photo of card B, M2 phone `59900002`, and card A (`...0001`) already stored without phone and older than M1
- WHEN ingested
- THEN the phone attaches to card A (oldest lacking a phone that arrived before the phone)
- AND card B remains without phone

### Requirement: Oldest card lacking a phone wins (F1)

Once the number has the card-contact role (D1, step d), a loose phone MUST attach to the oldest card, by arrival, that lacks a phone and arrived before the phone. A card that already has a phone MUST NOT be a candidate.

#### Scenario: Production failure (b) reproduced: pending phone for card #2 arrives after card #3 (F1)

- GIVEN three cards in arrival order: #1 `...0001` with phone `59900001`, #2 `...0002` without phone, #3 `...0003` without phone
- AND the bot listed #2 as pending the phone
- WHEN the customer sends loose phone `59900002` after card #3 arrived
- THEN the phone attaches to #2, the oldest card lacking a phone
- AND #3 stays without phone

#### Scenario: Card with phone is skipped (F1)

- GIVEN card #1 has a phone and card #2 lacks one
- WHEN a loose phone arrives
- THEN it attaches to card #2

### Requirement: A phone with no earlier card waits (F1)

When the role signals leave the card-contact role (step d) and no card lacking a phone arrived before the phone, the phone MUST be held as a pending loose datum. It attaches to the next card that arrives only if exactly one card lacking a phone arrives afterwards; if two or more later cards arrive and no other signal decides, the phone MUST be marked `doubtful` and the bot MUST ask (see number roles). It MUST NOT attach to a card that arrived earlier and already has a phone.
(Previously: the phone attached to the next card that arrives, with no rule for several later cards.)

#### Scenario: Phone before any card (F1)

- GIVEN an empty draft
- WHEN phone `59900001` arrives, then card `...0001` arrives and no second card follows
- THEN the phone attaches to card `...0001` when it arrives

#### Scenario: Phone before two later cards (F1)

- GIVEN an empty draft
- WHEN phone `59900001` arrives, then cards `...0001` and `...0002` arrive
- THEN the phone is `doubtful` and not attached to either card
- AND the bot asks naming the options

#### Scenario: Pending phone does not overwrite (F1)

- GIVEN card #1 has phone `59900001` and no card lacks a phone
- WHEN loose phone `59900002` arrives
- THEN it stays pending and card #1 keeps `59900001`
- AND the bot is told a phone is pending without an owner

### Requirement: Genuine ambiguity is marked doubtful and asked (F1)

When the order rule cannot decide (for instance, two cards lacking phones both arrived after the phone and no card arrived before it, or the customer's text can refer to several cards), the item MUST be marked `doubtful`, MUST NOT attach, and the bot MUST ask naming the last-4 of the candidate cards. The pairing MUST NOT guess silently.

#### Scenario: Two candidates, no ordering signal (F1)

- GIVEN cards `...0001` and `...0002` both lack a phone and both arrived in the same message
- WHEN loose phone `59900001` arrives after that message
- THEN the phone is marked `doubtful`
- AND the bot asks "Is 59900001 for the card ending 0001 or the one ending 0002?"

#### Scenario: Doubtful resolved by customer (F1)

- GIVEN the phone is `doubtful` between `...0001` and `...0002`
- WHEN the customer answers "the one ending 0002"
- THEN the phone attaches to `...0002` in state `confirmed`

### Requirement: Correction by card last-4 (F1)

A customer statement naming a card by its last-4 ("the phone is for the one ending 0002") MUST be applied as a move or set on the card with that last-4, overriding order pairing, in state `confirmed`. If the last-4 matches no card or more than one card, the edit MUST be rejected and the bot MUST ask.

#### Scenario: Correcting a wrong pairing (F1)

- GIVEN phone `59900001` is on `...0001` and the customer says "no, that phone is for the one ending 0002"
- WHEN the correct-by-last-4 edit is applied
- THEN `59900001` is on `...0002` and removed from `...0001` (superseded)
- AND `...0001` is listed as missing a phone

#### Scenario: Unknown last-4 (F1)

- GIVEN cards `...0001` and `...0002`
- WHEN the customer says "the one ending 0009"
- THEN the edit is rejected with reason `no_card_with_last4`
- AND the bot asks which card, listing the last-4 of existing cards

#### Scenario: Correction creating a duplicate phone (F1)

- GIVEN `59900001` is on `...0001`
- WHEN the customer says "that phone is also for the one ending 0002" without confirming a duplicate
- THEN the bot asks to confirm both cards share the phone
- AND only after the customer's yes the phone is stored on both (see order-draft duplicate guard)

### Requirement: "That card" resolves to the last mentioned part (F1)

Deictic references ("that card", "this one", "the same card") MUST resolve to the part last mentioned or edited in message order. The draft MUST expose the last mentioned part to the agent. If the customer's text names a different part explicitly, the explicit name wins.

#### Scenario: Name attachment by last mentioned (F1)

- GIVEN the last mentioned part is card `...0002`
- WHEN the customer writes a person's name with no card reference
- THEN the name attaches to `...0002`

#### Scenario: Ambiguous deictic (F1)

- GIVEN two parts were mentioned in the same message and the customer then says "that card, name is X"
- WHEN resolution runs
- THEN the name is marked `doubtful` and the bot asks naming the last-4 of both cards

#### Scenario: Explicit reference beats last mentioned (F1)

- GIVEN last mentioned part is `...0002`
- WHEN the customer writes "for the one ending 0001 the name is X"
- THEN the name attaches to `...0001`

### Requirement: Pairing never overwrites confirmed or human-registered data (F1)

An order-rule attachment MUST NOT replace a field in state `confirmed` and MUST NOT replace recipients registered by an admin or the agent.

#### Scenario: Confirmed phone is stable (F1)

- GIVEN card #1 phone `59900001` is `confirmed`
- WHEN a new loose phone arrives
- THEN card #1 keeps `59900001`

#### Scenario: Silent capture respects admin recipients (F2)

- GIVEN a human admin registered recipient data for part 1
- WHEN silent ingestion proposes a different phone for part 1
- THEN the admin value is kept and the proposal is logged as rejected `protected_recipient`

### Requirement: Replay safety of pairing (F1)

Re-running the pairing over the same ordered items MUST yield the same attachments and no new log entries beyond `duplicate_edit`.

#### Scenario: Replayed burst (F1)

- GIVEN pairing already applied for M1 and M2
- WHEN M1 and M2 are ingested again
- THEN the draft is unchanged
