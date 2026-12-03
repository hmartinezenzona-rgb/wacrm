-- ROLLBACK-439b-pedido-borrador-roles.sql
--
-- Drops the number-role helpers created by 439b. No data is touched; the
-- signal events they may have logged stay in the append-only edit log and are
-- harmless (the log is not dropped by a slice rollback).

DROP FUNCTION IF EXISTS public._cerebro_borrador_rol_numero(uuid, jsonb, jsonb);
DROP FUNCTION IF EXISTS public._cerebro_borrador_card_candidato(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_saldo_pendiente(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_recarga_pendiente(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_eventos_adyacentes(jsonb, bigint);
DROP FUNCTION IF EXISTS public._cerebro_borrador_palabras_rol();
