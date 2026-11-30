\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 417 (an agreed operation is still the deposit's
-- target after the freshness window).
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA 417 N', phones 5990303xxxx.
-- Shape of the production case (2026-11-29, Mirialis 566b3200): a recarga
-- opened the day before with an AGREED amount and its number, no money; the
-- deposit arrived 22 h later and a second recarga was opened beside it.
-- Cases:
--   A  stale agreed recarga (22 h) receives its deposit -> the operation is
--      reused: one open operation, the receipt lands on it
--   B  stale agreed recarga but the deposit resolves to Zelle -> NOT reused
--      (rail mismatch): the old recarga keeps no receipt
--   C  fresh agreed recarga (1 h) -> reused (unchanged behaviour)
--   D  stale recarga that already holds a receipt -> reused (unchanged)
--   E  stale empty recarga that already carries a recipient of its own ->
--      NOT reused; 391's protection stays
--   F  stale empty recarga (no amount, no recipient) -> reused: an empty
--      operation has no signal of another send
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990303' || lpad(p_n::text, 4, '0'), 'PRUEBA 417 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

-- The recarga the numbers writer opens: amount AGREED (no money) plus its number.
CREATE FUNCTION pg_temp.a_agreed(p_acc uuid, p_conv uuid, p_ct uuid, p_amount numeric, p_hours int)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     quoted_source_amount, created_at)
  VALUES (p_acc, p_conv, p_ct, 'collecting_information', 'recarga', p_amount,
          now() - make_interval(hours => p_hours))
  RETURNING id INTO v_op;
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (p_acc, 'remittance_operations', v_op, 'quoted_source_amount', 'agent_amount_change',
          'automation:registrar_numeros_recarga', 'agreed amount (not money)',
          jsonb_build_object('quoted_source_amount', 0),
          jsonb_build_object('agreed', true, 'quoted_source_amount', p_amount));
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, phone, position)
  VALUES (v_op, 'recarga', '59139012', 1);
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.a_deposito(p_conv uuid, p_monto numeric, p_ref text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, titular, asunto, recibido_en)
  VALUES (p_ref, p_monto, 'GYD', 'PRUEBA', 'assertion 417', now());
  PERFORM * FROM cerebro_registrar_deposito(p_conv, p_monto, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751',
    'DEPOSITO: ' || to_char(p_monto, 'FM999,999') || ' GYD' || chr(10) || 'Ref: ' || p_ref,
    'COMP-' || substr(md5(p_ref), 1, 20));
END $f$;

CREATE FUNCTION pg_temp.a_open(p_conv uuid) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM remittance_operations
   WHERE conversation_id = p_conv AND status NOT IN ('completed', 'cancelled');
$f$;

CREATE FUNCTION pg_temp.a_recibos(p_op uuid) RETURNS int LANGUAGE sql AS $f$
  SELECT count(*)::int FROM remittance_operation_receipts WHERE operation_id = p_op;
$f$;

CREATE FUNCTION pg_temp.a_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t417.fail', (coalesce(nullif(current_setting('t417.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  v_op uuid;
BEGIN
  -- A: stale agreed recarga -> reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(1);
  v_op := pg_temp.a_agreed(c_acc, c_conv, c_ct, 6200, 22);
  PERFORM pg_temp.a_deposito(c_conv, 6200, '10990000101');
  PERFORM pg_temp.a_chk(pg_temp.a_open(c_conv) = 1, 'A one open operation');
  PERFORM pg_temp.a_chk(pg_temp.a_recibos(v_op) = 1, 'A the receipt is on the old operation');

  -- B: stale agreed recarga, Zelle deposit -> not reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(2);
  v_op := pg_temp.a_agreed(c_acc, c_conv, c_ct, 6200, 22);
  PERFORM cerebro_declarar_servicio(c_conv, 'zelle', 'agent:test417');
  PERFORM pg_temp.a_deposito(c_conv, 13000, '10990000102');
  PERFORM pg_temp.a_chk(pg_temp.a_recibos(v_op) = 0, 'B foreign rail: the old recarga keeps no receipt');

  -- C: fresh agreed recarga -> reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(3);
  v_op := pg_temp.a_agreed(c_acc, c_conv, c_ct, 6200, 1);
  PERFORM pg_temp.a_deposito(c_conv, 6200, '10990000103');
  PERFORM pg_temp.a_chk(pg_temp.a_open(c_conv) = 1, 'C fresh: one open operation');

  -- D: stale recarga that already holds a receipt -> reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(4);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'collecting_information', 'recarga', 6200, now() - interval '22 hours')
  RETURNING id INTO v_op;
  INSERT INTO remittance_operation_receipts (operation_id, conversation_id, comp_id, amount, currency,
                                             receipt_status, reference, receipt_date, source)
  VALUES (v_op, c_conv, 'COMP-D417', 6200, 'GYD', 'verified', '10990000104', now(), 'bot');
  PERFORM cerebro_declarar_servicio(c_conv, 'recarga', 'agent:test417');
  PERFORM pg_temp.a_deposito(c_conv, 6200, '10990000104');
  PERFORM pg_temp.a_chk(pg_temp.a_open(c_conv) = 1, 'D with money: one open operation');

  -- E: stale empty recarga that already carries a recipient -> not reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(5);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'collecting_information', 'recarga', 0, now() - interval '22 hours')
  RETURNING id INTO v_op;
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, phone, position)
  VALUES (v_op, 'recarga', '59139012', 1);
  PERFORM cerebro_declarar_servicio(c_conv, 'recarga', 'agent:test417');
  PERFORM pg_temp.a_deposito(c_conv, 6200, '10990000105');
  PERFORM pg_temp.a_chk(pg_temp.a_recibos(v_op) = 0, 'E a recipient-only operation is not reused');

  -- F: stale empty recarga (no amount, no recipient) -> reused
  SELECT acc, usr, contact, conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.a_conv(6);
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     quoted_source_amount, created_at)
  VALUES (c_acc, c_conv, c_ct, 'collecting_information', 'recarga', 0, now() - interval '22 hours')
  RETURNING id INTO v_op;
  PERFORM cerebro_declarar_servicio(c_conv, 'recarga', 'agent:test417');
  PERFORM pg_temp.a_deposito(c_conv, 6200, '10990000106');
  PERFORM pg_temp.a_chk(pg_temp.a_open(c_conv) = 1, 'F an empty operation is reused');
  PERFORM pg_temp.a_chk(pg_temp.a_recibos(v_op) = 1, 'F the receipt is on the empty operation');

  IF coalesce(nullif(current_setting('t417.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t417.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
