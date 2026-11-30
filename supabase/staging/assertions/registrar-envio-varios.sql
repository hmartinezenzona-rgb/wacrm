\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 423 (registrar_envio writes several recipients
-- of the same service).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 423 N', phones 5990423xxxx.
-- Cases:
--   G  two Zelle accounts in ONE plan from scratch: both are written, each
--      with its own USD amount, and no split plan is left (one service).
--   H  the production shape (2026-11-30, conv ebb1edc1): one Zelle recipient
--      already in force with 150 USD and a verified deposit; the plan splits
--      it into two people. Both end written, the existing account keeps its
--      slot with its new amount.
-- =====================================================================

CREATE FUNCTION pg_temp.r423_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990423' || lpad(p_n::text, 4, '0'), 'PRUEBA 423 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.r423_plan() RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('partes', jsonb_build_array(
           jsonb_build_object('servicio','zelle','monto_gyd',26000,'nombre','PRUEBA UNO','zelle_cuenta','prueba423uno@example.com'),
           jsonb_build_object('servicio','zelle','monto_gyd',13000,'nombre','PRUEBA DOS','zelle_cuenta','prueba423dos@example.com')));
$f$;

CREATE FUNCTION pg_temp.r423_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t423.fail', (coalesce(nullif(current_setting('t423.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_res jsonb; v_holder uuid; v_n int; v_sum numeric; v_u1 numeric; v_u2 numeric;
BEGIN
  -- G: two Zelle accounts in one plan, nothing registered before
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r423_conv(1);
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r423_plan(), 'agent:test423', 'exec423g');
  PERFORM pg_temp.r423_chk(coalesce((v_res ->> 'ok')::boolean, false), 'G ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*), sum(amount) INTO v_n, v_sum
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'zelle';
  PERFORM pg_temp.r423_chk(v_n = 2, 'G two Zelle recipients written (got ' || coalesce(v_n::text, 'null') || ')');
  v_u1 := _cerebro_usd_parte('zelle', 26000);
  v_u2 := _cerebro_usd_parte('zelle', 13000);
  PERFORM pg_temp.r423_chk(v_sum = v_u1 + v_u2, 'G the amounts are each part''s own (' || coalesce(v_sum::text, 'null') || ')');
  PERFORM pg_temp.r423_chk(NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado WHERE conversation_id = c_conv),
                           'G no split plan for a single service');

  -- H: one Zelle recipient already in force, the plan splits it into two
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r423_conv(2);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'deposit_verification', 'remesa', 'zelle', 39000, now())
  RETURNING id INTO v_holder;
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, zelle_account, name, position, amount, currency, status, block_index)
  VALUES (v_holder, 'zelle', 'prueba423dos@example.com', 'PRUEBA DOS', 1, 150, 'USD', 'vigente', 1);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('10990000423', 39000, 'GYD', 'PRUEBA', 'assertion 423', now(), v_holder, now());
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r423_plan(), 'agent:test423', 'exec423h');
  PERFORM pg_temp.r423_chk(coalesce((v_res ->> 'ok')::boolean, false), 'H ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*), sum(amount) INTO v_n, v_sum
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'zelle';
  PERFORM pg_temp.r423_chk(v_n = 2, 'H two Zelle recipients in force (got ' || coalesce(v_n::text, 'null') || ')');
  PERFORM pg_temp.r423_chk(v_sum = v_u1 + v_u2, 'H the split carries 100 + 50 (got ' || coalesce(v_sum::text, 'null') || ')');
  PERFORM pg_temp.r423_chk((SELECT amount FROM remittance_beneficiaries b
                             WHERE b.operation_id = v_holder AND b.status = 'vigente'
                               AND b.zelle_account = 'prueba423dos@example.com' LIMIT 1) = v_u2,
                           'H the existing account keeps its slot with 50');

  IF coalesce(nullif(current_setting('t423.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t423.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
