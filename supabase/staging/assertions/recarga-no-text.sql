\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 406: a recarga is never inferred from the text.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA no texto N', phones 5990253xxxx.
-- Cases:
--   a  the text asks for a recarga and carries one Cuban mobile, with no
--      declaration and nothing open: the refusal is returned and zero rows are
--      written (no operation, no beneficiary, no declaration)
--   b  the same text with two mobiles: still refused, still zero rows (a bare
--      mobile never becomes a cuban_card recipient)
--   c  with a declared recarga the write lands on a recarga, never on a
--      cuban_card
--   d  with an open recarga the number is registered on it
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA no texto ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_counts(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM remittance_operations o WHERE o.conversation_id = p_conv) || '/' ||
         (SELECT count(*) FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
           WHERE o.conversation_id = p_conv) || '/' ||
         (SELECT count(*) FROM cerebro_servicio_declarado d WHERE d.conversation_id = p_conv);
$f$;

DO $$
DECLARE
  c    record;
  v_a  text;
  v_id uuid;
  v_n  integer;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 406', 'https://assert.invalid/v406', 'assert', md5('assert-vigente-406'), 'confirmada');

  -- a: the text asks for a recarga; nothing is declared and nothing is open.
  SELECT * INTO c FROM pg_temp.a_conv(601);
  SELECT x.deal_id, x.accion INTO v_id, v_a
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55501234', '', '', 'exec406-a',
                                           'quiero una recarga para el 55501234') x;
  IF v_a IS NULL OR v_a NOT LIKE '%no esta declarada%' THEN
    RAISE EXCEPTION 'case a: the refusal was not returned: %', v_a;
  END IF;
  IF pg_temp.a_counts(c.conv) <> '0/0/0' THEN
    RAISE EXCEPTION 'case a: the text wrote rows (% operations/beneficiaries/declarations)', pg_temp.a_counts(c.conv);
  END IF;

  -- b: two mobiles and no declaration.
  SELECT * INTO c FROM pg_temp.a_conv(602);
  SELECT x.deal_id, x.accion INTO v_id, v_a
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55501234', '', '', 'exec406-b',
                                           'recarga 55501234 y 55505678') x;
  IF pg_temp.a_counts(c.conv) <> '0/0/0' THEN
    RAISE EXCEPTION 'case b: the text wrote rows (% operations/beneficiaries/declarations)', pg_temp.a_counts(c.conv);
  END IF;

  -- c: a declared recarga takes the number, never as a cuban_card.
  SELECT * INTO c FROM pg_temp.a_conv(603);
  PERFORM cerebro_declarar_servicio(c.conv, 'recarga', 'agent:test');
  SELECT x.deal_id, x.accion INTO v_id, v_a
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55501234', '', '', 'exec406-c',
                                           'quiero una recarga para el 55501234') x;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c.conv AND b.beneficiary_type = 'cuban_card';
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case c: the declared recarga wrote % cuban_card recipients', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations o
              WHERE o.conversation_id = c.conv AND o.service_type NOT IN ('recarga', 'saldo')) THEN
    RAISE EXCEPTION 'case c: the declared recarga opened an operation of another service';
  END IF;

  -- d: an open recarga takes the number.
  SELECT * INTO c FROM pg_temp.a_conv(604);
  PERFORM cerebro_declarar_servicio(c.conv, 'recarga', 'agent:test');
  PERFORM crm_registrar_numeros_recarga(c.conv, '55501234', true, 'agent:test');
  SELECT x.deal_id, x.accion INTO v_id, v_a
    FROM cerebro_guardar_beneficiario_auto(c.conv, '', '55505678', '', '', 'exec406-d',
                                           'recarga 55505678') x;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = c.conv AND o.service_type = 'recarga' AND b.beneficiary_type = 'recarga';
  IF v_n < 2 THEN
    RAISE EXCEPTION 'case d: the open recarga kept % numbers instead of 2', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = c.conv AND b.beneficiary_type = 'cuban_card') THEN
    RAISE EXCEPTION 'case d: a cuban_card recipient was written';
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
