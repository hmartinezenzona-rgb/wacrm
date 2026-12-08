-- ROLLBACK-438 -- drop the order draft amount helpers.
--
-- 438 creates functions only (no tables, no config keys, no triggers), so the
-- rollback drops exactly those four functions. _cerebro_minimo_gyd is not
-- touched (438 never redefines it).

DROP FUNCTION IF EXISTS public._cerebro_borrador_verificar_suma(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_lecturas_monto(numeric, text, text[]);
DROP FUNCTION IF EXISTS public._cerebro_borrador_monto_gyd(numeric, text, text);
DROP FUNCTION IF EXISTS public._cerebro_minimo_servicio(text, integer);
