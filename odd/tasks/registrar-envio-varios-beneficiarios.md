# Varios beneficiarios del mismo servicio en registrar_envio

## Objective

Make `cerebro_registrar_envio` write more than one recipient for the same service
(two Zelle people on one deposit), so the single writer covers the split the
customer confirms in chat.

## Problem

Production conversation `ebb1edc1`, operation `55e3be43`, 2026-11-30 17:40 UTC
(execution 900704): the agent called `registrar_envio` with two Zelle parts
(26,000 GYD -> one account, 13,000 GYD -> another). The tool answered
`registrar_envio_no_escribio: zelle` and the whole plan rolled back; the operation
kept a single recipient of 150 USD until the owner corrected it by hand.

Two independent causes:

1. `cerebro_registrar_envio` calls `cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec)`
   without `p_agregar`. When the operation already has one Zelle recipient on a
   different account, the 285 ambiguity guard refuses to write, the caller discards
   the answer (`PERFORM`), and the 413 verification raises `registrar_envio_no_escribio`.
2. `_cerebro_reparto_planear` refuses a repeated service ("hay un servicio
   repetido"), so a plan with two parts of the same service could never leave a
   split either.

The 419 assertion battery has no case with two accounts of one service, which is
why both stayed green.

## Scope

- `supabase/migrations/423_registrar_envio_varios_beneficiarios.sql` (rewrite of
  `cerebro_registrar_envio`).
- `supabase/staging/assertions/registrar-envio-varios.sql` (cases G and H).

Out of scope: several cards of one service (clasica / tropical reparto), which needs
per-recipient amounts from the card writer. Tracked as a follow-up.

## Constraints

- Staging first; production only with the owner's explicit go-ahead.
- The change is a rewrite of one function plus its rollback; the previous body is
  kept verbatim in `ROLLBACK-423-*`.
- `p_monto` of `cerebro_guardar_zelle` is USD: the GYD part is converted with
  `_cerebro_usd_parte`.

## Tasks

- [x] T1 RED: assertion `registrar-envio-varios.sql` with case G (two Zelle accounts
  from scratch) and case H (split of an already-registered recipient) fails against
  the live staging function. RED seen: `registrar_envio_no_escribio: zelle`.
- [x] T2 Migration 423: group the plan's parts by service (summed amount), declare
  each service once, write every recipient with `agregar => true` and its USD
  amount, and leave the split plan only over distinct services.
- [x] T3 GREEN: `staging-migracion.sh aplicar` ends dry-run / apply / assertion /
  rollback OK and `relacionadas` stays green.
- [x] T4 Production (owner go-ahead 2026-11-30): `previa` VEREDICTO SEGURO, applied
  2026-11-30 18:42:47 UTC, `verificar` 1/1 equal (prod = staging, md5 `f0af7ce1`).

## Checks

- `infra/db/staging-migracion.sh aplicar supabase/migrations/423_*.sql supabase/staging/assertions/registrar-envio-varios.sql supabase/migrations/ROLLBACK-423-*.sql cerebro_registrar_envio`
- `infra/db/staging-migracion.sh relacionadas supabase/migrations/423_*.sql 'registrar-envio'`

## Progress

Started 2026-11-30 after the owner asked that the tools be able to add several
beneficiaries ("por ejemplo si es zelle poder añadir más beneficiarios").

Staging, 2026-11-30 12:33 UTC:

- RED: the new assertion fails against the 421 body with the production error
  (`registrar_envio_no_escribio: zelle`).
- Final state in case H: one operation, two vigente Zelle recipients (100 and 50 USD),
  the previous generation retired, `quoted_destination_amount` 150 USD.
- `aplicar` -> dry-run OK, apply OK, assertion OK, rollback OK (md5 igual al previo).
- `relacionadas 'cerebro_registrar_envio|cerebro_guardar_zelle'` -> TOTAL 26 | SAME 26 |
  DIFF 0. Two cases (`implicit-declaration`, `zelle-payee-resave`) fail identically
  before and after the migration: pre-existing staging failures, not caused by 423.

Production, 2026-11-30 18:42 UTC: `previa` VEREDICTO SEGURO, applied, `verificar`
1/1 equal (prod md5 `f0af7ce1` = staging). Rollback: `ROLLBACK-423-*.sql`.

## Follow-up

Several cards of one service (clasica / tropical) in one `registrar_envio` plan still
replace each other: `cerebro_guardar_beneficiario` has no `agregar` path and no
per-recipient amount, and the reparto branch demands the retired
`registrar_reparto_multiple`. Needs its own migration.

