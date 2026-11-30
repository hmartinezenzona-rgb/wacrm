\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 419 (ONE writer: registrar_envio leaves the plan)
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 419 N', phones 5990419xxxx.
-- Cases:
--   A  Zelle + clasica with quotes 13,000 / 15,600 and a plan that carries the
--      WRONG numbers (23,400 / 5,200): the quote wins, both operations get the
--      quoted amounts and the planned split is left by this same call.
--   B  the deposit was verified before the plan: the same call applies the
--      plan (one mixed group, 13,000 / 15,600).
--   C  a single part leaves no plan.
--   D  a part with no quote and no amount is refused with faltantes.
-- =====================================================================

CREATE FUNCTION pg_temp.r_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990419' || lpad(p_n::text, 4, '0'), 'PRUEBA 419 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.r_plan(p_z numeric, p_c numeric) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT jsonb_build_object('partes', jsonb_build_array(
           jsonb_build_object('servicio','zelle','monto_gyd',p_z,'nombre','PRUEBA ZELLE','zelle_cuenta','prueba419@example.com'),
           jsonb_build_object('servicio','clasica','monto_gyd',p_c,'tarjeta','4111111111111111','celular','53820003')),
         'total_gyd', p_z + p_c);
$f$;

CREATE FUNCTION pg_temp.r_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t419.fail', (coalesce(nullif(current_setting('t419.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_res jsonb; v_holder uuid; v_plan jsonb; v_mz numeric; v_mc numeric;
BEGIN
  -- A: wrong numbers in the plan, quotes win, plan is left
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r_conv(1);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec419a', 13000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec419a', 15600);
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r_plan(23400, 5200), 'agent:test419', 'exec419a');
  PERFORM pg_temp.r_chk(coalesce((v_res ->> 'ok')::boolean, false), 'A ok');
  PERFORM pg_temp.r_chk((SELECT quoted_source_amount FROM remittance_operations
                          WHERE conversation_id = c_conv AND cerebro_riel_op(id) = 'zelle') = 13000, 'A zelle 13,000');
  PERFORM pg_temp.r_chk((SELECT quoted_source_amount FROM remittance_operations
                          WHERE conversation_id = c_conv AND cerebro_riel_op(id) = 'clasica') = 15600, 'A clasica 15,600');
  SELECT pl.partes INTO v_plan FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = c_conv;
  PERFORM pg_temp.r_chk(v_plan IS NOT NULL, 'A the plan exists');
  SELECT (e ->> 'monto_gyd')::numeric INTO v_mz FROM jsonb_array_elements(v_plan) e WHERE e ->> 'servicio' = 'zelle';
  SELECT (e ->> 'monto_gyd')::numeric INTO v_mc FROM jsonb_array_elements(v_plan) e WHERE e ->> 'servicio' = 'clasica';
  PERFORM pg_temp.r_chk(v_mz = 13000 AND v_mc = 15600, 'A the plan carries the quotes');
  PERFORM pg_temp.r_chk((SELECT count(*) FROM remittance_operations WHERE conversation_id = c_conv AND mixed_group_id IS NOT NULL) = 0,
                        'A no group without a deposit');

  -- E: the resolved state carries the quote, never the minimum (420)
  SELECT coalesce(e ->> 'monto', e ->> 'monto_gyd')::numeric INTO v_mc
    FROM jsonb_array_elements((SELECT partes FROM cerebro_servicio_resuelto WHERE conversation_id = c_conv)) e
   WHERE e ->> 'servicio' = 'clasica' LIMIT 1;
  PERFORM pg_temp.r_chk(v_mc = 15600, 'E the state carries 15,600, not the minimum (got ' || coalesce(v_mc::text, 'null') || ')');
  -- 422: the post-turn producer (the 'ninguna' shape) must not lose the amount
  PERFORM cerebro_verificar_coherencia_servicio(c_conv, 'exec419e');
  SELECT coalesce(e ->> 'monto', e ->> 'monto_gyd')::numeric INTO v_mc
    FROM jsonb_array_elements((SELECT partes FROM cerebro_servicio_resuelto WHERE conversation_id = c_conv)) e
   WHERE e ->> 'servicio' = 'clasica' LIMIT 1;
  PERFORM pg_temp.r_chk(v_mc = 15600, 'E2 after the turn the state still carries 15,600 (got ' || coalesce(v_mc::text, 'null') || ')');

  -- B: deposit verified before the plan -> the same call applies it
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r_conv(2);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'deposit_verification', 'remesa', NULL, 28600, now())
  RETURNING id INTO v_holder;
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, zelle_account, name, position)
  VALUES (v_holder, 'zelle', 'prueba419@example.com', 'PRUEBA ZELLE B', 1);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('10990000419', 28600, 'GYD', 'PRUEBA', 'assertion 419', now(), v_holder, now());
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec419b', 13000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec419b', 15600);
  v_res := cerebro_registrar_envio(c_conv, pg_temp.r_plan(23400, 5200), 'agent:test419', 'exec419b');
  PERFORM pg_temp.r_chk(coalesce((v_res ->> 'plan_aplicado')::boolean, false), 'B plan applied');
  PERFORM pg_temp.r_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_holder) = 13000, 'B holder keeps 13,000');
  PERFORM pg_temp.r_chk((SELECT quoted_source_amount FROM remittance_operations
                          WHERE conversation_id = c_conv AND cerebro_riel_op(id) = 'clasica') = 15600, 'B clasica 15,600');
  PERFORM pg_temp.r_chk((SELECT count(DISTINCT mixed_group_id) FROM remittance_operations
                          WHERE conversation_id = c_conv AND mixed_group_id IS NOT NULL) = 1, 'B one mixed group');

  -- C: a single part leaves no plan
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r_conv(3);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec419c', 13000);
  v_res := cerebro_registrar_envio(c_conv,
    jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','zelle','monto_gyd',13000,'nombre','PRUEBA ZELLE C','zelle_cuenta','prueba419c@example.com'))),
    'agent:test419', 'exec419c');
  PERFORM pg_temp.r_chk(coalesce((v_res ->> 'ok')::boolean, false), 'C ok');
  PERFORM pg_temp.r_chk(NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado WHERE conversation_id = c_conv), 'C no plan');

  -- D: a part with no quote and no amount is refused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r_conv(4);
  v_res := cerebro_registrar_envio(c_conv,
    jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','clasica','tarjeta','4111111111111111','celular','53820004'))),
    'agent:test419', 'exec419d');
  PERFORM pg_temp.r_chk(NOT coalesce((v_res ->> 'ok')::boolean, true), 'D refused');
  PERFORM pg_temp.r_chk((v_res ->> 'faltantes')::text LIKE '%monto%', 'D names the missing amount');

  -- F: a name the model sends on the clasica part is never stored (421)
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.r_conv(5);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec419f', 13000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec419f', 15600);
  v_res := cerebro_registrar_envio(c_conv, jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','zelle','monto_gyd',13000,'nombre','PRUEBA ZELLE','zelle_cuenta','prueba419f@example.com'),
      jsonb_build_object('servicio','clasica','monto_gyd',15600,'nombre','PRUEBA NOMBRE','tarjeta','4111111111111111','celular','53820005'))),
    'agent:test419', 'exec419f');
  PERFORM pg_temp.r_chk(coalesce((v_res ->> 'ok')::boolean, false), 'F ok');
  PERFORM pg_temp.r_chk(coalesce((SELECT b.name FROM remittance_beneficiaries b
                                    JOIN remittance_operations o ON o.id = b.operation_id
                                   WHERE o.conversation_id = c_conv AND b.beneficiary_type = 'clasica'
                                     AND b.status = 'vigente' LIMIT 1), '') = '',
                        'F no name on the clasica part');

  IF coalesce(nullif(current_setting('t419.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t419.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
