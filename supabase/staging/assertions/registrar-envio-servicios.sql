\set ON_ERROR_STOP on
BEGIN;
-- Assertion for migration 412: registrar_envio covers zelle, efectivo and mexico.
-- Self-reverting; ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Cases:
--   a  a plan with clasica + recarga + zelle + mexico writes four recipients
--   b  a zelle part without its account is refused with faltantes, zero writes
CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990267' || lpad(p_n::text, 4, '0'), 'PRUEBA registrar envio svc ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

DO $$
DECLARE c record; v_r jsonb; v_plan jsonb; v_n int;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 412', 'https://assert.invalid/v412', 'assert', md5('assert-vigente-412'), 'confirmada');

  v_plan := '{"partes":[
      {"servicio":"clasica","monto_gyd":22400,"tarjeta":"9234123412344321","celular":"53821203","nombre":"PRUEBA Ana"},
      {"servicio":"recarga","monto_gyd":6200,"numeros_recarga":["55501234"]},
      {"servicio":"zelle","monto_gyd":13000,"zelle_cuenta":"ana@example.com","nombre":"PRUEBA Ana"},
      {"servicio":"mexico","monto_gyd":26000,"clabe":"012345678901234567","banco":"BBVA","nombre":"PRUEBA Luis"}
    ],"total_gyd":67600}'::jsonb;

  SELECT * INTO c FROM pg_temp.a_conv(1301);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert412-a');
  IF coalesce((v_r ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case a: the four-service plan was not written: %', v_r;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv AND b.status = 'vigente';
  IF v_n <> 4 THEN
    RAISE EXCEPTION 'case a: expected 4 recipients, found %', v_n;
  END IF;

  SELECT * INTO c FROM pg_temp.a_conv(1302);
  v_plan := jsonb_set(v_plan, '{partes,2,zelle_cuenta}', '""'::jsonb);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert412-b');
  IF coalesce((v_r ->> 'ok')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'case b: the zelle part without account was accepted: %', v_r;
  END IF;
  IF (v_r -> 'faltantes')::text NOT LIKE '%zelle%' THEN
    RAISE EXCEPTION 'case b: faltantes does not name zelle: %', v_r;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations o WHERE o.conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case b: the refused plan wrote % operations', v_n;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
