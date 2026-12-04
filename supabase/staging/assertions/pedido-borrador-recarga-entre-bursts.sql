\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 453: a recarga/saldo word and its number belong to one request
-- even across bursts, and the later explicit word wins.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t453_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test453') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t453_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test453', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t453_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t453_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t453_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t453_numero(p_conv uuid, p_serv text) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor
    FROM public.cerebro_borrador_parte p
    JOIN public.cerebro_borrador b ON b.id = p.borrador_id
    JOIN public.cerebro_borrador_dato d ON d.parte_id = p.id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL
   ORDER BY d.id LIMIT 1;
$f$;

-- ── §1: recarga word in one burst, phone in a later burst ────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530001');
  v_ev := pg_temp.t453_event(v_conv, 'mañana puedo hacer una recarga', 'wamid.453.1a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.1a', 0, 'palabra', 'recarga')), 'exec453-1a');
  IF pg_temp.t453_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '1: a recarga word must create the waiting part (real failure: parte 1: servicio recarga no aparece en lo producido)';
  END IF;

  v_ev := pg_temp.t453_event(v_conv, '59904531', 'wamid.453.1b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.1b', 0, 'celular', '59904531')), 'exec453-1b');
  IF pg_temp.t453_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '1: the later phone must attach to the same recarga part';
  END IF;
  IF pg_temp.t453_numero(v_conv, 'recarga') IS DISTINCT FROM '59904531' THEN
    RAISE EXCEPTION '1: the recarga part must carry the later phone, got %', pg_temp.t453_numero(v_conv, 'recarga');
  END IF;
END $$;

-- ── §2: phone registered as card_contact, then a recarga word ────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_parte uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530002');
  v_ev := pg_temp.t453_event(v_conv, '59904532', 'wamid.453.2a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.2a', 0, 'celular', '59904532')), 'exec453-2a');
  IF pg_temp.t453_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '2: a phone alone must not create a part';
  END IF;

  v_ev := pg_temp.t453_event(v_conv, 'es para una recarga', 'wamid.453.2b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.2b', 0, 'palabra', 'recarga')), 'exec453-2b');
  IF pg_temp.t453_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '2: the later recarga word must create the part';
  END IF;
  IF pg_temp.t453_numero(v_conv, 'recarga') IS DISTINCT FROM '59904532' THEN
    RAISE EXCEPTION '2: the card_contact number must move to the recarga part, got %', pg_temp.t453_numero(v_conv, 'recarga');
  END IF;
  SELECT d.parte_id INTO v_parte FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'celular' AND d.parte_id IS NULL AND d.reemplazado_en IS NULL;
  IF v_parte IS NOT NULL OR EXISTS (SELECT 1 FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
                                     WHERE b.conversation_id = v_conv AND d.campo = 'celular'
                                       AND d.parte_id IS NULL AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '2: the card_contact datum must move (no loose phone may remain)';
  END IF;
END $$;

-- ── §3: saldo word in one burst, phone in a later burst ──────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530003');
  v_ev := pg_temp.t453_event(v_conv, 'quiero saldo móvil', 'wamid.453.3a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.3a', 0, 'palabra', 'saldo')), 'exec453-3a');
  IF pg_temp.t453_count(v_conv, 'saldo') <> 1 THEN
    RAISE EXCEPTION '3: a saldo word must create the waiting part';
  END IF;
  v_ev := pg_temp.t453_event(v_conv, '59904533', 'wamid.453.3b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.3b', 0, 'celular', '59904533')), 'exec453-3b');
  IF pg_temp.t453_numero(v_conv, 'saldo') IS DISTINCT FROM '59904533' THEN
    RAISE EXCEPTION '3: the saldo part must carry the later phone, got %', pg_temp.t453_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §4: phone registered as card_contact, then a saldo word ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530004');
  v_ev := pg_temp.t453_event(v_conv, '59904534', 'wamid.453.4a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.4a', 0, 'celular', '59904534')), 'exec453-4a');
  v_ev := pg_temp.t453_event(v_conv, 'mejor saldo móvil', 'wamid.453.4b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.4b', 0, 'palabra', 'saldo')), 'exec453-4b');
  IF pg_temp.t453_count(v_conv, 'saldo') <> 1 THEN
    RAISE EXCEPTION '4: the later saldo word must create the part';
  END IF;
  IF pg_temp.t453_numero(v_conv, 'saldo') IS DISTINCT FROM '59904534' THEN
    RAISE EXCEPTION '4: the card_contact number must move to the saldo part, got %', pg_temp.t453_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §5: recarga word, then saldo word, then the phone -> the later word wins ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530005');
  v_ev := pg_temp.t453_event(v_conv, 'una recarga de 360', 'wamid.453.5a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.5a', 0, 'palabra', 'recarga'),
    pg_temp.t453_item(v_ev, 'wamid.453.5a', 1, 'monto', '360')), 'exec453-5a');
  v_ev := pg_temp.t453_event(v_conv, 'me refería a saldo móvil de 360', 'wamid.453.5b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.5b', 0, 'palabra', 'saldo'),
    pg_temp.t453_item(v_ev, 'wamid.453.5b', 1, 'monto', '360')), 'exec453-5b');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio IN ('recarga', 'saldo');
  IF v_n <> 1 THEN
    RAISE EXCEPTION '5: one request must leave one recarga/saldo part, got %', v_n;
  END IF;
  IF pg_temp.t453_count(v_conv, 'saldo') <> 1 OR pg_temp.t453_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '5: the later saldo word must win over the earlier recarga word';
  END IF;

  v_ev := pg_temp.t453_event(v_conv, '59904535', 'wamid.453.5c');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.5c', 0, 'celular', '59904535')), 'exec453-5c');
  IF pg_temp.t453_numero(v_conv, 'saldo') IS DISTINCT FROM '59904535' THEN
    RAISE EXCEPTION '5: the phone must attach to the saldo part, got %', pg_temp.t453_numero(v_conv, 'saldo');
  END IF;
END $$;

-- ── §6: the no-word shape still creates nothing (extractor gap) ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t453_conv(v_user, v_acc, '59904530006');
  v_ev := pg_temp.t453_event(v_conv, 'recargas de 1 thausand para 360', 'wamid.453.6a');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.6a', 0, 'monto', '1'),
    pg_temp.t453_item(v_ev, 'wamid.453.6a', 1, 'monto', '360')), 'exec453-6a');
  v_ev := pg_temp.t453_event(v_conv, 'ahora envío los 3 números', 'wamid.453.6b');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.6b', 0, 'monto', '3')), 'exec453-6b');
  v_ev := pg_temp.t453_event(v_conv, '59904501 59904502 59904503', 'wamid.453.6c');
  PERFORM pg_temp.t453_ingest(v_conv, jsonb_build_array(
    pg_temp.t453_item(v_ev, 'wamid.453.6c', 0, 'celular', '59904501'),
    pg_temp.t453_item(v_ev, 'wamid.453.6c', 1, 'celular', '59904502'),
    pg_temp.t453_item(v_ev, 'wamid.453.6c', 2, 'celular', '59904503')), 'exec453-6c');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio IN ('recarga', 'saldo');
  IF v_n <> 0 THEN
    RAISE EXCEPTION '6: a number with no service word anywhere must not create a part, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
