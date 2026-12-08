\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 462: the arriving datum merges into the waiting intent,
-- which is a placeholder, not a separate order line.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t462_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test462') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t462_draft(p_conv uuid) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT id FROM cerebro_borrador WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t462_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test462', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t462_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t462_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t462_n(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t462_servicio(p_conv uuid, p_pos int) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t462_estado(p_conv uuid, p_pos int) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.estado FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.posicion = p_pos
   ORDER BY p.creada_at, p.id LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t462_parte_de(p_conv uuid, p_campo text, p_valor text) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT d.parte_id FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = p_campo AND d.valor = p_valor
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
   ORDER BY d.id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t462_monto(p_conv uuid, p_pos int) RETURNS numeric
LANGUAGE sql AS $f$
  SELECT p.monto_gyd FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t462_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: early Clasica with an amount, then card + phone -> ONE part ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text;
  v_monto numeric; v_parte uuid; v_card uuid; v_phone uuid;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597001');
  v_ev := pg_temp.t462_event(v_conv, 'Clásica 90000 GYD', 'wamid.462.1a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.1a', 0, 'palabra', 'clasica'),
    pg_temp.t462_item(v_ev, 'wamid.462.1a', 1, 'monto', '90000', 'GYD')), 'exec462-1a');
  v_ev := pg_temp.t462_event(v_conv, '9200000000000711 59900001', 'wamid.462.1b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.1b', 0, 'tarjeta', '9200000000000711'),
    pg_temp.t462_item(v_ev, 'wamid.462.1b', 1, 'celular', '59900001')), 'exec462-1b');

  SELECT pg_temp.t462_n(v_conv), pg_temp.t462_parte_de(v_conv, 'tarjeta', '9200000000000711'),
         pg_temp.t462_parte_de(v_conv, 'celular', '59900001')
    INTO v_n, v_card, v_phone;
  v_serv := pg_temp.t462_servicio(v_conv, 1);
  v_monto := pg_temp.t462_monto(v_conv, 1);
  v_parte := (SELECT p.id FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
               WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.posicion = 1);
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '1: the card+phone must land on the one clasica intent (got % part(s), first %)', v_n, v_serv;
  END IF;
  IF v_card IS DISTINCT FROM v_parte OR v_phone IS DISTINCT FROM v_parte THEN
    RAISE EXCEPTION '1: the card and the phone must both be on the intent part';
  END IF;
  IF v_monto IS DISTINCT FROM 90000 THEN
    RAISE EXCEPTION '1: the intent keeps its amount, got %', v_monto;
  END IF;
END $$;

-- ── §2: early efectivo with an amount, then phone -> ONE efectivo part ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text;
  v_monto numeric; v_phone uuid;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597002');
  v_ev := pg_temp.t462_event(v_conv, 'efectivo 58720 GYD', 'wamid.462.2a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.2a', 0, 'palabra', 'efectivo'),
    pg_temp.t462_item(v_ev, 'wamid.462.2a', 1, 'monto', '58720', 'GYD')), 'exec462-2a');
  v_ev := pg_temp.t462_event(v_conv, '59900002', 'wamid.462.2b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.2b', 0, 'celular', '59900002')), 'exec462-2b');

  v_n := pg_temp.t462_n(v_conv);
  v_serv := pg_temp.t462_servicio(v_conv, 1);
  v_monto := pg_temp.t462_monto(v_conv, 1);
  v_phone := pg_temp.t462_parte_de(v_conv, 'celular', '59900002');
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'efectivo_usd' THEN
    RAISE EXCEPTION '2: the phone must land on the one efectivo_usd intent (got % part(s), first %)', v_n, v_serv;
  END IF;
  IF v_phone IS NULL OR v_monto IS DISTINCT FROM 58720 THEN
    RAISE EXCEPTION '2: the phone must join the intent and keep its amount';
  END IF;
END $$;

