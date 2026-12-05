\set ON_ERROR_STOP on
-- 474_enzona_saldo_sync.sql -- self-reverting assertion for 474_enzona_saldo_sync.sql
--
-- odd/tasks/enzona-saldo.md (T1). Fixture account with owner / admin / agent, CUP cards A (linked to EnZona + two manual lots),
-- B (linked, no lots) and C (not linked), USD cards X (linked + one manual lot) and Y (linked, no lots). Every fake EnZona
-- uuid is 32 hex. Nothing here calls EnZona.
--   case a  equal: no movement, no log row
--   case b  CUP lower: FIFO ajuste rows sum the difference, remaining matches, one 'lowered' log
--   case c  CUP higher with a prior lot: one enzona_sync lot with the previous rate and the review note, one 'lot_created' log
--   case d  rate edit: a manual lot is refused, a non-admin is refused, an unknown lot P0002, a bad rate refused; a sync lot
--           CAN be rate-edited after being consumed (amount and remaining untouched)
--   case e  CUP higher with no prior lot: error / sin_tasa_previa, no lot, balance untouched
--   case f  card without EnZona data: error / tarjeta_sin_enzona, logged, no raise
--   case g  argument guards (tipo_invalido, fuente_invalida, saldo_invalido, unknown card)
--   case h  USD equivalents: equal, lower, higher with a prior lot, no prior lot; manual vs sync rate edits
--   case i  table RLS (agent sees nothing, admin sees all), no direct writes, grants (system RPC service_role only)
--
-- Run it as: BEGIN; \i 474_enzona_saldo_sync.sql (migration); \i this file; ROLLBACK;  (STAGING only).
-- Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

CREATE FUNCTION pg_temp.en_claims(p_uid uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_uid IS NULL THEN '' ELSE json_build_object('sub', p_uid, 'role', 'authenticated')::text END, true);
END $f$;

CREATE FUNCTION pg_temp.en_chk(p_label text, p_ok boolean, p_detail text DEFAULT '') RETURNS integer LANGUAGE plpgsql AS $f$
BEGIN
  IF p_ok IS TRUE THEN RAISE NOTICE 'PASS [%]', p_label; RETURN 0; END IF;
  RAISE WARNING 'FAIL [%] %', p_label, p_detail; RETURN 1;
END $f$;

-- Runs a statement as p_uid; returns 'OK' or '<sqlstate>|<message>'.
CREATE FUNCTION pg_temp.en_try(p_sql text, p_uid uuid) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.en_claims(p_uid);
  BEGIN
    EXECUTE p_sql;
    PERFORM pg_temp.en_claims(NULL);
    RETURN 'OK';
  EXCEPTION WHEN OTHERS THEN
    PERFORM pg_temp.en_claims(NULL);
    RETURN SQLSTATE || '|' || SQLERRM;
  END;
END $f$;

-- Rows of enzona_balance_sync visible to p_uid under the real authenticated role (RLS applies).
CREATE FUNCTION pg_temp.en_visible(p_uid uuid) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE n bigint;
BEGIN
  PERFORM pg_temp.en_claims(p_uid);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.enzona_balance_sync;
  RESET ROLE;
  PERFORM pg_temp.en_claims(NULL);
  RETURN n;
END $f$;

DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_admin uuid := gen_random_uuid(); v_agent uuid := gen_random_uuid();
  v_hash  CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  v_acc uuid;
  v_ca cup_cards; v_cb cup_cards; v_cc cup_cards;
  v_cx usd_cards; v_cy usd_cards;
  v_l1 uuid; v_l2 uuid; v_u1 uuid;
  v_sync_lot cup_lots; v_sync_usd usd_lots;
  v_j jsonb; v_res text; v_n bigint;
  v_ua CONSTANT text := 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; v_ub CONSTANT text := 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  v_ux CONSTANT text := 'cccccccccccccccccccccccccccccccc'; v_uy CONSTANT text := 'dddddddddddddddddddddddddddddddd';
  v_note CONSTANT text := 'Sincronización EnZona — revisar tasa';
  v_fail integer := 0;
