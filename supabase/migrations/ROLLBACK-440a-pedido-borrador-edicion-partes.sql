-- ROLLBACK-440a-pedido-borrador-edicion-partes.sql
--
-- Drops the edit entry point and the part/amount helpers created by 440a. No
-- data is touched; draft rows, datums and events a past edit wrote are ordinary
-- draft state and stay (reachable only through the dropped functions until a
-- later slice restores them).

DROP FUNCTION IF EXISTS public.cerebro_borrador_editar(uuid, jsonb, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_aplicar_edicion(uuid, jsonb, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_aplicar_monto(uuid, text, text, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_parte_editable(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_resolver_ref(uuid, jsonb);
