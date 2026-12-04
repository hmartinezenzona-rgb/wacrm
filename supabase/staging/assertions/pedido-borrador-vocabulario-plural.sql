\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 454: the role vocabulary includes the plural/variant words the
-- customer writes, and the real 3567f3f1 shape produces a saldo part.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t454_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test454') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t454_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test454', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t454_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t454_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t454_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t454_numero(p_conv uuid, p_serv text) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor
    FROM public.cerebro_borrador_parte p
    JOIN public.cerebro_borrador b ON b.id = p.borrador_id
    JOIN public.cerebro_borrador_dato d ON d.parte_id = p.id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL
   ORDER BY d.id LIMIT 1;
$f$;

-- ── §1: the vocabulary keeps every old key and adds the variants ─────────────
DO $$
DECLARE v_vocab jsonb;
BEGIN
  SELECT valor::jsonb INTO v_vocab FROM cerebro_config WHERE clave = 'pedido_borrador_palabras_rol';
  IF v_vocab IS NULL THEN
    RAISE EXCEPTION '1: the role vocabulary must exist';
  END IF;
  IF v_vocab ->> 'recargas' IS DISTINCT FROM 'saldo_target' THEN
    RAISE EXCEPTION '1: recargas must map to saldo_target, got %', v_vocab ->> 'recargas';
  END IF;
  IF v_vocab ->> 'recargar' IS DISTINCT FROM 'recarga_target' THEN
    RAISE EXCEPTION '1: recargar must map to recarga_target, got %', v_vocab ->> 'recargar';
  END IF;
  IF v_vocab ->> 'saldo movil' IS DISTINCT FROM 'saldo_target'
     OR v_vocab ->> 'saldos' IS DISTINCT FROM 'saldo_target' THEN
    RAISE EXCEPTION '1: saldo movil/saldos must map to saldo_target, got % / %',
      v_vocab ->> 'saldo movil', v_vocab ->> 'saldos';
  END IF;
  IF v_vocab ->> 'recarga' IS DISTINCT FROM 'recarga_target'
     OR v_vocab ->> 'promo' IS DISTINCT FROM 'recarga_target'
     OR v_vocab ->> 'para recargar' IS DISTINCT FROM 'recarga_target'
     OR v_vocab ->> 'saldo' IS DISTINCT FROM 'saldo_target'
     OR v_vocab ->> 'tarjeta' IS DISTINCT FROM 'card_contact'
     OR v_vocab ->> 'telefono de la tarjeta' IS DISTINCT FROM 'card_contact'
     OR v_vocab ->> 'beneficiario' IS DISTINCT FROM 'card_contact' THEN
    RAISE EXCEPTION '1: no current vocabulary key may be dropped or changed: %', v_vocab;
  END IF;
END $$;

-- ── §2: the plural "recargas" + a later phone -> saldo part with its number ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t454_conv(v_user, v_acc, '59904540001');
  v_ev := pg_temp.t454_event(v_conv, 'quiero poner recargas', 'wamid.454.2a');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.2a', 0, 'palabra', 'recargas')), 'exec454-2a');
  IF pg_temp.t454_count(v_conv, 'saldo') <> 1 THEN
    RAISE EXCEPTION '2: recargas must create the saldo waiting part, got %', pg_temp.t454_count(v_conv, 'saldo');
  END IF;

  v_ev := pg_temp.t454_event(v_conv, '59904541', 'wamid.454.2b');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.2b', 0, 'celular', '59904541')), 'exec454-2b');
  IF pg_temp.t454_numero(v_conv, 'saldo') IS DISTINCT FROM '59904541' THEN
    RAISE EXCEPTION '2: the later phone must attach to the saldo part, got %', pg_temp.t454_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §3: the verb "recargar" + a later phone -> recarga part with its number ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t454_conv(v_user, v_acc, '59904540002');
  v_ev := pg_temp.t454_event(v_conv, 'quiero recargar', 'wamid.454.3a');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.3a', 0, 'palabra', 'recargar')), 'exec454-3a');
  IF pg_temp.t454_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '3: recargar must create the recarga waiting part, got %', pg_temp.t454_count(v_conv, 'recarga');
  END IF;
  v_ev := pg_temp.t454_event(v_conv, '59904542', 'wamid.454.3b');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.3b', 0, 'celular', '59904542')), 'exec454-3b');
  IF pg_temp.t454_numero(v_conv, 'recarga') IS DISTINCT FROM '59904542' THEN
    RAISE EXCEPTION '3: the later phone must attach to the recarga part, got %', pg_temp.t454_numero(v_conv, 'recarga');
  END IF;
END $$;

-- ── §4: the real 3567f3f1 shape produces a saldo part with its number ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_num text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t454_conv(v_user, v_acc, '59904540003');

  -- The extractor, with the extended vocabulary, emits the palabra "recargas"
  -- for this text; the amounts and the three phones follow in later bursts.
  v_ev := pg_temp.t454_event(v_conv,
            'Necesito saber si puedo enviar dinero a,su cuenta para poner recargas de 1 thausand para 360',
            'wamid.454.4a');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.4a', 0, 'palabra', 'recargas'),
    pg_temp.t454_item(v_ev, 'wamid.454.4a', 1, 'monto', '1'),
    pg_temp.t454_item(v_ev, 'wamid.454.4a', 2, 'monto', '360')), 'exec454-4a');
  v_ev := pg_temp.t454_event(v_conv, 'ahora envío los 3 números', 'wamid.454.4b');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.4b', 0, 'monto', '3')), 'exec454-4b');
  v_ev := pg_temp.t454_event(v_conv, '59904501 59904502 59904503', 'wamid.454.4c');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.4c', 0, 'celular', '59904501'),
    pg_temp.t454_item(v_ev, 'wamid.454.4c', 1, 'celular', '59904502'),
    pg_temp.t454_item(v_ev, 'wamid.454.4c', 2, 'celular', '59904503')), 'exec454-4c');

  IF pg_temp.t454_count(v_conv, 'saldo') <> 1 OR pg_temp.t454_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '4: the real shape must leave one saldo part and no recarga part, got saldo % recarga %',
      pg_temp.t454_count(v_conv, 'saldo'), pg_temp.t454_count(v_conv, 'recarga');
  END IF;
  SELECT pg_temp.t454_numero(v_conv, 'saldo') INTO v_num;
  IF v_num NOT IN ('59904501', '59904502', '59904503') THEN
    RAISE EXCEPTION '4: the saldo part must carry one of the customer numbers, got %', v_num;
  END IF;
END $$;

-- ── §5: an unknown word still maps to nothing ────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t454_conv(v_user, v_acc, '59904540004');
  v_ev := pg_temp.t454_event(v_conv, 'quiero un banano 59904555', 'wamid.454.5');
  PERFORM pg_temp.t454_ingest(v_conv, jsonb_build_array(
    pg_temp.t454_item(v_ev, 'wamid.454.5', 0, 'palabra', 'banano'),
    pg_temp.t454_item(v_ev, 'wamid.454.5', 1, 'celular', '59904555')), 'exec454-5');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active';
  IF v_n <> 0 THEN
    RAISE EXCEPTION '5: an unknown word must not create a part, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
