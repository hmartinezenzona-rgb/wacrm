\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 464: a later explicit figure supersedes the same part's
-- earlier customer amount; an invalid or template figure keeps the earlier.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t464_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test464') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t464_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test464', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t464_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t464_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t464_parte(p_conv uuid, p_pos int) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT p.id FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t464_monto(p_conv uuid, p_pos int) RETURNS numeric
LANGUAGE sql AS $f$
  SELECT p.monto_gyd FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t464_origen(p_conv uuid, p_pos int) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.monto_origen FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t464_dato_monto(p_conv uuid, p_parte uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor FROM cerebro_borrador_dato d
   WHERE d.parte_id = p_parte AND d.campo = 'monto' AND d.reemplazado_en IS NULL
   ORDER BY d.id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t464_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t464_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T464-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t464_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: 50000 then 58720 on the same efectivo part -> 58720 ─────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
        v_p uuid; v_monto numeric; v_origen text; v_dato text; v_ev2 bigint;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600001');
  v_ev := pg_temp.t464_event(v_conv, 'efectivo 50000 GYD', 'wamid.464.1a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.1a', 0, 'palabra', 'efectivo'),
    pg_temp.t464_item(v_ev, 'wamid.464.1a', 1, 'monto', '50000', 'GYD')), 'exec464-1a');
  IF pg_temp.t464_monto(v_conv, 1) IS DISTINCT FROM 50000 THEN
    RAISE EXCEPTION '1: fixture needs the first 50000, got %', pg_temp.t464_monto(v_conv, 1);
  END IF;
  v_ev2 := pg_temp.t464_event(v_conv, '58720 GYD', 'wamid.464.1b');
  v_res := pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev2, 'wamid.464.1b', 0, 'monto', '58720', 'GYD')), 'exec464-1b');
  v_p := pg_temp.t464_parte(v_conv, 1);
  v_monto := pg_temp.t464_monto(v_conv, 1);
  v_origen := pg_temp.t464_origen(v_conv, 1);
  v_dato := pg_temp.t464_dato_monto(v_conv, v_p);
  IF v_monto IS DISTINCT FROM 58720 THEN
    RAISE EXCEPTION '1: the later figure must supersede, got %', v_monto;
  END IF;
  IF v_origen IS DISTINCT FROM 'customer' OR v_dato IS DISTINCT FROM '58720' THEN
    RAISE EXCEPTION '1: provenance must stay customer and point at the later message (%, %)', v_origen, v_dato;
  END IF;
END $$;

-- ── §2: "1" then "3" on the same saldo part -> the later valid reading ──────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600002');
  v_ev := pg_temp.t464_event(v_conv, 'recargas 1', 'wamid.464.2a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.2a', 0, 'palabra', 'recargas'),
    pg_temp.t464_item(v_ev, 'wamid.464.2a', 1, 'monto', '1')), 'exec464-2a');
  IF pg_temp.t464_monto(v_conv, 1) IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION '2: fixture needs the first saldo 1000, got %', pg_temp.t464_monto(v_conv, 1);
  END IF;
  v_ev := pg_temp.t464_event(v_conv, '3', 'wamid.464.2b');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.2b', 0, 'monto', '3')), 'exec464-2b');
  v_monto := pg_temp.t464_monto(v_conv, 1);
  IF v_monto IS DISTINCT FROM 3000 THEN
    RAISE EXCEPTION '2: the later valid saldo reading must win, got %', v_monto;
  END IF;
END $$;

-- ── §3: a later figure below the minimum keeps the first ────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600003');
  v_ev := pg_temp.t464_event(v_conv, 'recargas 1', 'wamid.464.3a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.3a', 0, 'palabra', 'recargas'),
    pg_temp.t464_item(v_ev, 'wamid.464.3a', 1, 'monto', '1')), 'exec464-3a');
  v_ev := pg_temp.t464_event(v_conv, '0', 'wamid.464.3b');
  v_res := pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.3b', 0, 'monto', '0')), 'exec464-3b');
  v_monto := pg_temp.t464_monto(v_conv, 1);
  IF v_monto IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION '3: an invalid later figure must keep the first, got %', v_monto;
  END IF;
  IF coalesce(v_res::text, '') NOT LIKE '%monto%' THEN
    RAISE EXCEPTION '3: the invalid later figure must be reported';
  END IF;
END $$;

