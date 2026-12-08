\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 458: an amount that became a part's amount is no longer the
-- draft total.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t458_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test458') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t458_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test458', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t458_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t458_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t458_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t458_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T458-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: a deferred 200 that becomes cliente2's part clears the total ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_res jsonb; v_total numeric; v_pB uuid; v_orig numeric; v_mon text;
  v_suma numeric; v_dep numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t458_conv(v_user, v_acc, '59904580001');
  v_dep := 65000;
  v_op := pg_temp.t458_op(v_conv, v_dep);
  PERFORM pg_temp.t458_dep(v_op, v_dep, '1');

  -- The customer states 200 USD before any account: the draft total.
  v_ev := pg_temp.t458_event(v_conv, '200 USD', 'wamid.458.1a');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.1a', 0, 'monto', '200', 'USD')), 'exec458-1a');
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM 52000 THEN
    RAISE EXCEPTION '1: the fixture needs a 52000 draft total, got %', v_total;
  END IF;

  -- cliente1 with its real 50; cliente2 with the contact template's 100/50.
  v_ev := pg_temp.t458_event(v_conv, 'cliente458a@example.com Titular Clientea 50', 'wamid.458.1b');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.1b', 0, 'zelle_cuenta', 'cliente458a@example.com'),
    pg_temp.t458_item(v_ev, 'wamid.458.1b', 0, 'zelle_nombre', 'Titular Clientea'),
    pg_temp.t458_item(v_ev, 'wamid.458.1b', 1, 'monto', '50')), 'exec458-1b');
  v_ev := pg_temp.t458_event(v_conv,
            'Cuenta zelle cliente458b@example.com Titular Clienteb solo envios de 100 en adelante 50',
            'wamid.458.1c');
  v_res := pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.1c', 0, 'zelle_cuenta', 'cliente458b@example.com'),
    pg_temp.t458_item(v_ev, 'wamid.458.1c', 0, 'zelle_nombre', 'Titular Clienteb'),
    pg_temp.t458_item(v_ev, 'wamid.458.1c', 1, 'monto', '100'),
    pg_temp.t458_item(v_ev, 'wamid.458.1c', 2, 'monto', '50')), 'exec458-1c');

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS NOT NULL AND v_total <> v_dep THEN
    RAISE EXCEPTION '1: the consumed total must clear (null or the deposit), got %', v_total;
  END IF;
  SELECT p.id, p.monto_original, p.moneda_original INTO v_pB, v_orig, v_mon
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente458b@example.com' AND d.reemplazado_en IS NULL;
  IF v_orig IS DISTINCT FROM 200 OR v_mon IS DISTINCT FROM 'USD' THEN
    RAISE EXCEPTION '1: cliente2 must carry 200 USD, got % / %', v_orig, v_mon;
  END IF;
  SELECT coalesce(sum(monto_gyd), 0) INTO v_suma
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_suma <> v_dep THEN
    RAISE EXCEPTION '1: the parts must consume the 65000 deposit, got %', v_suma;
  END IF;

  -- A later ingest must not resurrect the old total.
  v_ev := pg_temp.t458_event(v_conv, '59904581', 'wamid.458.1d');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.1d', 0, 'celular', '59904581')), 'exec458-1d');
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1: a later ingest must not resurrect the old total, got %', v_total;
  END IF;
END $$;

-- ── §2: a stated total no part consumed is preserved ────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t458_conv(v_user, v_acc, '59904580002');
  v_ev := pg_temp.t458_event(v_conv, '200 USD', 'wamid.458.2a');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.2a', 0, 'monto', '200', 'USD')), 'exec458-2a');
  v_ev := pg_temp.t458_event(v_conv, '59904582', 'wamid.458.2b');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.2b', 0, 'celular', '59904582')), 'exec458-2b');
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM 52000 THEN
    RAISE EXCEPTION '2: a stated total with no part consuming it must stay, got %', v_total;
  END IF;
END $$;

-- ── §3: two accounts, one deferred amount that cannot bind -> total stays ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t458_conv(v_user, v_acc, '59904580003');
  v_ev := pg_temp.t458_event(v_conv, '200 USD', 'wamid.458.3a');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.3a', 0, 'monto', '200', 'USD')), 'exec458-3a');
  v_ev := pg_temp.t458_event(v_conv, 'cuenta cliente458c@example.com Titular Clientec cliente458d@example.com Titular Cliented', 'wamid.458.3b');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.3b', 0, 'zelle_cuenta', 'cliente458c@example.com'),
    pg_temp.t458_item(v_ev, 'wamid.458.3b', 0, 'zelle_nombre', 'Titular Clientec'),
    pg_temp.t458_item(v_ev, 'wamid.458.3b', 1, 'zelle_cuenta', 'cliente458d@example.com'),
    pg_temp.t458_item(v_ev, 'wamid.458.3b', 1, 'zelle_nombre', 'Titular Cliented')), 'exec458-3b');
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM 52000 THEN
    RAISE EXCEPTION '3: with two free parts the total must stay, got %', v_total;
  END IF;
END $$;

-- ── §4: the mixed case keeps no total and its two doubtful amounts ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_total numeric; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t458_conv(v_user, v_acc, '59904580004');
  v_ev := pg_temp.t458_event(v_conv, 'cliente458e@example.com Titular Clientee 55 USD', 'wamid.458.4a');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.4a', 0, 'zelle_cuenta', 'cliente458e@example.com'),
    pg_temp.t458_item(v_ev, 'wamid.458.4a', 0, 'zelle_nombre', 'Titular Clientee'),
    pg_temp.t458_item(v_ev, 'wamid.458.4a', 1, 'monto', '55', 'USD')), 'exec458-4a');
  v_ev := pg_temp.t458_event(v_conv, '9200000000005801 10000 en tarjetas', 'wamid.458.4b');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.4b', 0, 'tarjeta', '9200000000005801'),
    pg_temp.t458_item(v_ev, 'wamid.458.4b', 1, 'monto', '10000')), 'exec458-4b');
  v_ev := pg_temp.t458_event(v_conv, '9200000000005802 5000 en tarjetas', 'wamid.458.4c');
  PERFORM pg_temp.t458_ingest(v_conv, jsonb_build_array(
    pg_temp.t458_item(v_ev, 'wamid.458.4c', 0, 'tarjeta', '9200000000005802'),
    pg_temp.t458_item(v_ev, 'wamid.458.4c', 1, 'monto', '5000')), 'exec458-4c');

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '4: the mixed case must keep no total, got %', v_total;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL;
  IF v_n <> 2 THEN
    RAISE EXCEPTION '4: the mixed case must keep its two doubtful amounts, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
