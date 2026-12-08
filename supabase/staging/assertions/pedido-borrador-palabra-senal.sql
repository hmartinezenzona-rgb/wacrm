\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 483: a role word is a SIGNAL, never a part.
--
-- Design Revision 32 (owner, 2026-12-08): a `palabra` item never creates a
-- part. It records one pending `intencion_servicio` datum; a part is born
-- only from data (a phone, a card, or an amount applied to a service with a
-- pending intent) or an agent edit. `cerebro_borrador_ver` exposes pending
-- intents in `senales`, never in `faltantes`.
--
-- Root cause of two production incidents: a banned-words list containing
-- "Recarga" and the phrase "no le cobren recarga" each became a phantom
-- service part.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t483_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test483') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t483_draft(p_conv uuid) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT id FROM cerebro_borrador WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t483_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test483', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t483_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t483_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t483_n(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t483_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t483_serv(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
   ORDER BY p.posicion LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t483_monto(p_conv uuid) RETURNS numeric
LANGUAGE sql AS $f$
  SELECT p.monto_gyd FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
   ORDER BY p.posicion LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t483_numero(p_conv uuid, p_serv text) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL
   ORDER BY d.id LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t483_intentos(p_conv uuid, p_pendientes boolean DEFAULT true) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = 'intencion_servicio'
     AND (NOT p_pendientes OR (d.parte_id IS NULL AND d.reemplazado_en IS NULL));
$f$;

CREATE FUNCTION pg_temp.t483_intent_valor(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT d.valor FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = 'intencion_servicio'
     AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
   ORDER BY d.id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t483_ver(p_conv uuid) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ver(p_conv, 'exec483-ver');
$f$;

CREATE FUNCTION pg_temp.t483_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: the Mirian shape: banned words + a Zelle account + template figures ──
-- "No: Recarga, préstamo, tarjeta. Mínimo 50, máximo 500." plus a Zelle
-- account. Only the Zelle part may exist; no recarga part, no phantom amount.
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text; v_total numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830001');
  v_ev := pg_temp.t483_event(v_conv,
    'No: Recarga, préstamo, tarjeta. Mínimo 50, máximo 500. zelle: mirian.perez@example.com',
    'wamid.483.1a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.1a', 0, 'palabra', 'recarga'),
    pg_temp.t483_item(v_ev, 'wamid.483.1a', 1, 'palabra', 'tarjeta'),
    pg_temp.t483_item(v_ev, 'wamid.483.1a', 2, 'zelle_cuenta', 'mirian.perez@example.com'),
    pg_temp.t483_item(v_ev, 'wamid.483.1a', 3, 'monto', '50'),
    pg_temp.t483_item(v_ev, 'wamid.483.1a', 4, 'monto', '500')), 'exec483-1a');

  v_n := pg_temp.t483_n(v_conv);
  v_serv := pg_temp.t483_serv(v_conv);
  IF pg_temp.t483_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '1: a banned word must never become a recarga part';
  END IF;
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION '1: only the Zelle account may birth a part, got % part(s), first %', v_n, v_serv;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
              WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.parte_id IS NOT NULL) THEN
    RAISE EXCEPTION '1: the template figures must not become a part amount';
  END IF;
  SELECT total_gyd INTO v_total FROM cerebro_borrador b WHERE b.conversation_id = v_conv AND b.estado = 'open';
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1: the template figures must not become the draft total, got %', v_total;
  END IF;
  IF pg_temp.t483_intent_valor(v_conv) IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '1: the banned word must remain a signal, got %', pg_temp.t483_intent_valor(v_conv);
  END IF;
END $$;