-- ── §3: two words then one datum -> one part (the last word wins) ───────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597003');
  v_ev := pg_temp.t462_event(v_conv, 'Clásica', 'wamid.462.3a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.3a', 0, 'palabra', 'clasica')), 'exec462-3a');
  v_ev := pg_temp.t462_event(v_conv, 'tropical', 'wamid.462.3b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.3b', 0, 'palabra', 'tropical')), 'exec462-3b');
  v_ev := pg_temp.t462_event(v_conv, '9200000000000731', 'wamid.462.3c');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.3c', 0, 'tarjeta', '9200000000000731')), 'exec462-3c');
  v_n := pg_temp.t462_n(v_conv);
  v_serv := pg_temp.t462_servicio(v_conv, 1);
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'tropical' THEN
    RAISE EXCEPTION '3: two words then one datum must be one part, the last word (got % part(s), first %)', v_n, v_serv;
  END IF;
END $$;

-- ── §3b: a legacy second waiting intent is removed by the datum ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_d uuid; v_second uuid;
  v_n int; v_estado text; v_card uuid; v_parte uuid;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597004');
  v_ev := pg_temp.t462_event(v_conv, 'Clásica', 'wamid.462.4a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.4a', 0, 'palabra', 'clasica')), 'exec462-4a');
  v_d := pg_temp.t462_draft(v_conv);
  -- Simulate the pre-462 duplicate: a second waiting intent of the same family.
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d, 99, 'clasica') RETURNING id INTO v_second;

  v_ev := pg_temp.t462_event(v_conv, '9200000000000741', 'wamid.462.4b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.4b', 0, 'tarjeta', '9200000000000741')), 'exec462-4b');

  v_n := pg_temp.t462_n(v_conv);
  v_card := pg_temp.t462_parte_de(v_conv, 'tarjeta', '9200000000000741');
  v_parte := (SELECT p.id FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
               WHERE b.conversation_id = v_conv AND p.estado = 'active'
               ORDER BY p.posicion LIMIT 1);
  -- (483) The legacy duplicate is either absorbed (pre-483, oldest waiting
  -- part wins) or is the only remaining part (post-483): either way the card
  -- lands on the single active part.
  IF v_n <> 1 THEN
    RAISE EXCEPTION '4: the card must leave one active part, got %', v_n;
  END IF;
  IF v_card IS DISTINCT FROM v_parte THEN
    RAISE EXCEPTION '4: the oldest intent must take the card datum';
  END IF;
END $$;

-- ── §4: two cards with one intent -> the second card is cuban_card ──────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_1 text; v_2 text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597005');
  v_ev := pg_temp.t462_event(v_conv, 'Clásica', 'wamid.462.5a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.5a', 0, 'palabra', 'clasica')), 'exec462-5a');
  v_ev := pg_temp.t462_event(v_conv, '9200000000000751', 'wamid.462.5b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.5b', 0, 'tarjeta', '9200000000000751')), 'exec462-5b');
  v_ev := pg_temp.t462_event(v_conv, '9200000000000752', 'wamid.462.5c');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.5c', 0, 'tarjeta', '9200000000000752')), 'exec462-5c');
  v_1 := pg_temp.t462_servicio(v_conv, 1);
  v_2 := pg_temp.t462_servicio(v_conv, 2);
  IF v_1 IS DISTINCT FROM 'clasica' OR v_2 IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION '5: two cards with one intent (got %, %)', v_1, v_2;
  END IF;
END $$;

-- ── §5: an intent with no datum stays a single incomplete part ──────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text; v_datos int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t462_setup();
  v_conv := pg_temp.t462_conv(v_user, v_acc, '59904597006');
  v_ev := pg_temp.t462_event(v_conv, 'Clásica', 'wamid.462.6a');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.6a', 0, 'palabra', 'clasica')), 'exec462-6a');
  v_ev := pg_temp.t462_event(v_conv, 'tropical', 'wamid.462.6b');
  PERFORM pg_temp.t462_ingest(v_conv, jsonb_build_array(
    pg_temp.t462_item(v_ev, 'wamid.462.6b', 0, 'palabra', 'tropical')), 'exec462-6b');
  SELECT count(*) INTO v_datos FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo IN ('tarjeta', 'celular') AND d.reemplazado_en IS NULL;
  -- (483) A word alone is a signal and creates no part; the new assertion
  -- pedido-borrador-palabra-senal covers that rule.
  IF v_datos <> 0 THEN
    RAISE EXCEPTION '6: an intent with no datum must not create a named datum part (got % datum(s))', v_datos;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
