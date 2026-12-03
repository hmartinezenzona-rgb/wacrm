-- ROLLBACK-439a-pedido-borrador-proveniencia.sql
--
-- Restores staging to the state before 439a: drops the provenance and format
-- helpers created by the migration. No data is touched; the helper functions
-- hold no state, and 439b-439d are rolled back first (reverse order).

DROP FUNCTION IF EXISTS public._cerebro_borrador_registrar_dato(uuid, uuid, text, text, text, text, text, jsonb, text, bigint, timestamptz, integer, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_dato_del_cliente(uuid, text, text, bigint);
DROP FUNCTION IF EXISTS public._cerebro_borrador_cotizacion_coincide(uuid, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_vision_contiene(uuid, text, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_texto_contiene(text, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_normalizar(text, text);
