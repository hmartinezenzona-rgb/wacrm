-- =====================================================================
-- 474 -- EnZona balance sync: lot source, sync audit log, apply RPC, sync-lot rate edits (staging first)
--
-- odd/tasks/enzona-saldo.md (T1). EnZona is the source of truth for the balance of the inventory cards used to pay CUP,
-- Clasica and Tropical. A server-side job reads GET /saldo and calls the system RPC below with the real balance; nothing here
-- moves money or calls EnZona. This migration owns the DATA and the GUARDS:
--   * cup_lots / usd_lots.source: 'manual' (default, any lot created before or by hand) or 'enzona_sync' (a lot the sync
--     created for an increase). Existing rows keep 'manual'.
--   * enzona_balance_sync: one audit row per card observation that changed something, or that failed (volume control: an
--     equal balance writes nothing). account_id cascades with the account; card_id has no FK on purpose (the card cannot be
--     deleted while lots exist, and a log row never blocks an inventory operation). RLS: admin members SELECT only; there is
--     no write policy, writes go through the SECURITY DEFINER RPC below.
--   * crm_enzona_aplicar_saldo(kind, card, observed balance, source): SYSTEM ONLY (service_role; not authenticated / anon;
--     it does not use auth.uid()). Validates the arguments; loads the card (P0002); a card without EnZona data is logged as
--     'tarjeta_sin_enzona' and returned without raising. Serialized per account by the existing 'cup-inventory:<account>' /
--     'usd-inventory:<account>' advisory lock. Equal (to the cent) = no movement, no log row. LOWER = FIFO 'ajuste'
--     consumption rows for the difference, reason 'sincronización EnZona (<source>)', created_by NULL, one 'lowered' log.
--     HIGHER = ONE new 'enzona_sync' lot for the difference using the card's most recent rate (CUP rate_cup_per_usdt; USD
--     usd_per_usdt, with usdt_paid = round(diff / rate, 6)), note 'Sincronización EnZona — revisar tasa', one 'lot_created'
--     log; if the card has no previous lot there is no rate to copy: error 'sin_tasa_previa', balance untouched. Amounts are
--     never invented; a rate is never made up.
--   * crm_editar_tasa_lote_cup / crm_editar_tasa_lote_usd: admin+ only; refuse unless the lot is an 'enzona_sync' lot
--     ('lote_no_sincronizado'; manual lots keep the existing untouched-only rule). CUP changes rate_cup_per_usdt only; USD
--     changes usdt_paid and recomputes usd_per_usdt = amount_usd / usdt_paid (6 decimals). Amounts and remaining are never
--     touched, so a sync lot whose rate is corrected after being consumed is allowed on purpose.
-- Refusals (SQLSTATE 22023 unless noted): tipo_invalido, fuente_invalida, saldo_invalido, lote_no_sincronizado, tasa_invalida,
--   pago_invalido. Not admin: 42501. Unknown card / lot: P0002.
-- Pre-474: new table, new functions, new columns; no existing function is replaced, so there are no md5 notes.
-- Grants: crm_enzona_aplicar_saldo TO service_role only (REVOKE FROM PUBLIC, anon, authenticated); the two rate editors TO
--   authenticated, service_role (admin check inside; REVOKE FROM PUBLIC, anon). No BEGIN/COMMIT.
-- Guarded by supabase/staging/assertions/474_enzona_saldo_sync.sql. ROLLBACK: ROLLBACK-474-enzona-saldo-sync.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Where a lot came from
-- ---------------------------------------------------------------------
ALTER TABLE public.cup_lots
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'manual';
ALTER TABLE public.cup_lots
  ADD CONSTRAINT cup_lots_source_chk CHECK (source IN ('manual', 'enzona_sync'));

ALTER TABLE public.usd_lots
  ADD COLUMN IF NOT EXISTS source text NOT NULL DEFAULT 'manual';
ALTER TABLE public.usd_lots
  ADD CONSTRAINT usd_lots_source_chk CHECK (source IN ('manual', 'enzona_sync'));

