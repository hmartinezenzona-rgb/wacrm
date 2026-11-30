\set ON_ERROR_STOP on
BEGIN;
-- Assertion for 414: the part's operation is opened before its writer.
-- Self-reverting; ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
--   a  mexico + recarga in one plan: two operations, the CLABE written on the mexico one
--   b  mexico alone: its operation is opened and the CLABE written
CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990268' || lpad(p_n::text, 4, '0'), 'PRUEBA envio mexico ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

DO $$
DECLARE c record; v_r jsonb; v_plan jsonb; v_n int; v_cl text;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 414', 'https://assert.invalid/v414', 'assert', md5('assert-vigente-414'), 'confirmada');

  v_plan := '{"partes":[
      {"servicio":"recarga","monto_gyd":6200,"numeros_recarga":["55501234"]},
      {"servicio":"mexico","monto_gyd":22400,"clabe":"012345678901234567","banco":"BBVA","nombre":"PRUEBA Luis","celular":"5551234567"}
    ],"total_gyd":28600}'::jsonb;

  SELECT * INTO c FROM pg_temp.a_conv(1401);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert414-a');
  IF coalesce((v_r ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case a: the mexico plan was not written: %', v_r;
  END IF;
  SELECT count(*) INTO v_n FROM public.remittance_operations o WHERE o.conversation_id = c.conv;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'case a: expected 2 operations, found %', v_n;
  END IF;
  SELECT b.clabe INTO v_cl FROM public.remittance_beneficiaries b
    JOIN public.remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c.conv AND o.service_type = 'mexico' AND b.status = 'vigente' LIMIT 1;
  IF v_cl IS DISTINCT FROM '012345678901234567' THEN
    RAISE EXCEPTION 'case a: the CLABE is not on the mexico operation (got %)', v_cl;
  END IF;

  SELECT * INTO c FROM pg_temp.a_conv(1402);
  v_plan := '{"partes":[{"servicio":"mexico","monto_gyd":22400,"clabe":"012345678901234568","banco":"BBVA","nombre":"PRUEBA Ana"}],"total_gyd":22400}'::jsonb;
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert414-b');
  IF coalesce((v_r ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case b: mexico alone was not written: %', v_r;
  END IF;
  SELECT count(*) INTO v_n FROM public.remittance_beneficiaries b
    JOIN public.remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c.conv AND o.service_type = 'mexico' AND b.status = 'vigente';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case b: expected 1 mexico recipient, found %', v_n;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