BEGIN
  -- ---- fixtures ---------------------------------------------------------------------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  SELECT u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'es-' || u || '@test.invalid', v_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false
    FROM unnest(ARRAY[v_owner, v_admin, v_agent]) AS u;
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'enzona saldo test account', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'es owner', 'es-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'es admin', 'es-' || v_admin || '@test.invalid', v_acc, 'admin'),
    (gen_random_uuid(), v_agent, 'es agent', 'es-' || v_agent || '@test.invalid', v_acc, 'agent');

  INSERT INTO cup_cards (account_id, name, last4, priority, daily_limit_cup, active, enzona_account, enzona_card_uuid)
  VALUES (v_acc, 'CUP A', '1111', 1, 1000000, true, 'eliaba', v_ua) RETURNING * INTO v_ca;
  INSERT INTO cup_cards (account_id, name, last4, priority, daily_limit_cup, active, enzona_account, enzona_card_uuid)
  VALUES (v_acc, 'CUP B', '2222', 2, 1000000, true, 'osmany', v_ub) RETURNING * INTO v_cb;
  INSERT INTO cup_cards (account_id, name, last4, priority, daily_limit_cup, active)
  VALUES (v_acc, 'CUP C', '3333', 3, 1000000, true) RETURNING * INTO v_cc;
  INSERT INTO cup_lots (account_id, card_id, amount_cup, remaining_cup, rate_cup_per_usdt, loaded_at, note)
  VALUES (v_acc, v_ca.id, 1000, 1000, 950, now() - interval '3 hours', 'lote manual 1') RETURNING id INTO v_l1;
  INSERT INTO cup_lots (account_id, card_id, amount_cup, remaining_cup, rate_cup_per_usdt, loaded_at, note)
  VALUES (v_acc, v_ca.id, 500, 500, 1000, now() - interval '2 hours', 'lote manual 2') RETURNING id INTO v_l2;

  INSERT INTO usd_cards (account_id, service, name, last4, priority, monthly_limit_usd, active, enzona_account, enzona_card_uuid)
  VALUES (v_acc, 'TROPICAL', 'USD X', '7777', 1, 10000, true, 'eliaba', v_ux) RETURNING * INTO v_cx;
  INSERT INTO usd_cards (account_id, service, name, last4, priority, monthly_limit_usd, active, enzona_account, enzona_card_uuid)
  VALUES (v_acc, 'CLASICA', 'USD Y', '8888', 2, 10000, true, 'osmany', v_uy) RETURNING * INTO v_cy;
  INSERT INTO usd_lots (account_id, card_id, amount_usd, remaining_usd, usdt_paid, usd_per_usdt, loaded_at, note)
  VALUES (v_acc, v_cx.id, 1000, 1000, 1000, 1, now() - interval '2 hours', 'lote usd manual') RETURNING id INTO v_u1;

  -- ---- case a: equal ------------------------------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('cup', v_ca.id, 1500, 'manual');
  v_fail := v_fail + pg_temp.en_chk('a.equal action and balances',
    v_j->>'action' = 'equal' AND (v_j->>'crm_before')::numeric = 1500 AND (v_j->>'crm_after')::numeric = 1500, v_j::text);
  v_fail := v_fail + pg_temp.en_chk('a.equal leaves no log row', (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_ca.id) = 0);
  v_fail := v_fail + pg_temp.en_chk('a.equal leaves no movement', (SELECT count(*) FROM cup_lot_consumptions WHERE card_id = v_ca.id) = 0);

  -- ---- case b: CUP lower (FIFO) -----------------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('cup', v_ca.id, 1200, 'manual');
  v_fail := v_fail + pg_temp.en_chk('b.lowered action and balances',
    v_j->>'action' = 'lowered' AND (v_j->>'crm_before')::numeric = 1500 AND (v_j->>'crm_after')::numeric = 1200, v_j::text);
  v_fail := v_fail + pg_temp.en_chk('b.remaining matches the observed balance',
    (SELECT sum(remaining_cup) FROM cup_lots WHERE card_id = v_ca.id) = 1200, (SELECT sum(remaining_cup) FROM cup_lots WHERE card_id = v_ca.id)::text);
  v_fail := v_fail + pg_temp.en_chk('b.ajuste rows sum the difference',
    (SELECT sum(amount_cup) FROM cup_lot_consumptions WHERE card_id = v_ca.id AND kind = 'ajuste') = 300);
  v_fail := v_fail + pg_temp.en_chk('b.ajuste rows carry the sync reason and no actor',
    (SELECT count(*) FROM cup_lot_consumptions WHERE card_id = v_ca.id AND kind = 'ajuste'
       AND reason = 'sincronización EnZona (manual)' AND created_by IS NULL) = 1);
  v_fail := v_fail + pg_temp.en_chk('b.FIFO takes the oldest lot first',
    (SELECT remaining_cup FROM cup_lots WHERE id = v_l1) = 700 AND (SELECT remaining_cup FROM cup_lots WHERE id = v_l2) = 500);
  v_fail := v_fail + pg_temp.en_chk('b.one lowered log row',
    (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_ca.id AND action = 'lowered'
       AND observed_balance = 1200 AND crm_before = 1500 AND crm_after = 1200 AND source = 'manual') = 1);

  -- ---- case c: CUP higher with a prior lot -------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('cup', v_ca.id, 2000, 'manual');
  v_fail := v_fail + pg_temp.en_chk('c.lot_created action and balances',
    v_j->>'action' = 'lot_created' AND (v_j->>'crm_before')::numeric = 1200 AND (v_j->>'crm_after')::numeric = 2000, v_j::text);
  SELECT * INTO v_sync_lot FROM cup_lots WHERE card_id = v_ca.id AND source = 'enzona_sync';
  v_fail := v_fail + pg_temp.en_chk('c.exactly one sync lot',
    (SELECT count(*) FROM cup_lots WHERE card_id = v_ca.id AND source = 'enzona_sync') = 1);
  v_fail := v_fail + pg_temp.en_chk('c.sync lot copies the previous rate, marks the review, keeps the amount',
    v_sync_lot.amount_cup = 800 AND v_sync_lot.remaining_cup = 800 AND v_sync_lot.rate_cup_per_usdt = 1000 AND v_sync_lot.note = v_note,
    row_to_json(v_sync_lot)::text);
  v_fail := v_fail + pg_temp.en_chk('c.remaining matches the observed balance',
    (SELECT sum(remaining_cup) FROM cup_lots WHERE card_id = v_ca.id) = 2000);
  v_fail := v_fail + pg_temp.en_chk('c.one lot_created log row with the rate used',
    (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_ca.id AND action = 'lot_created'
       AND rate_used = 1000 AND observed_balance = 2000 AND crm_before = 1200 AND crm_after = 2000) = 1);

  -- ---- case d: rate edits ------------------------------------------------------------------------------------------------------
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_cup(%L, %L)', v_l1, 900), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.a manual lot cannot be rate-edited', v_res LIKE '22023|lote_no_sincronizado%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_cup(%L, %L)', v_sync_lot.id, 900), v_agent);
  v_fail := v_fail + pg_temp.en_chk('d.non-admin cannot edit a sync lot', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_cup(%L, %L)', gen_random_uuid(), 900), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.unknown lot P0002', v_res LIKE 'P0002|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_cup(%L, %L)', v_sync_lot.id, 0), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.bad rate refused', v_res LIKE '22023|tasa_invalida%', v_res);

  -- Lower to 500: the sync lot is consumed down to 500, then its rate can still be edited.
  v_j := crm_enzona_aplicar_saldo('cup', v_ca.id, 500, 'manual');
  v_fail := v_fail + pg_temp.en_chk('d.second lower consumes all three lots FIFO',
    (SELECT sum(remaining_cup) FROM cup_lots WHERE card_id = v_ca.id) = 500
    AND (SELECT remaining_cup FROM cup_lots WHERE id = v_sync_lot.id) = 500
    AND (SELECT remaining_cup FROM cup_lots WHERE id = v_l1) = 0
    AND (SELECT remaining_cup FROM cup_lots WHERE id = v_l2) = 0, v_j::text);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_cup(%L, %L)', v_sync_lot.id, 1100), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.a consumed sync lot CAN be rate-edited', v_res = 'OK', v_res);
  v_fail := v_fail + pg_temp.en_chk('d.editing the rate never touches amount or remaining',
    (SELECT amount_cup = 800 AND remaining_cup = 500 AND rate_cup_per_usdt = 1100 FROM cup_lots WHERE id = v_sync_lot.id),
    (SELECT amount_cup || '/' || remaining_cup || '/' || rate_cup_per_usdt FROM cup_lots WHERE id = v_sync_lot.id));

  -- ---- case e: CUP higher with no prior lot ------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('cup', v_cb.id, 100, 'cron');
  v_fail := v_fail + pg_temp.en_chk('e.no prior rate is an error',
    v_j->>'action' = 'error' AND v_j->>'error_code' = 'sin_tasa_previa', v_j::text);
  v_fail := v_fail + pg_temp.en_chk('e.no lot is created', (SELECT count(*) FROM cup_lots WHERE card_id = v_cb.id) = 0);
  v_fail := v_fail + pg_temp.en_chk('e.one error log row, balance untouched',
    (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cb.id AND action = 'error'
       AND error_code = 'sin_tasa_previa' AND observed_balance = 100 AND crm_before = 0 AND crm_after = 0 AND source = 'cron') = 1);

  -- ---- case f: card without EnZona data ----------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('cup', v_cc.id, 100, 'manual');
  v_fail := v_fail + pg_temp.en_chk('f.unlinked card is a logged error, not a raise',
    v_j->>'action' = 'error' AND v_j->>'error_code' = 'tarjeta_sin_enzona', v_j::text);
  v_fail := v_fail + pg_temp.en_chk('f.the error row keeps empty EnZona fields',
    (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cc.id AND action = 'error'
       AND error_code = 'tarjeta_sin_enzona' AND enzona_account = '' AND enzona_card_uuid = '') = 1);

  -- ---- case g: argument guards -------------------------------------------------------------------------------------------------
  v_res := pg_temp.en_try(format('SELECT crm_enzona_aplicar_saldo(%L, %L, %L, %L)', 'mlc', v_ca.id, 1, 'manual'), NULL);
  v_fail := v_fail + pg_temp.en_chk('g.bad kind refused', v_res LIKE '22023|tipo_invalido%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_aplicar_saldo(%L, %L, %L, %L)', 'cup', v_ca.id, 1, 'bogus'), NULL);
  v_fail := v_fail + pg_temp.en_chk('g.bad source refused', v_res LIKE '22023|fuente_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_aplicar_saldo(%L, %L, %L, %L)', 'cup', v_ca.id, -1, 'manual'), NULL);
  v_fail := v_fail + pg_temp.en_chk('g.negative balance refused', v_res LIKE '22023|saldo_invalido%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_aplicar_saldo(%L, %L, %L, %L)', 'cup', gen_random_uuid(), 1, 'manual'), NULL);
  v_fail := v_fail + pg_temp.en_chk('g.unknown card P0002', v_res LIKE 'P0002|%', v_res);

  -- ---- case h: USD equivalents -------------------------------------------------------------------------------------------------
  v_j := crm_enzona_aplicar_saldo('usd', v_cx.id, 1000, 'manual');
  v_fail := v_fail + pg_temp.en_chk('h.USD equal leaves no log row',
    v_j->>'action' = 'equal' AND (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cx.id) = 0, v_j::text);
  v_j := crm_enzona_aplicar_saldo('usd', v_cx.id, 700, 'manual');
  v_fail := v_fail + pg_temp.en_chk('h.USD lower adjusts FIFO and logs once',
    v_j->>'action' = 'lowered'
    AND (SELECT sum(remaining_usd) FROM usd_lots WHERE card_id = v_cx.id) = 700
    AND (SELECT sum(amount_usd) FROM usd_lot_consumptions WHERE card_id = v_cx.id AND kind = 'ajuste') = 300
    AND (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cx.id AND action = 'lowered' AND observed_balance = 700) = 1, v_j::text);
  v_j := crm_enzona_aplicar_saldo('usd', v_cx.id, 1500, 'manual');
  SELECT * INTO v_sync_usd FROM usd_lots WHERE card_id = v_cx.id AND source = 'enzona_sync';
  v_fail := v_fail + pg_temp.en_chk('h.USD higher creates one sync lot with the copied rate',
    v_j->>'action' = 'lot_created'
    AND (SELECT count(*) FROM usd_lots WHERE card_id = v_cx.id AND source = 'enzona_sync') = 1
    AND v_sync_usd.amount_usd = 800 AND v_sync_usd.remaining_usd = 800
    AND v_sync_usd.usdt_paid = 800 AND v_sync_usd.usd_per_usdt = 1 AND v_sync_usd.note = v_note, row_to_json(v_sync_usd)::text);
  v_fail := v_fail + pg_temp.en_chk('h.USD remaining matches and one lot_created log',
    (SELECT sum(remaining_usd) FROM usd_lots WHERE card_id = v_cx.id) = 1500
    AND (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cx.id AND action = 'lot_created' AND rate_used = 1) = 1);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_usd(%L, %L)', v_u1, 500), v_admin);
  v_fail := v_fail + pg_temp.en_chk('h.USD manual lot cannot be rate-edited', v_res LIKE '22023|lote_no_sincronizado%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_editar_tasa_lote_usd(%L, %L)', v_sync_usd.id, 640), v_admin);
  v_fail := v_fail + pg_temp.en_chk('h.USD sync lot rate edit recomputes the rate only',
    v_res = 'OK'
    AND (SELECT amount_usd = 800 AND remaining_usd = 800 AND usdt_paid = 640 AND usd_per_usdt = 1.25 FROM usd_lots WHERE id = v_sync_usd.id),
    v_res || ' ' || coalesce((SELECT amount_usd || '/' || remaining_usd || '/' || usdt_paid || '/' || usd_per_usdt FROM usd_lots WHERE id = v_sync_usd.id), 'no row'));
  v_j := crm_enzona_aplicar_saldo('usd', v_cy.id, 50, 'send');
  v_fail := v_fail + pg_temp.en_chk('h.USD higher with no prior lot is an error',
    v_j->>'action' = 'error' AND v_j->>'error_code' = 'sin_tasa_previa'
    AND (SELECT count(*) FROM usd_lots WHERE card_id = v_cy.id) = 0
    AND (SELECT count(*) FROM enzona_balance_sync WHERE card_id = v_cy.id AND action = 'error' AND source = 'send') = 1, v_j::text);

  -- ---- case i: RLS, grants -----------------------------------------------------------------------------------------------------
  v_n := pg_temp.en_visible(v_agent);
  v_fail := v_fail + pg_temp.en_chk('i.RLS: an agent sees no sync log rows', v_n = 0, v_n::text);
  v_n := pg_temp.en_visible(v_admin);
  v_fail := v_fail + pg_temp.en_chk('i.RLS: an admin sees the account log rows',
    v_n = (SELECT count(*) FROM enzona_balance_sync WHERE account_id = v_acc) AND v_n > 0, v_n::text);
  v_res := pg_temp.en_try(format('SET LOCAL ROLE authenticated; INSERT INTO enzona_balance_sync (account_id, card_kind, card_id, enzona_account, enzona_card_uuid, observed_balance, crm_before, crm_after, action) VALUES (%L, ''cup'', %L, ''x'', ''y'', 1, 1, 1, ''error'')', v_acc, v_ca.id), v_admin);
  RESET ROLE;
  v_fail := v_fail + pg_temp.en_chk('i.nobody writes the log table directly', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SET LOCAL ROLE authenticated; SELECT crm_enzona_aplicar_saldo(%L, %L, %L)', 'cup', v_ca.id, 500), NULL);
  RESET ROLE;
  v_fail := v_fail + pg_temp.en_chk('i.authenticated cannot execute the system RPC', v_res LIKE '42501|%', v_res);
  v_fail := v_fail + pg_temp.en_chk('i.grants: system RPC is service_role only',
    has_function_privilege('service_role', 'public.crm_enzona_aplicar_saldo(text, uuid, numeric, text)', 'EXECUTE')
    AND NOT has_function_privilege('authenticated', 'public.crm_enzona_aplicar_saldo(text, uuid, numeric, text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_aplicar_saldo(text, uuid, numeric, text)', 'EXECUTE'));
  v_fail := v_fail + pg_temp.en_chk('i.grants: rate editors are authenticated, not anon',
    has_function_privilege('authenticated', 'public.crm_editar_tasa_lote_cup(uuid, numeric)', 'EXECUTE')
    AND has_function_privilege('service_role', 'public.crm_editar_tasa_lote_cup(uuid, numeric)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_editar_tasa_lote_cup(uuid, numeric)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.crm_editar_tasa_lote_usd(uuid, numeric)', 'EXECUTE')
    AND has_function_privilege('service_role', 'public.crm_editar_tasa_lote_usd(uuid, numeric)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_editar_tasa_lote_usd(uuid, numeric)', 'EXECUTE'));

  IF v_fail > 0 THEN
    RAISE EXCEPTION '474_enzona_saldo_sync: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