-- ── §4: a later figure above the deposit keeps the first ────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_res jsonb; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600004');
  v_op := pg_temp.t464_op(v_conv, 50000);
  PERFORM pg_temp.t464_dep(v_op, 50000, '4');
  v_ev := pg_temp.t464_event(v_conv, 'efectivo 50000 GYD', 'wamid.464.4a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.4a', 0, 'palabra', 'efectivo'),
    pg_temp.t464_item(v_ev, 'wamid.464.4a', 1, 'monto', '50000', 'GYD')), 'exec464-4a');
  v_ev := pg_temp.t464_event(v_conv, '58720 GYD', 'wamid.464.4b');
  v_res := pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.4b', 0, 'monto', '58720', 'GYD')), 'exec464-4b');
  v_monto := pg_temp.t464_monto(v_conv, 1);
  IF v_monto IS DISTINCT FROM 50000 THEN
    RAISE EXCEPTION '4: a later figure above the deposit must keep the first, got %', v_monto;
  END IF;
  IF coalesce(v_res::text, '') NOT LIKE '%below_service_minimum%' THEN
    RAISE EXCEPTION '4: the over-deposit later figure must be reported';
  END IF;
END $$;

-- ── §5: a template figure after a customer figure keeps the customer ────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600005');
  v_ev := pg_temp.t464_event(v_conv, 'cliente464@example.com 50 USD', 'wamid.464.5a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.5a', 0, 'zelle_cuenta', 'cliente464@example.com'),
    pg_temp.t464_item(v_ev, 'wamid.464.5a', 1, 'monto', '50', 'USD')), 'exec464-5a');
  IF pg_temp.t464_monto(v_conv, 1) IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION '5: fixture needs the customer 13000, got %', pg_temp.t464_monto(v_conv, 1);
  END IF;
  v_ev := pg_temp.t464_event(v_conv,
          'Cuenta zelle cliente464@example.com solo envios de 100 en adelante 50', 'wamid.464.5b');
  v_res := pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.5b', 0, 'zelle_cuenta', 'cliente464@example.com'),
    pg_temp.t464_item(v_ev, 'wamid.464.5b', 1, 'monto', '100'),
    pg_temp.t464_item(v_ev, 'wamid.464.5b', 2, 'monto', '50')), 'exec464-5b');
  v_monto := pg_temp.t464_monto(v_conv, 1);
  IF v_monto IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION '5: a template figure must not supersede the customer figure, got %', v_monto;
  END IF;
  IF coalesce(v_res::text, '') NOT LIKE '%template_amount%' THEN
    RAISE EXCEPTION '5: the template figure must be reported';
  END IF;
END $$;

-- ── §6: two parts each keep their own later correction ──────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_1 numeric; v_2 numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t464_setup();
  v_conv := pg_temp.t464_conv(v_user, v_acc, '59904600006');
  -- Two efectivo parts, each identified by its phone.
  v_ev := pg_temp.t464_event(v_conv, 'efectivo 59900041 50000 GYD', 'wamid.464.6a');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.6a', 0, 'palabra', 'efectivo'),
    pg_temp.t464_item(v_ev, 'wamid.464.6a', 1, 'celular', '59900041'),
    pg_temp.t464_item(v_ev, 'wamid.464.6a', 2, 'monto', '50000', 'GYD')), 'exec464-6a');
  v_ev := pg_temp.t464_event(v_conv, 'efectivo 59900042 58000 GYD', 'wamid.464.6b');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.6b', 0, 'palabra', 'efectivo'),
    pg_temp.t464_item(v_ev, 'wamid.464.6b', 1, 'celular', '59900042'),
    pg_temp.t464_item(v_ev, 'wamid.464.6b', 2, 'monto', '58000', 'GYD')), 'exec464-6b');
  IF pg_temp.t464_monto(v_conv, 1) IS DISTINCT FROM 50000 OR pg_temp.t464_monto(v_conv, 2) IS DISTINCT FROM 58000 THEN
    RAISE EXCEPTION '6: fixture needs 50000/58000, got %/%', pg_temp.t464_monto(v_conv, 1), pg_temp.t464_monto(v_conv, 2);
  END IF;
  -- Each part corrected through its own phone.
  v_ev := pg_temp.t464_event(v_conv, '59900041 60000 GYD', 'wamid.464.6c');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.6c', 0, 'celular', '59900041'),
    pg_temp.t464_item(v_ev, 'wamid.464.6c', 1, 'monto', '60000', 'GYD')), 'exec464-6c');
  v_ev := pg_temp.t464_event(v_conv, '59900042 62000 GYD', 'wamid.464.6d');
  PERFORM pg_temp.t464_ingest(v_conv, jsonb_build_array(
    pg_temp.t464_item(v_ev, 'wamid.464.6d', 0, 'celular', '59900042'),
    pg_temp.t464_item(v_ev, 'wamid.464.6d', 1, 'monto', '62000', 'GYD')), 'exec464-6d');
  v_1 := pg_temp.t464_monto(v_conv, 1);
  v_2 := pg_temp.t464_monto(v_conv, 2);
  IF v_1 IS DISTINCT FROM 60000 OR v_2 IS DISTINCT FROM 62000 THEN
    RAISE EXCEPTION '6: each part keeps its own later correction (got %, %)', v_1, v_2;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