COMMENT ON COLUMN public.cup_lots.source IS
  '(474) manual = loaded by hand; enzona_sync = created by the EnZona balance sync for an increase (rate to be reviewed).';
COMMENT ON COLUMN public.usd_lots.source IS
  '(474) manual = loaded by hand; enzona_sync = created by the EnZona balance sync for an increase (rate to be reviewed).';

-- ---------------------------------------------------------------------
-- 2. enzona_balance_sync: the audit log of each observation that moved or failed
-- ---------------------------------------------------------------------
CREATE TABLE public.enzona_balance_sync (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id        uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  card_kind         text NOT NULL CHECK (card_kind IN ('cup', 'usd')),
  card_id           uuid NOT NULL,
  enzona_account    text NOT NULL,
  enzona_card_uuid  text NOT NULL,
  observed_balance  numeric(14,2) NOT NULL,
  crm_before        numeric(14,2) NOT NULL,
  crm_after         numeric(14,2) NOT NULL,
  action            text NOT NULL CHECK (action IN ('lowered', 'lot_created', 'error')),
  rate_used         numeric,
  error_code        text,
  error_detail      text,
  source            text NOT NULL DEFAULT 'cron' CHECK (source IN ('cron', 'manual', 'send')),
  created_at        timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT enzona_balance_sync_error_detail_length_chk CHECK (length(error_detail) <= 500)
);
CREATE INDEX enzona_balance_sync_card_idx ON public.enzona_balance_sync (card_id, created_at DESC);

ALTER TABLE public.enzona_balance_sync ENABLE ROW LEVEL SECURITY;
CREATE POLICY enzona_balance_sync_select ON public.enzona_balance_sync FOR SELECT TO authenticated
  USING (is_account_member(account_id, 'admin'::account_role_enum));
REVOKE ALL ON public.enzona_balance_sync FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.enzona_balance_sync TO authenticated;

