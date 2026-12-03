\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 436 (combo and visa join the planned split).
-- Self-reverting: BEGIN ... ROLLBACK; ends in RAISE 'ALL PASS ...'.
-- Synthetic fixtures only: contacts 'PRUEBA 436 N', phones 5990436xxxx.
-- Cases:
--   A  combo 25,000 first, card 13,000 second, deposit 38,000 -> one mixed
--      group with the card at 13,000 and the combo at 25,000.
--   B  card first, combo second, deposit 38,000 -> same group.
--   C  visa 5,000 first, card 13,000 second, deposit 18,000 -> group 13,000 + 5,000.
--   D  card first, visa second, deposit 18,000 -> same group.
-- =====================================================================

CREATE FUNCTION pg_temp.t436_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990436' || lpad(p_n::text, 4, '0'), 'PRUEBA 436 ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.t436_card(p_conv uuid, p_tarjeta text, p_cel text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT cerebro_registrar_envio($1,
    jsonb_build_object('partes', jsonb_build_array(
      jsonb_build_object('servicio','cuban_card','monto_gyd',13000,'tarjeta',$2,'celular',$3))),
    'agent:test436', 'exec436card');
$f$;

CREATE FUNCTION pg_temp.t436_chk(p_ok boolean, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  IF coalesce(p_ok, false) IS NOT TRUE THEN
    PERFORM set_config('t436.fail', (coalesce(nullif(current_setting('t436.fail', true), ''), '0')::int + 1)::text, true);
    RAISE NOTICE 'FAIL [%]', p_label;
  ELSE
    RAISE NOTICE 'ok   [%]', p_label;
  END IF;
END $f$;

CREATE FUNCTION pg_temp.t436_group(p_conv uuid, p_total numeric, p_label text) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE v_grp uuid; v_ops int; v_sum numeric; v_members int;
BEGIN
  SELECT count(DISTINCT o.mixed_group_id), count(*), sum(o.quoted_source_amount)
    INTO v_ops, v_members, v_sum
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.mixed_group_id IS NOT NULL;
  PERFORM pg_temp.t436_chk(v_ops = 1 AND v_members = 2,
                           p_label || ': one mixed group with two operations (got ' || coalesce(v_ops::text,'null') || '/' || coalesce(v_members::text,'null') || ')');
  PERFORM pg_temp.t436_chk(v_sum = p_total,
                           p_label || ': group adds up to ' || p_total || ' (got ' || coalesce(v_sum::text,'null') || ')');
END $f$;

DO $do$
DECLARE
  c_acc uuid; c_usr uuid; c_ct uuid; c_conv uuid;
  c record; v_t text;
BEGIN
  -- A: combo then card
  SELECT q.acc, q.usr, q.contact, q.conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t436_conv(1) q;
  v_t := cerebro_combo_con_plan(c_conv, 'PRUEBA COMBO', '55512345', 'La Habana', 'casa azul', NULL, 25000, 1);
  PERFORM pg_temp.t436_card(c_conv, '9205129911112222', '55990011');
  PERFORM cerebro_registrar_deposito(c_conv, 38000, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751', 'Ref: 20407402469060', 'COMP-T436A');
  PERFORM pg_temp.t436_group(c_conv, 38000, 'A');

  -- B: card then combo
  SELECT q.acc, q.usr, q.contact, q.conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t436_conv(2) q;
  PERFORM pg_temp.t436_card(c_conv, '9205129933334444', '55990022');
  v_t := cerebro_combo_con_plan(c_conv, 'PRUEBA COMBO', '55512345', 'La Habana', 'casa azul', NULL, 25000, 1);
  PERFORM cerebro_registrar_deposito(c_conv, 38000, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751', 'Ref: 20407402469061', 'COMP-T436B');
  PERFORM pg_temp.t436_group(c_conv, 38000, 'B');

  -- C: visa then card
  SELECT q.acc, q.usr, q.contact, q.conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t436_conv(3) q;
  v_t := cerebro_visa_con_plan(c_conv, 1);
  PERFORM pg_temp.t436_card(c_conv, '9205129955556666', '55990033');
  PERFORM cerebro_registrar_deposito(c_conv, 18000, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751', 'Ref: 20407402469062', 'COMP-T436C');
  PERFORM pg_temp.t436_group(c_conv, 18000, 'C');

  -- D: card then visa
  SELECT q.acc, q.usr, q.contact, q.conv INTO c_acc, c_usr, c_ct, c_conv FROM pg_temp.t436_conv(4) q;
  PERFORM pg_temp.t436_card(c_conv, '9205129977778888', '55990044');
  v_t := cerebro_visa_con_plan(c_conv, 1);
  PERFORM cerebro_registrar_deposito(c_conv, 18000, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751', 'Ref: 20407402469063', 'COMP-T436D');
  PERFORM pg_temp.t436_group(c_conv, 18000, 'D');

  IF coalesce(nullif(current_setting('t436.fail', true), ''), '0')::int > 0 THEN
    RAISE EXCEPTION '% case(s) FAILED (rolled back on purpose)', current_setting('t436.fail');
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $do$;
ROLLBACK;
