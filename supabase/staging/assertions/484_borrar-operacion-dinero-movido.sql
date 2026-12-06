\set ON_ERROR_STOP on
-- 484_borrar-operacion-dinero-movido.sql -- self-reverting assertion for 484_borrar-operacion-dinero-movido.sql
--
-- odd/tasks/borrar-operacion-dinero-movido.md (T3). Fixture account with owner / admin / agent and four operations:
--   ready_to_transfer with a consumed MMG deposit, collecting_information, completed, cancelled.
--   case a   an admin deletes the verified operation: status cancelled, audit keeps ready_to_transfer, the deposit
--            stays consumed and linked (money records are never released)
--   case b   the owner deletes an open operation without money
--   case c   an agent is refused (42501)
--   case d   completed and cancelled are refused (22023)
--   case e   an unknown operation is refused (P0002); a reason over 500 characters is refused (22023)
--   case f   grants: authenticated executes, anon does not
--
-- Run it as: BEGIN; \i 484 (migration); \i this file; ROLLBACK;  (STAGING only).
-- Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

CREATE FUNCTION pg_temp.br_claims(p_uid uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_uid IS NULL THEN '' ELSE json_build_object('sub', p_uid, 'role', 'authenticated')::text END, true);
END $f$;

CREATE FUNCTION pg_temp.br_chk(p_label text, p_ok boolean, p_detail text DEFAULT '') RETURNS integer LANGUAGE plpgsql AS $f$
BEGIN
  IF p_ok IS TRUE THEN RAISE NOTICE 'PASS [%]', p_label; RETURN 0; END IF;
  RAISE WARNING 'FAIL [%] %', p_label, p_detail; RETURN 1;
END $f$;

-- Calls the RPC as p_uid; returns 'OK|<json>' or '<sqlstate>|<message>'.
CREATE FUNCTION pg_temp.br_call(p_op uuid, p_motivo text, p_uid uuid) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v jsonb;
BEGIN
  PERFORM pg_temp.br_claims(p_uid);
  BEGIN
    SELECT crm_eliminar_operacion(p_op, p_motivo) INTO v;
    PERFORM pg_temp.br_claims(NULL);
    RETURN 'OK|' || v::text;
  EXCEPTION WHEN OTHERS THEN
    PERFORM pg_temp.br_claims(NULL);
    RETURN SQLSTATE || '|' || SQLERRM;
  END;
END $f$;

DO $f$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_admin uuid := gen_random_uuid();
  v_agent uuid := gen_random_uuid();
  v_hash  CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  v_acc uuid; v_contact uuid; v_conv uuid;
  v_ready uuid; v_plain uuid; v_done uuid; v_cancelled uuid;
  v_res text; v_fail integer := 0;
