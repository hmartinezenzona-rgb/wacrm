\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- M7 replay: the real production shapes that the service redesign fixes.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA replay N', phones 5990253xxxx.
-- Cases (named after the production conversation they replay):
--   a  1232671b: the customer writes "recarga" with a Cuban mobile while a
--      remesa is open. The auto path no longer writes that mobile as a
--      cuban_card recipient; once the recarga is declared, the number lands
--      on a recarga operation.
--   b  4afda26a: a mixed send with cash and a card. The card recipient lands
--      on the card operation, the cash recipient on the cash operation, and a
--      card write aimed at the cash operation writes nothing.
--   c  the cash rejections: the cash writer refuses a card operation, the
--      agent declares cash, the rail change is applied and then the cash
--      writer succeeds.
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA replay ' || p_n, v_acc)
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

CREATE FUNCTION pg_temp.a_vig(p_op uuid, p_type text) RETURNS integer
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM remittance_beneficiaries b
   WHERE b.operation_id = p_op AND b.status = 'vigente' AND b.beneficiary_type = p_type;
$f$;

DO $$
DECLARE
  c        record;
  c2       record;
  c3       record;
  v_op     uuid;
  v_card   uuid;
  v_act    text;
  v_r      jsonb;
  v_cash   jsonb;
  v_n      integer;
  v_e      jsonb;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE M7', 'https://assert.invalid/vm7', 'assert', md5('assert-vigente-m7'), 'confirmada');

  -- a (1232671b): the recarga text never becomes a cuban_card recipient.
  SELECT * INTO c FROM pg_temp.a_conv(701);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', NULL, 0);
  SELECT x.accion INTO v_act
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55599180', '', '', 'replay-a',
                                           'recarga 55599180') x;
  IF v_act IS NULL OR v_act NOT LIKE '%no esta declarada%' THEN
    RAISE EXCEPTION 'case a: the text was not refused: %', v_act;
  END IF;
  IF pg_temp.a_vig(v_op, 'cuban_card') <> 0 THEN
    RAISE EXCEPTION 'case a: the mobile was written as a cuban_card recipient';
  END IF;
  PERFORM cerebro_declarar_servicio(c.conv, 'recarga', 'agent:test');
  SELECT x.accion INTO v_act
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55599180', '', '', 'replay-a2',
                                           'recarga 55599180') x;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c.conv AND o.service_type = 'recarga' AND b.beneficiary_type = 'recarga';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case a: the declared recarga holds % numbers instead of 1', v_n;
  END IF;
  IF pg_temp.a_vig(v_op, 'cuban_card') <> 0 THEN
    RAISE EXCEPTION 'case a: the declared recarga still wrote a cuban_card recipient';
  END IF;

  -- b (4afda26a): a mixed send with cash and a card keeps each recipient on its operation.
  SELECT * INTO c2 FROM pg_temp.a_conv(702);
  v_op := pg_temp.a_op(c2, 'collecting_information', 'remesa', 'efectivo_usd', 0);
  PERFORM cerebro_declarar_servicio(c2.conv, 'efectivo_usd', 'agent:test');
  v_r := cerebro_aplicar_servicio(c2.conv, 'cuban_card', 'agregar', 'agent:agregar_servicio', NULL, 15000);
  IF coalesce((v_r ->> 'aplicado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case b: the card part was not added: %', v_r - 'operaciones';
  END IF;
  SELECT id INTO v_card FROM remittance_operations o
   WHERE o.conversation_id = c2.conv AND cerebro_riel_op(o.id) = 'cuban_card'
     AND o.status NOT IN ('completed', 'cancelled') LIMIT 1;
  IF v_card IS NULL THEN
    RAISE EXCEPTION 'case b: no card operation was opened';
  END IF;

  PERFORM cerebro_guardar_beneficiario(c2.conv, '', '1234567890123456', '52902365', 'replay-b', NULL, 'gestionar_beneficiario');
  IF pg_temp.a_vig(v_card, 'cuban_card') <> 1 THEN
    RAISE EXCEPTION 'case b: the card recipient did not land on the card operation';
  END IF;
  IF pg_temp.a_vig(v_op, 'cuban_card') <> 0 THEN
    RAISE EXCEPTION 'case b: the card recipient landed on the cash operation';
  END IF;

  v_cash := crm_registrar_datos_entrega_efectivo(c2.conv, '52994754', 'Calle 1', 'wamid-replay', 'Elena D', 1, 100);
  IF coalesce((v_cash ->> 'ok')::boolean, (v_cash ->> 'changed')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case b: the cash recipient was not accepted: %', v_cash;
  END IF;
  IF pg_temp.a_vig(v_op, 'efectivo_usd') <> 1 THEN
    RAISE EXCEPTION 'case b: the cash recipient did not land on the cash operation';
  END IF;

  -- a card write aimed at the cash operation writes nothing.
  PERFORM cerebro_guardar_beneficiario(c2.conv, '', '9999888877776666', '53691208', 'replay-b2', v_op, 'gestionar_beneficiario');
  IF pg_temp.a_vig(v_op, 'cuban_card') <> 0 THEN
    RAISE EXCEPTION 'case b: a cuban_card recipient was written on the cash operation';
  END IF;

  -- c (the cash rejections): declaring cash turns the rail and the writer accepts it.
  SELECT * INTO c3 FROM pg_temp.a_conv(703);
  v_op := pg_temp.a_op(c3, 'collecting_information', 'remesa', 'cuban_card', 0);
  -- The cash writer has no cash operation to write to: it refuses (the live guard raises).
  BEGIN
    v_cash := crm_registrar_datos_entrega_efectivo(c3.conv, '52994754', 'Calle 1', 'wamid-replay2', 'Elena D', 1, 100);
    RAISE EXCEPTION 'case c: the cash writer accepted a card operation: %', v_cash;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM LIKE 'case c:%' THEN RAISE; END IF;
  END;
  IF pg_temp.a_vig(v_op, 'efectivo_usd') <> 0 THEN
    RAISE EXCEPTION 'case c: the refused cash write left a cash recipient';
  END IF;
  v_r := cerebro_aplicar_servicio(c3.conv, 'efectivo_usd', 'cambiar', 'agent:cambiar_servicio', NULL);
  IF coalesce((v_r ->> 'aplicado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case c: the declared cash was not applied: %', v_r - 'operaciones';
  END IF;
  IF (SELECT cerebro_riel_op(v_op)) IS DISTINCT FROM 'efectivo_usd' THEN
    RAISE EXCEPTION 'case c: the rail is % instead of efectivo_usd', cerebro_riel_op(v_op);
  END IF;
  v_cash := crm_registrar_datos_entrega_efectivo(c3.conv, '52994754', 'Calle 1', 'wamid-replay3', 'Elena D', 1, 100);
  IF pg_temp.a_vig(v_op, 'efectivo_usd') <> 1 THEN
    RAISE EXCEPTION 'case c: the cash recipient was still not accepted: %', v_cash;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
