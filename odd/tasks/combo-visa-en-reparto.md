# Combo and visa join the planned split

## Objective

A deposit that covers a combo or a visa together with another service (a CUP
card, a Zelle send, a recharge) splits by itself, instead of landing entirely on
the other service and leaving the combo/visa unfunded.

## Problem

Measured 2026-12-03 on staging (rolled back):

- combo 25,000 + card 13,000, deposit 38,000 -> the deposit landed on the
  remesa operation (38,000, the card recipient); the combo stayed
  `collecting_information` at 25,000 with no money.
- visa 5,000 + card 13,000, deposit 18,000 -> the visa stayed at 5,000 with no
  money.

Cause: the planned split is created only by `registrar_envio`, which refuses
combo and visa. Their own tools (`registrar_destinatario_combo`,
`abrir_extension_visa`) open the operation but never enter the plan, so the
deposit takes the other operation.

## Scope

- Migration 436: `cerebro_replanear_reparto` rebuilds the plan from the open
  operations (one part per service, agreed amount), updates the persisted
  resolution so the split gate accepts every service, and applies a deposit
  that was already verified. `registrar_envio` calls it when its own plan has a
  single part. `cerebro_combo_con_plan` / `cerebro_visa_con_plan` wrap the two
  tools and re-plan after the write.
- n8n staging: the two tool queries point at the wrappers.
- Out of scope: the Decisor notes and the prompt (they already order the same
  tool names; the wrappers keep their text).

## Constraints

- Staging first; production only with the owner's explicit go-ahead.
- `registrar_envio` stays the single writer for the services it writes.
- The split is still applied only when the deposit equals the plan total; a
  different deposit keeps the facts for the bot to ask.

## Tasks

- [x] T1 Measured the gap on staging (combo/card and visa/card, both orders).
- [x] T2 Migration 436 + ROLLBACK; assertion `registrar-envio-combo-visa`
  (A-D: combo then card, card then combo, visa then card, card then visa) green;
  staging cycle dry-run/apply/assertion/rollback OK.
- [x] T3 Related assertions for `cerebro_registrar_envio` with the 436 rollback
  as the base: 8 SAME; `registrar-envio-combo-visa` is the migration's own
  assertion (its base has no wrapper, expected) and `registrar-envio-cotizacion`
  hit a transient network drop and passed when re-run.
- [x] T4 Staging workflow `aa853d2b`: `registrar_destinatario_combo` ->
  `cerebro_combo_con_plan`, `abrir_extension_visa` -> `cerebro_visa_con_plan`;
  `verificar-prompt` OK.
- [x] T5 Production (owner go-ahead 2026-12-03): migration 436 applied
  (`20261203164829`) and `VERIFICADO: 4/4`; workflow `287575cd` active, 128
  nodes, Decisor `5df386e3`, repo md5 match, `verificar-prompt` OK. Backup
  `produccion-...-9d45adec-...-20261203-104842.json`.

## Checks

- `infra/db/staging-migracion.sh aplicar supabase/migrations/436_*.sql ...`
- `infra/db/staging-migracion.sh relacionadas ... cerebro_registrar_envio --ya-aplicada supabase/migrations/ROLLBACK-436-*.sql`
- `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging|produccion`

## Progress

Started 2026-12-03 after the owner asked to measure combo and visa and close the
gap. Migration and staging workflow in place; related assertions running.