-- ---------------------------------------------------------------------
-- 3. crm_enzona_aplicar_saldo: align a card's CRM balance with the observed EnZona balance
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_enzona_aplicar_saldo(
  p_kind    text,
  p_card_id uuid,
  p_balance numeric,
  p_source  text DEFAULT 'cron'
) RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account   uuid;
  v_acct      text;
  v_uuid      text;
  v_before    numeric;
  v_after     numeric;
  v_balance   numeric;
  v_diff      numeric;
  v_left      numeric;
  v_take      numeric;
  v_rate      numeric;
  v_usdt_paid numeric;
  v_lot       record;
  v_lot_id    uuid;
  v_reason    text;
  v_day       date;
  v_month     date;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('cup', 'usd') THEN
    RAISE EXCEPTION 'tipo_invalido: the card kind must be cup or usd' USING ERRCODE = '22023';
  END IF;
  IF p_source IS NULL OR p_source NOT IN ('cron', 'manual', 'send') THEN
    RAISE EXCEPTION 'fuente_invalida: the source must be cron, manual or send' USING ERRCODE = '22023';
  END IF;
  IF p_balance IS NULL OR NOT (p_balance >= 0 AND p_balance < 1e12) THEN
    RAISE EXCEPTION 'saldo_invalido: the balance must be zero or greater' USING ERRCODE = '22023';
  END IF;
  v_balance := round(p_balance, 2);

  IF p_kind = 'cup' THEN
    SELECT account_id, enzona_account, enzona_card_uuid INTO v_account, v_acct, v_uuid
      FROM cup_cards WHERE id = p_card_id;
  ELSE
    SELECT account_id, enzona_account, enzona_card_uuid INTO v_account, v_acct, v_uuid
      FROM usd_cards WHERE id = p_card_id;
  END IF;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'card not found' USING ERRCODE = 'P0002';
  END IF;

  -- Defensive: a card that was never linked to EnZona has no real balance to sync. Log it, leave the CRM untouched.
  IF v_acct IS NULL OR v_uuid IS NULL THEN
    INSERT INTO enzona_balance_sync (account_id, card_kind, card_id, enzona_account, enzona_card_uuid,
                                     observed_balance, crm_before, crm_after, action, error_code, error_detail, source)
    VALUES (v_account, p_kind, p_card_id, coalesce(v_acct, ''), coalesce(v_uuid, ''),
            v_balance, 0, 0, 'error', 'tarjeta_sin_enzona', 'la tarjeta no está vinculada a EnZona', p_source);
    RETURN jsonb_build_object('action', 'error', 'error_code', 'tarjeta_sin_enzona');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended(
    CASE p_kind WHEN 'cup' THEN 'cup-inventory:' ELSE 'usd-inventory:' END || v_account::text, 0));

  IF p_kind = 'cup' THEN
    PERFORM 1 FROM cup_lots WHERE card_id = p_card_id ORDER BY loaded_at, created_at, id FOR UPDATE;
    SELECT coalesce(sum(remaining_cup), 0) INTO v_before FROM cup_lots WHERE card_id = p_card_id;
  ELSE
    PERFORM 1 FROM usd_lots WHERE card_id = p_card_id ORDER BY loaded_at, created_at, id FOR UPDATE;
    SELECT coalesce(sum(remaining_usd), 0) INTO v_before FROM usd_lots WHERE card_id = p_card_id;
  END IF;
  v_before := round(v_before, 2);

  IF v_before = v_balance THEN
    -- Volume control: an equal observation is not logged.
    RETURN jsonb_build_object('action', 'equal', 'crm_before', v_before, 'crm_after', v_before);
  END IF;

  IF v_balance < v_before THEN
    -- LOWER: take the difference FIFO (oldest loaded first) as positive 'ajuste' rows.
    v_left := v_before - v_balance;
    v_reason := 'sincronización EnZona (' || p_source || ')';
    IF p_kind = 'cup' THEN
      v_day := cup_cuba_day(now());
      FOR v_lot IN
        SELECT l.* FROM cup_lots l WHERE l.card_id = p_card_id AND l.remaining_cup > 0 ORDER BY l.loaded_at, l.created_at, l.id
      LOOP
        EXIT WHEN v_left <= 0;
        v_take := least(v_lot.remaining_cup, v_left);
        INSERT INTO cup_lot_consumptions (account_id, lot_id, card_id, amount_cup, consumed_at, cuba_day, kind, reason, created_by)
        VALUES (v_account, v_lot.id, p_card_id, v_take, clock_timestamp(), v_day, 'ajuste', v_reason, NULL);
        UPDATE cup_lots SET remaining_cup = remaining_cup - v_take WHERE id = v_lot.id;
        v_left := v_left - v_take;
      END LOOP;
      SELECT coalesce(sum(remaining_cup), 0) INTO v_after FROM cup_lots WHERE card_id = p_card_id;
    ELSE
      v_month := usd_cuba_month(now());
      FOR v_lot IN
        SELECT l.* FROM usd_lots l WHERE l.card_id = p_card_id AND l.remaining_usd > 0 ORDER BY l.loaded_at, l.created_at, l.id
      LOOP
        EXIT WHEN v_left <= 0;
        v_take := least(v_lot.remaining_usd, v_left);
        INSERT INTO usd_lot_consumptions (account_id, lot_id, card_id, amount_usd, consumed_at, cuba_month, kind, reason, created_by)
        VALUES (v_account, v_lot.id, p_card_id, v_take, clock_timestamp(), v_month, 'ajuste', v_reason, NULL);
        UPDATE usd_lots SET remaining_usd = remaining_usd - v_take WHERE id = v_lot.id;
        v_left := v_left - v_take;
      END LOOP;
      SELECT coalesce(sum(remaining_usd), 0) INTO v_after FROM usd_lots WHERE card_id = p_card_id;
    END IF;
    v_after := round(v_after, 2);

    INSERT INTO enzona_balance_sync (account_id, card_kind, card_id, enzona_account, enzona_card_uuid,
                                     observed_balance, crm_before, crm_after, action, source)
    VALUES (v_account, p_kind, p_card_id, v_acct, v_uuid, v_balance, v_before, v_after, 'lowered', p_source);
    RETURN jsonb_build_object('action', 'lowered', 'crm_before', v_before, 'crm_after', v_after);
  END IF;

  -- HIGHER: never invent a rate. Copy the most recent rate of the card, or log the error and leave the balance untouched.
  IF p_kind = 'cup' THEN
    SELECT l.rate_cup_per_usdt INTO v_rate
      FROM cup_lots l WHERE l.card_id = p_card_id
     ORDER BY l.loaded_at DESC, l.created_at DESC, l.id DESC LIMIT 1;
  ELSE
    SELECT l.usd_per_usdt INTO v_rate
      FROM usd_lots l WHERE l.card_id = p_card_id
     ORDER BY l.loaded_at DESC, l.created_at DESC, l.id DESC LIMIT 1;
  END IF;
  IF v_rate IS NULL THEN
    INSERT INTO enzona_balance_sync (account_id, card_kind, card_id, enzona_account, enzona_card_uuid,
                                     observed_balance, crm_before, crm_after, action, error_code, error_detail, source)
    VALUES (v_account, p_kind, p_card_id, v_acct, v_uuid, v_balance, v_before, v_before, 'error',
            'sin_tasa_previa', 'no previous lot on the card to copy the rate from', p_source);
    RETURN jsonb_build_object('action', 'error', 'error_code', 'sin_tasa_previa');
  END IF;

  v_diff := v_balance - v_before;
  IF p_kind = 'cup' THEN
    INSERT INTO cup_lots (account_id, card_id, amount_cup, remaining_cup, rate_cup_per_usdt, loaded_at, note, created_by, source)
    VALUES (v_account, p_card_id, v_diff, v_diff, v_rate, now(), 'Sincronización EnZona — revisar tasa', NULL, 'enzona_sync')
    RETURNING id INTO v_lot_id;
  ELSE
    v_usdt_paid := round(v_diff / v_rate, 6);
    INSERT INTO usd_lots (account_id, card_id, amount_usd, remaining_usd, usdt_paid, usd_per_usdt, loaded_at, note, created_by, source)
    VALUES (v_account, p_card_id, v_diff, v_diff, v_usdt_paid, v_rate, now(), 'Sincronización EnZona — revisar tasa', NULL, 'enzona_sync')
    RETURNING id INTO v_lot_id;
  END IF;

  INSERT INTO enzona_balance_sync (account_id, card_kind, card_id, enzona_account, enzona_card_uuid,
                                   observed_balance, crm_before, crm_after, action, rate_used, source)
  VALUES (v_account, p_kind, p_card_id, v_acct, v_uuid, v_balance, v_before, v_balance, 'lot_created', v_rate, p_source);
  RETURN jsonb_build_object('action', 'lot_created', 'crm_before', v_before, 'crm_after', v_balance);
