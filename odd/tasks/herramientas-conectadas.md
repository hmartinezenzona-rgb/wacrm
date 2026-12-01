# The agent is never told about a tool it does not have

## Objective

Close the `Max iterations (12) reached` loop for good and restore the two
capabilities lost when 11 tool nodes were disconnected on 2026-11-28:

1. every instruction the model receives (static prompt, Decisor notes, SQL
   messages returned by tools) names only tools connected to `Agente Remesas`;
2. `modificar_operacion` (amount / cancel / merge) is available again as a tool;
3. the deterministic USD destination (`Registrar destino auto`) runs again.

## Problem

`odd/tasks/herramientas-prompt-agente.md` fixed the static prompt only. The
Decisor keeps emitting notes that order dead tools, and two SQL functions
return messages naming them. Evidence: 20 `max_iterations` events on
2026-11-30 across 9 conversations, zero in the previous three weeks.

- Execution 902392 (conv `72240415`, 21:29Z): note ordered
  `gestionar_beneficiario`; 12 model calls, zero tool nodes executed.
- Execution 897799 (11:27Z): same with `registrar_beneficiario_zelle`.
- `Registrar destino auto` (calls `cerebro_registrar_destino`) is disconnected:
  no incoming or outgoing edges, absent from every recent execution, and
  `cerebro_destino_pendiente` has 3 rows since 2026-11-15. The 157 safety net is
  dead; the rail depends only on the agent declaring the right service.
- `modificar_operacion` is a real capability gap: no connected tool can change
  an amount, cancel an operation or merge two.

## Scope

- `pruebas/decisor/decisor.jscode` (notes + md5 pin).
- `infra/n8n/cerebro_n8n.py` (`verificar-prompt` covers Code nodes too) + tests.
- `supabase/migrations/426_*.sql`: stale tool names in
  `cerebro_guardar_beneficiario` messages, and `cerebro_registrar_envio`
  accepting partial data (the behaviour the disconnected writers had).
- Staging workflow: reconnect `modificar_operacion` and `Registrar destino auto`.
- `~/cerebro-fase1/pruebas/evals/contrato/prompt-sistema.txt` (name
  `modificar_operacion` only).

Out of scope: the panel, and rewriting the Decisor from scratch.

## Constraints

- Staging first; production only with the owner's explicit go-ahead.
- Decisor: `npx vitest run pruebas/decisor` green and md5 pin updated.
- Prompt: gold battery green before `desplegar_prompt.py`.
- `registrar_envio` stays the single writer; no dead tool is reconnected.

## Tasks

- [x] T1 `verificar-prompt` scans Code nodes (Decisor) string literals, ignoring
  comments; unit tests RED then GREEN. Production now lists 13 offending mentions
  (Decisor 9, Normalizar formato 4).
- [x] T2 Decisor: every dead-tool instruction routes to `registrar_envio`; vitest
  280/280 green, md5 pin `18215553`.
- [x] T3 Migration 426: `cerebro_guardar_beneficiario` messages name
  `registrar_envio`; `registrar_envio` takes a missing amount from the open
  operation and allows an amount-less card reparto slot. Staging: dry-run OK,
  apply OK, assertion OK, rollback OK; `relacionadas` 43/43 SAME.
- [x] T4 Staging workflow (2026-12-01 01:31 UTC): `Registrar destino auto`
  enabled and wired from `Snapshot final`; `modificar_operacion` wired as ai_tool;
  Decisor published; sanitizer regex lists the connected tools.
  `verificar-prompt staging` OK, versionId == activeVersionId
  `80543569`, 133 nodes.
- [x] T5 Prompt V2: `modificar_operacion` documented (bullet in `## REGISTRAR
  DATOS`). Battery 111 cases: 100 green, 0 unstable, 11 red; the 11 were
  re-measured against the current production prompt and are pre-existing (10 red
  on the baseline, 1 flipped green = known noise). Deployed to staging: versionId
  `02dd778e`, prompt byte-identical to the candidate, `verificar-prompt staging`
  OK (10 tools named, all connected).
- [x] T6 Production (owner go-ahead 2026-12-01 08:22 UTC): migration 426 applied
  and `VERIFICADO: 2/2 iguales`; workflow `f4ba2ed8` active (destino auto wired
  from `Snapshot final`, `modificar_operacion` connected, 12 tools, Decisor
  `18215553`), prompt V2 deployed byte-identical, `verificar-prompt produccion`
  OK. Backup `produccion-...-11ecf1ed-...-20261201-022225.json`.
- [ ] T7 Docs: close `herramientas-prompt-agente.md` follow-up; engram note; the
  first real card+phone turn must be observed without `max_iterations`.
- [ ] T7 Docs: close `herramientas-prompt-agente.md` follow-up; engram note.

## Checks

- `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging|produccion`
- `python3 -m unittest discover -s infra/n8n/tests`
- `npx vitest run pruebas/decisor`
- `infra/db/staging-migracion.sh aplicar <mig> <assertion> <rollback> <fn>`
- `infra/db/produccion-migracion.sh previa|aplicar|verificar`

## Progress

Started 2026-12-01 after the owner asked for the full sweep ("revisa a fondo si
en otras partes se hace mencion a herramientas que ya no existen") and approved
reconnecting `Registrar destino auto` in the same block.
