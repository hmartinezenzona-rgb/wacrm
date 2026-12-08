\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 465: the recarga/saldo pair is decided by the amount.
--
-- Owner rule 2026-12-04: "recarga", "recargas", "recargar" and "para
-- recargar" express a top-up intent, not a service. A whole multiple of the
-- live promo price (staging 5200) is recarga; a whole multiple of
-- cerebro_saldo_precio() (staging 1000) is saldo. With no customer amount,
-- the verified deposit decides the same way. Any other service is untouched.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t465_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test465') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t465_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test465', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t465_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t465_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t465_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t465_numero(p_conv uuid, p_serv text) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor
    FROM public.cerebro_borrador_parte p
    JOIN public.cerebro_borrador b ON b.id = p.borrador_id
    JOIN public.cerebro_borrador_dato d ON d.parte_id = p.id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL
   ORDER BY d.id LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t465_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t465_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T465-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: same burst, "recargas" + 5200 + phone -> recarga 5200 ───────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
  v_n int; v_serv text; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t465_conv(v_user, v_acc, '59900001');
  v_ev := pg_temp.t465_event(v_conv, 'recargas de 5200 al 59900001', 'wamid.465.1a');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.1a', 0, 'palabra', 'recargas'),
    pg_temp.t465_item(v_ev, 'wamid.465.1a', 1, 'monto', '5200'),
    pg_temp.t465_item(v_ev, 'wamid.465.1a', 2, 'celular', '59900001')), 'exec465-1a');

  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '1: one burst must leave one active part, got %', v_n;
  END IF;
  SELECT p.servicio, p.monto_gyd INTO v_serv, v_monto
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'recarga' OR v_monto IS DISTINCT FROM 5200 THEN
    RAISE EXCEPTION '1: 5200 must make the top-up word a recarga 5200, got servicio % monto %', v_serv, v_monto;
  END IF;
  IF pg_temp.t465_numero(v_conv, 'recarga') IS DISTINCT FROM '59900001' THEN
    RAISE EXCEPTION '1: the phone must attach to the recarga part, got %', pg_temp.t465_numero(v_conv, 'recarga');
  END IF;
END $$;

-- ── §2: same burst, "recarga" + 1000 + phone -> saldo 1000 ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
  v_n int; v_serv text; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t465_conv(v_user, v_acc, '59900002');
  v_ev := pg_temp.t465_event(v_conv, 'una recarga de 1000 al 59900002', 'wamid.465.2a');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.2a', 0, 'palabra', 'recarga'),
    pg_temp.t465_item(v_ev, 'wamid.465.2a', 1, 'monto', '1000'),
    pg_temp.t465_item(v_ev, 'wamid.465.2a', 2, 'celular', '59900002')), 'exec465-2a');

  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '2: one burst must leave one active part, got %', v_n;
  END IF;
  SELECT p.servicio, p.monto_gyd INTO v_serv, v_monto
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'saldo' OR v_monto IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION '2: 1000 must make the top-up word a saldo 1000, got servicio % monto %', v_serv, v_monto;
  END IF;
  IF pg_temp.t465_numero(v_conv, 'saldo') IS DISTINCT FROM '59900002' THEN
    RAISE EXCEPTION '2: the phone must attach to the saldo part, got %', pg_temp.t465_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §3: cross-burst, "recargas" + phone, then 5200 -> recarga 5200 ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
  v_n int; v_serv text; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t465_conv(v_user, v_acc, '59900003');
  v_ev := pg_temp.t465_event(v_conv, 'quiero poner recargas', 'wamid.465.3a');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.3a', 0, 'palabra', 'recargas')), 'exec465-3a');
  v_ev := pg_temp.t465_event(v_conv, '59900003', 'wamid.465.3b');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.3b', 0, 'celular', '59900003')), 'exec465-3b');
  IF pg_temp.t465_numero(v_conv, 'saldo') IS DISTINCT FROM '59900003' THEN
    RAISE EXCEPTION '3: fixture needs the phone on the waiting saldo part, got %', pg_temp.t465_numero(v_conv, 'saldo');
  END IF;

  v_ev := pg_temp.t465_event(v_conv, '5200', 'wamid.465.3c');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.3c', 0, 'monto', '5200')), 'exec465-3c');

  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '3: the later amount must resolve the same part, got % active parts', v_n;
  END IF;
  SELECT p.servicio, p.monto_gyd INTO v_serv, v_monto
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'recarga' OR v_monto IS DISTINCT FROM 5200 THEN
    RAISE EXCEPTION '3: a cross-burst 5200 must re-service the part to recarga 5200, got servicio % monto %', v_serv, v_monto;
  END IF;
  IF pg_temp.t465_numero(v_conv, 'recarga') IS DISTINCT FROM '59900003' THEN
    RAISE EXCEPTION '3: the phone must stay on the re-serviced part, got %', pg_temp.t465_numero(v_conv, 'recarga');
  END IF;
END $$;

-- ── §4: "recarga" + phone + verified deposit 1000 -> saldo 1000 ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_n int; v_serv text; v_monto numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t465_conv(v_user, v_acc, '59900004');
  v_op := pg_temp.t465_op(v_conv, 1000);
  PERFORM pg_temp.t465_dep(v_op, 1000, '4');
  v_ev := pg_temp.t465_event(v_conv, 'una recarga, el numero es 59900004', 'wamid.465.4a');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.4a', 0, 'palabra', 'recarga'),
    pg_temp.t465_item(v_ev, 'wamid.465.4a', 1, 'celular', '59900004')), 'exec465-4a');

  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '4: one request must leave one active part, got %', v_n;
  END IF;
  SELECT p.servicio, p.monto_gyd, p.monto_origen INTO v_serv, v_monto, v_origen
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'saldo' OR v_monto IS DISTINCT FROM 1000 OR v_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '4: a 1000 deposit must set the part to saldo 1000 total, got servicio % monto % origen %',
      v_serv, v_monto, v_origen;
  END IF;
  IF pg_temp.t465_numero(v_conv, 'saldo') IS DISTINCT FROM '59900004' THEN
    RAISE EXCEPTION '4: the phone must stay on the saldo part, got %', pg_temp.t465_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §5: ambiguous 26000 (5x5200 and 26x1000) keeps the word's service ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
  v_n int; v_serv text; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t465_conv(v_user, v_acc, '59900005');
  v_ev := pg_temp.t465_event(v_conv, 'recargas de 26000 al 59900005', 'wamid.465.5a');
  PERFORM pg_temp.t465_ingest(v_conv, jsonb_build_array(
    pg_temp.t465_item(v_ev, 'wamid.465.5a', 0, 'palabra', 'recargas'),
    pg_temp.t465_item(v_ev, 'wamid.465.5a', 1, 'monto', '26000'),
    pg_temp.t465_item(v_ev, 'wamid.465.5a', 2, 'celular', '59900005')), 'exec465-5a');

  IF pg_temp.t465_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '5: an ambiguous amount must not create a recarga part, got %', pg_temp.t465_count(v_conv, 'recarga');
  END IF;
  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '5: one burst must leave one active part, got %', v_n;
  END IF;
  SELECT p.servicio, p.monto_gyd INTO v_serv, v_monto
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'saldo' OR v_monto IS DISTINCT FROM 26000 THEN
    RAISE EXCEPTION '5: an ambiguous 26000 must keep the word mapped service (saldo) with the amount, got servicio % monto %',
      v_serv, v_monto;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
