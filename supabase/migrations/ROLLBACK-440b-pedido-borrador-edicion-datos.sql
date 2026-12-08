-- ROLLBACK-440b-pedido-borrador-edicion-datos.sql
--
-- Drops the datum operations, duplicate confirmation, cancel and text wrapper
-- created by 440b. No data is touched; the draft rows and datums an edit wrote
-- are ordinary draft state and stay. 440a's cerebro_borrador_editar still
-- dispatches datum ops to the dropped helper, so datum ops are unavailable
-- until 440b is re-applied (the tool is not wired before 440a+440b).

DROP FUNCTION IF EXISTS public.cerebro_borrador_editar_texto(uuid, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_editar_dato(uuid, jsonb, text, text);