END $function$;

-- ---------------------------------------------------------------------
-- 4. crm_editar_tasa_lote_cup: correct the cost basis of a sync lot (amount / remaining untouched)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_editar_tasa_lote_cup(p_lot_id uuid, p_rate numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account uuid;
  v_lot     cup_lots;
BEGIN
  SELECT account_id INTO v_account FROM cup_lots WHERE id = p_lot_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lot not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_account, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can edit the rate of a lot' USING ERRCODE = '42501';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cup-inventory:' || v_account::text, 0));

  SELECT * INTO v_lot FROM cup_lots WHERE id = p_lot_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lot not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_lot.source <> 'enzona_sync' THEN
    RAISE EXCEPTION 'lote_no_sincronizado: only a lot created by the EnZona sync can have its rate edited' USING ERRCODE = '22023';
  END IF;
  IF p_rate IS NULL OR NOT (p_rate > 0 AND p_rate < 1e9) THEN
    RAISE EXCEPTION 'tasa_invalida: the rate must be greater than zero' USING ERRCODE = '22023';
  END IF;

  UPDATE cup_lots SET rate_cup_per_usdt = p_rate WHERE id = p_lot_id RETURNING * INTO v_lot;
  RETURN jsonb_build_object('lot_id', v_lot.id, 'card_id', v_lot.card_id, 'amount_cup', v_lot.amount_cup,
                            'remaining_cup', v_lot.remaining_cup, 'rate_cup_per_usdt', v_lot.rate_cup_per_usdt, 'source', v_lot.source);
