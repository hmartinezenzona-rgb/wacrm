\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft model (migrations 437a-437d). Self-reverting:
-- BEGIN ... ROLLBACK is in this file and the final marker RAISEs, so a run leaves
-- nothing behind. Each section is guarded on its own slice, so the same file can
-- run in every staging queue slot (Q01 437a, Q02 437b, Q03 437c, Q04 437d) and
-- against the full model. Synthetic data only; the success line is
-- "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── §A 437a: tables, indexes, constraints, RLS/grants, mode and vocabulary ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_contact uuid; v_conv uuid;
  v_d1 uuid; v_p1 uuid; v_p2 uuid;
  v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (v_user, v_acc, '59904370001', 'test437') RETURNING id INTO v_contact;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (v_user, v_acc, v_contact) RETURNING id INTO v_conv;

  -- one open draft per conversation
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d1;
  BEGIN
    INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv);
    RAISE EXCEPTION 'A1: a second open draft must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- a closed row needs both cerrado_at and motivo_cierre
  BEGIN
    INSERT INTO cerebro_borrador (conversation_id, estado) VALUES (v_conv, 'closed');
    RAISE EXCEPTION 'A2: a closed row without cerrado_at/motivo must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d1, 1, 'cuban_card') RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d1, 2, 'cuban_card') RETURNING id INTO v_p2;

  -- a doubtful datum never sits on a part
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p1, 'tarjeta', '9200000000000001', 'doubtful', 'text');
    RAISE EXCEPTION 'A3: a doubtful datum with parte_id must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- a confirmed duplicate needs the cited customer message
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, duplicado_confirmado)
    VALUES (v_d1, v_p1, 'celular', '59900001', 'confirmed', 'text', true);
    RAISE EXCEPTION 'A4: duplicado_confirmado without confirmacion_evento_id must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- one current datum per (part, field)
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d1, v_p1, 'celular', '59900001', 'given', 'text');
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p1, 'celular', '59900002', 'given', 'text');
    RAISE EXCEPTION 'A5: a second current datum per (part, field) must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- the same phone on two parts is rejected until the customer confirms it
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p2, 'celular', '59900001', 'given', 'text');
    RAISE EXCEPTION 'A6: the same phone on a second part must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- a repeated event key is rejected
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
  VALUES (v_conv, v_d1, 'k1', 'ingest', 'test', '{}'::jsonb);
  BEGIN
    INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, v_d1, 'k1', 'ingest', 'test', '{}'::jsonb);
    RAISE EXCEPTION 'A7: a repeated event key must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- RLS on, no policies; anon/authenticated denied; service_role DML (event SELECT/INSERT only)
  IF NOT (SELECT bool_and(relrowsecurity) FROM pg_class
           WHERE oid IN ('public.cerebro_borrador'::regclass, 'public.cerebro_borrador_parte'::regclass,
                         'public.cerebro_borrador_dato'::regclass, 'public.cerebro_borrador_evento'::regclass)) THEN
    RAISE EXCEPTION 'A8: RLS must be enabled on all four draft tables'; END IF;
  IF has_table_privilege('anon', 'public.cerebro_borrador', 'SELECT')
     OR has_table_privilege('authenticated', 'public.cerebro_borrador_dato', 'SELECT')
     OR has_table_privilege('anon', 'public.cerebro_borrador_parte', 'SELECT')
     OR has_table_privilege('authenticated', 'public.cerebro_borrador_evento', 'SELECT') THEN
    RAISE EXCEPTION 'A8: anon/authenticated must not read the draft tables'; END IF;
  IF NOT has_table_privilege('service_role', 'public.cerebro_borrador', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_parte', 'UPDATE')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_dato', 'DELETE')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'INSERT') THEN
    RAISE EXCEPTION 'A8: service_role needs DML on the draft tables'; END IF;
  IF has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'UPDATE')
     OR has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'DELETE') THEN
    RAISE EXCEPTION 'A8: the edit log must be append-only for service_role'; END IF;

  -- mode: data, not code
  IF coalesce((SELECT valor FROM cerebro_config WHERE clave = 'pedido_borrador_modo'), '') <> 'off' THEN
    RAISE EXCEPTION 'A9: pedido_borrador_modo must default to off'; END IF;
  IF NOT (SELECT valor::jsonb ->> 'saldo' = 'saldo_target' AND valor::jsonb ->> 'tarjeta' = 'card_contact'
            FROM cerebro_config WHERE clave = 'pedido_borrador_palabras_rol') THEN
    RAISE EXCEPTION 'A9: pedido_borrador_palabras_rol must carry the role vocabulary'; END IF;
  IF _cerebro_borrador_modo(v_conv) <> 'off' THEN
    RAISE EXCEPTION 'A9: default mode must be off, got %', _cerebro_borrador_modo(v_conv); END IF;
  UPDATE cerebro_config SET valor = 'sombra' WHERE clave = 'pedido_borrador_modo';
  IF _cerebro_borrador_modo(v_conv) <> 'sombra' THEN
    RAISE EXCEPTION 'A9: global sombra must be observed'; END IF;
  UPDATE cerebro_config SET valor = '  ' || v_conv::text || '  ' WHERE clave = 'pedido_borrador_canario';
  IF _cerebro_borrador_modo(v_conv) <> 'activo' THEN
    RAISE EXCEPTION 'A9: a canary conversation must be activo while global is sombra (spaces tolerated)'; END IF;
  UPDATE cerebro_config SET valor = 'off' WHERE clave = 'pedido_borrador_modo';
  IF _cerebro_borrador_modo(v_conv) <> 'off' THEN
    RAISE EXCEPTION 'A9: off must win over the canary list'; END IF;
  UPDATE cerebro_config SET valor = '' WHERE clave = 'pedido_borrador_canario';
  UPDATE cerebro_config SET valor = 'off' WHERE clave = 'pedido_borrador_modo';

  IF has_function_privilege('anon', 'public._cerebro_borrador_modo(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_modo(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A10: mode helper is service_role only'; END IF;
  RAISE NOTICE 'PASS A: model tables/constraints/RLS and the mode flag';
END $$;

-- ── §B shared fixtures for the lifecycle cases ────────────────────────────────
CREATE FUNCTION pg_temp.t437b_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test437b') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t437b_op(p_conv uuid, p_amount numeric, p_status text DEFAULT 'collecting_information')
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', 'remesa', 'cuban_card', 'GYD', p_amount)
  RETURNING id INTO v_op;
  IF p_status <> 'collecting_information' THEN
    PERFORM set_config('wacrm.origin', 'admin', true);
    UPDATE remittance_operations SET status = p_status WHERE id = v_op;
    PERFORM set_config('wacrm.origin', '', true);
  END IF;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t437b_status(p_op uuid, p_status text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('wacrm.origin', 'admin', true);
  UPDATE remittance_operations SET status = p_status WHERE id = p_op;
  PERFORM set_config('wacrm.origin', '', true);
END $f$;

-- ── §B 437b: deposit helper, lazy open/expire, closing trigger ────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_contact uuid;
  v_conv uuid; v_op uuid; v_op2 uuid; v_dep jsonb; v_id uuid; v_id2 uuid;
  v_d1 uuid; v_d2 uuid; v_p1 uuid; v_p2 uuid;
  v_cerrado timestamptz;
  v_old_op uuid; v_h_op text; v_h_ben text; v_n_audit int;
  v_h_op2 text; v_h_ben2 text; v_n_audit2 int;
BEGIN
  IF to_regprocedure('public._cerebro_borrador_tiene_deposito(uuid)') IS NULL THEN
    RAISE NOTICE 'SKIP B: 437b not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- B1: a receipt keeps the draft alive but never materializes
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371001');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO remittance_operation_receipts (id, operation_id, conversation_id, source, created_at)
  VALUES (gen_random_uuid(), v_op, v_conv, 'admin', now());
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF NOT (v_dep ->> 'adjunto')::boolean OR (v_dep ->> 'verificado')::boolean
     OR (v_dep ->> 'monto_gyd') IS NOT NULL OR (v_dep ->> 'holder_op') IS NOT NULL THEN
    RAISE EXCEPTION 'B1: receipt-only must be adjunto, not verificado, got %', v_dep; END IF;

  -- B2: a consumed MMG is verified and gives the holder and the summed amount
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371002');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T437B-2', 5000, 'GYD', 'test', now(), v_op, now());
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF NOT (v_dep ->> 'adjunto')::boolean OR NOT (v_dep ->> 'verificado')::boolean
     OR (v_dep ->> 'monto_gyd')::numeric <> 5000 OR (v_dep ->> 'holder_op') <> v_op::text THEN
    RAISE EXCEPTION 'B2: consumed MMG must be verified with holder % and 5000, got %', v_op, v_dep; END IF;
  v_op2 := pg_temp.t437b_op(v_conv, 3000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T437B-2b', 3000, 'GYD', 'test', now(), v_op2, now());
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'monto_gyd')::numeric <> 8000 THEN
    RAISE EXCEPTION 'B2: the verified amount must be summed, got %', v_dep; END IF;

  -- B3: voided or discarded MMG never counts
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371003');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en, anulado_en)
  VALUES ('T437B-3', 5000, 'GYD', 'test', now(), v_op, now(), now());
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'adjunto')::boolean OR (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B3: a voided MMG must be ignored, got %', v_dep; END IF;
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en, descartado_en)
  VALUES ('T437B-3b', 5000, 'GYD', 'test', now(), v_op, now(), now());
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'adjunto')::boolean OR (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B3: a discarded MMG must be ignored, got %', v_dep; END IF;

  -- B4: a forced verification counts until superseded (352)
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371004');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, after, created_at)
  VALUES (v_acc, 'remittance_operations', v_op, 'status', 'human_forced_verification', 'test',
          '{"status":"ready_to_transfer"}'::jsonb, now() - interval '2 hours');
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF NOT (v_dep ->> 'verificado')::boolean OR (v_dep ->> 'holder_op') <> v_op::text THEN
    RAISE EXCEPTION 'B4: a forced verification must count, got %', v_dep; END IF;
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, after, created_at)
  VALUES (v_acc, 'remittance_operations', v_op, 'status', 'human_deposit_verification', 'test',
          '{"status":"deposit_received"}'::jsonb, now() - interval '1 hour');
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B4: a later real verification supersedes the forced one, got %', v_dep; END IF;
  -- a later cancel also supersedes
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, after, created_at)
  VALUES (v_acc, 'remittance_operations', v_op, 'status', 'human_forced_verification', 'test',
          '{"status":"ready_to_transfer"}'::jsonb, now() - interval '2 hours');
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, after, created_at)
  VALUES (v_acc, 'remittance_operations', v_op, 'status', 'human_correction', 'test',
          '{"status":"cancelled"}'::jsonb, now() - interval '1 hour');
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B4: a later cancelled move supersedes the forced one, got %', v_dep; END IF;

  -- B5: completed or cancelled operations are ignored
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371005');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T437B-5', 5000, 'GYD', 'test', now(), v_op, now());
  PERFORM pg_temp.t437b_status(v_op, 'completed');
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'adjunto')::boolean OR (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B5: a completed operation must be ignored, got %', v_dep; END IF;

  -- B6: an operation linked to another closed draft is ignored
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371006');
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T437B-6', 5000, 'GYD', 'test', now(), v_op, now());
  v_d1 := gen_random_uuid();
  INSERT INTO cerebro_borrador (id, conversation_id, estado, motivo_cierre, cerrado_at)
  VALUES (v_d1, v_conv, 'closed', 'completed', now());
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id)
  VALUES (v_d1, 1, 'cuban_card', v_op);
  v_dep := _cerebro_borrador_tiene_deposito(v_conv);
  IF (v_dep ->> 'adjunto')::boolean OR (v_dep ->> 'verificado')::boolean THEN
    RAISE EXCEPTION 'B6: an operation of another closed draft must be ignored, got %', v_dep; END IF;

  -- B7: lazy open and expire
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371007');
  INSERT INTO cerebro_borrador (conversation_id, actividad_at) VALUES (v_conv, now() - interval '25 hours')
  RETURNING id INTO v_d1;
  v_id := _cerebro_borrador_abierto(v_conv, true);
  IF v_id IS NULL OR v_id = v_d1 THEN
    RAISE EXCEPTION 'B7: an idle draft without deposit must expire and a clean one be created'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE id = v_d1 AND estado = 'closed' AND motivo_cierre = 'expired')
     OR (SELECT count(*) FROM cerebro_borrador_parte WHERE borrador_id = v_id) <> 0 THEN
    RAISE EXCEPTION 'B7: expired old draft and a clean new draft expected'; END IF;
  -- 23 h stays
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371008');
  INSERT INTO cerebro_borrador (conversation_id, actividad_at) VALUES (v_conv, now() - interval '23 hours')
  RETURNING id INTO v_d1;
  IF _cerebro_borrador_abierto(v_conv, false) <> v_d1 THEN
    RAISE EXCEPTION 'B7: a 23 h draft must stay'; END IF;
  -- receipt attached stays at 72 h
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371009');
  INSERT INTO cerebro_borrador (conversation_id, actividad_at) VALUES (v_conv, now() - interval '72 hours')
  RETURNING id INTO v_d1;
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO remittance_operation_receipts (id, operation_id, conversation_id, source, created_at)
  VALUES (gen_random_uuid(), v_op, v_conv, 'admin', now());
  IF _cerebro_borrador_abierto(v_conv, false) <> v_d1
     OR NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE id = v_d1 AND estado = 'open') THEN
    RAISE EXCEPTION 'B7: a draft with a receipt attached must not expire'; END IF;
  -- a verified deposit with only incomplete parts stays at 72 h
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371010');
  INSERT INTO cerebro_borrador (conversation_id, actividad_at) VALUES (v_conv, now() - interval '72 hours')
  RETURNING id INTO v_d1;
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T437B-10', 5000, 'GYD', 'test', now(), v_op, now());
  IF _cerebro_borrador_abierto(v_conv, false) <> v_d1
     OR NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE id = v_d1 AND estado = 'open') THEN
    RAISE EXCEPTION 'B7: a draft with a verified deposit and incomplete parts must not expire'; END IF;
  -- only a closed draft exists: p_crear opens a clean one
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371011');
  INSERT INTO cerebro_borrador (conversation_id, estado, motivo_cierre, cerrado_at)
  VALUES (v_conv, 'closed', 'cancelled', now());
  v_id := _cerebro_borrador_abierto(v_conv, true);
  IF v_id IS NULL OR NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE id = v_id AND estado = 'open') THEN
    RAISE EXCEPTION 'B7: p_crear must open a new draft when only a closed one exists'; END IF;

  -- B8: closing trigger
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371012');
  v_d1 := gen_random_uuid();
  INSERT INTO cerebro_borrador (id, conversation_id) VALUES (v_d1, v_conv);
  v_op := pg_temp.t437b_op(v_conv, 5000);
  v_op2 := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id) VALUES (v_d1, 1, 'cuban_card', v_op);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id) VALUES (v_d1, 2, 'cuban_card', v_op2);
  PERFORM pg_temp.t437b_status(v_op, 'completed');
  IF (SELECT estado FROM cerebro_borrador WHERE id = v_d1) <> 'open' THEN
    RAISE EXCEPTION 'B8: first completed operation must leave the draft open'; END IF;
  PERFORM pg_temp.t437b_status(v_op2, 'cancelled');
  IF (SELECT estado || '/' || motivo_cierre FROM cerebro_borrador WHERE id = v_d1) <> 'closed/completed' THEN
    RAISE EXCEPTION 'B8: two terminal operations with one completed must close as completed'; END IF;
  -- already closed: a later move does not change cerrado_at
  SELECT cerrado_at INTO v_cerrado FROM cerebro_borrador WHERE id = v_d1;
  PERFORM pg_temp.t437b_status(v_op, 'cancelled');
  IF (SELECT cerrado_at FROM cerebro_borrador WHERE id = v_d1) IS DISTINCT FROM v_cerrado THEN
    RAISE EXCEPTION 'B8: a closed draft must not be touched again'; END IF;
  -- all cancelled
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371013');
  v_d1 := gen_random_uuid();
  INSERT INTO cerebro_borrador (id, conversation_id) VALUES (v_d1, v_conv);
  v_op := pg_temp.t437b_op(v_conv, 5000);
  v_op2 := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id) VALUES (v_d1, 1, 'cuban_card', v_op);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id) VALUES (v_d1, 2, 'cuban_card', v_op2);
  PERFORM pg_temp.t437b_status(v_op, 'cancelled');
  PERFORM pg_temp.t437b_status(v_op2, 'cancelled');
  IF (SELECT estado || '/' || motivo_cierre FROM cerebro_borrador WHERE id = v_d1) <> 'closed/cancelled' THEN
    RAISE EXCEPTION 'B8: all-cancelled must close as cancelled'; END IF;
  -- a non-terminal move does not close
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371014');
  v_d1 := gen_random_uuid();
  INSERT INTO cerebro_borrador (id, conversation_id) VALUES (v_d1, v_conv);
  v_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, operacion_id) VALUES (v_d1, 1, 'cuban_card', v_op);
  PERFORM pg_temp.t437b_status(v_op, 'deposit_received');
  IF (SELECT estado FROM cerebro_borrador WHERE id = v_d1) <> 'open' THEN
    RAISE EXCEPTION 'B8: a non-terminal move must not close the draft'; END IF;
  -- an operation not linked to the draft does not close it
  v_op2 := pg_temp.t437b_op(v_conv, 5000);
  PERFORM pg_temp.t437b_status(v_op2, 'cancelled');
  IF (SELECT estado FROM cerebro_borrador WHERE id = v_d1) <> 'open' THEN
    RAISE EXCEPTION 'B8: an unlinked operation must not close the draft'; END IF;

  -- B9: yesterday's completed operation is untouched by today's draft
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904371015');
  v_old_op := pg_temp.t437b_op(v_conv, 5000);
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, card_number, phone, position, block_index, source, status)
  VALUES (v_old_op, 'cuban_card', '9200000000000005', '59900005', 1, 1, 'notes_parse', 'vigente');
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor)
  VALUES (v_acc, 'remittance_operations', v_old_op, 'status', 'human_deposit_verification', 'test');
  PERFORM pg_temp.t437b_status(v_old_op, 'completed');
  UPDATE remittance_operations SET created_at = now() - interval '1 day' WHERE id = v_old_op;
  SELECT md5(row_to_json(o)::text) INTO v_h_op FROM remittance_operations o WHERE o.id = v_old_op;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_ben
    FROM remittance_beneficiaries b WHERE b.operation_id = v_old_op;
  SELECT count(*) INTO v_n_audit FROM remittance_admin_audit a WHERE a.row_id = v_old_op;
  -- today's draft: open, edit-like writes, materialize-link and close
  v_id := _cerebro_borrador_abierto(v_conv, true);
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio) VALUES (v_id, 1, 'cuban_card');
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  SELECT v_id, p.id, 'celular', '59900009', 'given', 'text' FROM cerebro_borrador_parte p WHERE p.borrador_id = v_id;
  v_op := pg_temp.t437b_op(v_conv, 5000);
  UPDATE cerebro_borrador_parte SET operacion_id = v_op WHERE borrador_id = v_id;
  PERFORM pg_temp.t437b_status(v_op, 'completed');
  SELECT md5(row_to_json(o)::text) INTO v_h_op2 FROM remittance_operations o WHERE o.id = v_old_op;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_ben2
    FROM remittance_beneficiaries b WHERE b.operation_id = v_old_op;
  SELECT count(*) INTO v_n_audit2 FROM remittance_admin_audit a WHERE a.row_id = v_old_op;
  IF v_h_op IS DISTINCT FROM v_h_op2 OR v_h_ben IS DISTINCT FROM v_h_ben2 OR v_n_audit IS DISTINCT FROM v_n_audit2 THEN
    RAISE EXCEPTION 'B9: yesterday''s operation, recipients or audit changed'; END IF;

  RAISE NOTICE 'PASS B: deposit helper, lazy lifecycle, closing trigger, old operations untouched';
