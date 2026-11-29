-- =====================================================================
-- ROLLBACK for 411: drop cerebro_registrar_envio. It only wraps functions
-- that already exist; no data is touched.
-- =====================================================================
DROP FUNCTION IF EXISTS public.cerebro_registrar_envio(uuid, jsonb, text, text);
