# Saldo movil is written by registrar_envio

## Objective

The bot registers a SALDO MOVIL recharge end to end — service, Cuban number and
packages — through `registrar_envio`, with no "un companero le registra el
numero".

## Problem

Conversation `bce2fd6b` (Irenia Rivero Sanchez), 2026-12-02:

- 18:13 the customer asks for a 360 CUP recharge. The bot offers saldo movil:
  1,000 GYD per 360 CUP package, and the MMG account.
- 18:51 the 1,000 GYD receipt arrives; 18:53 the deposit is verified. The bot
  says the package for the number "lo registra un companero" — the prompt
  (`prompt-sistema.txt:111`) says exactly that.
- Operation `9f6c2be5` was created by the deposit as a generic operation. At
  19:32 a person changed its service to `saldo` and added phone `51731343`
  (`human_correction`, `human_beneficiary_added`). At 20:41 it was delivered.

Root cause: `cerebro_registrar_envio` refuses `saldo` ("registrar_envio todavia
no lo escribe; lo registra una persona", migration 426) and no connected tool
writes the number for a saldo operation (`crm_registrar_numeros_recarga` only
targets `service_type = 'recarga'`).

## Scope

- `supabase/migrations/435_*`: `registrar_envio` accepts a `saldo` part
  (`servicio`, `monto_gyd`, `numeros_recarga` with one Cuban mobile);
  `crm_registrar_numeros_recarga` targets recarga and saldo operations.
- `pruebas/decisor/decisor.jscode`: when the rail is saldo and the number is
  known, the note orders `registrar_envio` with the saldo part instead of the
  remesa fallback.
- Agent prompt (`prompt-sistema.txt:111`): saldo is registered by the bot, not
  handed off.
- `registrar_envio` tool description: saldo part shape.

Out of scope: combo and visa, which already have their own connected tools
(`registrar_destinatario_combo`, `abrir_extension_visa`).

## Constraints

- Staging first; production only with the owner's explicit go-ahead.
- `registrar_envio` stays the single writer; no dead tool is reconnected.
- Saldo rules unchanged: one Cuban number per operation, 1,000 GYD per 360 CUP
  package (`cerebro_saldo_precio`), deposit must be a whole multiple of the
  package price (`cerebro_saldo_paquetes`).

## Tasks

- [x] T1 Assertion RED on staging: a saldo part with one number and 1,000 GYD is
  refused today; wrong number count, a tarjeta or a non-multiple amount are
  refused too. `supabase/staging/assertions/registrar-envio-saldo.sql`, cases A-D.
- [x] T2 Migration 435 + ROLLBACK; staging cycle (dry-run, apply, assertion,
  rollback `md5 igual al previo`) and `relacionadas` 9/9 SAME.
  `cerebro_registrar_numero_saldo` writes the phone-only `recarga` row on the
  open saldo operation and audits it.
- [x] T3 Decisor: `saldoEnCurso` note and the `datos a medias` branch order
  `registrar_envio` with the saldo part; vitest 284/284 green; md5 `5df386e3`.
- [x] T4 Prompt line 111 + tool description; staging deploy; battery for the
  prompt candidate. Tool description and Decisor `5df386e3` on staging
  (`6ed2f53f`); battery: 112 cases, 102 green, 10 red vs the 11 of the baseline
  `informe-20261201-021439`; 9 shared, 2 flipped green, and the only new one
  (`reg-474079-derivar-humano`) also fails against the production prompt, so no
  regression.
- [x] T5 Production (owner go-ahead 2026-12-03): migration 435 applied
  (`20261203155610`) and `VERIFICADO: 2/2`; workflow `218e1253` with Decisor
  `5df386e3` and the 1,107-char description; prompt deployed (live == candidate,
  28,025 chars); final `9d45adec` active, 128 nodes, repo md5 match,
  `verificar-prompt produccion` OK. Backups
  `produccion-...-0297bcab-...-20261203-095621.json` and
  `ROLLBACK-v2-antes-saldo-movil.json`.

## Checks

- `infra/db/staging-migracion.sh aplicar supabase/migrations/435_*.sql ...`
- `npx vitest run pruebas/decisor`
- `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging|produccion`

## Progress

Started 2026-12-03 after the owner reported the saldo recharge of 2026-12-02 and
asked to close the pending services.
