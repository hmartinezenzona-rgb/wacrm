\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 461: a card-variant word persists across bursts and names
-- the part when the datum the service requires arrives.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t461_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test461') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t461_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test461', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t461_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', NULL);
$f$;

CREATE FUNCTION pg_temp.t461_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t461_servicio(p_conv uuid, p_pos int) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active' AND p.posicion = p_pos;
$f$;

CREATE FUNCTION pg_temp.t461_parte_de(p_conv uuid, p_campo text, p_valor text) RETURNS uuid
LANGUAGE sql AS $f$
  SELECT d.parte_id FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = p_campo AND d.valor = p_valor
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
   ORDER BY d.id DESC LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t461_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: "Clásica" early, card + phone later -> clasica with the phone ───────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_part uuid; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t461_setup();
  v_conv := pg_temp.t461_conv(v_user, v_acc, '59904596001');
  v_ev := pg_temp.t461_event(v_conv, 'Clásica', 'wamid.461.1a');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.1a', 0, 'palabra', 'clasica')), 'exec461-1a');
  v_ev := pg_temp.t461_event(v_conv, '9200000000000411 59900001', 'wamid.461.1b');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.1b', 0, 'tarjeta', '9200000000000411'),
    pg_temp.t461_item(v_ev, 'wamid.461.1b', 1, 'celular', '59900001')), 'exec461-1b');
  v_serv := pg_temp.t461_servicio(v_conv, 1);
  v_part := pg_temp.t461_parte_de(v_conv, 'celular', '59900001');
  IF v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '1: the early Clasica word must name the later card part, got %', v_serv;
  END IF;
  IF v_part IS DISTINCT FROM (SELECT p.id FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id=p.borrador_id
                               WHERE b.conversation_id=v_conv AND p.estado='active' AND p.posicion=1) THEN
    RAISE EXCEPTION '1: the later phone must join the clasica part';
  END IF;
END $$;

-- ── §2: "efectivo" early, phone later -> an efectivo_usd part ───────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_part uuid; v_n int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t461_setup();
  v_conv := pg_temp.t461_conv(v_user, v_acc, '59904596002');
  v_ev := pg_temp.t461_event(v_conv, 'efectivo', 'wamid.461.2a');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.2a', 0, 'palabra', 'efectivo')), 'exec461-2a');
  v_ev := pg_temp.t461_event(v_conv, '59900002', 'wamid.461.2b');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.2b', 0, 'celular', '59900002')), 'exec461-2b');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id=p.borrador_id
   WHERE b.conversation_id=v_conv AND p.estado='active';
  v_serv := pg_temp.t461_servicio(v_conv, 1);
  v_part := pg_temp.t461_parte_de(v_conv, 'celular', '59900002');
  IF v_serv IS DISTINCT FROM 'efectivo_usd' OR v_n <> 1 THEN
    RAISE EXCEPTION '2: the early efectivo word plus a later phone must be one efectivo_usd part (got %, % parts)', v_serv, v_n;
  END IF;
  IF v_part IS NULL THEN
    RAISE EXCEPTION '2: the later phone must join the efectivo_usd part';
  END IF;
END $$;

-- ── §3: two variants in two bursts -> the last explicit one wins ────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t461_setup();
  v_conv := pg_temp.t461_conv(v_user, v_acc, '59904596003');
  v_ev := pg_temp.t461_event(v_conv, 'Clásica', 'wamid.461.3a');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.3a', 0, 'palabra', 'clasica')), 'exec461-3a');
  v_ev := pg_temp.t461_event(v_conv, 'tropical', 'wamid.461.3b');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.3b', 0, 'palabra', 'tropical')), 'exec461-3b');
  v_ev := pg_temp.t461_event(v_conv, '9200000000000431', 'wamid.461.3c');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.3c', 0, 'tarjeta', '9200000000000431')), 'exec461-3c');
  v_serv := pg_temp.t461_servicio(v_conv, 1);
  IF v_serv IS DISTINCT FROM 'tropical' THEN
    RAISE EXCEPTION '3: the last explicit variant word must win, got %', v_serv;
  END IF;
END $$;

-- ── §4: a variant word with no datum creates no named part ──────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_serv text; v_n int; v_datos int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t461_setup();
  v_conv := pg_temp.t461_conv(v_user, v_acc, '59904596004');
  v_ev := pg_temp.t461_event(v_conv, 'Clásica', 'wamid.461.4a');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.4a', 0, 'palabra', 'clasica')), 'exec461-4a');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id=p.borrador_id
   WHERE b.conversation_id=v_conv AND p.estado='active';
  SELECT count(*) INTO v_datos FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id=d.borrador_id
   WHERE b.conversation_id=v_conv AND d.campo IN ('tarjeta','celular') AND d.reemplazado_en IS NULL;
  v_serv := pg_temp.t461_servicio(v_conv, 1);
  IF v_datos <> 0 THEN
    RAISE EXCEPTION '4: a variant word alone must not create a named datum part, got % datum(s)', v_datos;
  END IF;
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION '4: the word alone must leave one waiting intent part, got % part(s), first %', v_n, v_serv;
  END IF;
END $$;

-- ── §5: a second card after the intent was consumed stays cuban_card ────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_1 text; v_2 text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t461_setup();
  v_conv := pg_temp.t461_conv(v_user, v_acc, '59904596005');
  v_ev := pg_temp.t461_event(v_conv, 'Clásica', 'wamid.461.5a');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.5a', 0, 'palabra', 'clasica')), 'exec461-5a');
  v_ev := pg_temp.t461_event(v_conv, '9200000000000451', 'wamid.461.5b');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.5b', 0, 'tarjeta', '9200000000000451')), 'exec461-5b');
  v_ev := pg_temp.t461_event(v_conv, '9200000000000452', 'wamid.461.5c');
  PERFORM pg_temp.t461_ingest(v_conv, jsonb_build_array(
    pg_temp.t461_item(v_ev, 'wamid.461.5c', 0, 'tarjeta', '9200000000000452')), 'exec461-5c');
  v_1 := pg_temp.t461_servicio(v_conv, 1);
  v_2 := pg_temp.t461_servicio(v_conv, 2);
  IF v_1 IS DISTINCT FROM 'clasica' OR v_2 IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION '5: the consumed intent must not leak (got %, %)', v_1, v_2;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
