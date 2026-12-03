\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migrations 442a + 442b: a deposit verified from the panel
-- materializes the order draft immediately, through the single writer,
-- with no customer message -- even while the bot is silent.
--
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only (PRUEBA names, cards 9200 0000 0000 000N,
-- phones 599000NN). Depends on 437-441 applied on staging.
--
-- Cases:
--   a  panel verification of a complete part materializes the recipient
--      with NO customer message
--   b  same while the bot is SILENT (human pause active)
--   c  a later bot call on the same draft reports 'unchanged'
--   g  a forced verification from the panel also materializes
--   h  the late MMG re-cross action (automation_late_deposit_verification,
--      inserted as 168/170 do) triggers the same materialization
--   d  a writer exception is logged as a 'fallo' event plus a
--      pedido_borrador_fallo notification and NEVER rolls back the
--      verification; the writer's partial work is undone
--   e  mode 'off' -> zero writes even when the conversation is in the canary
--   f  mode 'sombra' -> zero writes
-- =====================================================================
DO $$
DECLARE
  c_hash CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  c_por_verificar CONSTANT uuid := '3cf01654-cd27-47c1-ac92-62abf5435751';
  v_owner    uuid := gen_random_uuid();
  v_admin    uuid := gen_random_uuid();
  v_agent    uuid := gen_random_uuid();
  v_acc      uuid;
  v_contact  uuid;
  v_conv     uuid;
  v_conv_a   uuid;
  v_op       uuid;
  v_ref      text;
  v_borr     uuid;
  v_parte    uuid;
  v_res      jsonb;
  v_status   text;
  v_n        int;
  v_msgs     int;
  v_modo     text;
