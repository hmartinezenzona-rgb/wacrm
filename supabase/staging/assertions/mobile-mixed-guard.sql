\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 409: a bare mobile in a mixed send is not a recarga
-- number.
-- Self-reverting: the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)' and the file closes with
-- ROLLBACK.
-- Synthetic fixtures only: contacts 'PRUEBA numero mixto N', phones 5990264xxxx.
-- Cases:
--   a  with declared parts, a bare mobile is not registered: the tool answers
--      that the agent decides the part, and no beneficiary is written
--   b  the same mobile with no declared parts (single recarga): the old path
--      registers it on the recarga
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990264' || lpad(p_n::text, 4, '0'), 'PRUEBA numero mixto ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

DO $$
DECLARE
  c    record;
  v_a  text;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 409', 'https://assert.invalid/v409', 'assert', md5('assert-vigente-409'), 'confirmada');

  -- a: declared parts: the bare mobile is not taken.
  SELECT * INTO c FROM pg_temp.a_conv(901);
  INSERT INTO public.remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), c.acc, c.conv, c.contact, 'collecting_information', 'recarga', NULL, 'GYD', 6200, clock_timestamp()),
         (gen_random_uuid(), c.acc, c.conv, c.contact, 'collecting_information', 'remesa', 'clasica', 'GYD', 22400, clock_timestamp());

  SELECT x.accion INTO v_a
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '53456789', '', '', 'exec409-a', 'aqui va el 53456789') x;
  IF v_a IS NULL OR v_a NOT LIKE '%envio mixto%' THEN
    RAISE EXCEPTION 'case a: the bare mobile was not stopped: %', v_a;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = c.conv) THEN
    RAISE EXCEPTION 'case a: a beneficiary was written for the bare mobile';
  END IF;

  -- b: no declared parts: the single recarga keeps taking the number.
  SELECT * INTO c FROM pg_temp.a_conv(902);
  PERFORM public.cerebro_declarar_servicio(c.conv, 'recarga', 'agent:test');
  PERFORM cerebro_guardar_beneficiario_auto(c.conv, '', '53456789', '', '', 'exec409-b', 'aqui va el 53456789');
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = c.conv AND b.beneficiary_type = 'recarga') THEN
    RAISE EXCEPTION 'case b: the single recarga did not take the number';
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
