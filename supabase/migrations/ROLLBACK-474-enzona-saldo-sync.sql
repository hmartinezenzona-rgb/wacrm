-- =====================================================================
-- ROLLBACK for 474_enzona_saldo_sync.sql
--
-- Removes exactly what 474 created: the sync audit log, the three RPCs and the two lot source columns (with their checks).
-- No existing function is restored because 474 replaced none. No BEGIN/COMMIT.
-- =====================================================================

DROP FUNCTION IF EXISTS public.crm_enzona_aplicar_saldo(text, uuid, numeric, text);
DROP FUNCTION IF EXISTS public.crm_editar_tasa_lote_cup(uuid, numeric);
DROP FUNCTION IF EXISTS public.crm_editar_tasa_lote_usd(uuid, numeric);

DROP TABLE IF EXISTS public.enzona_balance_sync;

ALTER TABLE public.cup_lots
  DROP CONSTRAINT IF EXISTS cup_lots_source_chk,
  DROP COLUMN IF EXISTS source;

ALTER TABLE public.usd_lots
  DROP CONSTRAINT IF EXISTS usd_lots_source_chk,
  DROP COLUMN IF EXISTS source;