BEGIN
  -- ---- fixtures ----------------------------------------------------------------------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  SELECT u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'br-' || u || '@test.invalid', v_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false
    FROM unnest(ARRAY[v_owner, v_admin, v_agent]) AS u;
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'borrar test account', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'br owner', 'br-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'br admin', 'br-' || v_admin || '@test.invalid', v_acc, 'admin'),
    (gen_random_uuid(), v_agent, 'br agent', 'br-' || v_agent || '@test.invalid', v_acc, 'agent');
  INSERT INTO contacts (id, user_id, phone, account_id, name) VALUES (gen_random_uuid(), v_owner, '15550004840', v_acc, 'Cliente BR') RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id) VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;

  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount)
  VALUES (gen_random_uuid(), v_acc, v_conv, 'ready_to_transfer', 'remesa', 'GYD', 10000) RETURNING id INTO v_ready;
  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount)
  VALUES (gen_random_uuid(), v_acc, v_conv, 'collecting_information', 'remesa', 'GYD', 20000) RETURNING id INTO v_plain;
  -- The completion guard only lets a human actor insert a completed operation; from automation it coerces to incident.
  PERFORM pg_temp.br_claims(v_owner);
  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount, completed_at)
  VALUES (gen_random_uuid(), v_acc, v_conv, 'completed', 'remesa', 'GYD', 30000, now()) RETURNING id INTO v_done;
  PERFORM pg_temp.br_claims(NULL);
  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount)
  VALUES (gen_random_uuid(), v_acc, v_conv, 'cancelled', 'remesa', 'GYD', 40000) RETURNING id INTO v_cancelled;

  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, consumido_en, operation_id)
  VALUES ('484TEST0001', 10000, 'GYD', '484 test deposit', now(), now(), v_ready);

  -- ---- case a: the verified operation is deleted and keeps its money records ---------------------------------------------------
  v_res := pg_temp.br_call(v_ready, NULL, v_admin);
  v_fail := v_fail + pg_temp.br_chk('a.admin deletes a verified operation', v_res LIKE 'OK|%', v_res);
  v_fail := v_fail + pg_temp.br_chk('a.status is cancelled', (SELECT status FROM remittance_operations WHERE id = v_ready) = 'cancelled');
  v_fail := v_fail + pg_temp.br_chk('a.audit keeps the previous status',
    EXISTS (SELECT 1 FROM remittance_admin_audit WHERE row_id = v_ready AND action = 'human_operation_deleted'
              AND before->>'status' = 'ready_to_transfer' AND after->>'status' = 'cancelled'));
  v_fail := v_fail + pg_temp.br_chk('a.the deposit stays consumed and linked',
    EXISTS (SELECT 1 FROM depositos_mmg WHERE trans_id = '484TEST0001' AND operation_id = v_ready
              AND consumido_en IS NOT NULL AND anulado_en IS NULL));

  -- ---- case b: an open operation without money ---------------------------------------------------------------------------------
  v_res := pg_temp.br_call(v_plain, 'mistake', v_owner);
  v_fail := v_fail + pg_temp.br_chk('b.owner deletes an open operation', v_res LIKE 'OK|%', v_res);
  v_fail := v_fail + pg_temp.br_chk('b.status is cancelled', (SELECT status FROM remittance_operations WHERE id = v_plain) = 'cancelled');

  -- ---- case c: role gate -------------------------------------------------------------------------------------------------------
  v_res := pg_temp.br_call(v_plain, NULL, v_agent);
  v_fail := v_fail + pg_temp.br_chk('c.an agent is refused', v_res LIKE '42501|%', v_res);

  -- ---- case d: closed operations -----------------------------------------------------------------------------------------------
  v_res := pg_temp.br_call(v_done, NULL, v_owner);
  v_fail := v_fail + pg_temp.br_chk('d.completed is refused', v_res LIKE '22023|%an operation that is completed cannot be deleted%', v_res);
  v_res := pg_temp.br_call(v_cancelled, NULL, v_owner);
  v_fail := v_fail + pg_temp.br_chk('d.cancelled is refused', v_res LIKE '22023|%an operation that is cancelled cannot be deleted%', v_res);

  -- ---- case e: unknown operation and reason limit -------------------------------------------------------------------------------
  v_res := pg_temp.br_call(gen_random_uuid(), NULL, v_owner);
  v_fail := v_fail + pg_temp.br_chk('e.unknown operation is refused', v_res LIKE 'P0002|%', v_res);
  v_res := pg_temp.br_call(v_done, repeat('x', 501), v_owner);
  v_fail := v_fail + pg_temp.br_chk('e.reason over 500 characters is refused', v_res LIKE '22023|%', v_res);

  -- ---- case f: grants ----------------------------------------------------------------------------------------------------------
  v_fail := v_fail + pg_temp.br_chk('f.authenticated executes', has_function_privilege('authenticated', 'public.crm_eliminar_operacion(uuid, text)', 'EXECUTE'));
  v_fail := v_fail + pg_temp.br_chk('f.anon does not execute', NOT has_function_privilege('anon', 'public.crm_eliminar_operacion(uuid, text)', 'EXECUTE'));

  IF v_fail > 0 THEN
    RAISE EXCEPTION '484_borrar-operacion-dinero-movido: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $f$;
