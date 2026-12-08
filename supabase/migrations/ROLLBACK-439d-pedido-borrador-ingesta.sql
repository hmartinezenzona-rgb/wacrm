-- ROLLBACK-439d-pedido-borrador-ingesta.sql
--
-- Drops the ingestion entry point and its part helper created by 439d. No data
-- is touched; the draft rows and events a past ingestion wrote are ordinary
-- draft state and stay (they are only reachable through the dropped functions
-- until a later slice restores them).

DROP FUNCTION IF EXISTS public.cerebro_borrador_ingerir(uuid, jsonb, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_nueva_parte(uuid, text);
