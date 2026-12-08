\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 459: a completed, fully-consumed draft must not keep a
-- contradictory total.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t459_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test459') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t459_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t459_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto, 'customer', p_monto, 'GYD', 1)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t459_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t459_total(p_draft uuid, p_monto numeric) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE cerebro_borrador
     SET total_gyd = p_monto, total_original = p_monto, total_moneda = 'GYD',
         total_tasa = 1, total_evento_id = NULL
   WHERE id = p_draft;
END $f$;

CREATE FUNCTION pg_temp.t459_op(p_conv uuid, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', 'remesa', 'cuban_card', 'GYD', p_amount)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t459_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T459-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t459_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test459', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t459_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t459_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

-- ── §1: four parts summing 65000, stale total 26000 -> cleared ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_p4 uuid; v_total numeric; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590001');
  v_d := pg_temp.t459_draft(v_conv);
  v_op := pg_temp.t459_op(v_conv, 65000);
  PERFORM pg_temp.t459_dep(v_op, 65000, '1');
  v_p1 := pg_temp.t459_parte(v_d, 1, 'zelle', 13000);
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'zelle_cuenta', 'q1@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'nombre', 'Titular Q');
  v_p2 := pg_temp.t459_parte(v_d, 2, 'zelle', 13000);
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'zelle_cuenta', 'q2@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'nombre', 'Titular Q');
  v_p3 := pg_temp.t459_parte(v_d, 3, 'zelle', 13000);
  PERFORM pg_temp.t459_dato(v_d, v_p3, 'zelle_cuenta', 'q3@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p3, 'nombre', 'Titular Q');
  v_p4 := pg_temp.t459_parte(v_d, 4, 'zelle', 26000);
  PERFORM pg_temp.t459_dato(v_d, v_p4, 'zelle_cuenta', 'q4@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p4, 'nombre', 'Titular Q');
  PERFORM pg_temp.t459_total(v_d, 26000);

  PERFORM public._cerebro_borrador_asignar_total(v_d);

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1: a completed set summing the deposit must clear the stale total, got %', v_total;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte WHERE borrador_id = v_d AND monto_gyd IS NOT NULL;
  IF v_n <> 4 THEN
    RAISE EXCEPTION '1: the four parts must stay priced, got %', v_n;
  END IF;
END $$;

-- ── §2: completed single part whose total equals the deposit -> unchanged ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid; v_p uuid;
  v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590002');
  v_d := pg_temp.t459_draft(v_conv);
  v_op := pg_temp.t459_op(v_conv, 15000);
  PERFORM pg_temp.t459_dep(v_op, 15000, '2');
  v_p := pg_temp.t459_parte(v_d, 1, 'zelle', 15000);
  PERFORM pg_temp.t459_dato(v_d, v_p, 'zelle_cuenta', 'q5@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p, 'nombre', 'Titular Q');
  PERFORM pg_temp.t459_total(v_d, 15000);

  PERFORM public._cerebro_borrador_asignar_total(v_d);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION '2: a total equal to the deposit must stay, got %', v_total;
  END IF;
END $$;

-- ── §3: parts sum less than the deposit -> total untouched, surplus shows ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_p1 uuid; v_p2 uuid; v_total numeric; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590003');
  v_d := pg_temp.t459_draft(v_conv);
  v_op := pg_temp.t459_op(v_conv, 65000);
  PERFORM pg_temp.t459_dep(v_op, 65000, '3');
  v_p1 := pg_temp.t459_parte(v_d, 1, 'zelle', 13000);
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'zelle_cuenta', 'q6@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'nombre', 'Titular Q');
  v_p2 := pg_temp.t459_parte(v_d, 2, 'zelle', 26000);
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'zelle_cuenta', 'q7@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'nombre', 'Titular Q');
  PERFORM pg_temp.t459_total(v_d, 26000);

  PERFORM public._cerebro_borrador_asignar_total(v_d);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS DISTINCT FROM 26000 THEN
    RAISE EXCEPTION '3: a sum below the deposit must leave the total untouched, got %', v_total;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec459-3');
  IF (v_ver -> 'total' ->> 'sobrante_gyd')::numeric IS DISTINCT FROM 26000 THEN
    RAISE EXCEPTION '3: the real surplus must stay visible, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §4: a declared total equal to the deposit -> preserved ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_p1 uuid; v_p2 uuid; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590004');
  v_d := pg_temp.t459_draft(v_conv);
  v_op := pg_temp.t459_op(v_conv, 65000);
  PERFORM pg_temp.t459_dep(v_op, 65000, '4');
  v_p1 := pg_temp.t459_parte(v_d, 1, 'zelle', 39000);
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'zelle_cuenta', 'q8@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'nombre', 'Titular Q');
  v_p2 := pg_temp.t459_parte(v_d, 2, 'zelle', 26000);
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'zelle_cuenta', 'q9@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p2, 'nombre', 'Titular Q');
  PERFORM pg_temp.t459_total(v_d, 65000);

  PERFORM public._cerebro_borrador_asignar_total(v_d);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS DISTINCT FROM 65000 THEN
    RAISE EXCEPTION '4: a total equal to the deposit must be preserved, got %', v_total;
  END IF;
END $$;

-- ── §5: an incomplete draft -> untouched ────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_p1 uuid; v_p2 uuid; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590005');
  v_d := pg_temp.t459_draft(v_conv);
  v_op := pg_temp.t459_op(v_conv, 65000);
  PERFORM pg_temp.t459_dep(v_op, 65000, '5');
  v_p1 := pg_temp.t459_parte(v_d, 1, 'zelle', 39000);
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'zelle_cuenta', 'qa@example.com');
  PERFORM pg_temp.t459_dato(v_d, v_p1, 'nombre', 'Titular Qa');
  v_p2 := pg_temp.t459_parte(v_d, 2, 'zelle', 26000);
  -- v_p2 has no zelle_cuenta on purpose: the draft is incomplete.
  PERFORM pg_temp.t459_total(v_d, 26000);

  PERFORM public._cerebro_borrador_asignar_total(v_d);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS DISTINCT FROM 26000 THEN
    RAISE EXCEPTION '5: an incomplete draft must be untouched, got %', v_total;
  END IF;
END $$;

-- ── §6: the mixed case keeps no total and its doubts ────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_total numeric; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t459_conv(v_user, v_acc, '59904590006');
  v_ev := pg_temp.t459_event(v_conv, 'cliente459a@example.com 55 USD', 'wamid.459.6a');
  PERFORM pg_temp.t459_ingest(v_conv, jsonb_build_array(
    pg_temp.t459_item(v_ev, 'wamid.459.6a', 0, 'zelle_cuenta', 'cliente459a@example.com'),
    pg_temp.t459_item(v_ev, 'wamid.459.6a', 0, 'zelle_nombre', 'Titular Clientea'),
    pg_temp.t459_item(v_ev, 'wamid.459.6a', 1, 'monto', '55', 'USD')), 'exec459-6a');
  v_ev := pg_temp.t459_event(v_conv, '9200000000005901 10000 en tarjetas', 'wamid.459.6b');
  PERFORM pg_temp.t459_ingest(v_conv, jsonb_build_array(
    pg_temp.t459_item(v_ev, 'wamid.459.6b', 0, 'tarjeta', '9200000000005901'),
    pg_temp.t459_item(v_ev, 'wamid.459.6b', 1, 'monto', '10000')), 'exec459-6b');
  v_ev := pg_temp.t459_event(v_conv, '9200000000005902 5000 en tarjetas', 'wamid.459.6c');
  PERFORM pg_temp.t459_ingest(v_conv, jsonb_build_array(
    pg_temp.t459_item(v_ev, 'wamid.459.6c', 0, 'tarjeta', '9200000000005902'),
    pg_temp.t459_item(v_ev, 'wamid.459.6c', 1, 'monto', '5000')), 'exec459-6c');

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '6: the mixed case must keep no total, got %', v_total;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL;
  IF v_n <> 2 THEN
    RAISE EXCEPTION '6: the mixed case must keep its two doubtful amounts, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
