\set ON_ERROR_STOP on
-- 450_enzona_payouts.sql -- self-reverting assertion for 450_enzona_payouts.sql
--
-- odd/tasks/enzona-payouts.md (T1). Fixture account with owner / admin / agent, CUP cards A (priority 1, limit 1000, 800 already used
-- today), B (priority 2, big limit) and C (priority 0, NOT linked to EnZona), USD cards CLASICA X / TROPICAL Y linked and a CLASICA Z
-- (priority 0) not linked. All EnZona uuids are fake. Nothing here calls EnZona.
--   case a   crm_enzona_vincular_tarjeta: bad kind / uuid / account / half pair / duplicate refused, unlink and relink, non-admin refused
--   case b   preparar guards: non-admin 42501, wrong status, third-party mark, beneficiary not vigente, unsupported service, bad card,
--            bad amount, BIN mismatch per service (clasica, tropical, cuban_card x 4 prefixes), currency mismatch, no linked source card
--   case c   source card choice: CUP skips an unlinked card and a card whose daily room is too small and takes the next priority;
--            USD takes the card of the service; deterministic ref; full card only with 'enviar'; audit row
--   case d   idempotency: pending / uncertain -> bloqueado without change, sent -> ya_enviado, failed -> same row and same ref (attempts + 1)
--   case e   registrar_resultado transitions, registrar_captura only on sent, non-admin refused
--   case f   RLS: an agent sees no attempt rows, an admin sees them, nobody writes the table directly; grants; table constraints
--
-- Run it as: BEGIN; \i 450_enzona_payouts.sql (migration); \i this file; ROLLBACK;  (STAGING only). Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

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

-- Calls an RPC as p_uid and returns its jsonb (NULL when it raised).
CREATE FUNCTION pg_temp.en_call(p_sql text, p_uid uuid) RETURNS jsonb LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.en_claims(p_uid);
  BEGIN
    EXECUTE p_sql INTO v;
  EXCEPTION WHEN OTHERS THEN
    v := NULL;
  END;
  PERFORM pg_temp.en_claims(NULL);
  RETURN v;
END $f$;

-- Rows of enzona_transfer_attempts visible to p_uid under the real authenticated role (RLS applies).
CREATE FUNCTION pg_temp.en_visible(p_uid uuid) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE n bigint;
BEGIN
  PERFORM pg_temp.en_claims(p_uid);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO n FROM public.enzona_transfer_attempts;
  RESET ROLE;
  PERFORM pg_temp.en_claims(NULL);
  RETURN n;
END $f$;

CREATE FUNCTION pg_temp.en_op(p_acct uuid, p_conv uuid, p_status text DEFAULT 'ready_to_transfer') RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount)
  VALUES (gen_random_uuid(), p_acct, p_conv, p_status, 'remesa', 'GYD', 26000) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.en_ben(p_op uuid, p_type text, p_card text, p_amount numeric, p_cur text DEFAULT NULL, p_status text DEFAULT 'vigente', p_pos integer DEFAULT 1) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, card_number, phone, amount, currency, position, block_index, status, source)
  VALUES (p_op, p_type, 'PRUEBA EN', p_card, '53000000', p_amount, p_cur, p_pos, p_pos, p_status, 'manual') RETURNING id INTO v;
  RETURN v;
END $f$;

DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_admin uuid := gen_random_uuid(); v_agent uuid := gen_random_uuid();
  v_hash  CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  v_acc uuid; v_contact uuid; v_conv uuid;
  v_ca cup_cards; v_cb cup_cards; v_cc cup_cards; v_x usd_cards; v_y usd_cards; v_z usd_cards; v_lot cup_lots;
  v_op uuid; v_opx uuid; v_ops uuid; v_opt uuid;
  v_b1 uuid; v_b2 uuid; v_b3 uuid; v_b4 uuid; v_bad uuid;
  v_j jsonb; v_j2 jsonb; v_res text; v_att enzona_transfer_attempts; v_n bigint; v_card text;
  v_ua CONSTANT text := 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa'; v_ub CONSTANT text := 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  v_ux CONSTANT text := 'cccccccccccccccccccccccccccccccc'; v_uy CONSTANT text := 'dddddddddddddddddddddddddddddddd';
  v_fail integer := 0;
