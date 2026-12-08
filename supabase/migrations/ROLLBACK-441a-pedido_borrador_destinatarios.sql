-- ROLLBACK-441a -- drop the materializable-parts helper, the part fingerprint and
-- the N-ary recipient writer. Nothing else was touched by 441a.
DROP FUNCTION IF EXISTS public._cerebro_escribir_destinatarios(uuid, uuid, jsonb, text);
DROP FUNCTION IF EXISTS public._cerebro_borrador_partes_materializables(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_huella(jsonb);
