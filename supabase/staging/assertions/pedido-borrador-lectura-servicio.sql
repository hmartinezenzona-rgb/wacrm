\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 451: the amount reading follows the part's service, the
-- second pass pairs by proximity, and duplicate accounts are surfaced.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t451_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test451') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t451_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test451', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t451_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t451_parte(p_draft uuid, p_pos int, p_serv text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_draft, p_pos, p_serv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t451_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t451_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t451_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t451_lectura(p_valor numeric, p_mon text, p_serv text) RETURNS numeric
LANGUAGE sql AS $f$
  SELECT (x ->> 'monto_gyd')::numeric
    FROM jsonb_array_elements(public._cerebro_borrador_lecturas_monto(p_valor, p_mon, ARRAY[p_serv])->'validas') x
   WHERE x ->> 'moneda' = p_mon
   LIMIT 1;
$f$;

-- ── §1: a bare number on a card binds CUP ────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_orig numeric; v_mon text; v_monto numeric; v_cup numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_cup := pg_temp.t451_lectura(20000, 'CUP', 'cuban_card');
  IF v_cup IS NULL THEN
    RAISE EXCEPTION '1: fixture needs a valid CUP reading for 20000';
  END IF;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510001');
  v_ev := pg_temp.t451_event(v_conv, 'tarjeta 9200000000005101 20000 en tarjetas', 'wamid.451.1');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.1', 0, 'tarjeta', '9200000000005101'),
    pg_temp.t451_item(v_ev, 'wamid.451.1', 1, 'monto', '20000')), 'exec451-1');

  SELECT p.id, p.monto_original, p.moneda_original, p.monto_gyd
    INTO v_p, v_orig, v_mon, v_monto
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_orig IS DISTINCT FROM 20000 OR v_mon IS DISTINCT FROM 'CUP' OR v_monto IS DISTINCT FROM v_cup THEN
    RAISE EXCEPTION '1: a bare card amount must bind CUP (expected %), got orig % moneda % monto %', v_cup, v_orig, v_mon, v_monto;
  END IF;
END $$;

-- ── §2: a bare number on a Zelle binds USD ───────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_orig numeric; v_mon text; v_usd numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_usd := pg_temp.t451_lectura(50, 'USD', 'zelle');
  IF v_usd IS NULL THEN RAISE EXCEPTION '2: fixture needs a valid USD reading for 50'; END IF;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510002');
  v_ev := pg_temp.t451_event(v_conv, 'cuenta cliente451b@example.com mando 50', 'wamid.451.2');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.2', 0, 'zelle_cuenta', 'cliente451b@example.com'),
    pg_temp.t451_item(v_ev, 'wamid.451.2', 1, 'monto', '50')), 'exec451-2');

  SELECT p.id, p.monto_original, p.moneda_original
    INTO v_p, v_orig, v_mon
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_orig IS DISTINCT FROM 50 OR v_mon IS DISTINCT FROM 'USD' THEN
    RAISE EXCEPTION '2: a bare Zelle amount must bind USD, got orig % moneda %', v_orig, v_mon;
  END IF;
END $$;

-- ── §3: an explicit currency word wins over the service default ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_pc uuid; v_pz uuid; v_mon text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510003');
  v_ev := pg_temp.t451_event(v_conv, 'tarjeta 9200000000005103 20000 GYD en tarjetas', 'wamid.451.3');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.3', 0, 'tarjeta', '9200000000005103'),
    pg_temp.t451_item(v_ev, 'wamid.451.3', 1, 'monto', '20000', 'GYD')), 'exec451-3a');
  SELECT p.moneda_original INTO v_mon FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card';
  IF v_mon IS DISTINCT FROM 'GYD' THEN
    RAISE EXCEPTION '3: an explicit GYD on a card must win, got %', v_mon;
  END IF;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510004');
  v_ev := pg_temp.t451_event(v_conv, 'cuenta cliente451c@example.com 15000 GYD', 'wamid.451.3b');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.3b', 0, 'zelle_cuenta', 'cliente451c@example.com'),
    pg_temp.t451_item(v_ev, 'wamid.451.3b', 1, 'monto', '15000', 'GYD')), 'exec451-3b');
  SELECT p.moneda_original INTO v_mon FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle';
  IF v_mon IS DISTINCT FROM 'GYD' THEN
    RAISE EXCEPTION '3: an explicit GYD on Zelle must win over USD, got %', v_mon;
  END IF;
END $$;

-- ── §4: a card amount below the CUP minimum ─────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_ev bigint; v_res jsonb;
  v_padj uuid; v_pno uuid; v_mon text; v_monto numeric; v_asig jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- Adjacent card, 10000 bare: the CUP reading is below the minimum -> the
  -- amount stays doubtful (pre-450 ASKS), never a GYD amount on the card.
  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510005');
  v_ev := pg_temp.t451_event(v_conv, 'tarjeta 9200000000005105 10000 en tarjetas', 'wamid.451.4a');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.4a', 0, 'tarjeta', '9200000000005105'),
    pg_temp.t451_item(v_ev, 'wamid.451.4a', 1, 'monto', '10000')), 'exec451-4a');
  SELECT p.id INTO v_padj FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF (SELECT monto_gyd FROM cerebro_borrador_parte WHERE id = v_padj) IS NOT NULL THEN
    RAISE EXCEPTION '4: an adjacent card below the CUP minimum must not take GYD';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato d, jsonb_array_elements(coalesce(d.candidatos,'[]')) c
                  WHERE d.borrador_id = (SELECT borrador_id FROM cerebro_borrador_parte WHERE id = v_padj)
                    AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
                    AND c ->> 'parte_id' = v_padj::text) THEN
    RAISE EXCEPTION '4: the adjacent card amount must stay doubtful naming the card';
  END IF;

  -- No adjacent datum, one card part, 6000 bare: CUP invalid, GYD fallback as today.
  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510006');
  v_d := pg_temp.t451_draft(v_conv);
  v_pno := pg_temp.t451_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t451_dato(v_d, v_pno, 'tarjeta', '9200000000005106');
  v_ev := pg_temp.t451_event(v_conv, 'mando 6000', 'wamid.451.4b');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.4b', 0, 'monto', '6000')), 'exec451-4b');
  SELECT monto_gyd, moneda_original INTO v_monto, v_mon FROM cerebro_borrador_parte WHERE id = v_pno;
  IF v_monto IS DISTINCT FROM 6000 OR v_mon IS DISTINCT FROM 'GYD' THEN
    RAISE EXCEPTION '4: a no-adjacency card amount must fall back to GYD as today, got % / %', v_monto, v_mon;
  END IF;
