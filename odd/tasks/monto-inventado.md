# An invented amount never becomes a shipment part

## Objective

Stop the bot from writing a shipment part with an amount the customer never
stated, so one recipient and one deposit can never turn into a phantom split.

## Problem

Conversation `78e3540b`, 2026-12-02:

- 18:48 UTC the customer sends only the Zelle account (`WK LOPEZ CLEANING
  SERVICES LLC`, `9047291545`). No amount was ever given; the bot had asked
  for it at 17:42 and the customer did not answer the amount.
- Execution `921580`: the Decisor orders `registrar_envio` with the recipient
  and no amount. The model adds `monto_gyd: 13000` on its own. The only
  13,000 in the note was the history line ("ultimo el 2026-11-17 por 13000
  GYD"); the ledger also reported 13,000 disponibles. Operation `fd90a869` is
  created at 13,000 GYD = 50 USD and the beneficiary at 50 USD.
- 18:50 the 26,000 GYD receipt (ref `20407402469026`) raises the operation to
  100 USD, but the beneficiary stays at 50.
- Decisor rule `zellePorAsignar = deposit 100 - assigned 50` emits "FALTAN 50
  USD POR ASIGNAR" (execution `921594`), and again after the manual deposit
  verification (execution `921834`, 19:23), so the bot asks a customer who
  deposited 100 for a second recipient.

## Root cause

The `registrar_envio` tool description told the model "Cada parte lleva su
monto_gyd". Migration 426 made the amount optional when the money is already
known, but the contract the model reads still demanded a figure, so the model
filled the gap with any nearby number. The Decisor note ordered the part
without forbidding an amount.

## Scope

- `pruebas/decisor/decisor.jscode`: the rendered `TOOL OBLIGATORIA` note and
  the Zelle-data note forbid inventing or copying an amount.
- `registrar_envio` node description (n8n): the amount is optional and comes
  only from the customer, a quote or an open operation.
- Out of scope: SQL enforcement of the quote law. The quote is the bot's own
  output, and 8 staging assertion files call `cerebro_registrar_envio` with
  amounts and no quote; enforcing it means migrating those fixtures first.
  Recorded as an open decision, not shipped here.

## Constraints

- Staging first; production only with the owner's explicit go-ahead.
- Decisor suite green and md5 pin updated.
- `registrar_envio` stays the single writer.

## Tasks

- [x] T1 Production data correction: beneficiary of `fd90a869` from 50 to
  100 USD (`amount_origin = 'manual'`), audit row `human_correction`
  2026-12-03 05:53. The operation was already completed at 21:26 (silent
  manual close) and the calculator line already read 100 USD / 26,000 GYD.
- [x] T2 Decisor: the rendered `TOOL OBLIGATORIA` clause and the Zelle note
  forbid inventing or copying an amount; `npx vitest run pruebas/decisor`
  282/282 green; md5 `3b8fd2b7`.
- [x] T3 Staging workflow (2026-12-02 23:58 UTC): `registrar_envio`
  description rewritten (1001 chars), Decisor published; versionId ==
  activeVersionId `ba3925ee`; `verificar-prompt staging` OK. Backup
  `staging-...-02dd778e-...-20261202-235823.json`.
- [x] T4 Production (owner go-ahead 2026-12-03 00:08 UTC): `registrar_envio`
  description rewritten (1001 chars) and Decisor `3b8fd2b7` published;
  versionId == activeVersionId `0297bcab`, active, 128 nodes, repo md5 match;
  `verificar-prompt produccion` OK. Backup
  `produccion-...-f4ba2ed8-...-20261203-000801.json`.
- [ ] T5 Decide whether to add the explicit "no inventes el monto" bullet to
  the agent prompt (needs a battery run).

## Checks

- `npx vitest run pruebas/decisor`
- `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging|produccion`
- `python3 infra/n8n/cerebro_n8n.py estado staging|produccion`

## Progress

Started 2026-12-02 after the owner reported that the client's 100 USD deposit
was not credited in full. Correction applied and verified; production fix
deployed 2026-12-03 00:08 UTC.
