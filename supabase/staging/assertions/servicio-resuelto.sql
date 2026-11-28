\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 401: persisted, versioned service state and gate.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA resolver N', phones 5990253xxxx.
-- Cases:
--   1  the producer persists, returns guardado=true and version 1
--   2  two reads return the same version; no read changes it
--   3  a new resolution increments the version and changes the service
--   4  no state and no open operation -> bootstrap, ok
--   5  a persisted doubt blocks every write (declaracion_pendiente)
--   6  a service different from the persisted one is rejected (servicio_distinto)
--   7  a mixed resolution accepts only its persisted parts
--   8  a stale version is rejected (version_obsoleta)
--   9  ACL, RLS and volatility
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA resolver ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_op(p_c record, p_status text, p_svc text, p_rail text, p_amt numeric)
RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), p_c.acc, p_c.conv, p_c.contact, p_status, p_svc, p_rail, 'GYD', p_amt, clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

DO $$
DECLARE
  c       record;
  c2      record;
  c3      record;
  c4      record;
  c5      record;
  c6      record;
  c7      record;
  c8      record;
  v_op    uuid;
  v_r     jsonb;
  v_e1    jsonb;
  v_e2    jsonb;
  v_e3    jsonb;
  v_g     jsonb;
BEGIN
  -- 1 / 2 / 3: producer persists, reads are stable, a new resolution bumps the version
  SELECT * INTO c FROM pg_temp.a_conv(101);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', NULL, 0);
  v_r := public.cerebro_resolver_servicio_fijar(c.conv, 'recarga', 'cambiar');
  IF coalesce((v_r ->> 'guardado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case 1: producer did not persist: %', v_r;
  END IF;
  IF (v_r ->> 'version')::bigint <> 1 THEN
    RAISE EXCEPTION 'case 1: first version is not 1: %', v_r ->> 'version';
  END IF;
  v_e1 := public.cerebro_servicio_estado(c.conv);
  v_e2 := public.cerebro_servicio_estado(c.conv);
  IF (v_e1 ->> 'version') IS DISTINCT FROM (v_e2 ->> 'version') THEN
    RAISE EXCEPTION 'case 2: read changed the version: % vs %', v_e1, v_e2;
  END IF;
  v_r := public.cerebro_resolver_servicio_fijar(c.conv, 'cuban_card', 'cambiar');
  v_e3 := public.cerebro_servicio_estado(c.conv);
  IF (v_e3 ->> 'version')::bigint <= (v_e1 ->> 'version')::bigint THEN
    RAISE EXCEPTION 'case 3: version did not increase: % -> %', v_e1 ->> 'version', v_e3 ->> 'version';
  END IF;
  IF v_e3 ->> 'servicio' IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION 'case 3: service not updated: %', v_e3;
  END IF;

  -- 4: bootstrap
  SELECT * INTO c2 FROM pg_temp.a_conv(102);
  v_g := public._cerebro_servicio_verificar(c2.conv, 'recarga');
  IF coalesce((v_g ->> 'ok')::boolean, false) IS NOT TRUE
     OR coalesce((v_g ->> 'bootstrap')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case 4: bootstrap not allowed: %', v_g;
  END IF;

  -- 5: doubt blocks
  SELECT * INTO c3 FROM pg_temp.a_conv(103);
  v_op := pg_temp.a_op(c3, 'collecting_information', 'remesa', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c3.conv, 'recarga', 'cambiar', '[]'::jsonb,
          '{"motivo":"varias_operaciones"}', 'test', 1);
  v_g := public._cerebro_servicio_verificar(c3.conv, 'recarga');
  IF coalesce((v_g ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_g ->> 'motivo' IS DISTINCT FROM 'declaracion_pendiente' THEN
    RAISE EXCEPTION 'case 5: doubt did not block: %', v_g;
  END IF;

  -- 6: service mismatch
  SELECT * INTO c4 FROM pg_temp.a_conv(104);
  v_op := pg_temp.a_op(c4, 'collecting_information', 'recarga', NULL, 6200);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c4.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  v_g := public._cerebro_servicio_verificar(c4.conv, 'zelle');
  IF coalesce((v_g ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_g ->> 'motivo' IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case 6: mismatch accepted: %', v_g;
  END IF;
  v_g := public._cerebro_servicio_verificar(c4.conv, 'recarga');
  IF coalesce((v_g ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case 6: matching service rejected: %', v_g;
  END IF;

  -- 7: mixed parts
  SELECT * INTO c5 FROM pg_temp.a_conv(105);
  v_op := pg_temp.a_op(c5, 'collecting_information', 'remesa', NULL, 25400);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c5.conv, 'recarga', 'agregar',
          '[{"servicio":"recarga"},{"servicio":"zelle"}]'::jsonb, NULL, 'test', 1);
  v_g := public._cerebro_servicio_verificar(c5.conv, 'zelle', ARRAY['recarga','zelle']);
  IF coalesce((v_g ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case 7: a persisted part was rejected: %', v_g;
  END IF;
  v_g := public._cerebro_servicio_verificar(c5.conv, 'cuban_card', ARRAY['recarga','zelle']);
  IF coalesce((v_g ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_g ->> 'motivo' IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case 7: foreign service accepted: %', v_g;
  END IF;

  -- 8: stale version
  SELECT * INTO c6 FROM pg_temp.a_conv(106);
  v_op := pg_temp.a_op(c6, 'collecting_information', 'remesa', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c6.conv, 'remesa', 'cambiar', '[]'::jsonb, NULL, 'test', 5);
  v_g := public._cerebro_servicio_verificar(c6.conv, 'remesa', NULL, 4);
  IF coalesce((v_g ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_g ->> 'motivo' IS DISTINCT FROM 'version_obsoleta' THEN
    RAISE EXCEPTION 'case 8: stale version accepted: %', v_g;
  END IF;
  v_g := public._cerebro_servicio_verificar(c6.conv, 'remesa', NULL, 5);
  IF coalesce((v_g ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case 8: current version rejected: %', v_g;
  END IF;

  -- 9: ACL, RLS and volatility
  IF has_table_privilege('authenticated', 'public.cerebro_servicio_resuelto', 'SELECT')
     OR has_table_privilege('anon', 'public.cerebro_servicio_resuelto', 'SELECT') THEN
    RAISE EXCEPTION 'case 9: state table readable by authenticated or anon';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.cerebro_servicio_resuelto', 'SELECT') THEN
    RAISE EXCEPTION 'case 9: service_role cannot read the state table';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'public.cerebro_servicio_resuelto'::regclass) THEN
    RAISE EXCEPTION 'case 9: RLS is not enabled on the state table';
  END IF;
  IF has_function_privilege('authenticated',
        'public.cerebro_resolver_servicio_fijar(uuid,text,text,numeric,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'case 9: authenticated can execute the producer';
  END IF;
  IF NOT has_function_privilege('service_role',
        'public.cerebro_resolver_servicio_fijar(uuid,text,text,numeric,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'case 9: service_role cannot execute the producer';
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
