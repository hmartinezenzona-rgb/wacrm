\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 424 (registrar_envio writes several recipients of
-- ANY service that can carry more than one).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 424 N', phones 5990424xxxx.
-- Cases:
--   I  two clasica cards in one plan -> two card slots, each with its amount.
--   J  two cash (efectivo_usd) deliveries -> positions 1 and 2.
--   K  two Mexico accounts -> two recipients.
--   L  two recarga numbers -> two numbers.
-- =====================================================================

CREATE FUNCTION pg_temp.r424_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990424' || lpad(p_n::text, 4, '0'), 'PRUEBA 424 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.r424_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t424.fail', (coalesce(nullif(current_setting('t424.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

CREATE FUNCTION pg_temp.r424_bienes(p_conv uuid, p_tipo text) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = p_conv AND b.status = 'vigente' AND b.beneficiary_type = p_tipo;
$f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_res jsonb; v_n int; v_sum numeric; v_u1 numeric; v_u2 numeric;
BEGIN
  -- I: two clasica cards in one plan
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r424_conv(1);
  v_res := cerebro_registrar_envio(c_conv, jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','clasica','monto_gyd',26000,'tarjeta','4111111111111111','celular','53820001'),
      jsonb_build_object('servicio','clasica','monto_gyd',13000,'tarjeta','4111111111111112','celular','53820002'))),
    'agent:test424', 'exec424i');
  PERFORM pg_temp.r424_chk(coalesce((v_res ->> 'ok')::boolean, false), 'I ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*), sum(amount) INTO v_n, v_sum
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente'
     AND b.beneficiary_type IN ('clasica', 'tropical', 'multiple_distribution', 'cuban_card');
  PERFORM pg_temp.r424_chk(v_n = 2, 'I two card slots (got ' || coalesce(v_n::text, 'null') || ')');
  v_u1 := _cerebro_usd_parte('clasica', 26000);
  v_u2 := _cerebro_usd_parte('clasica', 13000);
  PERFORM pg_temp.r424_chk(v_sum = v_u1 + v_u2, 'I each card with its amount (got ' || coalesce(v_sum::text, 'null') || ')');

  -- J: two cash deliveries
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r424_conv(2);
  v_res := cerebro_registrar_envio(c_conv, jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','efectivo_usd','monto_gyd',26000,'celular','53820003','direccion','CALLE UNO 1'),
      jsonb_build_object('servicio','efectivo_usd','monto_gyd',13000,'celular','53820004','direccion','CALLE DOS 2'))),
    'agent:test424', 'exec424j');
  PERFORM pg_temp.r424_chk(coalesce((v_res ->> 'ok')::boolean, false), 'J ok (' || coalesce(v_res::text, 'null') || ')');
  v_n := pg_temp.r424_bienes(c_conv, 'efectivo_usd');
  PERFORM pg_temp.r424_chk(v_n = 2, 'J two cash recipients (got ' || coalesce(v_n::text, 'null') || ')');

  -- K: two Mexico accounts
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r424_conv(3);
  v_res := cerebro_registrar_envio(c_conv, jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','mexico','monto_gyd',26000,'clabe','111111111111111111','banco','BBVA','nombre','PRUEBA MX UNO'),
      jsonb_build_object('servicio','mexico','monto_gyd',13000,'clabe','222222222222222222','banco','BBVA','nombre','PRUEBA MX DOS'))),
    'agent:test424', 'exec424k');
  PERFORM pg_temp.r424_chk(coalesce((v_res ->> 'ok')::boolean, false), 'K ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type IN ('mexico_cuenta', 'mexico_retiro');
  PERFORM pg_temp.r424_chk(v_n = 2, 'K two Mexico recipients (got ' || coalesce(v_n::text, 'null') || ')');

  -- L: two recarga numbers
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r424_conv(4);
  v_res := cerebro_registrar_envio(c_conv, jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','recarga','monto_gyd',13000,'numeros_recarga',jsonb_build_array('53820005')),
      jsonb_build_object('servicio','recarga','monto_gyd',13000,'numeros_recarga',jsonb_build_array('53820006')))),
    'agent:test424', 'exec424l');
  PERFORM pg_temp.r424_chk(coalesce((v_res ->> 'ok')::boolean, false), 'L ok (' || coalesce(v_res::text, 'null') || ')');
  v_n := pg_temp.r424_bienes(c_conv, 'recarga');
  PERFORM pg_temp.r424_chk(v_n = 2, 'L two recarga numbers (got ' || coalesce(v_n::text, 'null') || ')');

  IF coalesce(nullif(current_setting('t424.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t424.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
