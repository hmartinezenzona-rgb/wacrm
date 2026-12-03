-- ROLLBACK 437c -- order draft renderer: drop the renderer and the completeness
-- helper. Nothing else is touched.

DROP FUNCTION IF EXISTS public.cerebro_borrador_ver(uuid, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_parte_completa(uuid);
