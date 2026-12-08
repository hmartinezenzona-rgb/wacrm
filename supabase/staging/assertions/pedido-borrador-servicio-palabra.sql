\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 460: a card-variant word in the same burst names the new
-- card part's service.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t460_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test460') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t460_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test460', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t460_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', NULL);
$f$;

CREATE FUNCTION pg_temp.t460_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t460_servicio(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active'
   ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t460_partes(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t460_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: "Clásica" plus a card in one burst -> clasica ───────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595001');
  v_ev := pg_temp.t460_event(v_conv, 'Clásica 9200000000000111', 'wamid.460.1');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.1', 0, 'palabra', 'clasica'),
    pg_temp.t460_item(v_ev, 'wamid.460.1', 1, 'tarjeta', '9200000000000111')), 'exec460-1');
  v_serv := pg_temp.t460_servicio(v_conv);
  IF v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '1: a Clasica word plus a card must create a clasica part, got %', v_serv;
  END IF;
END $$;

-- ── §2: the accented key "clásica" also names the card part ─────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595002');
  v_ev := pg_temp.t460_event(v_conv, 'Clásica 9200000000000121', 'wamid.460.2');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.2', 0, 'palabra', 'clásica'),
    pg_temp.t460_item(v_ev, 'wamid.460.2', 1, 'tarjeta', '9200000000000121')), 'exec460-2');
  v_serv := pg_temp.t460_servicio(v_conv);
  IF v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '2: the accented key must create a clasica part, got %', v_serv;
  END IF;
END $$;

-- ── §3: "tropical" -> tropical ──────────────────────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595003');
  v_ev := pg_temp.t460_event(v_conv, 'tropical 9200000000000131', 'wamid.460.3');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.3', 0, 'palabra', 'tropical'),
    pg_temp.t460_item(v_ev, 'wamid.460.3', 1, 'tarjeta', '9200000000000131')), 'exec460-3');
  v_serv := pg_temp.t460_servicio(v_conv);
  IF v_serv IS DISTINCT FROM 'tropical' THEN
    RAISE EXCEPTION '3: a tropical word plus a card must create a tropical part, got %', v_serv;
  END IF;
END $$;

-- ── §4: "efectivo usd" -> efectivo_usd ──────────────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595004');
  v_ev := pg_temp.t460_event(v_conv, 'efectivo usd 9200000000000141', 'wamid.460.4');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.4', 0, 'palabra', 'efectivo usd'),
    pg_temp.t460_item(v_ev, 'wamid.460.4', 1, 'tarjeta', '9200000000000141')), 'exec460-4');
  v_serv := pg_temp.t460_servicio(v_conv);
  IF v_serv IS DISTINCT FROM 'efectivo_usd' THEN
    RAISE EXCEPTION '4: an efectivo usd word plus a card must create efectivo_usd, got %', v_serv;
  END IF;
END $$;

-- ── §5: a card with no variant word stays cuban_card ────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595005');
  v_ev := pg_temp.t460_event(v_conv, '9200000000000151', 'wamid.460.5');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.5', 0, 'tarjeta', '9200000000000151')), 'exec460-5');
  v_serv := pg_temp.t460_servicio(v_conv);
  IF v_serv IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION '5: a card with no variant word must stay cuban_card, got %', v_serv;
  END IF;
END $$;

-- ── §6: a clasica word next to a Zelle account never retypes it ─────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595006');
  v_ev := pg_temp.t460_event(v_conv, 'Clásica cliente460@example.com', 'wamid.460.6');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.6', 0, 'palabra', 'clasica'),
    pg_temp.t460_item(v_ev, 'wamid.460.6', 1, 'zelle_cuenta', 'cliente460@example.com')), 'exec460-6');
  -- (461) The word persists as a waiting intent; the Zelle part must stay and
  -- the intent must not become a card part.
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
                  WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle') THEN
    RAISE EXCEPTION '6: the Zelle account must keep its part';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
              WHERE b.conversation_id = v_conv AND d.campo = 'tarjeta' AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '6: a clasica word must not create a card part';
  END IF;
END $$;

-- ── §7: a variant word with no card datum creates no part ───────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595007');
  v_ev := pg_temp.t460_event(v_conv, 'Clásica', 'wamid.460.7');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.7', 0, 'palabra', 'clasica')), 'exec460-7');
  -- (461) The word alone leaves a waiting intent part; it must not carry a datum.
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
              WHERE b.conversation_id = v_conv AND d.campo IN ('tarjeta', 'celular') AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '7: a variant word with no datum must not create a named part';
  END IF;
END $$;

-- ── §8: a repeated card never overrides the service already set ─────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t460_setup();
  v_conv := pg_temp.t460_conv(v_user, v_acc, '59904595008');
  v_ev := pg_temp.t460_event(v_conv, '9200000000000161', 'wamid.460.8a');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.8a', 0, 'tarjeta', '9200000000000161')), 'exec460-8a');
  v_ev := pg_temp.t460_event(v_conv, 'Clásica 9200000000000161', 'wamid.460.8b');
  PERFORM pg_temp.t460_ingest(v_conv, jsonb_build_array(
    pg_temp.t460_item(v_ev, 'wamid.460.8b', 0, 'palabra', 'clasica'),
    pg_temp.t460_item(v_ev, 'wamid.460.8b', 1, 'tarjeta', '9200000000000161')), 'exec460-8b');
  -- (461) The repeated card keeps its cuban_card part; the word is a separate
  -- waiting intent for a future card.
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                  JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'tarjeta' AND d.reemplazado_en IS NULL
                  JOIN cerebro_borrador b ON b.id = p.borrador_id
                  WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card') THEN
    RAISE EXCEPTION '8: the repeated card must keep its cuban_card part';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'tarjeta' AND d.reemplazado_en IS NULL
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '8: the repeated card must stay one card part, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
