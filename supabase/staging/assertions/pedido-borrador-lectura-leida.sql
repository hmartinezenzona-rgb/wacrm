\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 455: an amount reading must never exceed the available money
-- (verified deposit, else the draft total); discard, never clamp.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t455_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test455') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t455_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test455', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t455_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t455_parte(p_draft uuid, p_pos int, p_serv text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_draft, p_pos, p_serv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t455_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t455_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t455_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t455_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t455_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T455-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: deposit 1000, "360" -> the 360000 reading is discarded ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_op uuid; v_res jsonb; v_reads jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550001');
  v_d := pg_temp.t455_draft(v_conv);
  v_p := pg_temp.t455_parte(v_d, 1, 'saldo');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'numero_recarga', '59904551');
  v_op := pg_temp.t455_op(v_conv, 1000);
  PERFORM pg_temp.t455_dep(v_op, 1000, '1');
  v_ev := pg_temp.t455_event(v_conv, '360', 'wamid.455.1');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.1', 0, 'monto', '360')), 'exec455-1');

  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS NOT DISTINCT FROM 360000 OR v_row.monto_origen = 'customer' THEN
    RAISE EXCEPTION '1: a 360000 reading against a 1000 deposit must be discarded, part got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) r
                  WHERE r ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION '1: the impossible amount must be rejected as today, got %', v_res -> 'rechazados';
  END IF;
  v_reads := public._cerebro_borrador_lecturas_monto(360, NULL, ARRAY['saldo'], 1000);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_reads -> 'validas', '[]'::jsonb)) x
              WHERE (x ->> 'monto_gyd')::numeric = 360000) THEN
    RAISE EXCEPTION '1: the 360000 reading must not be valid, got %', v_reads -> 'validas';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_reads -> 'descartadas', '[]'::jsonb)) x
                  WHERE (x ->> 'monto_gyd')::numeric = 360000 AND x ->> 'reason' = 'exceeds_available') THEN
    RAISE EXCEPTION '1: the discarded 360000 reading must say exceeds_available, got %', v_reads -> 'descartadas';
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec455-1');
  IF v_row.monto_gyd IS NULL
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                      WHERE f LIKE 'parte 1: monto%') THEN
    RAISE EXCEPTION '1: the render must keep the pending amount line when the part stays unpaid, got %', v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §2: deposit 12400, 2293445 -> discarded, no amount, no surplus invented ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_op uuid; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550002');
  v_d := pg_temp.t455_draft(v_conv);
  v_p := pg_temp.t455_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'tarjeta', '9200000000005502');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'celular', '59904552');
  v_op := pg_temp.t455_op(v_conv, 12400);
  PERFORM pg_temp.t455_dep(v_op, 12400, '2');
  v_ev := pg_temp.t455_event(v_conv, '2293445', 'wamid.455.2');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.2', 0, 'monto', '2293445')), 'exec455-2');

  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS NOT DISTINCT FROM 2293445 OR v_row.monto_origen = 'customer' THEN
    RAISE EXCEPTION '2: a 2293445 reading against a 12400 deposit must be discarded, part got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec455-2');
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '2: no surplus may be invented while the part awaits an amount, got %', v_ver -> 'total';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE 'sobrante%') THEN
    RAISE EXCEPTION '2: no surplus line may appear, got %', v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §3: deposit 20000, "15" -> the x1000 reading survives as 15000 ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_op uuid; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550003');
  v_d := pg_temp.t455_draft(v_conv);
  v_p := pg_temp.t455_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'tarjeta', '9200000000005503');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'celular', '59904553');
  v_op := pg_temp.t455_op(v_conv, 20000);
  PERFORM pg_temp.t455_dep(v_op, 20000, '3');
  v_ev := pg_temp.t455_event(v_conv, '15', 'wamid.455.3');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.3', 0, 'monto', '15')), 'exec455-3');
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 15000 OR v_row.monto_original IS DISTINCT FROM 15 THEN
    RAISE EXCEPTION '3: "15" with a 20000 deposit must stay 15000, got monto % original %',
      v_row.monto_gyd, v_row.monto_original;
  END IF;
END $$;

-- ── §4: a reading exactly equal to the deposit is accepted ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_op uuid; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550004');
  v_d := pg_temp.t455_draft(v_conv);
  v_p := pg_temp.t455_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'tarjeta', '9200000000005504');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'celular', '59904554');
  v_op := pg_temp.t455_op(v_conv, 15000);
  PERFORM pg_temp.t455_dep(v_op, 15000, '4');
  v_ev := pg_temp.t455_event(v_conv, '15', 'wamid.455.4');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.4', 0, 'monto', '15')), 'exec455-4');
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION '4: a reading equal to the deposit must be accepted, got %', v_row.monto_gyd;
  END IF;
END $$;

-- ── §5: no deposit and no draft total -> behaviour unchanged ────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550005');
  v_d := pg_temp.t455_draft(v_conv);
  v_p := pg_temp.t455_parte(v_d, 1, 'saldo');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'numero_recarga', '59904555');
  v_ev := pg_temp.t455_event(v_conv, '360', 'wamid.455.5');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.5', 0, 'monto', '360')), 'exec455-5');
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 360000 THEN
    RAISE EXCEPTION '5: with no deposit and no total the 360000 reading must stay, got %', v_row.monto_gyd;
  END IF;
END $$;

-- ── §6: the same with the draft total instead of a deposit ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE; v_reads jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t455_conv(v_user, v_acc, '59904550006');
  v_d := pg_temp.t455_draft(v_conv);
  UPDATE cerebro_borrador SET total_gyd = 1000 WHERE id = v_d;
  v_p := pg_temp.t455_parte(v_d, 1, 'saldo');
  PERFORM pg_temp.t455_dato(v_d, v_p, 'numero_recarga', '59904556');
  v_ev := pg_temp.t455_event(v_conv, '360', 'wamid.455.6');
  v_res := pg_temp.t455_ingest(v_conv, jsonb_build_array(
    pg_temp.t455_item(v_ev, 'wamid.455.6', 0, 'monto', '360')), 'exec455-6');
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS NOT DISTINCT FROM 360000 OR v_row.monto_origen = 'customer' THEN
    RAISE EXCEPTION '6: the draft total must cap the reading too, part got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  v_reads := public._cerebro_borrador_lecturas_monto(360, NULL, ARRAY['saldo'], 1000);
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_reads -> 'validas', '[]'::jsonb)) x
              WHERE (x ->> 'monto_gyd')::numeric = 360000) THEN
    RAISE EXCEPTION '6: the 360000 reading must not be valid against the draft total';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
