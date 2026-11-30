\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 425 (the quote rules the service total, never one part).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 425 N', phones 5990425xxxx.
-- Cases:
--   M  quote 28,600 GYD and a plan of 13,000 + 15,600 -> 50 + 60 USD (the production
--      shape of 2026-11-30, operation a15ac590), operation quoted 28,600.
--   N  quote 28,600 and parts that do not add up (13,000 + 13,000) -> refused with
--      faltantes and nothing written.
-- =====================================================================

CREATE FUNCTION pg_temp.r425_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990425' || lpad(p_n::text, 4, '0'), 'PRUEBA 425 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.r425_quote(p_conv uuid, p_gyd numeric) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO tool_execution_log (id, idempotency_key, tool_name, execution_id, conversation_id, arguments, outcome, created_at)
  VALUES (gen_random_uuid(), 'assert425-' || gen_random_uuid()::text, 'calcular_usd', 'exec425',
          p_conv, jsonb_build_array(p_gyd, 'zelle'), 'zelle', now());
END $f$;

CREATE FUNCTION pg_temp.r425_plan(p_a numeric, p_b numeric) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('partes', jsonb_build_array(
           jsonb_build_object('servicio','zelle','monto_gyd',p_a,'nombre','PRUEBA UNO','zelle_cuenta','prueba425uno@example.com'),
           jsonb_build_object('servicio','zelle','monto_gyd',p_b,'nombre','PRUEBA DOS','zelle_cuenta','prueba425dos@example.com')));
$f$;

CREATE FUNCTION pg_temp.r425_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t425.fail', (coalesce(nullif(current_setting('t425.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_res jsonb; v_n int; v_sum numeric; v_u1 numeric; v_u2 numeric;
BEGIN
  -- M: the quote is the total, each part keeps its own amount
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r425_conv(1);
  PERFORM pg_temp.r425_quote(c_conv, 28600);
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r425_plan(13000, 15600), 'agent:test425', 'exec425m');
  PERFORM pg_temp.r425_chk(coalesce((v_res ->> 'ok')::boolean, false), 'M ok (' || coalesce(v_res::text, 'null') || ')');
  SELECT count(*), sum(amount) INTO v_n, v_sum
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c_conv AND b.status = 'vigente' AND b.beneficiary_type = 'zelle';
  v_u1 := _cerebro_usd_parte('zelle', 13000);
  v_u2 := _cerebro_usd_parte('zelle', 15600);
  PERFORM pg_temp.r425_chk(v_n = 2, 'M two Zelle recipients (got ' || coalesce(v_n::text, 'null') || ')');
  PERFORM pg_temp.r425_chk(v_sum = v_u1 + v_u2, 'M 50 + 60, not 110 + 110 (got ' || coalesce(v_sum::text, 'null') || ')');
  PERFORM pg_temp.r425_chk((SELECT quoted_source_amount FROM remittance_operations
                             WHERE conversation_id = c_conv AND cerebro_riel_op(id) = 'zelle' LIMIT 1) = 28600,
                           'M the operation keeps the 28,600 quote');

  -- N: parts that do not add up to the quote are refused, nothing written
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r425_conv(2);
  PERFORM pg_temp.r425_quote(c_conv, 28600);
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r425_plan(13000, 13000), 'agent:test425', 'exec425n');
  PERFORM pg_temp.r425_chk(NOT coalesce((v_res ->> 'ok')::boolean, true), 'N refused (' || coalesce(v_res::text, 'null') || ')');
  PERFORM pg_temp.r425_chk((v_res ->> 'faltantes')::text LIKE '%cotizacion%', 'N names the quote');
  PERFORM pg_temp.r425_chk(NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                                         JOIN remittance_operations o ON o.id = b.operation_id
                                        WHERE o.conversation_id = c_conv), 'N nothing written');

  IF coalesce(nullif(current_setting('t425.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t425.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
