\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 485: the pending intent is the context for loose data.
--
-- Owner rule (2026-12-08): data is collected in arrival order and the
-- operation's intent decides which data belongs to it. "Quiero una recarga"
-- collects recarga data, never Zelle account data.
--
-- Cases: Katia (name burst, account burst -> one Zelle part), recarga intent
-- then a loose mobile, zelle intent then name then account, account then name,
-- card before a clasica intent, last intent wins (recarga -> zelle with a
-- pending mobile), the Mirian block, and the INTENCION render line.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t485_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test485') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t485_draft(p_conv uuid) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT id FROM cerebro_borrador WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t485_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test485', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t485_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t485_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t485_ver(p_conv uuid) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ver(p_conv, 'exec485-ver');
$f$;

CREATE FUNCTION pg_temp.t485_last(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT (string_to_array(public.cerebro_borrador_ver(p_conv, 'exec485-last') ->> 'tabla', chr(10)))
         [array_length(string_to_array(public.cerebro_borrador_ver(p_conv, 'exec485-last') ->> 'tabla', chr(10)), 1)];
$f$;

CREATE FUNCTION pg_temp.t485_n(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t485_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t485_serv(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
   ORDER BY p.posicion LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t485_dato(p_conv uuid, p_campo text) RETURNS text
LANGUAGE sql AS $f$
  SELECT string_agg(d.valor, ', ' ORDER BY d.id)
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = p_campo
     AND d.parte_id IS NOT NULL AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
$f$;

CREATE FUNCTION pg_temp.t485_intentos(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = 'intencion_servicio'
     AND d.parte_id IS NULL AND d.reemplazado_en IS NULL;
$f$;

CREATE FUNCTION pg_temp.t485_suelto(p_conv uuid, p_campo text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = p_campo
     AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
$f$;

CREATE FUNCTION pg_temp.t485_nums(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = 'numero_recarga'
     AND d.parte_id IS NOT NULL AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
$f$;

CREATE FUNCTION pg_temp.t485_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: Katia: the name burst, then the account burst -> one Zelle part ─────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_nombre text; v_cta text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850001');
  v_ev := pg_temp.t485_event(v_conv, 'Katia Rodríguez', 'wamid.485.1a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.1a', 0, 'zelle_nombre', 'Katia Rodríguez')), 'exec485-1a');
  v_ev := pg_temp.t485_event(v_conv, 'katia.rodriguez@example.com', 'wamid.485.1b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.1b', 0, 'zelle_cuenta', 'katia.rodriguez@example.com')), 'exec485-1b');
  v_serv := pg_temp.t485_serv(v_conv);
  v_nombre := pg_temp.t485_dato(v_conv, 'nombre');
  v_cta := pg_temp.t485_dato(v_conv, 'zelle_cuenta');
  IF pg_temp.t485_n(v_conv) <> 1 OR v_serv IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION '1: the name and the later account must be one Zelle part, got % part(s), %',
      pg_temp.t485_n(v_conv), v_serv;
  END IF;
  IF v_nombre IS DISTINCT FROM 'Katia Rodríguez'
     OR v_cta IS DISTINCT FROM 'katia.rodriguez@example.com' THEN
    RAISE EXCEPTION '1: the part must carry the name and the account, got % / %', v_nombre, v_cta;
  END IF;
END $$;

-- ── §2: "quiero una recarga" then a loose mobile -> a recarga part ──────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_num text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850002');
  v_ev := pg_temp.t485_event(v_conv, 'quiero una recarga', 'wamid.485.2a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.2a', 0, 'palabra', 'recarga')), 'exec485-2a');
  v_ev := pg_temp.t485_event(v_conv, '59904851', 'wamid.485.2b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.2b', 0, 'celular', '59904851')), 'exec485-2b');
  v_serv := pg_temp.t485_serv(v_conv);
  v_num := pg_temp.t485_dato(v_conv, 'numero_recarga');
  IF pg_temp.t485_count(v_conv, 'recarga') <> 1 OR v_serv IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '2: the recarga intent must take the loose mobile, got % part(s), %',
      pg_temp.t485_n(v_conv), v_serv;
  END IF;
  IF v_num IS DISTINCT FROM '59904851' THEN
    RAISE EXCEPTION '2: the recarga part must carry the number, got %', v_num;
  END IF;
  IF pg_temp.t485_count(v_conv, 'zelle') <> 0 THEN
    RAISE EXCEPTION '2: a recarga intent must never ask for Zelle data';
  END IF;