END $$;

-- ── §5: the amount written next to the datum wins (200/50 ordering) ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_pA uuid; v_pB uuid; v_orig numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510007');
  v_ev := pg_temp.t451_event(v_conv, '200 y 50 cuenta cliente451d@example.com y cliente451e@example.com', 'wamid.451.5');
  v_res := pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.5', 0, 'monto', '200'),
    pg_temp.t451_item(v_ev, 'wamid.451.5', 1, 'monto', '50'),
    pg_temp.t451_item(v_ev, 'wamid.451.5', 2, 'zelle_cuenta', 'cliente451d@example.com'),
    pg_temp.t451_item(v_ev, 'wamid.451.5', 3, 'zelle_cuenta', 'cliente451e@example.com')), 'exec451-5');

  SELECT p.id, p.monto_original INTO v_pA, v_orig
    FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente451d@example.com' AND d.reemplazado_en IS NULL;
  IF v_orig IS DISTINCT FROM 50 THEN
    RAISE EXCEPTION '5: the first account must take the amount written next to it (50), got %', v_orig;
  END IF;
  SELECT p.id, p.monto_original INTO v_pB, v_orig
    FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente451e@example.com' AND d.reemplazado_en IS NULL;
  IF v_orig IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION '5: the second account must take the remaining stated amount (200), got %', v_orig;
  END IF;
END $$;

-- ── §6: the mixed shape is back to ASKS (cards doubtful, Zelle bound) ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid; v_mon text; v_orig numeric; v_ver jsonb; v_asig jsonb;
  v_dudas int; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t451_conv(v_user, v_acc, '59904510008');
  v_ev := pg_temp.t451_event(v_conv, 'cuenta cliente451f@example.com 55 USD', 'wamid.451.6a');
  PERFORM pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.6a', 0, 'zelle_cuenta', 'cliente451f@example.com'),
    pg_temp.t451_item(v_ev, 'wamid.451.6a', 1, 'monto', '55', 'USD')), 'exec451-6a');

  v_ev := pg_temp.t451_event(v_conv, 'tarjeta 9200000000005108 10000 en tarjetas', 'wamid.451.6b');
  PERFORM pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.6b', 0, 'tarjeta', '9200000000005108'),
    pg_temp.t451_item(v_ev, 'wamid.451.6b', 1, 'monto', '10000')), 'exec451-6b');
  v_ev := pg_temp.t451_event(v_conv, 'tarjeta 9200000000005109 5000 en tarjetas', 'wamid.451.6c');
  PERFORM pg_temp.t451_ingest(v_conv, jsonb_build_array(
    pg_temp.t451_item(v_ev, 'wamid.451.6c', 0, 'tarjeta', '9200000000005109'),
    pg_temp.t451_item(v_ev, 'wamid.451.6c', 1, 'monto', '5000')), 'exec451-6c');

  SELECT p.id, p.monto_original, p.moneda_original INTO v_pz, v_orig, v_mon
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle';
  IF v_orig IS DISTINCT FROM 55 OR v_mon IS DISTINCT FROM 'USD' THEN
    RAISE EXCEPTION '6: the Zelle 55 USD must bind, got orig % moneda %', v_orig, v_mon;
  END IF;
  SELECT count(*) INTO v_n
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card' AND p.monto_gyd IS NOT NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '6: no card may take a GYD amount, got %', v_n;
  END IF;
  SELECT count(*) INTO v_dudas
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL;
  IF v_dudas <> 2 THEN
    RAISE EXCEPTION '6: the two card amounts must stay doubtful, got %', v_dudas;
  END IF;

  SELECT account_id, contact_id INTO v_acc, v_user FROM conversations WHERE id = v_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, v_conv, v_user, 'collecting_information', 'remesa', 'cuban_card', 'GYD', 29300)
  RETURNING id INTO v_op;
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T451-6', 29300, 'GYD', 'test', now(), v_op, now());

  v_asig := public._cerebro_borrador_asignar_total((SELECT id FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open'));
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '6: the doubts must block the assigner, got %', v_asig;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec451-6');
  IF jsonb_array_length(coalesce(v_ver -> 'dudas', '[]'::jsonb)) < 2 THEN
    RAISE EXCEPTION '6: the render must list both card doubts, got %', v_ver -> 'dudas';
  END IF;
END $$;

-- ── §7: the reading helper is service_role only ──────────────────────────────
DO $$
BEGIN
  IF has_function_privilege('anon', 'public._cerebro_borrador_lectura_parte(jsonb,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_borrador_lectura_parte(jsonb,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_lectura_parte(jsonb,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION '7: the reading helper must be service_role only';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