-- ── §2: "no le cobren recarga" alone: no part, one signal, senales not faltantes ─
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb; v_falt text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830002');
  v_ev := pg_temp.t483_event(v_conv, 'no le cobren recarga', 'wamid.483.2a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.2a', 0, 'palabra', 'recarga')), 'exec483-2a');

  IF pg_temp.t483_n(v_conv) <> 0 THEN
    RAISE EXCEPTION '2: a word alone must not create a part, got %', pg_temp.t483_n(v_conv);
  END IF;
  IF pg_temp.t483_intentos(v_conv) <> 1 OR pg_temp.t483_intent_valor(v_conv) IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '2: the word must leave one recarga signal, got % signal(s), %',
      pg_temp.t483_intentos(v_conv), pg_temp.t483_intent_valor(v_conv);
  END IF;
  v_ver := pg_temp.t483_ver(v_conv);
  IF NOT (v_ver -> 'senales') @> '["recarga"]'::jsonb THEN
    RAISE EXCEPTION '2: ver must expose the signal in senales, got %', v_ver -> 'senales';
  END IF;
  SELECT string_agg(x, ' | ') INTO v_falt FROM jsonb_array_elements_text(v_ver -> 'faltantes') x;
  IF coalesce(v_falt, '') ~ 'intencion_servicio' OR coalesce(v_falt, '') ~ 'recarga' THEN
    RAISE EXCEPTION '2: a signal must never appear in faltantes, got %', v_falt;
  END IF;
END $$;

-- ── §3: a recarga signal in burst 1 + the phone in burst 2 -> one recarga part ─
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830003');
  v_ev := pg_temp.t483_event(v_conv, 'quiero una recarga', 'wamid.483.3a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.3a', 0, 'palabra', 'recarga')), 'exec483-3a');
  IF pg_temp.t483_n(v_conv) <> 0 THEN
    RAISE EXCEPTION '3: the intent burst must not create a part';
  END IF;

  v_ev := pg_temp.t483_event(v_conv, '59904831', 'wamid.483.3b');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.3b', 0, 'celular', '59904831')), 'exec483-3b');

  IF pg_temp.t483_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '3: the phone must birth the recarga part, got %', pg_temp.t483_count(v_conv, 'recarga');
  END IF;
  IF pg_temp.t483_numero(v_conv, 'recarga') IS DISTINCT FROM '59904831' THEN
    RAISE EXCEPTION '3: the recarga part must carry the phone, got %', pg_temp.t483_numero(v_conv, 'recarga');
  END IF;
  IF pg_temp.t483_intentos(v_conv) <> 0 THEN
    RAISE EXCEPTION '3: the part must consume the signal, got % pending', pg_temp.t483_intentos(v_conv);
  END IF;
END $$;

-- ── §4: a clasica signal + a card in a later burst -> one clasica part ───────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830004');
  v_ev := pg_temp.t483_event(v_conv, 'Clásica', 'wamid.483.4a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.4a', 0, 'palabra', 'clasica')), 'exec483-4a');
  v_ev := pg_temp.t483_event(v_conv, '9200000000004831', 'wamid.483.4b');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.4b', 0, 'tarjeta', '9200000000004831')), 'exec483-4b');

  v_n := pg_temp.t483_n(v_conv);
  v_serv := pg_temp.t483_serv(v_conv);
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '4: the card must birth one clasica part, got % part(s), first %', v_n, v_serv;
  END IF;
  IF pg_temp.t483_intentos(v_conv) <> 0 THEN
    RAISE EXCEPTION '4: the clasica part must consume the signal';
  END IF;
END $$;

-- ── §5: a recarga signal + an amount in the same burst -> the part carries it ─
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830005');
  v_ev := pg_temp.t483_event(v_conv, 'recarga de 5200', 'wamid.483.5a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.5a', 0, 'palabra', 'recarga'),
    pg_temp.t483_item(v_ev, 'wamid.483.5a', 1, 'monto', '5200')), 'exec483-5a');

  v_serv := pg_temp.t483_serv(v_conv);
  v_monto := pg_temp.t483_monto(v_conv);
  IF pg_temp.t483_count(v_conv, 'recarga') <> 1 OR v_serv IS DISTINCT FROM 'recarga' OR v_monto IS DISTINCT FROM 5200 THEN
    RAISE EXCEPTION '5: the amount must birth the recarga part with 5200, got % part(s), % %',
      pg_temp.t483_count(v_conv, 'recarga'), v_serv, v_monto;
  END IF;
END $$;