END $$;

-- ── §3: zelle intent, then the name, then the account -> one Zelle part ─────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_nombre text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850003');
  v_ev := pg_temp.t485_event(v_conv, 'por zelle', 'wamid.485.3a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.3a', 0, 'palabra', 'zelle')), 'exec485-3a');
  v_ev := pg_temp.t485_event(v_conv, 'Katia Rodríguez', 'wamid.485.3b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.3b', 0, 'zelle_nombre', 'Katia Rodríguez')), 'exec485-3b');
  IF pg_temp.t485_n(v_conv) <> 0 THEN
    RAISE EXCEPTION '3: a name must not create a part before its account, got %', pg_temp.t485_n(v_conv);
  END IF;
  v_ev := pg_temp.t485_event(v_conv, 'katia.rodriguez@example.com', 'wamid.485.3c');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.3c', 0, 'zelle_cuenta', 'katia.rodriguez@example.com')), 'exec485-3c');
  v_nombre := pg_temp.t485_dato(v_conv, 'nombre');
  IF pg_temp.t485_n(v_conv) <> 1 OR pg_temp.t485_serv(v_conv) IS DISTINCT FROM 'zelle'
     OR v_nombre IS DISTINCT FROM 'Katia Rodríguez' THEN
    RAISE EXCEPTION '3: the account must birth the Zelle part with the pending name, got % / % / %',
      pg_temp.t485_n(v_conv), pg_temp.t485_serv(v_conv), v_nombre;
  END IF;
  IF pg_temp.t485_intentos(v_conv) <> 0 THEN
    RAISE EXCEPTION '3: the account must consume the zelle intent, got % pending', pg_temp.t485_intentos(v_conv);
  END IF;
END $$;

-- ── §4: account, then the name (existing 452 direction) ─────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_nombre text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850004');
  v_ev := pg_temp.t485_event(v_conv, 'katia.rodriguez@example.com', 'wamid.485.4a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.4a', 0, 'zelle_cuenta', 'katia.rodriguez@example.com')), 'exec485-4a');
  v_ev := pg_temp.t485_event(v_conv, 'Katia Rodríguez', 'wamid.485.4b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.4b', 0, 'zelle_nombre', 'Katia Rodríguez')), 'exec485-4b');
  v_nombre := pg_temp.t485_dato(v_conv, 'nombre');
  IF pg_temp.t485_n(v_conv) <> 1 OR v_nombre IS DISTINCT FROM 'Katia Rodríguez' THEN
    RAISE EXCEPTION '4: the later name must join the Zelle account, got % / %', pg_temp.t485_n(v_conv), v_nombre;
  END IF;
END $$;

-- ── §5: a card, then a clasica intent -> the card part becomes clasica ──────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_card text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850005');
  v_ev := pg_temp.t485_event(v_conv, '9200000000004851', 'wamid.485.5a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.5a', 0, 'tarjeta', '9200000000004851')), 'exec485-5a');
  IF pg_temp.t485_serv(v_conv) IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION '5: fixture must start as cuban_card, got %', pg_temp.t485_serv(v_conv);
  END IF;
  v_ev := pg_temp.t485_event(v_conv, 'es clásica', 'wamid.485.5b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.5b', 0, 'palabra', 'clasica')), 'exec485-5b');
  v_serv := pg_temp.t485_serv(v_conv);
  v_card := pg_temp.t485_dato(v_conv, 'tarjeta');
  IF pg_temp.t485_n(v_conv) <> 1 OR v_serv IS DISTINCT FROM 'clasica' OR v_card IS DISTINCT FROM '9200000000004851' THEN
    RAISE EXCEPTION '5: the clasica intent must take the card that arrived first, got % / % / %',
      pg_temp.t485_n(v_conv), v_serv, v_card;
  END IF;
  IF pg_temp.t485_intentos(v_conv) <> 0 THEN
    RAISE EXCEPTION '5: the card must consume the clasica intent';
  END IF;
END $$;

