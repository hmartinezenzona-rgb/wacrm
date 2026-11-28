\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 402: the bot's service change is gated by the
-- persisted resolved state; a human/panel actor keeps owning the change.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA gate N', phones 5990253xxxx.
-- Cases:
--   a  a bot change to a service different from the persisted one is rejected
--      (servicio_distinto) and writes nothing: operation, state version and
--      the number of open operations stay as they were
--   b  a bot change to the same service is not rejected as servicio_distinto
--   c  a persisted doubt returns declaracion_pendiente and writes nothing
--   d  a human actor through _cambiar_servicio_core still changes the service
--      (gate bypass)
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA gate ' || p_n, v_acc)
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
  c      record;
  c2     record;
  c3     record;
  v_op   uuid;
  v_op2  uuid;
  v_op3  uuid;
  v_r    jsonb;
  v_n    integer;
  v_svc  text;
  v_rail text;
  v_ver  bigint;
BEGIN
  -- a: the bot asks for a service different from the persisted one.
  -- The resolver sees an open recarga operation and a 'zelle' declaration, so it decides to
  -- convert; the gate must reject it before any write.
  SELECT * INTO c FROM pg_temp.a_conv(201);
  v_op := pg_temp.a_op(c, 'collecting_information', 'recarga', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);

  v_r := public.cerebro_aplicar_servicio(c.conv, 'zelle', 'cambiar');
  IF coalesce((v_r ->> 'aplicado')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'case a: application was not rejected: %', v_r;
  END IF;
  IF v_r ->> 'motivo' IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case a: motivo is not servicio_distinto: %', v_r;
  END IF;
  SELECT service_type INTO v_svc FROM remittance_operations WHERE id = v_op;
  IF v_svc IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case a: the operation service changed to %', v_svc;
  END IF;
  SELECT version INTO v_ver FROM public.cerebro_servicio_resuelto WHERE conversation_id = c.conv;
  IF v_ver IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'case a: the persisted version changed to %', v_ver;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations
   WHERE conversation_id = c.conv AND status NOT IN ('completed', 'cancelled');
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case a: the number of open operations changed to %', v_n;
  END IF;

  -- b: the same service the state already holds is not a mismatch.
  v_r := public.cerebro_aplicar_servicio(c.conv, 'recarga', 'cambiar');
  IF v_r ->> 'motivo' = 'servicio_distinto' THEN
    RAISE EXCEPTION 'case b: a matching service was rejected as servicio_distinto: %', v_r;
  END IF;

  -- c: a persisted doubt blocks the change before the service comparison.
  SELECT * INTO c2 FROM pg_temp.a_conv(202);
  v_op2 := pg_temp.a_op(c2, 'collecting_information', 'recarga', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c2.conv, 'recarga', 'cambiar', '[]'::jsonb,
          '{"motivo":"varias_operaciones"}', 'test', 1);

  v_r := public.cerebro_aplicar_servicio(c2.conv, 'zelle', 'cambiar');
  IF coalesce((v_r ->> 'aplicado')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'case c: application was not rejected: %', v_r;
  END IF;
  IF v_r ->> 'motivo' IS DISTINCT FROM 'declaracion_pendiente' THEN
    RAISE EXCEPTION 'case c: motivo is not declaracion_pendiente: %', v_r;
  END IF;
  SELECT o.service_type INTO v_svc FROM remittance_operations o WHERE o.id = v_op2;
  IF v_svc IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case c: the operation service changed to %', v_svc;
  END IF;
  SELECT version INTO v_ver FROM public.cerebro_servicio_resuelto WHERE conversation_id = c2.conv;
  IF v_ver IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'case c: the persisted version changed to %', v_ver;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations
   WHERE conversation_id = c2.conv AND status NOT IN ('completed', 'cancelled');
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case c: the number of open operations changed to %', v_n;
  END IF;

  -- d: a human actor (not agent/automation/resolver) bypasses the gate.
  SELECT * INTO c3 FROM pg_temp.a_conv(203);
  v_op3 := pg_temp.a_op(c3, 'collecting_information', 'recarga', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c3.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);

  v_r := public._cambiar_servicio_core(v_op3, 'zelle', 'human_correction', 'operator:test',
                                      'assertion: human bypass');
  IF coalesce((v_r ->> 'changed')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case d: the human change was not applied: %', v_r;
  END IF;
  SELECT service_type, delivery_method INTO v_svc, v_rail
    FROM remittance_operations WHERE id = v_op3;
  IF v_svc IS DISTINCT FROM 'remesa' OR v_rail IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION 'case d: the operation is not remesa/zelle: %, %', v_svc, v_rail;
  END IF;
  SELECT version INTO v_ver FROM public.cerebro_servicio_resuelto WHERE conversation_id = c3.conv;
  IF v_ver IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'case d: the human path changed the persisted version to %', v_ver;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
