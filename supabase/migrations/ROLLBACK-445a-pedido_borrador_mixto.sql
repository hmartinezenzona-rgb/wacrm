-- ROLLBACK-445a -- restore the F1 bodies that 445a redefines.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_completa(p_parte uuid)
 RETURNS jsonb LANGUAGE sql AS $function$ SELECT '{}'::jsonb; $function$;
