\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 484: a pending intent is visible in the rendered `tabla`.
--
-- The Decisor injects only `borrador.tabla`; `senales` is a sibling field it
-- never reads. A single-word request ("quiero una recarga", no amount yet)
-- must therefore surface as a final SIGNAL line in `tabla`, never in
-- `faltantes` or `dudas` (a negated or quoted word must not revive the Mirian
-- false positive).
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t484_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test484') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t484_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test484', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t484_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t484_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t484_ver(p_conv uuid) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ver(p_conv, 'exec484-ver');
$f$;

CREATE FUNCTION pg_temp.t484_last(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT (string_to_array(public.cerebro_borrador_ver(p_conv, 'exec484-last') ->> 'tabla', chr(10)))
         [array_length(string_to_array(public.cerebro_borrador_ver(p_conv, 'exec484-last') ->> 'tabla', chr(10)), 1)];
$f$;

CREATE FUNCTION pg_temp.t484_n(p_conv uuid) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active';
$f$;

CREATE FUNCTION pg_temp.t484_count(p_conv uuid, p_serv text) RETURNS int
LANGUAGE sql AS $f$
  SELECT count(*)::int FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = p_conv AND b.estado = 'open' AND p.estado = 'active'
     AND p.servicio = p_serv;
$f$;

CREATE FUNCTION pg_temp.t484_setup() RETURNS TABLE(v_user uuid, v_acc uuid)
LANGUAGE sql AS $f$
  SELECT p.user_id, p.account_id
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
$f$;

-- ── §1: a single-word intent renders the final SENALES line ─────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb; v_last text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t484_setup();
  v_conv := pg_temp.t484_conv(v_user, v_acc, '59904840001');
  v_ev := pg_temp.t484_event(v_conv, 'quiero una recarga', 'wamid.484.1a');
  PERFORM pg_temp.t484_ingest(v_conv, jsonb_build_array(
    pg_temp.t484_item(v_ev, 'wamid.484.1a', 0, 'palabra', 'recarga')), 'exec484-1a');
  IF pg_temp.t484_n(v_conv) <> 0 THEN
    RAISE EXCEPTION '1: a word alone must not create a part, got %', pg_temp.t484_n(v_conv);
  END IF;
  v_ver := pg_temp.t484_ver(v_conv);
  v_last := pg_temp.t484_last(v_conv);
  IF v_last IS DISTINCT FROM 'SENALES: recarga (mencionado, sin monto ni numero)' THEN
    RAISE EXCEPTION '1: the last tabla line must be the signal, got %', v_last;
  END IF;
  IF NOT (v_ver -> 'senales') @> '["recarga"]'::jsonb THEN
    RAISE EXCEPTION '1: the senales field must stay, got %', v_ver -> 'senales';
  END IF;
  IF jsonb_array_length(v_ver -> 'faltantes') <> 0 THEN
    RAISE EXCEPTION '1: the signal may not enter faltantes, got %', v_ver -> 'faltantes';
  END IF;
  IF jsonb_array_length(v_ver -> 'dudas') <> 0 THEN
    RAISE EXCEPTION '1: the signal may not enter dudas, got %', v_ver -> 'dudas';
  END IF;
END $$;

-- ── §2: a negated word never enters faltantes (the Mirian lesson) ───────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb; v_falt text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t484_setup();
  v_conv := pg_temp.t484_conv(v_user, v_acc, '59904840002');
  v_ev := pg_temp.t484_event(v_conv, 'no le cobren recarga', 'wamid.484.2a');
  PERFORM pg_temp.t484_ingest(v_conv, jsonb_build_array(
    pg_temp.t484_item(v_ev, 'wamid.484.2a', 0, 'palabra', 'recarga')), 'exec484-2a');
  v_ver := pg_temp.t484_ver(v_conv);
  SELECT string_agg(x, ' | ') INTO v_falt FROM jsonb_array_elements_text(v_ver -> 'faltantes') x;
  IF coalesce(v_falt, '') ~ 'intencion' OR coalesce(v_falt, '') ~ 'recarga' THEN
    RAISE EXCEPTION '2: a negated word must not appear in faltantes, got %', v_falt;
  END IF;
  IF jsonb_array_length(v_ver -> 'faltantes') <> 0 OR jsonb_array_length(v_ver -> 'dudas') <> 0 THEN
    RAISE EXCEPTION '2: a negated word may not add faltantes/dudas, got % / %',
      v_ver -> 'faltantes', v_ver -> 'dudas';
  END IF;
END $$;

-- ── §3: the Mirian block shape (extractor drops its word) has no SENALES line ─
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t484_setup();
  v_conv := pg_temp.t484_conv(v_user, v_acc, '59904840003');
  v_ev := pg_temp.t484_event(v_conv,
    'No: Recarga, préstamo, tarjeta. Mínimo 50, máximo 500. zelle: mirian.perez@example.com',
    'wamid.484.3a');
  -- The extractor already drops the banned word: no palabra item reaches us.
  PERFORM pg_temp.t484_ingest(v_conv, jsonb_build_array(
    pg_temp.t484_item(v_ev, 'wamid.484.3a', 0, 'zelle_cuenta', 'mirian.perez@example.com'),
    pg_temp.t484_item(v_ev, 'wamid.484.3a', 1, 'monto', '50'),
    pg_temp.t484_item(v_ev, 'wamid.484.3a', 2, 'monto', '500')), 'exec484-3a');
  v_ver := pg_temp.t484_ver(v_conv);
  IF pg_temp.t484_count(v_conv, 'recarga') <> 0 THEN
    RAISE EXCEPTION '3: the Mirian shape must not create a recarga part';
  END IF;
  IF position('SENALES:' in (v_ver ->> 'tabla')) > 0 THEN
    RAISE EXCEPTION '3: the Mirian shape must not render a SENALES line, got %', v_ver ->> 'tabla';
  END IF;
  IF jsonb_array_length(v_ver -> 'senales') <> 0 THEN
    RAISE EXCEPTION '3: the Mirian shape must leave no signal, got %', v_ver -> 'senales';
  END IF;
END $$;

-- ── §4: a variant intent is named as the tabla names the service ────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_last text;
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t484_setup();
  v_conv := pg_temp.t484_conv(v_user, v_acc, '59904840004');
  v_ev := pg_temp.t484_event(v_conv, 'Clásica', 'wamid.484.4a');
  PERFORM pg_temp.t484_ingest(v_conv, jsonb_build_array(
    pg_temp.t484_item(v_ev, 'wamid.484.4a', 0, 'palabra', 'clasica')), 'exec484-4a');
  v_last := pg_temp.t484_last(v_conv);
  IF v_last IS DISTINCT FROM 'SENALES: clasica (mencionado, sin monto ni numero)' THEN
    RAISE EXCEPTION '4: a variant signal must use the tabla service name, got %', v_last;
  END IF;
END $$;

-- ── §5: the existing render fields are unchanged ────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_ver jsonb; v_lines text[];
BEGIN
  SELECT * INTO v_user, v_acc FROM pg_temp.t484_setup();
  v_conv := pg_temp.t484_conv(v_user, v_acc, '59904840005');
  v_ev := pg_temp.t484_event(v_conv, '9200000000004841', 'wamid.484.5a');
  PERFORM pg_temp.t484_ingest(v_conv, jsonb_build_array(
    pg_temp.t484_item(v_ev, 'wamid.484.5a', 0, 'tarjeta', '9200000000004841')), 'exec484-5a');
  v_ver := pg_temp.t484_ver(v_conv);
  IF position('SENALES:' in (v_ver ->> 'tabla')) > 0 THEN
    RAISE EXCEPTION '5: a plain card draft must not render a SENALES line';
  END IF;
  IF jsonb_array_length(v_ver -> 'senales') <> 0 THEN
    RAISE EXCEPTION '5: a plain card draft must leave senales empty';
  END IF;
  v_lines := string_to_array(v_ver ->> 'tabla', chr(10));
  IF v_lines[1] !~ '^PEDIDO \(v[0-9]+\)$' THEN
    RAISE EXCEPTION '5: the first line must stay the order header, got %', v_lines[1];
  END IF;
  IF v_lines[2] !~ '^1\. cuban_card \| tarjeta \.\.\.4841 \| falta ' THEN
    RAISE EXCEPTION '5: the part line changed, got %', v_lines[2];
  END IF;
  IF v_lines[3] IS DISTINCT FROM 'DEPOSITO: sin deposito' THEN
    RAISE EXCEPTION '5: the deposit line changed, got %', v_lines[3];
  END IF;
  IF v_lines[4] IS DISTINCT FROM 'ULTIMA PARTE: 1' THEN
    RAISE EXCEPTION '5: the last part line changed, got %', v_lines[4];
  END IF;
  IF jsonb_array_length(v_ver -> 'partes') <> 1
     OR jsonb_array_length(v_ver -> 'sueltos') <> 0
     OR jsonb_array_length(v_ver -> 'dudas') <> 0 THEN
    RAISE EXCEPTION '5: the render fields changed: % / % / %',
      v_ver -> 'partes', v_ver -> 'sueltos', v_ver -> 'dudas';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
