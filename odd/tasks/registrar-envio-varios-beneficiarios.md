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
- [x] T5 Root scope (owner): migration 424 writes several recipients for cards,
  efectivo, Mexico and recarga, not only Zelle; assertion `registrar-envio-todos.sql`.
- [x] T6 Production for 424 (owner go-ahead 2026-11-30): `previa` VEREDICTO SEGURO,
  applied 2026-11-30 19:00:09 UTC, `verificar` 1/1 equal (prod md5 `2098f479` = staging).
- [x] T7 Migration 425 (quote law) in production, go-ahead 2026-11-30: applied
  19:27:20 UTC, `verificar` 1/1 equal (prod md5 `490877ff` = staging). Test number
  5219624564224 cleaned, failed operation `a15ac590` deleted, receipt
  `10406951819248` free with 0 hashes.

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

## Root scope (owner: "arreglo de raíz, nada de parches")

Owner (2026-11-30): the fix must cover every operation that can carry more than one
beneficiary, not just Zelle.

Migration 424 (`424_registrar_envio_todos_los_servicios.sql`):

- clasica / tropical / cuban_card with 2-3 parts -> one `cerebro_guardar_reparto` call
  with every card and its own share (the REPARTO block is the only format that carries
  several cards); more than 3 is refused with `faltantes`.
- efectivo_usd -> one recipient per POSITION (342), each with its USD amount.
- mexico -> the second and later recipients are appended with `agregar` and their
  amount instead of replacing the first.
- recarga -> unchanged: `crm_registrar_numeros_recarga` already appends every number.
- zelle -> 423.

Staging, 2026-11-30 12:47 UTC: assertion `registrar-envio-todos.sql` (cases I cards,
J cash, K Mexico, L recarga) -> dry-run OK, apply OK, assertion OK, rollback OK (md5
igual al previo). `relacionadas 'cerebro_registrar_envio|cerebro_guardar_zelle|
cerebro_guardar_beneficiario|crm_registrar'` -> TOTAL 74 | SAME 74 | DIFF 0.

Pre-existing staging failures seen identically before and after: `saldo-model` case 11,
`visa-model`, `writers-resolver` (2 cases), `zelle-payee-resave`, `implicit-declaration`.
They are not caused by this change and are not covered here.

## Follow-up

None known for the tool path. The panel and the calculator still treat a cash or
Mexico operation with several recipients as one, which is a display concern, not a
writing gap.

## Production test 2026-11-30 19:08 (conversation 69623546, operation a15ac590)

The owner tested 110 USD split 50 + 60. The agent sent the right plan (13,000 and
15,600 GYD) and the tool wrote **110 USD to each person**: the quote law read the
service quote (28,600 GYD, from `calcular_usd` logged as `[28600, "zelle"]`) and
replaced **every** part with it. The operation declared 57,200 GYD, so the 28,600
receipt went to `incident` instead of matching.

Migration 425 (`425_cotizacion_por_servicio.sql`):

- one part of a service still takes the quote (the model cannot invent it);
- several parts keep their own amounts and must add up to the quote; a sum that does
  not match is refused with `faltantes` instead of writing the whole amount to all.

RED seen against 424: sum 220, operation 57,200, case N accepted. GREEN on staging:
`dry-run OK`, `apply OK`, `assertion OK`, `rollback OK`; `relacionadas` 46/46 SAME.



