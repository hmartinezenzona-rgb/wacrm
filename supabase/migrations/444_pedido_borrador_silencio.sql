-- 444 -- order draft (F2): ingestion-triggered materialization while the bot is
-- silent because a human of the team attends the conversation.
--
-- Owner decisions round 1 (2) and round 3 (2): while a human attends, the bot
-- still stores what the customer sends and the draft's single writer still
-- materializes complete parts over a verified deposit. That path sends no
-- customer message and overwrites no recipient an admin or the agent
-- registered. There is NO flag: F2 ships as this migration and its rollback is
-- ROLLBACK-444-pedido-borrador-silencio.sql.
--
-- Where F1 stopped: ingestion (439d) already calls cerebro_registrar_envio when
-- the mode is `activo` and a deposit is verified. What could still refuse the
-- write while the bot is silent were the legacy writers' pause gates: 390, 393,
-- 399 and 404 all ask _cerebro_conversacion_pausada(conv) (the conversations
-- .ai_autoreply_disabled flag the Decisor reads as bot_pausado). That guard
-- exists to stop the BOT from opening operations while a person answers.
--
-- The draft writer is not the bot. 441c runs it with the transaction-local
-- marker `cerebro.escritor_borrador` set to the conversation (D-2, the same
-- marker 443 uses to let the writer through the legacy guard). This migration
-- lifts the pause refusal for exactly that conversation while the marker is
-- set, and for nothing else:
--   * the pause flag itself is never changed;
--   * another conversation stays paused even with the marker set;
--   * legacy callers (no marker) keep the exact 390 behaviour;
--   * admin_locked_fields ? 'beneficiaries' still suppresses recipient writes
--     (protected_recipient), so data captured while silent never overwrites an
--     admin/agent recipient.
--
-- Body captured from the live 390 function with pg_get_functiondef; only the
-- draft-writer exemption is added.
-- Rollback: ROLLBACK-444-pedido-borrador-silencio.sql

CREATE OR REPLACE FUNCTION public._cerebro_conversacion_pausada(p_conv uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT coalesce((SELECT cv.ai_autoreply_disabled FROM conversations cv WHERE cv.id = p_conv), false)
     AND coalesce(current_setting('cerebro.escritor_borrador', true), '') IS DISTINCT FROM p_conv::text;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_conversacion_pausada(uuid) FROM PUBLIC, anon, authenticated, service_role;