-- ── §5b: the 465 reading still decides: "recarga" + 6000 is a saldo ──────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830006');
  v_ev := pg_temp.t483_event(v_conv, 'recarga de 6000', 'wamid.483.5b');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.5b', 0, 'palabra', 'recarga'),
    pg_temp.t483_item(v_ev, 'wamid.483.5b', 1, 'monto', '6000')), 'exec483-5b');
  v_serv := pg_temp.t483_serv(v_conv);
  v_monto := pg_temp.t483_monto(v_conv);
  IF v_serv IS DISTINCT FROM 'saldo' OR v_monto IS DISTINCT FROM 6000 THEN
    RAISE EXCEPTION '5b: the unique 6000 saldo reading must decide over the word, got % %', v_serv, v_monto;
  END IF;
END $$;

-- ── §6: the agent's agregar_parte consumes the matching signal ───────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_d uuid; v_res jsonb;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830007');
  v_ev := pg_temp.t483_event(v_conv, 'recarga', 'wamid.483.6a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.6a', 0, 'palabra', 'recarga')), 'exec483-6a');
  v_d := pg_temp.t483_draft(v_conv);
  v_res := public._cerebro_borrador_aplicar_edicion(
    v_d, jsonb_build_object('op', 'agregar_parte', 'servicio', 'recarga'), 'exec483-6b', 'agent');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION '6: agregar_parte must succeed, got %', v_res;
  END IF;
  IF pg_temp.t483_count(v_conv, 'recarga') <> 1 THEN
    RAISE EXCEPTION '6: agregar_parte must create the recarga part';
  END IF;
  IF pg_temp.t483_intentos(v_conv) <> 0 THEN
    RAISE EXCEPTION '6: agregar_parte must consume the signal, got % pending', pg_temp.t483_intentos(v_conv);
  END IF;
END $$;

-- ── §7: the old gate finals still hold ───────────────────────────────────────
-- 7a: word burst, then number burst
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830008');
  v_ev := pg_temp.t483_event(v_conv, 'recargas', 'wamid.483.7a');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7a', 0, 'palabra', 'recargas')), 'exec483-7a');
  v_ev := pg_temp.t483_event(v_conv, '59904838', 'wamid.483.7b');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7b', 0, 'celular', '59904838')), 'exec483-7b');
  IF pg_temp.t483_numero(v_conv, 'saldo') IS DISTINCT FROM '59904838' THEN
    RAISE EXCEPTION '7a: word burst then number burst must keep the saldo part with its phone';
  END IF;
END $$;

-- 7b: word + amount in the same burst (465 reading decides)
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_monto numeric;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830009');
  v_ev := pg_temp.t483_event(v_conv, 'una recarga de 1000', 'wamid.483.7c');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7c', 0, 'palabra', 'recarga'),
    pg_temp.t483_item(v_ev, 'wamid.483.7c', 1, 'monto', '1000')), 'exec483-7c');
  v_serv := pg_temp.t483_serv(v_conv);
  v_monto := pg_temp.t483_monto(v_conv);
  IF v_serv IS DISTINCT FROM 'saldo' OR v_monto IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION '7b: the 465 reading must keep the saldo-1000 final, got % %', v_serv, v_monto;
  END IF;
END $$;

-- 7c: the last explicit word wins
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t483_setup();
  v_conv := pg_temp.t483_conv(v_user, v_acc, '59904830010');
  v_ev := pg_temp.t483_event(v_conv, 'Clásica', 'wamid.483.7d');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7d', 0, 'palabra', 'clasica')), 'exec483-7d');
  v_ev := pg_temp.t483_event(v_conv, 'tropical', 'wamid.483.7e');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7e', 0, 'palabra', 'tropical')), 'exec483-7e');
  v_ev := pg_temp.t483_event(v_conv, '9200000000004832', 'wamid.483.7f');
  PERFORM pg_temp.t483_ingest(v_conv, jsonb_build_array(
    pg_temp.t483_item(v_ev, 'wamid.483.7f', 0, 'tarjeta', '9200000000004832')), 'exec483-7f');
  v_n := pg_temp.t483_n(v_conv);
  v_serv := pg_temp.t483_serv(v_conv);
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'tropical' THEN
    RAISE EXCEPTION '7c: the last explicit word must win, got % part(s), first %', v_n, v_serv;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
