\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 418 (the agreed amount of every part comes from
-- the quote the bot already gave, recorded in SQL).
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA 418 N', phones 5990418xxxx.
-- Cases:
--   A  production shape (Zelle 50 USD + clasica 60 USD): quotes 13,000 and
--      15,600; two open operations without amount; repartir_envio called with
--      the WRONG numbers (zelle 23400, clasica 5200). The recorded amounts win:
--      the plan carries 13,000 / 15,600 and the operations get them.
--   B  a person's amount (quoted_source_amount > 0, not agreed) is never
--      overwritten by a quote.
--   C  quotes older than the last closed send do not count.
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990418' || lpad(p_n::text, 4, '0'), 'PRUEBA 418 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_op(p_acc uuid, p_conv uuid, p_ct uuid, p_dm text, p_cuoted numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, quoted_source_amount, created_at)
  VALUES (p_acc, p_conv, p_ct, 'collecting_information', 'remesa', p_dm, p_cuoted, now())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.a_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t418.fail', (coalesce(nullif(current_setting('t418.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_zelle uuid; v_clasica uuid; v_plan jsonb; v_mz numeric; v_mc numeric; v_op uuid;
BEGIN
  -- A: the production shape, caller numbers wrong
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(1);
  v_zelle := pg_temp.a_op(c_acc, c_conv, c_ct, NULL, 0);
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, zelle_account, name, position)
  VALUES (v_zelle, 'zelle', 'prueba418@example.com', 'PRUEBA ZELLE', 1);
  v_clasica := pg_temp.a_op(c_acc, c_conv, c_ct, 'clasica', 0);
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, card_number, phone, position)
  VALUES (v_clasica, 'clasica', '4111111111111111', '53820001', 1);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec418a', 13000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec418a', 15600);

  PERFORM cerebro_repartir_envio(c_conv, 'zelle 23400, clasica 5200', 'exec418a');

  SELECT pl.partes INTO v_plan FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = c_conv;
  PERFORM pg_temp.a_chk(v_plan IS NOT NULL, 'A the plan exists');
  SELECT (e ->> 'monto_gyd')::numeric INTO v_mz FROM jsonb_array_elements(v_plan) e WHERE e ->> 'servicio' = 'zelle' LIMIT 1;
  SELECT (e ->> 'monto_gyd')::numeric INTO v_mc FROM jsonb_array_elements(v_plan) e WHERE e ->> 'servicio' = 'clasica' LIMIT 1;
  PERFORM pg_temp.a_chk(v_mz = 13000, 'A zelle keeps 13,000 (got ' || coalesce(v_mz::text, 'null') || ')');
  PERFORM pg_temp.a_chk(v_mc = 15600, 'A clasica keeps 15,600 (got ' || coalesce(v_mc::text, 'null') || ')');
  PERFORM pg_temp.a_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_clasica) = 15600,
                        'A the clasica operation carries 15,600');
  PERFORM pg_temp.a_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_zelle) = 13000,
                        'A the zelle operation carries 13,000');

  -- D: production shape with the verified deposit already on the Zelle holder.
  -- The caller sends the same wrong numbers; the holder's share is the remainder.
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(4);
  v_zelle := pg_temp.a_op(c_acc, c_conv, c_ct, NULL, 0);
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, zelle_account, name, position)
  VALUES (v_zelle, 'zelle', 'prueba418d@example.com', 'PRUEBA ZELLE D', 1);
  v_clasica := pg_temp.a_op(c_acc, c_conv, c_ct, 'clasica', 0);
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, card_number, phone, position)
  VALUES (v_clasica, 'clasica', '4111111111111111', '53820002', 1);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'zelle', 'exec418d', 13000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec418d', 15600);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('10990000418', 28600, 'GYD', 'PRUEBA', 'assertion 418', now(), v_zelle, now());

  PERFORM cerebro_repartir_envio(c_conv, 'zelle 23400, clasica 5200', 'exec418d');

  PERFORM pg_temp.a_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_zelle) = 13000,
                        'D the holder keeps its remainder 13,000');
  PERFORM pg_temp.a_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_clasica) = 15600,
                        'D the clasica operation carries 15,600');
  PERFORM pg_temp.a_chk((SELECT count(DISTINCT mixed_group_id) FROM remittance_operations
                          WHERE id IN (v_zelle, v_clasica) AND mixed_group_id IS NOT NULL) = 1,
                        'D both operations are one mixed group');

  -- B: a person's amount is never overwritten
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(2);
  v_op := pg_temp.a_op(c_acc, c_conv, c_ct, 'clasica', 20000);
  PERFORM cerebro_registrar_via_cotizada(c_conv, 'calcular_usd', 'clasica', 'exec418b', 15600);
  PERFORM _cerebro_sembrar_montos_cotizados(c_conv);
  PERFORM pg_temp.a_chk((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_op) = 20000,
                        'B a person''s amount survives');

  -- C: quotes older than the last closed send do not count
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(3);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'collecting_information', 'remesa', 'clasica', 15600, now() - interval '2 hours');
  PERFORM set_config('wacrm.origin', 'admin', true);
  UPDATE remittance_operations SET status = 'cancelled', cancelled_at = now() - interval '1 hour',
                                   status_changed_at = now() - interval '1 hour'
   WHERE conversation_id = c_conv AND status = 'collecting_information';
  v_op := pg_temp.a_op(c_acc, c_conv, c_ct, 'clasica', 0);
  INSERT INTO tool_execution_log (idempotency_key, tool_name, execution_id, conversation_id, arguments, outcome, created_at)
  VALUES ('exec418c:cotizar', 'calcular_usd', 'exec418c', c_conv, jsonb_build_array(15600, 'clasica'), 'clasica',
          now() - interval '2 hours');
  PERFORM _cerebro_sembrar_montos_cotizados(c_conv);
  PERFORM pg_temp.a_chk(coalesce((SELECT quoted_source_amount FROM remittance_operations WHERE id = v_op), 0) = 0,
                        'C an old quote is ignored');

  IF coalesce(nullif(current_setting('t418.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t418.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
