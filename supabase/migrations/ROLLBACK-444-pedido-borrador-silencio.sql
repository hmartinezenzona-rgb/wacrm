-- ROLLBACK 444 -- restores the pre-444 pause helper.
--
-- Reverts _cerebro_conversacion_pausada to the live 390 body (captured with
-- pg_get_functiondef): the draft-writer marker no longer exempts the pause, so
-- the bot pause refuses every writer again. Drops nothing: 444 only restates
-- this function.

CREATE OR REPLACE FUNCTION public._cerebro_conversacion_pausada(p_conv uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT coalesce((SELECT cv.ai_autoreply_disabled FROM conversations cv WHERE cv.id = p_conv), false);
$function$;

REVOKE ALL ON FUNCTION public._cerebro_conversacion_pausada(uuid) FROM PUBLIC, anon, authenticated, service_role;
