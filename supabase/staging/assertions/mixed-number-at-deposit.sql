\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 410: a deposit does not harvest recarga numbers from
-- the text in a mixed send.
-- Self-reverting: the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)' and the file closes with
-- ROLLBACK.
-- Synthetic fixtures only: contacts 'PRUEBA numeros deposito N', phones 5990265xxxx.
-- Cases:
--   a  two open rails (clasica 22,400 + recarga 6,200): the deposit text carries
--      a second Cuban mobile and it is NOT registered as a recarga number
--   b  a single recarga: the same text mobile IS registered (old path)
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990265' || lpad(p_n::text, 4, '0'), 'PRUEBA numeros deposito ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_op(p_c record, p_svc text, p_rail text, p_amt numeric)
RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), p_c.acc, p_c.conv, p_c.contact, 'collecting_information', p_svc, p_rail, 'GYD', p_amt, clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

DO $$
DECLARE
  c     record;
  v_rec uuid;
  v_ref text;
  v_n   integer;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 410', 'https://assert.invalid/v410', 'assert', md5('assert-vigente-410'), 'confirmada');

  -- a: mixed send: the text mobile is not harvested.
  SELECT * INTO c FROM pg_temp.a_conv(1001);
  PERFORM pg_temp.a_op(c, 'remesa', 'clasica', 22400);
  v_rec := pg_temp.a_op(c, 'recarga', NULL, 6200);
  INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text, created_at)
  VALUES (c.conv, 'customer', 'text', 'el otro numero es 54677612', now());
  v_ref := '10407000000101';
  INSERT INTO public.depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (v_ref, 28600, 'GYD', 'Osmany', 'test410', now());
  PERFORM public.cerebro_registrar_deposito(c.conv, 28600, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751',
    'DEPOSITO: 28,600 GYD - EXITOSA' || chr(10) || 'Ref: ' || v_ref || chr(10) || 'el otro numero es 54677612', 'COMP-410A');
  SELECT count(*) INTO v_n FROM public.remittance_beneficiaries b
   WHERE b.operation_id = v_rec AND b.beneficiary_type = 'recarga';
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case a: the mixed send harvested % recarga number(s) from the text', v_n;
  END IF;

  -- b: a single recarga: the text mobile is registered.
  SELECT * INTO c FROM pg_temp.a_conv(1002);
  v_rec := pg_temp.a_op(c, 'recarga', NULL, 6200);
  INSERT INTO public.messages (conversation_id, sender_type, content_type, content_text, created_at)
  VALUES (c.conv, 'customer', 'text', 'el numero es 54677612', now());
  v_ref := '10407000000102';
  INSERT INTO public.depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (v_ref, 28600, 'GYD', 'Osmany', 'test410', now());
  PERFORM public.cerebro_registrar_deposito(c.conv, 28600, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751',
    'DEPOSITO: 28,600 GYD - EXITOSA' || chr(10) || 'Ref: ' || v_ref || chr(10) || 'el numero es 54677612', 'COMP-410B');
  SELECT count(*) INTO v_n FROM public.remittance_beneficiaries b
   WHERE b.operation_id = v_rec AND b.beneficiary_type = 'recarga';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case b: the single recarga registered % numbers instead of 1', v_n;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
