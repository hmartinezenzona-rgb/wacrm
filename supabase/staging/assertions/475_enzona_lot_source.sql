\set ON_ERROR_STOP on
-- 475_enzona_lot_source.sql -- self-reverting assertion for 475_enzona_inventory_lot_source.sql
--
-- odd/tasks/enzona-saldo.md (T6a). The inventory reports must let the panel tell a sync lot apart and allow a rate-only edit
-- for it even after consumption, without changing the existing keys (editable keeps its untouched-only meaning for amounts
-- and notes).
--   case a  CUP report: a manual lot is source 'manual', rate_editable false, editable true; a consumed sync lot is source
--           'enzona_sync', rate_editable true, editable false; every pre-existing key is still there
--   case b  USD report: same expectations, plus the card-level and top-level shape
--
-- Fixture: one account (owner + admin), one CUP card and one USD card, each with one manual lot and one enzona_sync lot; the
-- sync lots carry one consumption so they are no longer untouched. Reports are read as an admin under the real authenticated
-- role (JWT claims + SET LOCAL ROLE authenticated). Nothing here calls EnZona.
--
-- Run it as: BEGIN; \i 475_enzona_inventory_lot_source.sql (migration); \i this file; ROLLBACK;  (STAGING only).
-- Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

CREATE FUNCTION pg_temp.ls_claims(p_uid uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_uid IS NULL THEN '' ELSE json_build_object('sub', p_uid, 'role', 'authenticated')::text END, true);
END $f$;

CREATE FUNCTION pg_temp.ls_chk(p_label text, p_ok boolean, p_detail text DEFAULT '') RETURNS integer LANGUAGE plpgsql AS $f$
BEGIN
  IF p_ok IS TRUE THEN RAISE NOTICE 'PASS [%]', p_label; RETURN 0; END IF;
  RAISE WARNING 'FAIL [%] %', p_label, p_detail; RETURN 1;
END $f$;

-- The CUP report as p_uid under the real authenticated role (RLS applies).
CREATE FUNCTION pg_temp.ls_cup(p_uid uuid, p_acc uuid) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ls_claims(p_uid);
  SET LOCAL ROLE authenticated;
  SELECT public.crm_inventario_cup(p_acc) INTO v;
  RESET ROLE;
  PERFORM pg_temp.ls_claims(NULL);
  RETURN v;
END $f$;

-- The USD report as p_uid under the real authenticated role (RLS applies).
CREATE FUNCTION pg_temp.ls_usd(p_uid uuid, p_acc uuid) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.ls_claims(p_uid);
  SET LOCAL ROLE authenticated;
  SELECT public.crm_inventario_usd(p_acc) INTO v;
  RESET ROLE;
  PERFORM pg_temp.ls_claims(NULL);
  RETURN v;
END $f$;

DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_admin uuid := gen_random_uuid();
  v_hash  CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  v_acc uuid;
  v_cup_card uuid; v_usd_card uuid;
  v_cup_manual uuid; v_cup_sync uuid;
  v_usd_manual uuid; v_usd_sync uuid;
  v_report jsonb; v_card jsonb; v_lot jsonb;
  v_fail integer := 0;