-- ── §6: recarga intent, then zelle intent, then a mobile: the last intent wins ─
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_last text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850006');
  v_ev := pg_temp.t485_event(v_conv, 'quiero una recarga', 'wamid.485.6a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.6a', 0, 'palabra', 'recarga')), 'exec485-6a');
  v_ev := pg_temp.t485_event(v_conv, 'mejor por zelle', 'wamid.485.6b');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.6b', 0, 'palabra', 'zelle')), 'exec485-6b');
  v_ev := pg_temp.t485_event(v_conv, '59904856', 'wamid.485.6c');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.6c', 0, 'celular', '59904856')), 'exec485-6c');
  IF pg_temp.t485_n(v_conv) <> 0 THEN
    RAISE EXCEPTION '6: a zelle intent must not birth a recarga part from a mobile, got %', pg_temp.t485_n(v_conv);
  END IF;
  IF pg_temp.t485_nums(v_conv) <> 0 THEN
    RAISE EXCEPTION '6: the mobile must not silently stay numero_recarga, got %', pg_temp.t485_nums(v_conv);
  END IF;
  IF pg_temp.t485_suelto(v_conv, 'celular') <> 1 THEN
    RAISE EXCEPTION '6: the mobile must stay a loose phone, got %', pg_temp.t485_suelto(v_conv, 'celular');
  END IF;
  v_last := pg_temp.t485_last(v_conv);
  IF v_last IS DISTINCT FROM 'INTENCION zelle: falta zelle_cuenta, nombre' THEN
    RAISE EXCEPTION '6: the render must ask for the Zelle data, got %', v_last;
  END IF;
  IF pg_temp.t485_ver(v_conv) ->> 'faltantes' ~ 'zelle' THEN
    RAISE EXCEPTION '6: the intent may not enter faltantes, got %', pg_temp.t485_ver(v_conv) -> 'faltantes';
  END IF;
END $$;

-- ── §7: the Mirian block shape still creates nothing ────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850007');
  v_ev := pg_temp.t485_event(v_conv,
    'No: Recarga, préstamo, tarjeta. Mínimo 50, máximo 500. zelle: mirian.perez@example.com',
    'wamid.485.7a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.7a', 0, 'zelle_cuenta', 'mirian.perez@example.com'),
    pg_temp.t485_item(v_ev, 'wamid.485.7a', 1, 'monto', '50'),
    pg_temp.t485_item(v_ev, 'wamid.485.7a', 2, 'monto', '500')), 'exec485-7a');
  v_ver := pg_temp.t485_ver(v_conv);
  IF pg_temp.t485_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '7: the Mirian shape must not create a recarga part';
  END IF;
  IF position('INTENCION ' in (v_ver ->> 'tabla')) > 0 THEN
    RAISE EXCEPTION '7: the Mirian shape must not render an intent line, got %', v_ver ->> 'tabla';
  END IF;
END $$;

-- ── §8: the render names the missing data of that service ───────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_last text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850008');
  v_ev := pg_temp.t485_event(v_conv, 'quiero una recarga', 'wamid.485.8a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.8a', 0, 'palabra', 'recarga')), 'exec485-8a');
  v_last := pg_temp.t485_last(v_conv);
  IF v_last IS DISTINCT FROM 'INTENCION recarga: falta monto, numero_recarga' THEN
    RAISE EXCEPTION '8: the render must name the recarga data, got %', v_last;
  END IF;

  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850009');
  v_ev := pg_temp.t485_event(v_conv, 'Clásica', 'wamid.485.9a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.9a', 0, 'palabra', 'clasica')), 'exec485-9a');
  v_last := pg_temp.t485_last(v_conv);
  IF v_last IS DISTINCT FROM 'INTENCION clasica: falta tarjeta, monto' THEN
    RAISE EXCEPTION '8: the render must name the clasica data, got %', v_last;
  END IF;
END $$;

-- ── §9: the old finals still hold (word + amount) ───────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t485_setup();
  v_conv := pg_temp.t485_conv(v_user, v_acc, '59904850010');
  v_ev := pg_temp.t485_event(v_conv, 'recarga de 5200', 'wamid.485.10a');
  PERFORM pg_temp.t485_ingest(v_conv, jsonb_build_array(
    pg_temp.t485_item(v_ev, 'wamid.485.10a', 0, 'palabra', 'recarga'),
    pg_temp.t485_item(v_ev, 'wamid.485.10a', 1, 'monto', '5200')), 'exec485-10a');
  v_serv := pg_temp.t485_serv(v_conv);
  IF pg_temp.t485_count(v_conv, 'recarga') <> 1 OR v_serv IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '9: word + 5200 must stay one recarga part, got % / %',
      pg_temp.t485_n(v_conv), v_serv;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
