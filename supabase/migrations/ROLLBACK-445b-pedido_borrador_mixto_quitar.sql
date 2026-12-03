-- ROLLBACK-445b -- restore the F1 bodies that 445b redefines.
CREATE OR REPLACE FUNCTION public.cerebro_borrador_editar(p_conv uuid, p_ediciones jsonb, p_exec text, p_actor text DEFAULT 'agent:editar_pedido'::text)
 RETURNS jsonb LANGUAGE sql AS $function$ SELECT '{}'::jsonb; $function$;
