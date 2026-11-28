\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 403: the mixed-send split honours the persisted
-- resolved parts.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA gate split N', phones 5990253xxxx.
-- Cases:
--   a  the persisted state holds the holder in `servicio` and only the
--      additional service in `partes`; a split with holder + additional applies:
--      two linked operations, one mixed_group_id, the exact services and amounts
--   b  the same conversation, a split with a foreign part (cuban_card or cup) is
--      rejected with the plain-text message and creates zero new operations
--   c  a conversation with no persisted parts (bootstrap) still splits
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA gate split ' || p_n, v_acc)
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
  v_op    uuid;
  v_op2   uuid;
  v_txt   text;
  v_n     integer;
  v_ng    integer;
  v_amt   numeric;
  c_msg   constant text := 'No se puede repartir: las partes no coinciden con el servicio resuelto.';
BEGIN
  -- a: the split carries exactly the two persisted parts.
  SELECT * INTO c FROM pg_temp.a_conv(301);
  v_op := pg_temp.a_op(c, 'collecting_information', 'recarga', NULL, 19200);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'agregar',
          '[{"servicio":"zelle","monto_gyd":13000}]'::jsonb,
          NULL, 'test', 1);

  v_txt := public.cerebro_repartir_envio(c.conv, 'recarga 6200, zelle 13000');
  IF v_txt IS NULL OR v_txt NOT LIKE 'Reparto hecho:%' THEN
    RAISE EXCEPTION 'case a: the split was not applied: %', v_txt;
  END IF;
  SELECT count(*), count(DISTINCT mixed_group_id) INTO v_n, v_ng
    FROM remittance_operations
   WHERE conversation_id = c.conv AND status <> 'cancelled';
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'case a: expected 2 operations, found %', v_n;
  END IF;
  IF v_ng <> 1 THEN
    RAISE EXCEPTION 'case a: expected one mixed_group_id, found %', v_ng;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations
              WHERE conversation_id = c.conv AND status <> 'cancelled'
                AND mixed_group_id IS DISTINCT FROM v_op) THEN
    RAISE EXCEPTION 'case a: the group is not anchored on the seeded operation';
  END IF;
  SELECT quoted_source_amount INTO v_amt
    FROM remittance_operations
   WHERE conversation_id = c.conv AND status <> 'cancelled'
     AND cerebro_riel_op(id) = 'recarga';
  IF v_amt IS DISTINCT FROM 6200 THEN
    RAISE EXCEPTION 'case a: recarga amount is % instead of 6200', v_amt;
  END IF;
  SELECT quoted_source_amount INTO v_amt
    FROM remittance_operations
   WHERE conversation_id = c.conv AND status <> 'cancelled'
     AND cerebro_riel_op(id) = 'zelle';
  IF v_amt IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION 'case a: zelle amount is % instead of 13000', v_amt;
  END IF;

  -- b: a foreign part (cuban_card) instead of a persisted one.
  v_txt := public.cerebro_repartir_envio(c.conv, 'cup 10000, recarga 9200');
  IF v_txt IS DISTINCT FROM c_msg THEN
    RAISE EXCEPTION 'case b: foreign part was not rejected with the gate text: %', v_txt;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations
   WHERE conversation_id = c.conv AND status <> 'cancelled';
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'case b: the rejected split changed the operation count to %', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations
              WHERE conversation_id = c.conv
                AND cerebro_riel_op(id) = 'cuban_card') THEN
    RAISE EXCEPTION 'case b: the rejected foreign part created an operation';
  END IF;

  -- b: a different number of parts than persisted (one extra).
  v_txt := public.cerebro_repartir_envio(c.conv, 'recarga 6200, zelle 6500, cup 6500');
  IF v_txt IS DISTINCT FROM c_msg THEN
    RAISE EXCEPTION 'case b: count mismatch was not rejected with the gate text: %', v_txt;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations
   WHERE conversation_id = c.conv AND status <> 'cancelled';
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'case b: the count-mismatch split changed the operation count to %', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations
              WHERE conversation_id = c.conv
                AND cerebro_riel_op(id) = 'cuban_card') THEN
    RAISE EXCEPTION 'case b: the count-mismatch split created a cuban_card operation';
  END IF;

  -- c: no persisted parts (bootstrap) still splits.
  SELECT * INTO c2 FROM pg_temp.a_conv(302);
  v_op2 := pg_temp.a_op(c2, 'collecting_information', 'recarga', NULL, 19200);
  IF (public.cerebro_servicio_estado(c2.conv) ->> 'version')::bigint <> 0 THEN
    RAISE EXCEPTION 'case c: the bootstrap conversation already has a persisted state';
  END IF;

  v_txt := public.cerebro_repartir_envio(c2.conv, 'recarga 6200, zelle 13000');
  IF v_txt IS NULL OR v_txt NOT LIKE 'Reparto hecho:%' THEN
    RAISE EXCEPTION 'case c: the bootstrap split was not applied: %', v_txt;
  END IF;
  SELECT count(*), count(DISTINCT mixed_group_id) INTO v_n, v_ng
    FROM remittance_operations
   WHERE conversation_id = c2.conv AND status <> 'cancelled';
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'case c: expected 2 operations, found %', v_n;
  END IF;
  IF v_ng <> 1 THEN
    RAISE EXCEPTION 'case c: expected one mixed_group_id, found %', v_ng;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations
              WHERE conversation_id = c2.conv AND status <> 'cancelled'
                AND mixed_group_id IS DISTINCT FROM v_op2) THEN
    RAISE EXCEPTION 'case c: the group is not anchored on the seeded operation';
  END IF;
  SELECT quoted_source_amount INTO v_amt
    FROM remittance_operations
   WHERE conversation_id = c2.conv AND status <> 'cancelled'
     AND cerebro_riel_op(id) = 'zelle';
  IF v_amt IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION 'case c: zelle amount is % instead of 13000', v_amt;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
