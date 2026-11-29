\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 408: an over-deposit with declared parts is not an
-- incident.
-- Self-reverting: the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)' and the file closes with
-- ROLLBACK.
-- Synthetic fixtures only: contacts 'PRUEBA sobredeposito N', phones 5990263xxxx.
-- Cases:
--   a  a 28,600 GYD deposit on a recarga operation of 6,200 whose conversation
--      declares a clasica part and whose objective (22,400) sits on the clasica
--      operation: the recarga stays in deposit_verification, waiting for
--      repartir_envio, instead of going to incident
--   b  the same over-deposit with NO declared parts: still incident
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990263' || lpad(p_n::text, 4, '0'), 'PRUEBA sobredeposito ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_op(p_c record, p_status text, p_svc text, p_rail text, p_amt numeric)
RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), p_c.acc, p_c.conv, p_c.contact, p_status, p_svc, p_rail, 'GYD', p_amt, clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.a_registra(p_conv uuid, p_monto numeric, p_ref text)
RETURNS TABLE(deal_id uuid, accion text, es_revendedor boolean, sumado boolean)
LANGUAGE sql AS $f$
  SELECT * FROM cerebro_registrar_deposito(p_conv, p_monto, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751',
           'DEPOSITO: ' || to_char(p_monto, 'FM999,999') || ' GYD - EXITOSA' || chr(10) || 'Ref: ' || p_ref,
           'COMP-' || substr(md5(p_ref), 1, 20));
$f$;

CREATE FUNCTION pg_temp.a_verifica(p_conv uuid, p_monto numeric, p_ref text) RETURNS void
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (p_ref, p_monto, 'GYD', 'Osmany', 'test408', now());
  SELECT r.deal_id INTO v_id FROM pg_temp.a_registra(p_conv, p_monto, p_ref) r;
  PERFORM cerebro_cruzar_depositos(v_id, ARRAY[p_ref], ARRAY[p_monto],
            'f5cf87f8-b570-4d71-b6ea-a3cafd458c63', 'da7b3e24-9222-4150-8be8-d7f7378e16aa', '3cf01654-cd27-47c1-ac92-62abf5435751');
END $f$;

DO $$
DECLARE
  c     record;
  v_rec uuid;
  v_st  text;
  v_ref text;
  v_deal uuid;
BEGIN
  -- a: the customer's objective (22,400) is below the deposit (28,600) and the
  -- conversation declares a clasica part: the recarga waits for the split.
  SELECT * INTO c FROM pg_temp.a_conv(801);
  v_rec := pg_temp.a_op(c, 'collecting_information', 'recarga', NULL, 6200);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'agregar', '[{"servicio":"clasica","monto_gyd":22400}]'::jsonb, NULL, 'test', 1);

  v_ref := '10407000000001';
  INSERT INTO public.depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (v_ref, 28600, 'GYD', 'Osmany', 'test408', now());
  SELECT r.deal_id INTO v_deal FROM pg_temp.a_registra(c.conv, 28600, v_ref) r;
  UPDATE public.cerebro_objetivo_envio SET monto = 22400 WHERE conversation_id = c.conv;
  PERFORM public.cerebro_cruzar_depositos(v_deal, ARRAY[v_ref], ARRAY[28600],
            'f5cf87f8-b570-4d71-b6ea-a3cafd458c63', 'da7b3e24-9222-4150-8be8-d7f7378e16aa', '3cf01654-cd27-47c1-ac92-62abf5435751');

  SELECT status INTO v_st FROM public.remittance_operations WHERE id = v_rec;
  IF v_st IS DISTINCT FROM 'deposit_verification' THEN
    RAISE EXCEPTION 'case a: the over-deposit went to % instead of deposit_verification', v_st;
  END IF;

  -- b: the same over-deposit with NO declared parts: the old incident rule stands.
  SELECT * INTO c FROM pg_temp.a_conv(802);
  v_rec := pg_temp.a_op(c, 'collecting_information', 'recarga', NULL, 6200);

  v_ref := '10407000000002';
  INSERT INTO public.depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (v_ref, 28600, 'GYD', 'Osmany', 'test408', now());
  SELECT r.deal_id INTO v_deal FROM pg_temp.a_registra(c.conv, 28600, v_ref) r;
  UPDATE public.cerebro_objetivo_envio SET monto = 22400 WHERE conversation_id = c.conv;
  PERFORM public.cerebro_cruzar_depositos(v_deal, ARRAY[v_ref], ARRAY[28600],
            'f5cf87f8-b570-4d71-b6ea-a3cafd458c63', 'da7b3e24-9222-4150-8be8-d7f7378e16aa', '3cf01654-cd27-47c1-ac92-62abf5435751');

  SELECT status INTO v_st FROM public.remittance_operations WHERE id = v_rec;
  IF v_st IS DISTINCT FROM 'incident' THEN
    RAISE EXCEPTION 'case b: an over-deposit with no parts went to % instead of incident', v_st;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;

ROLLBACK;