END $function$;

-- ---------------------------------------------------------------------
-- 5. crm_editar_tasa_lote_usd: correct the USDT paid of a sync lot (amount / remaining untouched)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_editar_tasa_lote_usd(p_lot_id uuid, p_usdt_paid numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account uuid;
  v_lot     usd_lots;
BEGIN
  SELECT account_id INTO v_account FROM usd_lots WHERE id = p_lot_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lot not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_account, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can edit the rate of a lot' USING ERRCODE = '42501';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('usd-inventory:' || v_account::text, 0));

  SELECT * INTO v_lot FROM usd_lots WHERE id = p_lot_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'lot not found' USING ERRCODE = 'P0002';
  END IF;
  IF v_lot.source <> 'enzona_sync' THEN
    RAISE EXCEPTION 'lote_no_sincronizado: only a lot created by the EnZona sync can have its rate edited' USING ERRCODE = '22023';
  END IF;
  IF p_usdt_paid IS NULL OR NOT (p_usdt_paid > 0 AND p_usdt_paid < 1e12) THEN
    RAISE EXCEPTION 'pago_invalido: usdt_paid must be greater than zero' USING ERRCODE = '22023';
  END IF;

  UPDATE usd_lots SET usdt_paid = p_usdt_paid, usd_per_usdt = round(amount_usd / p_usdt_paid, 6)
   WHERE id = p_lot_id RETURNING * INTO v_lot;
  RETURN jsonb_build_object('lot_id', v_lot.id, 'card_id', v_lot.card_id, 'amount_usd', v_lot.amount_usd,
                            'remaining_usd', v_lot.remaining_usd, 'usdt_paid', v_lot.usdt_paid, 'usd_per_usdt', v_lot.usd_per_usdt,
                            'source', v_lot.source);
END $function$;

-- ---------------------------------------------------------------------
-- 6. Grants
-- ---------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_enzona_aplicar_saldo(text, uuid, numeric, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_enzona_aplicar_saldo(text, uuid, numeric, text) TO service_role;

REVOKE ALL ON FUNCTION public.crm_editar_tasa_lote_cup(uuid, numeric) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_editar_tasa_lote_usd(uuid, numeric) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_editar_tasa_lote_cup(uuid, numeric) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.crm_editar_tasa_lote_usd(uuid, numeric) TO authenticated, service_role;

COMMENT ON TABLE public.enzona_balance_sync IS
  '(474) One row per EnZona balance observation that moved a card or failed; an equal balance writes nothing. Writes only through crm_enzona_aplicar_saldo.';
COMMENT ON FUNCTION public.crm_enzona_aplicar_saldo(text, uuid, numeric, text) IS
  '(474) System only (service_role). Aligns a card balance with the observed EnZona balance: equal = no-op, lower = FIFO ajuste rows, higher = one enzona_sync lot at the previous rate (or error sin_tasa_previa); audited.';
COMMENT ON FUNCTION public.crm_editar_tasa_lote_cup(uuid, numeric) IS
  '(474) Admin+. Edits the rate of an enzona_sync CUP lot only; amount and remaining are never touched.';
COMMENT ON FUNCTION public.crm_editar_tasa_lote_usd(uuid, numeric) IS
  '(474) Admin+. Edits usdt_paid (and recomputes usd_per_usdt) of an enzona_sync USD lot only; amount and remaining are never touched.';
