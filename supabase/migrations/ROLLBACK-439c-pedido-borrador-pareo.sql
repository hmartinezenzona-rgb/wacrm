-- ROLLBACK-439c-pedido-borrador-pareo.sql
--
-- Drops the D1 pairing helpers created by 439c. No data is touched; a phone
-- already attached by pairing stays attached (it is ordinary draft state) and
-- the signal events stay in the append-only edit log.

DROP FUNCTION IF EXISTS public._cerebro_borrador_reevaluar_pendientes(uuid);
DROP FUNCTION IF EXISTS public._cerebro_borrador_pareo_d1(uuid, bigint);
DROP FUNCTION IF EXISTS public._cerebro_borrador_cards(uuid);
