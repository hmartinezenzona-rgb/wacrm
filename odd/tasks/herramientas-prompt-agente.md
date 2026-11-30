# Coherencia entre el prompt del agente y sus herramientas

## Objective

End the production `Max iterations (12) reached` loop and make the class of defect
impossible: the agent must never be instructed to call a tool it does not have.

## Problem

On 2026-11-28, between 21:38 and 23:02, 11 `postgresTool` nodes were disconnected
from the `Agente Remesas` node in the production workflow and the system message was
not updated. From that moment, any conversation that needs one of those tools makes
the model emit a tool call, n8n discards it silently (`actions: []`,
`tool_calls.requested: 0`), the reply is empty, and the agent retries with the same
prompt until it exhausts `maxIterations: 12`.

Evidence: execution 899822 (conversation `90d59c41`) shows 12 identical model calls
(20,394 prompt tokens each), `finish_reason: tool_calls`, empty text, zero executed
tools. 53 executions failed this way between 2026-11-29 18:54 and 2026-11-30 16:11;
zero in the previous three weeks.

## Scope

- `~/cerebro-fase1/pruebas/evals/contrato/prompt-sistema.txt` (the deployed system message).
- `infra/n8n/cerebro_n8n.py` (new `verificar-prompt` command).
- `~/.claude/skills/wacrm-cerebro-n8n/SKILL.md` (document the invariant).

Out of scope: reconnecting the seven data-capture tools. `cerebro_registrar_envio`
already writes card, Zelle, recarga, México and efectivo parts (migrations 412-419);
only `cambiar_servicio` stays as an independent tool.

## Constraints

- Staging first, production only with the owner's go-ahead.
- The prompt source is deployed with `desplegar_prompt.py`; the battery must be green.
- No tool may be named in the prompt unless it is connected to the agent.

## Tasks

- [x] T1 Invariant `verificar-prompt <env>` in `infra/n8n/cerebro_n8n.py`: every tool
  name used by the system message (call position, `- name:` bullets, `## name`
  annotations) must be a tool node connected to the agent. Fails with the missing list.
- [x] T2 Rewrite `prompt-sistema.txt` so every data-capture flow goes through
  `registrar_envio`; remove `gestionar_beneficiario`, `registrar_reparto_multiple`,
  `registrar_beneficiario_zelle`, `registrar_destinatario_mexico`,
  `registrar_datos_entrega_efectivo`, `registrar_numeros_recarga`, `marcar_destino_usd`
  and `repartir_envio`. Keep `cambiar_servicio`, `registrar_destinatario_combo`,
  `abrir_extension_visa` and the calculation/consultation tools.
- [x] T3 Reconnect `cambiar_servicio` to `Agente Remesas` in staging, publish the new
  prompt there, verify `verificar-prompt staging` and `versionId == activeVersionId`.
- [x] T4 Production (owner go-ahead 2026-11-30): `cambiar_servicio` reconnected and the
  aligned prompt published (backup `produccion-jEzlVLCLUaJhVwzs-c8373b5d-...-20261130-104319.json`,
  versionId `298ca47b-fe55-4209-9fa2-691001e5783f`). `verificar-prompt produccion` → OK,
  `versionId == activeVersionId`, 128 nodes, Decisor md5 `c49e5d82` unchanged.

## Checks

- `python3 infra/n8n/cerebro_n8n.py verificar-prompt staging` → OK.
- `python3 -m unittest discover -s infra/n8n/tests` → green (24 tests).
- `python3 infra/n8n/cerebro_n8n.py estado <env>` → `versionId == activeVersionId`.

## Progress

Started 2026-11-30 after the owner approved the plan (staging first).

- T1 done: `verificar-prompt` added; RED on production lists the 9 offending names
  (`cambiar_servicio`, `gestionar_beneficiario`, `marcar_destino_usd`,
  `registrar_beneficiario_zelle`, `registrar_datos_entrega_efectivo`,
  `registrar_destinatario_mexico`, `registrar_numeros_recarga`,
  `registrar_reparto_multiple`, `repartir_envio`). 24/24 tests green.
- T2 done: prompt now names 9 tools, all connected; `registrar_envio` is the single
  writer for recipients, `cambiar_servicio` stays for service changes, saldo is handed
  to a person as the 416 refusal already requires.
- T3 done in staging: `cambiar_servicio` reconnected, prompt published (backup
  `staging-U52y1kSNvhgxvWeb-manual-20261130-104153.json`), `verificar-prompt staging`
  OK, versionId == activeVersionId, Decisor md5 matches the repo.

Note: staging keeps its own "Contexto conversacion" query, so this staging run proves
structure (connections + prompt), not the bot's behaviour; the behavioural evidence
has to come from production.

## Review (Prompt Crafter Pro) and V1

Scored the live prompt: 30/30 across the six dimensions, extras Herramientas 4,
Estado 3, Seguridad 5, Voz 5. Three gaps fixed in V1 (2026-11-30, production
versionId `11ecf1ed-e351-4b26-bfb3-4d9b71e664df`, 27,304 chars):

1. `## TU TRABAJO` now says who writes when the system did not: "Si el [CONTEXTO] no
   lo da por registrado, lo guardas tú con registrar_envio (ver REGISTRAR DATOS)".
2. The saldo bullet no longer claims the number was recorded; it says a colleague
   registers it.
3. The `registrar_envio` bullet carries a real plan example instead of `numero`/`...`
   placeholders, and says the tool sums the total.

V2 (full rewrite) was not produced: the prompt is already complete on the rubric and
the risk lives in the contradictions, not the structure.