END $$;

-- ── §C shared fixtures for the renderer cases ─────────────────────────────────
CREATE FUNCTION pg_temp.t437c_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text,
                                   p_estado text DEFAULT 'given', p_origen text DEFAULT 'text',
                                   p_candidatos jsonb DEFAULT NULL, p_motivo text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, candidatos, duda_motivo)
  VALUES (p_draft, p_parte, p_campo, p_valor, p_estado, p_origen, p_candidatos, p_motivo)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t437c_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (p_draft, p_pos, p_serv, p_monto) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

-- ── §C 437c: part completeness and the renderer ───────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_p uuid; v_p2 uuid; v_p3 uuid; v_comp jsonb;
  v_recarga uuid; v_saldo uuid; v_zelle uuid; v_efec uuid; v_mex uuid; v_combo uuid;
  v_num bigint; v_id bigint;
  v_ver jsonb; v_card1 text := '9200000000000001';
  v_h_d text; v_h_p text; v_h_dt text;
  v_h_d2 text; v_h_p2 text; v_h_dt2 text;
  v_msg jsonb; v_i int; v_len int;
BEGIN
  IF to_regprocedure('public._cerebro_borrador_parte_completa(uuid)') IS NULL THEN
    RAISE NOTICE 'SKIP C: 437c not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- ---- part completeness ----
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904372001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t437c_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'tarjeta', v_card1);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'celular', '59900001');
  v_comp := _cerebro_borrador_parte_completa(v_p);
  IF NOT (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C1: a card with card and phone must be complete, got %', v_comp; END IF;

  v_p := pg_temp.t437c_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'tarjeta', '9200000000000002');
  v_comp := _cerebro_borrador_parte_completa(v_p);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'celular') THEN
    RAISE EXCEPTION 'C1: a card without a phone must list celular, got %', v_comp; END IF;

  v_p := pg_temp.t437c_parte(v_d, 3, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'tarjeta', '9200000000000003');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900003', 'doubtful', 'text',
                             jsonb_build_array(jsonb_build_object('parte_id', v_p)), 'later_cards');
  v_comp := _cerebro_borrador_parte_completa(v_p);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'celular (en duda)') THEN
    RAISE EXCEPTION 'C1: a doubtful phone must block its candidate card with "(en duda)", got %', v_comp; END IF;

  -- a doubtful amount targeting the part also blocks it
  v_p3 := pg_temp.t437c_parte(v_d, 4, 'cuban_card', 7000);
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'tarjeta', '9200000000000004');
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'celular', '59900004');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'monto', '5200', 'doubtful', 'text',
                             jsonb_build_array(jsonb_build_object('parte_id', v_p3)), 'amount_readings');
  v_comp := _cerebro_borrador_parte_completa(v_p3);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'en duda: monto') THEN
    RAISE EXCEPTION 'C1: a doubtful amount must block its candidate part, got %', v_comp; END IF;

  -- resolving the doubt supersedes it and completes the part
  UPDATE cerebro_borrador_dato SET reemplazado_en = now()
   WHERE borrador_id = v_d AND campo = 'celular' AND estado = 'doubtful';
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'celular', '59900003', 'confirmed');
  v_comp := _cerebro_borrador_parte_completa(v_p);
  IF NOT (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C1: resolving the doubt must complete the part, got %', v_comp; END IF;
  UPDATE cerebro_borrador_dato SET reemplazado_en = now()
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful';

  -- recarga: cerebro_recarga_unidades numbers
  v_recarga := pg_temp.t437c_parte(v_d, 5, 'recarga', 10400);
  PERFORM pg_temp.t437c_dato(v_d, v_recarga, 'numero_recarga', '59900011');
  v_comp := _cerebro_borrador_parte_completa(v_recarga);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'numero_recarga') THEN
    RAISE EXCEPTION 'C2: a 2-unit recarga with one number must be incomplete, got %', v_comp; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_recarga, 'numero_recarga', '59900012');
  v_comp := _cerebro_borrador_parte_completa(v_recarga);
  IF NOT (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C2: a 2-unit recarga with two numbers must be complete, got %', v_comp; END IF;
  -- a recarga carries no card
  PERFORM pg_temp.t437c_dato(v_d, v_recarga, 'tarjeta', '9200000000000099');
  v_comp := _cerebro_borrador_parte_completa(v_recarga);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'tarjeta (no aplica)') THEN
    RAISE EXCEPTION 'C2: a recarga must not carry a card, got %', v_comp; END IF;

  -- saldo: exactly one number
  v_saldo := pg_temp.t437c_parte(v_d, 6, 'saldo', 3000);
  v_comp := _cerebro_borrador_parte_completa(v_saldo);
  IF (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C3: a saldo without its number must be incomplete'; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_saldo, 'numero_recarga', '59900013');
  v_comp := _cerebro_borrador_parte_completa(v_saldo);
  IF NOT (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C3: a saldo with one number must be complete, got %', v_comp; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_saldo, 'numero_recarga', '59900014');
  v_comp := _cerebro_borrador_parte_completa(v_saldo);
  IF (v_comp ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C3: a saldo with two numbers must be incomplete'; END IF;

  -- zelle, efectivo_usd and mexico required fields
  v_zelle := pg_temp.t437c_parte(v_d, 7, 'zelle', 7000);
  v_comp := _cerebro_borrador_parte_completa(v_zelle);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'zelle_cuenta') THEN
    RAISE EXCEPTION 'C4: zelle needs its account'; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_zelle, 'zelle_cuenta', 'cliente@example.com');
  IF NOT (_cerebro_borrador_parte_completa(v_zelle) ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C4: zelle with its account must be complete'; END IF;
  v_efec := pg_temp.t437c_parte(v_d, 8, 'efectivo_usd', 13000);
  v_comp := _cerebro_borrador_parte_completa(v_efec);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'celular') OR NOT (v_comp -> 'faltan' ? 'direccion') THEN
    RAISE EXCEPTION 'C4: cash needs phone and address, got %', v_comp; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_efec, 'celular', '59900015');
  PERFORM pg_temp.t437c_dato(v_d, v_efec, 'direccion', 'Calle 1, Habana');
  IF NOT (_cerebro_borrador_parte_completa(v_efec) ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C4: cash with phone and address must be complete'; END IF;
  v_mex := pg_temp.t437c_parte(v_d, 9, 'mexico', 13000);
  v_comp := _cerebro_borrador_parte_completa(v_mex);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'tipo_mexico') THEN
    RAISE EXCEPTION 'C4: mexico needs its type'; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_mex, 'tipo_mexico', 'cuenta');
  v_comp := _cerebro_borrador_parte_completa(v_mex);
  IF (v_comp ->> 'completa')::boolean OR NOT (v_comp -> 'faltan' ? 'clabe') THEN
    RAISE EXCEPTION 'C4: mexico cuenta needs the CLABE, got %', v_comp; END IF;
  PERFORM pg_temp.t437c_dato(v_d, v_mex, 'clabe', '012345678901234567');
  IF NOT (_cerebro_borrador_parte_completa(v_mex) ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C4: mexico cuenta with its CLABE must be complete'; END IF;
  v_combo := pg_temp.t437c_parte(v_d, 10, 'combo', 25000);
  IF NOT (_cerebro_borrador_parte_completa(v_combo) ->> 'completa')::boolean THEN
    RAISE EXCEPTION 'C4: combo is tracked as service + amount only'; END IF;

  -- ---- renderer ----
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904372002');
  INSERT INTO cerebro_borrador (conversation_id, actividad_at) VALUES (v_conv, now() - interval '72 hours')
  RETURNING id INTO v_d;
  v_p := pg_temp.t437c_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'tarjeta', v_card1);
  PERFORM pg_temp.t437c_dato(v_d, v_p, 'celular', '59900001');
  v_p2 := pg_temp.t437c_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  v_p3 := pg_temp.t437c_parte(v_d, 3, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'tarjeta', '9200000000000003');
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'celular', '59900004', 'given', 'audio');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900002', 'given', 'text');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900003', 'doubtful', 'text',
                             jsonb_build_array(jsonb_build_object('parte_id', v_p2)), 'later_cards');
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
  VALUES (v_conv, v_d, 'corr:test:1', 'signal', 'system',
          '{"ultimos4":"0002","campo":"celular","valor":"59900003","mensaje_id":9101}'::jsonb);
  FOR v_i IN 1..6 LOOP
    INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, creado_at)
    VALUES (v_conv, '59904372002', 'text', 'mensaje ' || v_i || ' del cliente', now() - (7 - v_i) * interval '1 minute');
  END LOOP;

  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_d FROM cerebro_borrador b WHERE b.id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_p FROM cerebro_borrador_parte b WHERE b.borrador_id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_dt FROM cerebro_borrador_dato b WHERE b.borrador_id = v_d;

  v_ver := cerebro_borrador_ver(v_conv);

  IF NOT coalesce((v_ver ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'C5: renderer must return ok, got %', v_ver; END IF;
  IF jsonb_array_length(v_ver -> 'partes') <> 3 THEN
    RAISE EXCEPTION 'C5: three parts expected in the render'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ver -> 'faltantes') x WHERE x LIKE 'parte 2: celular%')
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ver -> 'faltantes') x WHERE x LIKE 'celular 59900002:%dueno pendiente%') THEN
    RAISE EXCEPTION 'C5: faltantes must name the missing phone and the ownerless number, got %', v_ver -> 'faltantes'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ver -> 'dudas') d WHERE d LIKE 'celular 59900003:%' AND d LIKE '%...0002%') THEN
    RAISE EXCEPTION 'C5: dudas must name the doubtful phone and its candidate last-4, got %', v_ver -> 'dudas'; END IF;
  IF jsonb_array_length(v_ver -> 'mensajes_cliente') <> 5 THEN
    RAISE EXCEPTION 'C5: mensajes_cliente must be capped at five, got %', jsonb_array_length(v_ver -> 'mensajes_cliente'); END IF;
  FOR v_msg IN SELECT * FROM jsonb_array_elements(v_ver -> 'mensajes_cliente') LOOP
    v_len := length(v_msg ->> 'texto');
    IF v_len > 80 THEN RAISE EXCEPTION 'C5: a customer message exceeds 80 chars (% chars)', v_len; END IF;
  END LOOP;
  IF jsonb_array_length(v_ver -> 'pistas_correccion') <> 1
     OR (v_ver -> 'pistas_correccion' -> 0 ->> 'ultimos4') <> '0002' THEN
    RAISE EXCEPTION 'C5: pistas_correccion must expose the correction hint, got %', v_ver -> 'pistas_correccion'; END IF;
  IF (v_ver ->> 'tabla') LIKE '%' || v_card1 || '%' THEN
    RAISE EXCEPTION 'C5: the table must show cards by last-4 only'; END IF;
  IF (v_ver ->> 'tabla') NOT LIKE '%0001%' OR (v_ver ->> 'tabla') NOT LIKE '%59900001%'
     OR (v_ver ->> 'tabla') NOT LIKE '%(audio, confirma)%' THEN
    RAISE EXCEPTION 'C5: the table must show last-4, full phones and the audio flag, got %', v_ver ->> 'tabla'; END IF;
  IF coalesce(length(v_ver ->> 'resumen_cliente'), 0) = 0 THEN
    RAISE EXCEPTION 'C5: resumen_cliente must be a non-empty text'; END IF;
  IF jsonb_typeof(v_ver -> 'total' -> 'sobrante_gyd') IS DISTINCT FROM 'null' THEN
    RAISE EXCEPTION 'C5: the surplus wiring is WU2.5 (D-1) and must stay null here, got %', v_ver -> 'total'; END IF;

  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_d2 FROM cerebro_borrador b WHERE b.id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_p2 FROM cerebro_borrador_parte b WHERE b.borrador_id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_dt2 FROM cerebro_borrador_dato b WHERE b.borrador_id = v_d;
  IF v_h_d IS DISTINCT FROM v_h_d2 OR v_h_p IS DISTINCT FROM v_h_p2 OR v_h_dt IS DISTINCT FROM v_h_dt2 THEN
    RAISE EXCEPTION 'C5: the renderer must be read-only'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE id = v_d AND estado = 'open') THEN
    RAISE EXCEPTION 'C5: the renderer must not expire the draft'; END IF;

  IF has_function_privilege('anon', 'public.cerebro_borrador_ver(uuid, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._cerebro_borrador_parte_completa(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.cerebro_borrador_ver(uuid, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'C6: the renderer and the completeness helper are service_role only'; END IF;

  RAISE NOTICE 'PASS C: part completeness per service and the read-only renderer';
END $$;

-- ── §D 437d: failure logger, notifications type, compare and health reports ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid; v_r jsonb;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_n int; v_n0 int; v_n1 int;
  v_txt text; v_cel text; v_disc text;
  v_since timestamptz; v_future timestamptz;
  v_sal jsonb;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_registrar_fallo(uuid,text,text,text,boolean)') IS NULL THEN
    RAISE NOTICE 'SKIP D: 437d not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- D1: a data-path failure logs one event and does not alert
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904373001');
  SELECT count(*) INTO v_n0 FROM cerebro_borrador_evento WHERE conversation_id = v_conv AND tipo = 'failure';
  v_r := cerebro_borrador_registrar_fallo(v_conv, 'exec-d1', 'ingesta', 'un fallo tecnico', false);
  SELECT count(*) INTO v_n1 FROM cerebro_borrador_evento WHERE conversation_id = v_conv AND tipo = 'failure';
  IF v_n1 <> v_n0 + 1 OR NOT coalesce((v_r ->> 'fallo')::boolean, false) THEN
    RAISE EXCEPTION 'D1: one failure event expected, got % events and %', v_n1 - v_n0, v_r; END IF;
  IF EXISTS (SELECT 1 FROM notifications WHERE conversation_id = v_conv AND type = 'pedido_borrador_fallo') THEN
    RAISE EXCEPTION 'D1: a non-derivado failure must not notify'; END IF;

  -- D2: derivar also hands the conversation off and notifies owners/admins
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904373002');
  v_r := cerebro_borrador_registrar_fallo(v_conv, 'exec-d2', 'ingesta', 'fallo critico', true);
  IF NOT EXISTS (SELECT 1 FROM notifications WHERE conversation_id = v_conv AND type = 'pedido_borrador_fallo') THEN
    RAISE EXCEPTION 'D2: a derivado failure must insert a pedido_borrador_fallo notification'; END IF;
  IF (SELECT assigned_agent_id FROM conversations WHERE id = v_conv) IS NULL THEN
    RAISE EXCEPTION 'D2: a derivado failure must call cerebro_registrar_derivacion'; END IF;

  -- D3: the notifications type CHECK accepts the new value and still rejects others
  INSERT INTO notifications (account_id, user_id, type, title) VALUES (v_acc, v_user, 'pedido_borrador_fallo', 'x');
  BEGIN
    INSERT INTO notifications (account_id, user_id, type, title) VALUES (v_acc, v_user, 'tipo_invalido', 'x');
    RAISE EXCEPTION 'D3: an unknown notification type must be rejected';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- D4: comparar shows draft card->phone against the vigente recipients
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904373003');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_op := pg_temp.t437b_op(v_conv, 10000);
  v_p1 := pg_temp.t437c_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p1, 'tarjeta', '9200000000000011');
  PERFORM pg_temp.t437c_dato(v_d, v_p1, 'celular', '59900001');
  v_p2 := pg_temp.t437c_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p2, 'tarjeta', '9200000000000012');
  PERFORM pg_temp.t437c_dato(v_d, v_p2, 'celular', '59900002');
  v_p3 := pg_temp.t437c_parte(v_d, 3, 'cuban_card', 5000);
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'tarjeta', '9200000000000013');
  PERFORM pg_temp.t437c_dato(v_d, v_p3, 'celular', '59900003');
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, card_number, phone, status)
  VALUES (v_op, 'cuban_card', '9200000000000011', '59900009', 'vigente');
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, card_number, phone, status)
  VALUES (v_op, 'cuban_card', '9200000000000013', '59900003', 'vigente');
  SELECT count(*) INTO v_n FROM cerebro_borrador_comparar(now() - interval '1 hour') c
   WHERE c.conversation_id = v_conv;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'D4: two disagreements expected (one different phone, one missing), got %', v_n; END IF;
  SELECT c.discrepancia INTO v_disc FROM cerebro_borrador_comparar(now() - interval '1 hour') c
   WHERE c.parte_id = v_p1;
  IF v_disc <> 'celular_distinto' THEN
    RAISE EXCEPTION 'D4: a different phone must be celular_distinto, got %', v_disc; END IF;
  SELECT c.discrepancia INTO v_disc FROM cerebro_borrador_comparar(now() - interval '1 hour') c
   WHERE c.parte_id = v_p2;
  IF v_disc <> 'sin_destinatario' THEN
    RAISE EXCEPTION 'D4: a card without a recipient must be sin_destinatario, got %', v_disc; END IF;

  -- D5: health counts, isolated by a future timestamp
  v_conv := pg_temp.t437b_conv(v_user, v_acc, '59904373004');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_since := now() + interval '50 seconds';
  v_future := now() + interval '100 seconds';
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada, resultado, creado_at)
  VALUES (v_conv, v_d, 'fail:health', 'failure', 'test', '{}'::jsonb, NULL, v_future);
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada, creado_at)
  VALUES (v_conv, v_d, 'signal_conflict:1', 'signal', 'test', '{}'::jsonb, v_future);
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada, creado_at)
  VALUES (v_conv, v_d, 'leg:func:1', 'signal', 'test', '{}'::jsonb, v_future);
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada, creado_at)
  VALUES (v_conv, v_d, 'later_card_after_materialization:1', 'signal', 'test', '{}'::jsonb, v_future);
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada, resultado, creado_at)
  VALUES (v_conv, v_d, 'ing:reject', 'ingest', 'test', '{}'::jsonb,
          '{"rechazados":[{"reason":"bad_card_format"},{"reason":"bad_card_format"},{"reason":"below_service_minimum"}]}'::jsonb,
          v_future);
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900031', 'doubtful', 'text', NULL, 'later_cards');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900032', 'doubtful', 'text', NULL, 'later_cards');
  PERFORM pg_temp.t437c_dato(v_d, NULL, 'celular', '59900033', 'doubtful', 'text', NULL, 'role_conflict');
  UPDATE cerebro_borrador_dato SET creado_at = v_future WHERE borrador_id = v_d;
  v_sal := cerebro_borrador_salud(v_since);
  IF (v_sal ->> 'fallos_tecnicos')::int <> 1 THEN
    RAISE EXCEPTION 'D5: one technical failure expected, got %', v_sal -> 'fallos_tecnicos'; END IF;
  IF (v_sal -> 'rechazos_por_motivo' ->> 'bad_card_format')::int <> 2
     OR (v_sal -> 'rechazos_por_motivo' ->> 'below_service_minimum')::int <> 1 THEN
    RAISE EXCEPTION 'D5: rejections by reason expected, got %', v_sal -> 'rechazos_por_motivo'; END IF;
  IF (v_sal -> 'dudas_por_motivo' ->> 'later_cards')::int <> 2
     OR (v_sal -> 'dudas_por_motivo' ->> 'role_conflict')::int <> 1 THEN
    RAISE EXCEPTION 'D5: doubtful items by motivo expected, got %', v_sal -> 'dudas_por_motivo'; END IF;
  IF (v_sal ->> 'signal_conflict')::int <> 1
     OR (v_sal ->> 'legacy_write_skipped')::int <> 1
     OR (v_sal ->> 'later_card_after_materialization')::int <> 1 THEN
    RAISE EXCEPTION 'D5: signal counters expected, got %', v_sal; END IF;

  IF has_function_privilege('anon', 'public.cerebro_borrador_registrar_fallo(uuid, text, text, text, boolean)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.cerebro_borrador_comparar(timestamptz)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.cerebro_borrador_salud(timestamptz)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.cerebro_borrador_registrar_fallo(uuid, text, text, text, boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'D6: the failure logger and the reports are service_role only'; END IF;

  RAISE NOTICE 'PASS D: failure logger, notification type, compare and health reports';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