BEGIN
  -- ---- fixtures ---------------------------------------------------------------------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  SELECT u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'en-' || u || '@test.invalid', v_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false
    FROM unnest(ARRAY[v_owner, v_admin, v_agent]) AS u;
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'enzona test account', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'en owner', 'en-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'en admin', 'en-' || v_admin || '@test.invalid', v_acc, 'admin'),
    (gen_random_uuid(), v_agent, 'en agent', 'en-' || v_agent || '@test.invalid', v_acc, 'agent');
  INSERT INTO contacts (id, user_id, phone, account_id, name) VALUES (gen_random_uuid(), v_owner, '15550004500', v_acc, 'Cliente EN') RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id) VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;

  PERFORM pg_temp.en_claims(v_admin);
  v_cc := crm_guardar_tarjeta_cup(v_acc, NULL, 'Tarjeta C', '3333', 0, 1000000, NULL);      -- priority 0, never linked
  v_ca := crm_guardar_tarjeta_cup(v_acc, NULL, 'Tarjeta A', '1111', 1, 1000, NULL);         -- limit 1000
  v_cb := crm_guardar_tarjeta_cup(v_acc, NULL, 'Tarjeta B', '2222', 2, 1000000, NULL);
  v_lot := crm_cargar_lote_cup(v_acc, v_ca.id, 5000, 960, 'lote EN', NULL);
  v_z := crm_guardar_tarjeta_usd(v_acc, NULL, 'CLASICA', 'Clasica Z', '9999', 0, NULL, NULL); -- priority 0, never linked
  v_x := crm_guardar_tarjeta_usd(v_acc, NULL, 'CLASICA', 'Clasica X', '7777', 1, NULL, NULL);
  v_y := crm_guardar_tarjeta_usd(v_acc, NULL, 'TROPICAL', 'Tropical Y', '8888', 1, NULL, NULL);
  PERFORM pg_temp.en_claims(NULL);
  -- 800 of card A's 1000 daily limit were already used today (inserted as owner of the schema, like the feed would).
  INSERT INTO cup_lot_consumptions (account_id, lot_id, card_id, amount_cup, consumed_at, cuba_day)
  VALUES (v_acc, v_lot.id, v_ca.id, 800, now(), cup_cuba_day(now()));

  -- ---- case a: link / unlink --------------------------------------------------------------------------------------------------------
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_ca.id, 'eliaba', v_ua), v_agent);
  v_fail := v_fail + pg_temp.en_chk('a.non-admin cannot link', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'mlc', v_ca.id, 'eliaba', v_ua), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.bad kind refused', v_res LIKE '22023|tipo_invalido%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_ca.id, 'eliaba', 'not-a-uuid'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.bad uuid format refused', v_res LIKE '22023|enzona_uuid_invalido%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_ca.id, 'Bad Account!', v_ua), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.bad account name refused', v_res LIKE '22023|enzona_cuenta_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, NULL)', 'cup', v_ca.id, 'eliaba'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.half pair refused', v_res LIKE '22023|enzona_datos_incompletos%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', gen_random_uuid(), 'eliaba', v_ua), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.unknown card P0002', v_res LIKE 'P0002|%', v_res);

  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_ca.id, 'eliaba', upper(v_ua)), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.cup A linked (uuid lowercased)', v_res = 'OK'
    AND (SELECT enzona_card_uuid FROM cup_cards WHERE id = v_ca.id) = v_ua AND (SELECT enzona_account FROM cup_cards WHERE id = v_ca.id) = 'eliaba', v_res);
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_cb.id, 'osmany', v_ub), v_admin);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'cup', v_cc.id, 'osmany', v_ub), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.same EnZona uuid on a second card refused', v_res LIKE '22023|enzona_tarjeta_ya_vinculada%', v_res);
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'usd', v_x.id, 'eliaba', v_ux), v_admin);
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'usd', v_y.id, 'osmany', v_uy), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.link writes audit rows',
    (SELECT count(*) FROM remittance_admin_audit WHERE account_id = v_acc AND action = 'human_enzona_card_link') = 4);
  -- unlink the Tropical card and relink it
  v_res := pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, NULL, NULL)', 'usd', v_y.id), v_admin);
  v_fail := v_fail + pg_temp.en_chk('a.unlink with null/null', v_res = 'OK' AND (SELECT enzona_card_uuid FROM usd_cards WHERE id = v_y.id) IS NULL, v_res);

  -- ---- case b: preparar guards --------------------------------------------------------------------------------------------------------
  v_op := pg_temp.en_op(v_acc, v_conv);
  v_b1 := pg_temp.en_ben(v_op, 'cuban_card', '6060 0000 0000 0001', 500, 'CUP', 'vigente', 1);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b1), v_agent);
  v_fail := v_fail + pg_temp.en_chk('b.non-admin refused 42501', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', gen_random_uuid(), v_b1), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.unknown operation P0002', v_res LIKE 'P0002|%', v_res);

  v_opx := pg_temp.en_op(v_acc, v_conv, 'awaiting_deposit');
  v_bad := pg_temp.en_ben(v_opx, 'cuban_card', '6060000000000001', 500, 'CUP');
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_opx, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.wrong status', v_res LIKE '22023|estado_no_listo%', v_res);

  v_opt := pg_temp.en_op(v_acc, v_conv);
  v_bad := pg_temp.en_ben(v_opt, 'cuban_card', '6060000000000001', 500, 'CUP');
  UPDATE remittance_operations SET pagado_por_tercero = true WHERE id = v_opt;
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_opt, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.third-party mark', v_res LIKE '22023|pagado_por_tercero%', v_res);

  v_ops := pg_temp.en_op(v_acc, v_conv);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '6060000000000001', 500, 'CUP', 'reemplazado', 1);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.beneficiary not vigente', v_res LIKE 'P0002|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.beneficiary of another operation', v_res LIKE 'P0002|%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'zelle', '6060000000000001', 500, 'USD', 'vigente', 2);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.unsupported service (zelle)', v_res LIKE '22023|servicio_no_soportado%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '6060 0000', 500, 'CUP', 'vigente', 3);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.card without 16 digits', v_res LIKE '22023|tarjeta_invalida%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '6060000000000001', 0, 'CUP', 'vigente', 4);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.amount zero', v_res LIKE '22023|monto_invalido%', v_res);

  v_bad := pg_temp.en_ben(v_ops, 'clasica', '9240000000000001', 10, 'USD', 'vigente', 5);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.clasica with a Tropical BIN', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'clasica', '6060000000000001', 10, 'USD', 'vigente', 6);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.clasica with a non-9760 BIN', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'tropical', '9760000000000001', 10, 'USD', 'vigente', 7);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.tropical with a Clasica BIN', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '9760000000000001', 10, 'CUP', 'vigente', 8);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.cuban_card with 9760', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '9240000000000001', 10, 'CUP', 'vigente', 9);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.cuban_card with 9240', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '9225000000000001', 10, 'CUP', 'vigente', 10);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.cuban_card with MLC 9225', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '9235000000000001', 10, 'CUP', 'vigente', 11);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.cuban_card with MLC 9235', v_res LIKE '22023|tarjeta_no_coincide_servicio%', v_res);

  v_bad := pg_temp.en_ben(v_ops, 'cuban_card', '6060000000000001', 10, 'USD', 'vigente', 12);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.currency mismatch (cuban_card in USD)', v_res LIKE '22023|moneda_no_coincide%', v_res);
  v_bad := pg_temp.en_ben(v_ops, 'clasica', '9760000000000001', 10, 'CUP', 'vigente', 13);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.currency mismatch (clasica in CUP)', v_res LIKE '22023|moneda_no_coincide%', v_res);

  -- Tropical has no linked card right now (unlinked above): no source card.
  v_bad := pg_temp.en_ben(v_ops, 'tropical', '9240000000000001', 10, NULL, 'vigente', 14);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_ops, v_bad), v_admin);
  v_fail := v_fail + pg_temp.en_chk('b.no linked source card', v_res LIKE '22023|sin_tarjeta_origen%', v_res);
  v_fail := v_fail + pg_temp.en_chk('b.refusals leave no attempt row', (SELECT count(*) FROM enzona_transfer_attempts WHERE account_id = v_acc) = 0);
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_vincular_tarjeta(%L, %L, %L, %L)', 'usd', v_y.id, 'osmany', v_uy), v_admin);

  -- ---- case c: source card choice -----------------------------------------------------------------------------------------------------
  -- CUP 500: card C is not linked (skipped), card A has 200 room (skipped), card B is chosen.
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b1), v_admin);
  v_fail := v_fail + pg_temp.en_chk('c.CUP skips unlinked and exhausted cards, takes the next priority',
    v_j->>'decision' = 'enviar' AND v_j->>'source_card_kind' = 'cup' AND (v_j->>'source_card_id')::uuid = v_cb.id
    AND v_j->>'enzona_account' = 'osmany' AND v_j->>'enzona_card_uuid' = v_ub, v_j::text);
  v_fail := v_fail + pg_temp.en_chk('c.deterministic ref and payload',
    v_j->>'ref' = 'wc' || substr(md5(v_op::text || ':' || v_b1::text), 1, 22)
    AND v_j->>'service' = 'cuban_card' AND v_j->>'currency' = 'CUP' AND (v_j->>'amount')::numeric = 500
    AND v_j->>'destination_card' = '6060000000000001' AND v_j->>'destination_last4' = '0001' AND v_j->>'phone' = '53000000', v_j::text);
  v_fail := v_fail + pg_temp.en_chk('c.audit row for the prepare',
    (SELECT count(*) FROM remittance_admin_audit WHERE account_id = v_acc AND action = 'human_enzona_prepare' AND row_id = (v_j->>'attempt_id')::uuid) = 1);
  -- CUP 150 fits card A (room 200) and A comes first by priority.
  v_b2 := pg_temp.en_ben(v_op, 'cuban_card', '6060000000000002', 150, 'CUP', 'vigente', 2);
  v_j2 := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b2), v_admin);
  v_fail := v_fail + pg_temp.en_chk('c.CUP takes card A while it still has room', (v_j2->>'source_card_id')::uuid = v_ca.id, v_j2::text);
  -- USD by service
  v_b3 := pg_temp.en_ben(v_op, 'clasica', '9760000000000003', 25.5, 'USD', 'vigente', 3);
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b3), v_admin);
  v_fail := v_fail + pg_temp.en_chk('c.Clasica takes the linked CLASICA card (not the unlinked priority-0 one)',
    v_j->>'decision' = 'enviar' AND v_j->>'source_card_kind' = 'usd' AND (v_j->>'source_card_id')::uuid = v_x.id AND v_j->>'currency' = 'USD'
    AND (v_j->>'amount')::numeric = 25.5, v_j::text);
  v_b4 := pg_temp.en_ben(v_op, 'tropical', '9240000000000004', 40, NULL, 'vigente', 4);
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b4), v_admin);
  v_fail := v_fail + pg_temp.en_chk('c.Tropical takes the TROPICAL card', (v_j->>'source_card_id')::uuid = v_y.id AND v_j->>'source_card_kind' = 'usd', v_j::text);

  -- ---- case d: idempotency ---------------------------------------------------------------------------------------------------------------
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b1), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.second prepare on pending returns bloqueado, no change, no full card',
    v_j->>'decision' = 'bloqueado' AND v_j->>'state' = 'pending' AND (v_j->>'attempts')::int = 1 AND NOT (v_j ? 'destination_card'), v_j::text);
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L, %L, %L)', (SELECT id FROM enzona_transfer_attempts WHERE beneficiary_id = v_b1), 'uncertain', 'timeout', 'no answer'), v_admin);
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b1), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.prepare on uncertain returns bloqueado, unchanged',
    v_j->>'decision' = 'bloqueado' AND v_j->>'state' = 'uncertain' AND (v_j->>'attempts')::int = 1, v_j::text);
  v_fail := v_fail + pg_temp.en_chk('d.still one row per beneficiary', (SELECT count(*) FROM enzona_transfer_attempts WHERE operation_id = v_op AND beneficiary_id = v_b1) = 1);
  -- uncertain -> sent (verified by history), then a new prepare says ya_enviado
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', (SELECT id FROM enzona_transfer_attempts WHERE beneficiary_id = v_b1), 'sent'), v_admin);
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b1), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.prepare on sent returns ya_enviado, unchanged',
    v_j->>'decision' = 'ya_enviado' AND v_j->>'state' = 'sent' AND (v_j->>'attempts')::int = 1, v_j::text);
  -- failed -> same row, same ref
  SELECT * INTO v_att FROM enzona_transfer_attempts WHERE beneficiary_id = v_b2;
  PERFORM pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L, %L, %L)', v_att.id, 'failed', 'saldo_insuficiente', 'EnZona said no'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.failed recorded with its error', (SELECT state || '/' || error_code FROM enzona_transfer_attempts WHERE id = v_att.id) = 'failed/saldo_insuficiente');
  UPDATE cup_lot_consumptions SET amount_cup = 990 WHERE card_id = v_ca.id;   -- card A has no room any more: the retry re-selects the card
  v_j := pg_temp.en_call(format('SELECT crm_enzona_preparar_intento(%L, %L)', v_op, v_b2), v_admin);
  v_fail := v_fail + pg_temp.en_chk('d.retry after failed reuses the SAME row and ref, attempts + 1, error cleared, card re-selected',
    v_j->>'decision' = 'enviar' AND (v_j->>'attempt_id')::uuid = v_att.id AND v_j->>'ref' = v_att.ref AND (v_j->>'attempts')::int = 2
    AND v_j->>'state' = 'pending' AND v_j->>'error_code' IS NULL AND (v_j->>'source_card_id')::uuid = v_cb.id
    AND (SELECT count(*) FROM enzona_transfer_attempts WHERE operation_id = v_op AND beneficiary_id = v_b2) = 1, v_j::text);

  -- ---- case e: registrar_resultado / captura -----------------------------------------------------------------------------------------------
  SELECT * INTO v_att FROM enzona_transfer_attempts WHERE beneficiary_id = v_b3;   -- pending
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'sent'), v_agent);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: non-admin refused', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', gen_random_uuid(), 'sent'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: unknown attempt P0002', v_res LIKE 'P0002|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'pending'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: pending -> pending invalid', v_res LIKE '22023|transicion_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'bogus'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: unknown state invalid', v_res LIKE '22023|transicion_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L)', v_att.id, 'ok'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.captura only on sent (pending refused)', v_res LIKE '22023|intento_no_enviado%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'uncertain'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: pending -> uncertain', v_res = 'OK', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'failed'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: uncertain -> failed invalid', v_res LIKE '22023|transicion_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L)', v_att.id, 'ok'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.captura only on sent (uncertain refused)', v_res LIKE '22023|intento_no_enviado%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'sent'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: uncertain -> sent', v_res = 'OK', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'failed'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: sent -> failed invalid', v_res LIKE '22023|transicion_invalida%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_resultado(%L, %L)', v_att.id, 'sent'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.resultado: sent -> sent invalid', v_res LIKE '22023|transicion_invalida%', v_res);
  v_fail := v_fail + pg_temp.en_chk('e.resultado audit rows', (SELECT count(*) FROM remittance_admin_audit WHERE row_id = v_att.id AND action = 'human_enzona_result') = 2);

  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L, %L)', v_att.id, 'ok', 'caps/x.png'), v_agent);
  v_fail := v_fail + pg_temp.en_chk('e.captura: non-admin refused', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L)', v_att.id, 'none'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.captura: bad state refused', v_res LIKE '22023|estado_captura_invalido%', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L)', v_att.id, 'pending'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.captura: pending on a sent attempt', v_res = 'OK', v_res);
  v_res := pg_temp.en_try(format('SELECT crm_enzona_registrar_captura(%L, %L, %L)', v_att.id, 'ok', 'caps/x.png'), v_admin);
  v_fail := v_fail + pg_temp.en_chk('e.captura: ok with its path',
    v_res = 'OK' AND (SELECT capture_state || '|' || capture_path FROM enzona_transfer_attempts WHERE id = v_att.id) = 'ok|caps/x.png', v_res);
  v_fail := v_fail + pg_temp.en_chk('e.captura audit rows', (SELECT count(*) FROM remittance_admin_audit WHERE row_id = v_att.id AND action = 'human_enzona_capture') = 2);

  -- ---- case f: RLS, grants, constraints -----------------------------------------------------------------------------------------------------
  v_n := pg_temp.en_visible(v_agent);
  v_fail := v_fail + pg_temp.en_chk('f.RLS: a non-admin member sees no attempt rows', v_n = 0, v_n::text);
  v_n := pg_temp.en_visible(v_admin);
  v_fail := v_fail + pg_temp.en_chk('f.RLS: an admin sees the attempts of the account', v_n = 4, v_n::text);
  v_res := pg_temp.en_try('SET LOCAL ROLE authenticated; UPDATE enzona_transfer_attempts SET state = ''sent''', v_admin);
  RESET ROLE;
  v_fail := v_fail + pg_temp.en_chk('f.nobody writes the table directly', v_res LIKE '42501|%', v_res);
  v_fail := v_fail + pg_temp.en_chk('f.grants: authenticated executes, anon does not, helper closed',
    has_function_privilege('authenticated', 'public.crm_enzona_preparar_intento(uuid, uuid)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.crm_enzona_registrar_resultado(uuid, text, text, text)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.crm_enzona_registrar_captura(uuid, text, text)', 'EXECUTE')
    AND has_function_privilege('authenticated', 'public.crm_enzona_vincular_tarjeta(text, uuid, text, text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_preparar_intento(uuid, uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_registrar_resultado(uuid, text, text, text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_registrar_captura(uuid, text, text)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_vincular_tarjeta(text, uuid, text, text)', 'EXECUTE')
    AND NOT has_function_privilege('authenticated', 'public.enzona_intento_json(enzona_transfer_attempts, text, text, text)', 'EXECUTE'));
  v_res := pg_temp.en_try(format('UPDATE cup_cards SET enzona_account = NULL WHERE id = %L', v_ca.id), NULL);
  v_fail := v_fail + pg_temp.en_chk('f.pair constraint: account without uuid refused', v_res LIKE '23514|%', v_res);
  v_res := pg_temp.en_try(format('INSERT INTO enzona_transfer_attempts (account_id, operation_id, beneficiary_id, ref, source_card_id, enzona_account, enzona_card_uuid, destination_last4, amount) VALUES (%L, %L, %L, ''bad ref'', %L, ''x1'', %L, ''0001'', 1)', v_acc, v_op, v_b3, v_ca.id, v_ua), NULL);
  v_fail := v_fail + pg_temp.en_chk('f.ref format constraint', v_res LIKE '23514|%', v_res);

  IF v_fail > 0 THEN
    RAISE EXCEPTION '450_enzona_payouts: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