BEGIN
  -- ---- fixtures ---------------------------------------------------------------------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  SELECT u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'ls-' || u || '@test.invalid', v_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false
    FROM unnest(ARRAY[v_owner, v_admin]) AS u;
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'enzona lot source test account', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'ls owner', 'ls-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'ls admin', 'ls-' || v_admin || '@test.invalid', v_acc, 'admin');

  INSERT INTO cup_cards (account_id, name, last4, priority, daily_limit_cup, active)
  VALUES (v_acc, 'CUP LS', '4444', 1, 1000000, true) RETURNING id INTO v_cup_card;
  INSERT INTO cup_lots (account_id, card_id, amount_cup, remaining_cup, rate_cup_per_usdt, loaded_at, note, source)
  VALUES (v_acc, v_cup_card, 1000, 1000, 950, now() - interval '3 hours', 'lote manual', 'manual') RETURNING id INTO v_cup_manual;
  INSERT INTO cup_lots (account_id, card_id, amount_cup, remaining_cup, rate_cup_per_usdt, loaded_at, note, source)
  VALUES (v_acc, v_cup_card, 400, 400, 1000, now() - interval '2 hours', 'Sincronización EnZona — revisar tasa', 'enzona_sync') RETURNING id INTO v_cup_sync;
  -- Consume from the sync lot: it is no longer untouched, so editable must be false, but its rate stays editable.
  INSERT INTO cup_lot_consumptions (account_id, lot_id, card_id, amount_cup, cuba_day, kind, reason, created_by)
  VALUES (v_acc, v_cup_sync, v_cup_card, 100, cup_cuba_day(now()), 'manual', 'fixture consumo', v_admin);
  UPDATE cup_lots SET remaining_cup = remaining_cup - 100 WHERE id = v_cup_sync;

  INSERT INTO usd_cards (account_id, service, name, last4, priority, monthly_limit_usd, active)
  VALUES (v_acc, 'TROPICAL', 'USD LS', '9999', 1, 10000, true) RETURNING id INTO v_usd_card;
  INSERT INTO usd_lots (account_id, card_id, amount_usd, remaining_usd, usdt_paid, usd_per_usdt, loaded_at, note, source)
  VALUES (v_acc, v_usd_card, 1000, 1000, 1000, 1, now() - interval '3 hours', 'lote manual usd', 'manual') RETURNING id INTO v_usd_manual;
  INSERT INTO usd_lots (account_id, card_id, amount_usd, remaining_usd, usdt_paid, usd_per_usdt, loaded_at, note, source)
  VALUES (v_acc, v_usd_card, 400, 400, 400, 1, now() - interval '2 hours', 'Sincronización EnZona — revisar tasa', 'enzona_sync') RETURNING id INTO v_usd_sync;
  INSERT INTO usd_lot_consumptions (account_id, lot_id, card_id, amount_usd, cuba_month, kind, reason, created_by)
  VALUES (v_acc, v_usd_sync, v_usd_card, 100, usd_cuba_month(now()), 'manual', 'fixture consumo', v_admin);
  UPDATE usd_lots SET remaining_usd = remaining_usd - 100 WHERE id = v_usd_sync;

  -- ---- case a: CUP report -----------------------------------------------------------------------------------------------------
  v_report := pg_temp.ls_cup(v_admin, v_acc);
  SELECT c INTO v_card FROM jsonb_array_elements(v_report->'cards') c WHERE c->>'id' = v_cup_card::text;
  v_fail := v_fail + pg_temp.ls_chk('a.CUP report returns the fixture card', v_card IS NOT NULL, coalesce(v_report::text, 'null'));

  v_fail := v_fail + pg_temp.ls_chk('a.CUP card keeps its pre-existing keys',
    jsonb_exists(v_card, 'id') AND jsonb_exists(v_card, 'name') AND jsonb_exists(v_card, 'last4')
    AND jsonb_exists(v_card, 'priority') AND jsonb_exists(v_card, 'active') AND jsonb_exists(v_card, 'daily_limit_cup')
    AND jsonb_exists(v_card, 'balance_cup') AND jsonb_exists(v_card, 'used_today_cup')
    AND jsonb_exists(v_card, 'remaining_limit_today_cup') AND jsonb_exists(v_card, 'lots')
    AND jsonb_exists(v_card, 'consumptions_today'), v_card::text);

  SELECT c INTO v_lot FROM jsonb_array_elements(v_card->'lots') c WHERE c->>'id' = v_cup_manual::text;
  v_fail := v_fail + pg_temp.ls_chk('a.CUP manual lot keeps every pre-existing key',
    jsonb_exists(v_lot, 'id') AND jsonb_exists(v_lot, 'amount_cup') AND jsonb_exists(v_lot, 'remaining_cup')
    AND jsonb_exists(v_lot, 'rate_cup_per_usdt') AND jsonb_exists(v_lot, 'loaded_at') AND jsonb_exists(v_lot, 'note')
    AND jsonb_exists(v_lot, 'editable') AND jsonb_exists(v_lot, 'agotado') AND jsonb_exists(v_lot, 'adjusted')
    AND jsonb_exists(v_lot, 'adjustment_net_cup'), v_lot::text);
  v_fail := v_fail + pg_temp.ls_chk('a.CUP manual lot: source manual, rate_editable false, editable true',
    v_lot->>'source' = 'manual' AND (v_lot->>'rate_editable')::boolean IS FALSE AND (v_lot->>'editable')::boolean IS TRUE,
    v_lot::text);

  SELECT c INTO v_lot FROM jsonb_array_elements(v_card->'lots') c WHERE c->>'id' = v_cup_sync::text;
  v_fail := v_fail + pg_temp.ls_chk('a.CUP consumed sync lot: source enzona_sync, rate_editable true, editable false',
    v_lot->>'source' = 'enzona_sync' AND (v_lot->>'rate_editable')::boolean IS TRUE
    AND (v_lot->>'editable')::boolean IS FALSE AND (v_lot->>'remaining_cup')::numeric = 300, v_lot::text);

  -- ---- case b: USD report -----------------------------------------------------------------------------------------------------
  v_report := pg_temp.ls_usd(v_admin, v_acc);
  v_fail := v_fail + pg_temp.ls_chk('b.USD report keeps its top-level keys',
    jsonb_exists(v_report, 'cuba_month') AND jsonb_exists(v_report, 'cards') AND jsonb_exists(v_report, 'totals'), v_report::text);
  SELECT c INTO v_card FROM jsonb_array_elements(v_report->'cards') c WHERE c->>'id' = v_usd_card::text;
  v_fail := v_fail + pg_temp.ls_chk('b.USD card keeps its pre-existing keys',
    jsonb_exists(v_card, 'id') AND jsonb_exists(v_card, 'service') AND jsonb_exists(v_card, 'name')
    AND jsonb_exists(v_card, 'last4') AND jsonb_exists(v_card, 'priority') AND jsonb_exists(v_card, 'active')
    AND jsonb_exists(v_card, 'monthly_limit_usd') AND jsonb_exists(v_card, 'balance_usd')
    AND jsonb_exists(v_card, 'used_this_month_usd') AND jsonb_exists(v_card, 'remaining_month_usd')
    AND jsonb_exists(v_card, 'lots') AND jsonb_exists(v_card, 'consumptions_month'), v_card::text);

  SELECT c INTO v_lot FROM jsonb_array_elements(v_card->'lots') c WHERE c->>'id' = v_usd_manual::text;
  v_fail := v_fail + pg_temp.ls_chk('b.USD manual lot keeps every pre-existing key',
    jsonb_exists(v_lot, 'id') AND jsonb_exists(v_lot, 'amount_usd') AND jsonb_exists(v_lot, 'remaining_usd')
    AND jsonb_exists(v_lot, 'usdt_paid') AND jsonb_exists(v_lot, 'usd_per_usdt') AND jsonb_exists(v_lot, 'loaded_at')
    AND jsonb_exists(v_lot, 'note') AND jsonb_exists(v_lot, 'editable') AND jsonb_exists(v_lot, 'agotado')
    AND jsonb_exists(v_lot, 'adjusted') AND jsonb_exists(v_lot, 'adjustment_net_usd'), v_lot::text);
  v_fail := v_fail + pg_temp.ls_chk('b.USD manual lot: source manual, rate_editable false, editable true',
    v_lot->>'source' = 'manual' AND (v_lot->>'rate_editable')::boolean IS FALSE AND (v_lot->>'editable')::boolean IS TRUE,
    v_lot::text);

  SELECT c INTO v_lot FROM jsonb_array_elements(v_card->'lots') c WHERE c->>'id' = v_usd_sync::text;
  v_fail := v_fail + pg_temp.ls_chk('b.USD consumed sync lot: source enzona_sync, rate_editable true, editable false',
    v_lot->>'source' = 'enzona_sync' AND (v_lot->>'rate_editable')::boolean IS TRUE
    AND (v_lot->>'editable')::boolean IS FALSE AND (v_lot->>'remaining_usd')::numeric = 300, v_lot::text);

  IF v_fail > 0 THEN
    RAISE EXCEPTION '475_enzona_lot_source: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
