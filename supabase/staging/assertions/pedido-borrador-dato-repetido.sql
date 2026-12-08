\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 463: a repeated datum value never crashes and never leaves
-- two current datums of the same field and value.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t463_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test463') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t463_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test463', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t463_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t463_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t463_partes(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t463_servicio(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT p.servicio FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND p.estado = 'active'
   ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.t463_current(p_conv uuid, p_campo text, p_valor text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = p_conv AND d.campo = p_campo AND d.valor = p_valor
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
$f$;

CREATE FUNCTION pg_temp.t463_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: the exact crash — same phone in two messages with an efectivo intent
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_serv text; v_d int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t463_setup();
  v_conv := pg_temp.t463_conv(v_user, v_acc, '59904599001');
  v_ev := pg_temp.t463_event(v_conv, 'efectivo', 'wamid.463.1a');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.1a', 0, 'palabra', 'efectivo')), 'exec463-1a');
  v_ev := pg_temp.t463_event(v_conv, '59900001', 'wamid.463.1b');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.1b', 0, 'celular', '59900001')), 'exec463-1b');
  -- A second efectivo word creates a second waiting intent while the first
  -- already carries the phone; the repeated phone must not violate the index.
  v_ev := pg_temp.t463_event(v_conv, 'efectivo', 'wamid.463.1c');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.1c', 0, 'palabra', 'efectivo')), 'exec463-1c');
  v_ev := pg_temp.t463_event(v_conv, '59900001', 'wamid.463.1d');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.1d', 0, 'celular', '59900001')), 'exec463-1d');

  v_n := pg_temp.t463_partes(v_conv);
  v_serv := pg_temp.t463_servicio(v_conv);
  v_d := pg_temp.t463_current(v_conv, 'celular', '59900001');
  IF v_n <> 1 OR v_serv IS DISTINCT FROM 'efectivo_usd' THEN
    RAISE EXCEPTION '1: the repeated phone must keep one efectivo part (got % part(s), first %)', v_n, v_serv;
  END IF;
  IF v_d <> 1 THEN
    RAISE EXCEPTION '1: exactly one current celular 59900001 expected, got %', v_d;
  END IF;
END $$;

-- ── §2: the same value twice in the same burst ──────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_d int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t463_setup();
  v_conv := pg_temp.t463_conv(v_user, v_acc, '59904599002');
  v_ev := pg_temp.t463_event(v_conv, 'efectivo 59900002 59900002', 'wamid.463.2a');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.2a', 0, 'palabra', 'efectivo'),
    pg_temp.t463_item(v_ev, 'wamid.463.2a', 1, 'celular', '59900002'),
    pg_temp.t463_item(v_ev, 'wamid.463.2a', 2, 'celular', '59900002')), 'exec463-2a');
  v_n := pg_temp.t463_partes(v_conv);
  v_d := pg_temp.t463_current(v_conv, 'celular', '59900002');
  IF v_n <> 1 OR v_d <> 1 THEN
    RAISE EXCEPTION '2: the same phone twice in one burst must leave one part and one datum (got %, %)', v_n, v_d;
  END IF;
END $$;

-- ── §3: the same card twice (456 path) ──────────────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_d int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t463_setup();
  v_conv := pg_temp.t463_conv(v_user, v_acc, '59904599003');
  v_ev := pg_temp.t463_event(v_conv, '9200000000000811', 'wamid.463.3a');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.3a', 0, 'tarjeta', '9200000000000811')), 'exec463-3a');
  v_ev := pg_temp.t463_event(v_conv, '9200000000000811', 'wamid.463.3b');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.3b', 0, 'tarjeta', '9200000000000811')), 'exec463-3b');
  v_n := pg_temp.t463_partes(v_conv);
  v_d := pg_temp.t463_current(v_conv, 'tarjeta', '9200000000000811');
  IF v_n <> 1 OR v_d <> 1 THEN
    RAISE EXCEPTION '3: the same card twice must leave one part and one current card (got %, %)', v_n, v_d;
  END IF;
END $$;

-- ── §4: a repeated Zelle account keeps the 451/452 doubt path ───────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_n int; v_dudas int; v_given int;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t463_setup();
  v_conv := pg_temp.t463_conv(v_user, v_acc, '59904599004');
  v_ev := pg_temp.t463_event(v_conv, 'cliente463@example.com', 'wamid.463.4a');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.4a', 0, 'zelle_cuenta', 'cliente463@example.com')), 'exec463-4a');
  v_ev := pg_temp.t463_event(v_conv, 'cliente463@example.com', 'wamid.463.4b');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.4b', 0, 'zelle_cuenta', 'cliente463@example.com')), 'exec463-4b');
  v_n := pg_temp.t463_partes(v_conv);
  SELECT count(*) INTO v_dudas FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'zelle_cuenta'
     AND d.duda_motivo = 'duplicate_zelle_account' AND d.reemplazado_en IS NULL;
  SELECT count(*) INTO v_given FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'zelle_cuenta'
     AND d.estado <> 'doubtful' AND d.reemplazado_en IS NULL;
  IF v_n <> 1 OR v_dudas <> 1 OR v_given <> 1 THEN
    RAISE EXCEPTION '4: the repeated Zelle account must keep one part, one given account and one doubt (got %, %, %)', v_n, v_dudas, v_given;
  END IF;
END $$;

-- ── §5: a repeat after the part was already complete ────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_p uuid; v_n int; v_d int; v_comp boolean;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t463_setup();
  v_conv := pg_temp.t463_conv(v_user, v_acc, '59904599005');
  v_ev := pg_temp.t463_event(v_conv, 'efectivo 58720 GYD', 'wamid.463.5a');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.5a', 0, 'palabra', 'efectivo'),
    pg_temp.t463_item(v_ev, 'wamid.463.5a', 1, 'monto', '58720', 'GYD')), 'exec463-5a');
  v_ev := pg_temp.t463_event(v_conv, '59900003', 'wamid.463.5b');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.5b', 0, 'celular', '59900003')), 'exec463-5b');
  SELECT p.id INTO v_p FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' LIMIT 1;
  -- efectivo_usd needs a direccion: add the address datum so the part is complete.
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  SELECT b.id, v_p, 'direccion', 'Calle 1', 'given', 'text'
    FROM cerebro_borrador b WHERE b.conversation_id = v_conv AND b.estado = 'open';
  v_comp := (public._cerebro_borrador_parte_completa(v_p) ->> 'completa')::boolean;
  IF NOT coalesce(v_comp, false) THEN
    RAISE EXCEPTION '5: fixture must be a complete efectivo part';
  END IF;
  v_ev := pg_temp.t463_event(v_conv, '59900003', 'wamid.463.5c');
  PERFORM pg_temp.t463_ingest(v_conv, jsonb_build_array(
    pg_temp.t463_item(v_ev, 'wamid.463.5c', 0, 'celular', '59900003')), 'exec463-5c');
  v_n := pg_temp.t463_partes(v_conv);
  v_d := pg_temp.t463_current(v_conv, 'celular', '59900003');
  IF v_n <> 1 OR v_d <> 1 THEN
    RAISE EXCEPTION '5: a repeat after completion must leave one part and one datum (got %, %)', v_n, v_d;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
