-- ROLLBACK-441b -- drop the extracted 436 writer body. `cerebro_registrar_envio`
-- is still the 436 body at this slice (441c replaces it), so nothing else changes.
DROP FUNCTION IF EXISTS public._cerebro_escribir_envio(uuid, jsonb, text, text);