BEGIN
  -- ---- people and account ------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password,
                          email_confirmed_at, created_at, updated_at,
                          raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  VALUES
    (v_owner, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'p442-owner-' || v_owner || '@test.invalid', c_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false),
    (v_admin, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'p442-admin-' || v_admin || '@test.invalid', c_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false),
    (v_agent, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'p442-agent-' || v_agent || '@test.invalid', c_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false);

  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'PRUEBA panel 442', v_owner)
  RETURNING id INTO v_acc;

  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'p442 owner', 'p442-owner-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'p442 admin', 'p442-admin-' || v_admin || '@test.invalid', v_acc, 'admin'),
    (gen_random_uuid(), v_agent, 'p442 agent', 'p442-agent-' || v_agent || '@test.invalid', v_acc, 'agent');

  -- Every case starts with the global mode at 'sombra'; a conversation in the
  -- canary is 'activo'. Cases e/f move the global mode afterwards.
  INSERT INTO cerebro_config (clave, valor) VALUES ('pedido_borrador_modo', 'sombra')
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
  INSERT INTO cerebro_config (clave, valor) VALUES ('pedido_borrador_canario', '')
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
  -- Loopback no-op notify config, same posture as the other deposit assertions:
  -- pg_net queues inside this transaction, which never dispatches on rollback.
  INSERT INTO cerebro_config (clave, valor) VALUES ('notify_url', 'http://127.0.0.1:1/p442-noop')
    ON CONFLICT (clave) DO NOTHING;
  INSERT INTO cerebro_config (clave, valor) VALUES ('notify_secret', 'p442-noop')
    ON CONFLICT (clave) DO NOTHING;

  -- 442a is a hard dependency of every case below.
  IF position('pg_advisory_xact_lock' in
              pg_get_functiondef('public.crm_verificar_deposito(uuid,jsonb,boolean)'::regprocedure)) = 0
     OR position('pg_advisory_xact_lock' in
                 pg_get_functiondef('public.crm_forzar_verificacion(uuid,text,boolean)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION 'dependency: 442a (lock-first panel functions) is not applied';
  END IF;

  -- =====================================================================
  -- case a: panel verification materializes, no customer message
  -- =====================================================================
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004421', 'PRUEBA panel A', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;
  v_conv_a := v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+$';
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA panel titular', 'p442');

  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000001', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900001', 'given', 'text');

  SELECT count(*) INTO v_msgs FROM messages WHERE conversation_id = v_conv;
  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  SELECT crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000))) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  IF (v_res ->> 'resultado') IS DISTINCT FROM 'verificado' THEN
    RAISE EXCEPTION 'case a: the panel did not verify the deposit: %', v_res;
  END IF;
  SELECT status INTO v_status FROM remittance_operations WHERE id = v_op;
  IF v_status IS DISTINCT FROM 'ready_to_transfer' THEN
    RAISE EXCEPTION 'case a: operation status is %, expected ready_to_transfer', v_status;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.card_number = '9200000000000001' AND b.phone = '59900001') THEN
    RAISE EXCEPTION 'case a: the recipient was not materialized by the panel verification';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                  WHERE p.id = v_parte AND p.materializada_at IS NOT NULL AND p.huella IS NOT NULL) THEN
    RAISE EXCEPTION 'case a: the draft part was not stamped as materialized';
  END IF;
  SELECT count(*) INTO v_n FROM messages WHERE conversation_id = v_conv;
  IF v_n <> v_msgs THEN
    RAISE EXCEPTION 'case a: the panel path sent % customer message(s)', v_n - v_msgs;
  END IF;

  -- =====================================================================
  -- case b: same while the bot is silent (human pause active)
  -- =====================================================================
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004422', 'PRUEBA panel B', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id, ai_autoreply_disabled)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc, true) RETURNING id INTO v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+$';
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA panel titular', 'p442');

  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000002', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900002', 'given', 'text');

  IF NOT public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'case b: fixture broken, the conversation is not paused';
  END IF;
  SELECT count(*) INTO v_msgs FROM messages WHERE conversation_id = v_conv;
  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  SELECT crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000))) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  IF (v_res ->> 'resultado') IS DISTINCT FROM 'verificado' THEN
    RAISE EXCEPTION 'case b: the panel did not verify the deposit: %', v_res;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.card_number = '9200000000000002' AND b.phone = '59900002') THEN
    RAISE EXCEPTION 'case b: the recipient was not materialized while the bot was silent';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                  WHERE p.id = v_parte AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'case b: the draft part was not stamped as materialized';
  END IF;
  SELECT count(*) INTO v_n FROM messages WHERE conversation_id = v_conv;
  IF v_n <> v_msgs THEN
    RAISE EXCEPTION 'case b: the silent panel path sent % customer message(s)', v_n - v_msgs;
  END IF;

  -- =====================================================================
  -- case c: a later bot call on the same draft reports 'unchanged'
  -- =====================================================================
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv_a;
  SELECT public.cerebro_registrar_envio(v_conv_a, NULL, 'agent:prueba', 'EX-P442-C') INTO v_res;
  IF (v_res ->> 'resultado') IS DISTINCT FROM 'unchanged' THEN
    RAISE EXCEPTION 'case c: the second writer call reported %, expected unchanged: %',
      v_res ->> 'resultado', v_res;
  END IF;
  IF v_n <> (SELECT count(*) FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv_a) THEN
    RAISE EXCEPTION 'case c: the unchanged call wrote recipients';
  END IF;

  -- =====================================================================
  -- case g: forced verification from the panel also materializes
  -- =====================================================================
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004423', 'PRUEBA panel G', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000003', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900003', 'given', 'text');

  SELECT count(*) INTO v_msgs FROM messages WHERE conversation_id = v_conv;
  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_admin, 'role', 'authenticated')::text, true);
  SELECT crm_forzar_verificacion(v_op, NULL, true) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  IF (v_res ->> 'new_status') IS DISTINCT FROM 'ready_to_transfer' THEN
    RAISE EXCEPTION 'case g: the forced verification did not advance the status: %', v_res;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.card_number = '9200000000000003' AND b.phone = '59900003') THEN
    RAISE EXCEPTION 'case g: the recipient was not materialized by the forced verification';
  END IF;
  SELECT count(*) INTO v_n FROM messages WHERE conversation_id = v_conv;
  IF v_n <> v_msgs THEN
    RAISE EXCEPTION 'case g: the forced verification sent % customer message(s)', v_n - v_msgs;
  END IF;

  -- =====================================================================
  -- case h: the late MMG re-cross action (168/170) triggers the hook
  -- =====================================================================
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004424', 'PRUEBA panel H', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+$';
  -- 170 consumed the email before writing the audit row (cerebro_cruzar_pendientes).
  -- 170 consumed the email (operation_id + consumido_en are what the deposit helper
  -- reads) before writing the audit row.
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto, operation_id, consumido_en)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA panel titular', 'p442', v_op, now());
  UPDATE remittance_operations SET status = 'ready_to_transfer' WHERE id = v_op;

  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000004', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900004', 'given', 'text');

  SELECT count(*) INTO v_msgs FROM messages WHERE conversation_id = v_conv;
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
    VALUES (v_acc, 'remittance_operations', v_op, 'status', 'automation_late_deposit_verification', NULL,
            'p442 assertion: late MMG re-cross', jsonb_build_object('status', 'deposit_verification'),
            jsonb_build_object('status', 'ready_to_transfer'));

  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.card_number = '9200000000000004' AND b.phone = '59900004') THEN
    RAISE EXCEPTION 'case h: the late re-cross did not materialize the draft';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                  WHERE p.id = v_parte AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'case h: the draft part was not stamped after the late re-cross';
  END IF;
  SELECT count(*) INTO v_n FROM messages WHERE conversation_id = v_conv;
  IF v_n <> v_msgs THEN
    RAISE EXCEPTION 'case h: the late re-cross sent % customer message(s)', v_n - v_msgs;
  END IF;

  -- =====================================================================
  -- case d: a writer exception never rolls back the verification
  -- =====================================================================
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004425', 'PRUEBA panel D', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  -- An operator locked this operation's recipients. The draft part is still
  -- materializable (it has no operation yet), so the writer reaches its own
  -- recipient gate, the write is suppressed, and the 413 post-check raises
  -- registrar_envio_no_escribio: a real writer exception to catch.
  -- The lock map only changes in a human context (trg: human actor or
  -- wacrm.origin='admin'); an operator set this lock from the panel.
  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_admin, 'role', 'authenticated')::text, true);
  UPDATE remittance_operations
     SET delivery_method = 'cuban_card',
         admin_locked_fields = jsonb_build_object('beneficiaries',
               jsonb_build_object('by', v_admin::text, 'at', clock_timestamp()))
   WHERE id = v_op;
  PERFORM set_config('request.jwt.claims', '', true);
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000007', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900007', 'given', 'text');

  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_admin, 'role', 'authenticated')::text, true);
  SELECT crm_forzar_verificacion(v_op, NULL, true) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  SELECT status INTO v_status FROM remittance_operations WHERE id = v_op;
  IF v_status IS DISTINCT FROM 'ready_to_transfer' THEN
    RAISE EXCEPTION 'case d: the writer failure rolled back the verification (status %)', v_status;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'case d: the failing writer left recipient rows behind';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_evento e
                  WHERE e.conversation_id = v_conv AND e.tipo = 'failure'
                    AND e.entrada ->> 'donde' = 'materializacion') THEN
    RAISE EXCEPTION 'case d: the writer exception was not logged as a failure event';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM notifications n
                  WHERE n.conversation_id = v_conv AND n.type = 'pedido_borrador_fallo') THEN
    RAISE EXCEPTION 'case d: the writer exception raised no pedido_borrador_fallo notification';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
              WHERE p.id = v_parte AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'case d: the failed materialization stamped the draft part';
  END IF;

  -- =====================================================================
  -- case e: mode 'off' wins even when the conversation is in the canary
  -- =====================================================================
  UPDATE cerebro_config SET valor = 'off' WHERE clave = 'pedido_borrador_modo';
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004426', 'PRUEBA panel E', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || v_conv::text, ',')
    WHERE clave = 'pedido_borrador_canario';

  v_modo := public._cerebro_borrador_modo(v_conv);
  IF v_modo IS DISTINCT FROM 'off' THEN
    RAISE EXCEPTION 'case e: fixture broken, mode is % instead of off', v_modo;
  END IF;
  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+$';
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA panel titular', 'p442');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000005', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900005', 'given', 'text');

  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  SELECT crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000))) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'case e: mode off wrote recipients from the panel hook';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
              WHERE p.id = v_parte AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'case e: mode off stamped the draft part';
  END IF;

  -- =====================================================================
  -- case f: mode 'sombra' -> zero writes
  -- =====================================================================
  UPDATE cerebro_config SET valor = 'sombra' WHERE clave = 'pedido_borrador_modo';
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '15550004427', 'PRUEBA panel F', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;

  v_modo := public._cerebro_borrador_modo(v_conv);
  IF v_modo IS DISTINCT FROM 'sombra' THEN
    RAISE EXCEPTION 'case f: fixture broken, mode is % instead of sombra', v_modo;
  END IF;
  v_op := cerebro_crear_operacion(v_conv, 5000, 'GYD', c_por_verificar);
  UPDATE remittance_operations SET delivery_method = 'cuban_card' WHERE id = v_op;
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+$';
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA panel titular', 'p442');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '9200000000000006', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '59900006', 'given', 'text');

  PERFORM set_config('request.jwt.claims',
                     json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  SELECT crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000))) INTO v_res;
  PERFORM set_config('request.jwt.claims', '', true);

  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'case f: mode sombra wrote recipients from the panel hook';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
              WHERE p.id = v_parte AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'case f: mode sombra stamped the draft part';
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
