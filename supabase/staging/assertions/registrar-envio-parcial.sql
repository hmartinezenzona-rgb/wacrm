\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 426 (registrar_envio accepts partial data).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 426 N', phones 5990426xxxx.
-- Cases:
--   O  a Zelle part without monto_gyd, with one open operation already carrying
--      26,000 GYD -> the amount is taken from the operation and the recipient is
--      written (the card+phone turn of 2026-11-30 21:29, execution 902392).
--   P  a card reparto of two slots where only the first has an amount -> both cards
--      are written and the answer is ok (the slot without amount stays pending).
--   Q  a lone card part without amount, no operation and no quote -> refused with
--      "falta el monto", nothing written.
-- =====================================================================

CREATE FUNCTION pg_temp.r426_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990426' || lpad(p_n::text, 4, '0'), 'PRUEBA 426 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.r426_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t426.fail', (coalesce(nullif(current_setting('t426.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_res jsonb; v_n int; v_m numeric; v_op numeric;
BEGIN
  -- O: the money is already on the operation; the part brings only the recipient
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r426_conv(1);
  PERFORM cerebro_declarar_servicio(c_conv, 'zelle', 'agent:test426', 26000);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','zelle','nombre','PRUEBA UNO','zelle_cuenta','prueba426uno@example.com'))),
             'agent:test426', 'exec426o');
  PERFORM pg_temp.r426_chk(coalesce((v_res ->> 'ok')::boolean, false), 'O ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*), max(b.amount) INTO v_n, v_m
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'zelle';
  PERFORM pg_temp.r426_chk(v_n = 1, 'O one Zelle recipient (got ' || coalesce(v_n::text, 'null') || ')');
  PERFORM pg_temp.r426_chk(v_m = _cerebro_usd_parte('zelle', 26000),
                           'O the recipient takes the operation amount (got ' || coalesce(v_m::text, 'null') || ')');
  SELECT quoted_source_amount INTO v_op FROM remittance_operations
   WHERE conversation_id = c_conv AND cerebro_riel_op(id) = 'zelle' AND status NOT IN ('completed','cancelled') LIMIT 1;
  PERFORM pg_temp.r426_chk(v_op = 26000, 'O the operation keeps 26,000 (got ' || coalesce(v_op::text, 'null') || ')');

  -- P: a card reparto with one slot still without amount
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r426_conv(2);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','cuban_card','monto_gyd',13000,
                                  'tarjeta','9205129911112222','celular','55990011'),
               jsonb_build_object('servicio','cuban_card',
                                  'tarjeta','9205129933334444','celular','55990022'))),
             'agent:test426', 'exec426p');
  PERFORM pg_temp.r426_chk(coalesce((v_res ->> 'ok')::boolean, false), 'P ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*) INTO v_n
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente'
     AND b.card_number IN ('9205129911112222','9205129933334444');
  PERFORM pg_temp.r426_chk(v_n = 2, 'P both cards written (got ' || coalesce(v_n::text, 'null') || ')');

  -- Q: a lone card part without amount cannot be completed
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r426_conv(3);
  v_res := cerebro_registrar_envio(c_conv,
             jsonb_build_object('partes', jsonb_build_array(
               jsonb_build_object('servicio','cuban_card','tarjeta','9205129955556666'))),
             'agent:test426', 'exec426q');
  PERFORM pg_temp.r426_chk(NOT coalesce((v_res ->> 'ok')::boolean, true), 'Q refused (' || coalesce(v_res::text, 'null') || ')');
  PERFORM pg_temp.r426_chk((v_res ->> 'faltantes')::text LIKE '%falta el monto%', 'Q names the missing amount');
  PERFORM pg_temp.r426_chk(NOT EXISTS (SELECT 1 FROM remittance_operations o WHERE o.conversation_id = c_conv
                                        AND EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = o.id)),
                           'Q nothing written');

  IF coalesce(nullif(current_setting('t426.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t426.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
