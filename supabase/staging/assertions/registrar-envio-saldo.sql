\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 435 (registrar_envio writes saldo movil).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 435 N', phones 5990435xxxx.
-- Cases:
--   A  one saldo part: 1,000 GYD and one Cuban mobile -> ok, the
--      operation is service_type saldo and the number is a 'recarga'
--      recipient (the 2026-12-02 shape, conversation bce2fd6b).
--   B  a saldo part with two numbers -> accepted, both registered on the
--      same operation (467: a saldo part may carry several mobiles).
--   C  a saldo part with a card -> refused (saldo never takes a card).
--   D  1,500 GYD -> refused (not a whole multiple of the package price).
-- =====================================================================

CREATE FUNCTION pg_temp.t435_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990435' || lpad(p_n::text, 4, '0'), 'PRUEBA 435 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.t435_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t435.fail', (coalesce(nullif(current_setting('t435.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  c record;
  v_res jsonb;
  v_n int;
  v_phone text;
  v_srv text;
  v_amt numeric;
BEGIN
  -- A: one saldo part is written end to end.
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t435_conv(1);
  PERFORM cerebro_declarar_servicio(c_conv, 'saldo', 'agent:test435', 1000);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','saldo','monto_gyd',1000,
                                  'numeros_recarga', jsonb_build_array('51731343')))),
             'agent:test435', 'exec435a');
  PERFORM pg_temp.t435_chk(coalesce((v_res ->> 'ok')::boolean, false), 'A ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT o.service_type, o.quoted_source_amount INTO v_srv, v_amt
    FROM remittance_operations o
   WHERE o.conversation_id = c_conv AND o.status NOT IN ('completed','cancelled')
   ORDER BY o.created_at DESC LIMIT 1;
  PERFORM pg_temp.t435_chk(v_srv = 'saldo', 'A operation is saldo (got ' || coalesce(v_srv,'null') || ')');
  PERFORM pg_temp.t435_chk(v_amt = 1000, 'A operation keeps 1,000 GYD (got ' || coalesce(v_amt::text,'null') || ')');
  SELECT count(*), max(b.phone) INTO v_n, v_phone
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'recarga';
  PERFORM pg_temp.t435_chk(v_n = 1 AND v_phone = '51731343',
                           'A one recarga recipient 51731343 (got ' || coalesce(v_n::text,'null') || '/' || coalesce(v_phone,'null') || ')');

  -- B: two numbers are accepted and both registered on the same operation (467).
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t435_conv(2);
  PERFORM cerebro_declarar_servicio(c_conv, 'saldo', 'agent:test435', 2000);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','saldo','monto_gyd',2000,
                                  'numeros_recarga', jsonb_build_array('51731343','51731344')))),
             'agent:test435', 'exec435b');
  PERFORM pg_temp.t435_chk(coalesce((v_res ->> 'ok')::boolean, false), 'B two numbers accepted (' || coalesce(v_res::text,'null') || ')');
  SELECT count(*), string_agg(b.phone, ',' ORDER BY b.phone) INTO v_n, v_phone
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'recarga';
  PERFORM pg_temp.t435_chk(v_n = 2 AND v_phone = '51731343,51731344',
                           'B both numbers registered (got ' || coalesce(v_n::text,'null') || '/' || coalesce(v_phone,'null') || ')');

  -- C: a card is refused.
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t435_conv(3);
  PERFORM cerebro_declarar_servicio(c_conv, 'saldo', 'agent:test435', 1000);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','saldo','monto_gyd',1000,
                                  'tarjeta','9205129911112222','numeros_recarga', jsonb_build_array('51731343')))),
             'agent:test435', 'exec435c');
  PERFORM pg_temp.t435_chk(NOT coalesce((v_res ->> 'ok')::boolean, true), 'C card refused (' || coalesce(v_res::text,'null') || ')');

  -- D: an amount that is not a whole number of packages is refused.
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t435_conv(4);
  PERFORM cerebro_declarar_servicio(c_conv, 'saldo', 'agent:test435', 1500);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','saldo','monto_gyd',1500,
                                  'numeros_recarga', jsonb_build_array('51731343')))),
             'agent:test435', 'exec435d');
  PERFORM pg_temp.t435_chk(NOT coalesce((v_res ->> 'ok')::boolean, true), 'D 1,500 GYD refused (' || coalesce(v_res::text,'null') || ')');

  IF coalesce(nullif(current_setting('t435.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t435.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
