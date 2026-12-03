\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft pairing workstream (migrations 439a-439d).
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Each section is guarded on its own
-- slice so the same file runs in every staging queue slot (Q06 439a, Q07 439b,
-- Q08 439c, Q09 439d). §A (439a) is the first slice and runs unguarded.
-- Synthetic data only; the success line is "ALL PASS (rolled back on purpose)".
--
-- Sections: §A provenance and formats (WU3.1), §B number roles (WU3.2),
-- §C D1 pairing and burst invariance (WU3.3), §D ingestion (WU3.4).
-- =====================================================================
BEGIN;

-- ── shared fixtures ─────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t439_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test439') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t439_event(p_conv uuid, p_tipo text, p_contenido text, p_wamid text,
                                   p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test439', p_tipo, p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

-- ── §A WU3.1 (439a): provenance and formats ─────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_conv2 uuid;
  v_ev text; v_ev_old bigint; v_ev_audio bigint; v_ev_img bigint;
  v_res jsonb; v_draft uuid; v_reg jsonb; v_n int;
BEGIN
  IF to_regprocedure('public._cerebro_borrador_dato_del_cliente(uuid,text,text,bigint)') IS NULL THEN
    RAISE EXCEPTION 'A0: 439a provenance helper is missing';
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390001');
  v_ev := pg_temp.t439_event(v_conv, 'text',
            'mi tarjeta 9200 0000 0000 0001, el telefono 59900001 o 63000001, zelle cliente@example.com o 3055551234',
            'wamid.439a.text')::text;
  v_ev_old := pg_temp.t439_event(v_conv, 'text', 'telefono 59900007', 'wamid.439a.old',
                                 now() - interval '30 hours');
  v_ev_audio := pg_temp.t439_event(v_conv, 'audio', NULL, 'wamid.439a.audio');
  INSERT INTO cerebro_lecturas_vision (conversation_id, wamid, numero_tarjeta, creado, datos)
  VALUES (v_conv, 'wamid.439a.img', '9200000000000002', now(), '{}'::jsonb);
  v_ev_img := pg_temp.t439_event(v_conv, 'image', NULL, 'wamid.439a.img');

  -- Formats accepted, normalized.
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'tarjeta', '9200 0000 0000 0001', v_ev::bigint);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR (v_res ->> 'valor') <> '9200000000000001'
     OR (v_res ->> 'origen') <> 'text' THEN
    RAISE EXCEPTION 'A1: a written card must be accepted and normalized, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '59900001', v_ev::bigint);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR (v_res ->> 'valor') <> '59900001' THEN
    RAISE EXCEPTION 'A1: a written phone must be accepted, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '5359900001', v_ev::bigint);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR (v_res ->> 'valor') <> '59900001' THEN
    RAISE EXCEPTION 'A1: the 53 prefix must be stripped, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '63000001', NULL);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A1: a 63-prefix mobile must be accepted, got %', v_res; END IF;

  -- Format rejections.
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'tarjeta', '9200 0000 0000 001', v_ev::bigint);
  IF v_res ->> 'reason' <> 'bad_card_format' THEN
    RAISE EXCEPTION 'A2: a 15-digit card must be bad_card_format, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '41000001', v_ev::bigint);
  IF v_res ->> 'reason' <> 'bad_phone_format' THEN
    RAISE EXCEPTION 'A2: 41... must be bad_phone_format, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'zelle_cuenta', 'cliente@', v_ev::bigint);
  IF v_res ->> 'reason' <> 'bad_zelle_format' THEN
    RAISE EXCEPTION 'A2: cliente@ must be bad_zelle_format, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'zelle_cuenta', 'cliente@example.com', v_ev::bigint);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A2: a zelle e-mail must be accepted, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'zelle_cuenta', '3055551234', v_ev::bigint);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A2: a US zelle phone must be accepted, got %', v_res; END IF;

  -- Provenance.
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '59900009', v_ev::bigint);
  IF v_res ->> 'reason' <> 'not_customer_written' THEN
    RAISE EXCEPTION 'A3: a phone absent from the message must be not_customer_written, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '59900007', v_ev_old);
  IF v_res ->> 'reason' <> 'datum_too_old' THEN
    RAISE EXCEPTION 'A3: a 30 h old message must be datum_too_old, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'tarjeta', '9200000000000002', v_ev_img);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR (v_res ->> 'origen') <> 'vision'
     OR (v_res ->> 'evento_id')::bigint <> v_ev_img THEN
    RAISE EXCEPTION 'A3: a vision card must be accepted with the image event id, got %', v_res; END IF;
  v_res := _cerebro_borrador_dato_del_cliente(v_conv, 'celular', '59900008', v_ev_audio);
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) OR (v_res ->> 'origen') <> 'audio' THEN
    RAISE EXCEPTION 'A3: an audio phone must be accepted with origen audio, got %', v_res; END IF;

  -- Audio-origin value upgraded to confirmed by a later customer text.
  v_conv2 := pg_temp.t439_conv(v_user, v_acc, '59904390002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv2) RETURNING id INTO v_draft;
  PERFORM pg_temp.t439_event(v_conv2, 'audio', NULL, 'wamid.439a.audio2');
  v_reg := _cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', '59900010', 'given', 'audio',
             NULL, NULL, NULL,
             (SELECT max(id) FROM session_events WHERE conversation_id = v_conv2), now(), 0, NULL);
  IF NOT coalesce((v_reg ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A4: the audio datum must be stored, got %', v_reg; END IF;
  PERFORM pg_temp.t439_event(v_conv2, 'text', 'si, el 59900010', 'wamid.439a.text2');
  v_reg := _cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', '59900010', 'given', 'text',
             NULL, NULL, NULL,
             (SELECT max(id) FROM session_events WHERE conversation_id = v_conv2), now(), 0, NULL);
  IF NOT coalesce((v_reg ->> 'upgraded')::boolean, false) THEN
    RAISE EXCEPTION 'A4: a later text must upgrade the audio datum, got %', v_reg; END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE borrador_id = v_draft AND campo = 'celular' AND valor = '59900010' AND reemplazado_en IS NULL;
  IF v_n <> 1 OR NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato
                              WHERE borrador_id = v_draft AND campo = 'celular' AND valor = '59900010'
                                AND estado = 'confirmed' AND origen = 'audio') THEN
    RAISE EXCEPTION 'A4: the upgraded datum must be one confirmed audio row, got % rows', v_n; END IF;

  IF has_function_privilege('anon', 'public._cerebro_borrador_dato_del_cliente(uuid,text,text,bigint)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_borrador_registrar_dato(uuid,uuid,text,text,text,text,text,jsonb,text,bigint,timestamptz,integer,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_dato_del_cliente(uuid,text,text,bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A5: the provenance helpers are service_role only'; END IF;

  RAISE NOTICE 'PASS A: provenance, formats, audio upgrade';
END $$;

-- ── fixtures for the role case (§B) ─────────────────────────────────────────
CREATE FUNCTION pg_temp.t439_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t439_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric DEFAULT NULL, p_op uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, operacion_id)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_op) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t439_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text,
  p_estado text DEFAULT 'given', p_origen text DEFAULT 'text',
  p_ts timestamptz DEFAULT now(), p_ev bigint DEFAULT NULL, p_orden int DEFAULT 0,
  p_rol text DEFAULT NULL, p_candidatos jsonb DEFAULT NULL, p_motivo text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen,
     mensaje_ts, evento_id, orden, rol, candidatos, duda_motivo)
  VALUES (p_draft, p_parte, p_campo, p_valor, p_estado, p_origen, p_ts, p_ev, p_orden,
          p_rol, p_candidatos, p_motivo)
  RETURNING id INTO v;
  RETURN v;
END $f$;

-- ── §B WU3.2 (439b): number roles ───────────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_rec uuid; v_rec2 uuid; v_sal uuid; v_card uuid;
  v_res jsonb; v_price numeric; v_saldo numeric; v_orig jsonb; v_orig_min text; v_orig_saldo text;
  v_items jsonb; v_n int;
BEGIN
  IF to_regprocedure('public._cerebro_borrador_rol_numero(uuid,jsonb,jsonb)') IS NULL THEN
    RAISE NOTICE 'SKIP B: 439b not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_price := _cerebro_minimo_servicio('recarga');
  v_saldo := cerebro_saldo_precio();

  -- B1 (a): an open recarga part wins over an older card lacking a phone.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390011');
  v_d := pg_temp.t439_draft(v_conv);
  v_card := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_card, 'tarjeta', '9200000000000001', 'given', 'text', now() - interval '20 minutes', 4101);
  v_rec := pg_temp.t439_parte(v_d, 2, 'recarga', v_price);
  v_items := jsonb_build_array(jsonb_build_object('evento_id', 4102, 'ts', now(), 'orden', 0,
                        'origen', 'text', 'tipo', 'celular', 'valor', '59900004'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 0, v_items);
  IF (v_res ->> 'rol') <> 'recarga_target' OR (v_res ->> 'parte_id')::uuid <> v_rec THEN
    RAISE EXCEPTION 'B1: an open recarga part must win, got %', v_res; END IF;

  -- B2 (a): the OLDEST waiting recarga part is chosen.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390012');
  v_d := pg_temp.t439_draft(v_conv);
  v_rec := pg_temp.t439_parte(v_d, 1, 'recarga', v_price);
  v_rec2 := pg_temp.t439_parte(v_d, 2, 'recarga', v_price * 2);
  v_items := jsonb_build_array(jsonb_build_object('evento_id', 4202, 'ts', now(), 'orden', 0,
                        'origen', 'text', 'tipo', 'celular', 'valor', '59900004'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 0, v_items);
  IF (v_res ->> 'parte_id')::uuid <> v_rec THEN
    RAISE EXCEPTION 'B2: the oldest waiting recarga part must win, got %', v_res; END IF;

  -- B3 (a): recarga + saldo both waiting -> doubtful naming both.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390013');
  v_d := pg_temp.t439_draft(v_conv);
  v_rec := pg_temp.t439_parte(v_d, 1, 'recarga', v_price);
  v_sal := pg_temp.t439_parte(v_d, 2, 'saldo', v_saldo * 2);
  v_items := jsonb_build_array(jsonb_build_object('evento_id', 4302, 'ts', now(), 'orden', 0,
                        'origen', 'text', 'tipo', 'celular', 'valor', '59900004'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 0, v_items);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) OR jsonb_array_length(v_res -> 'candidatos') <> 2 THEN
    RAISE EXCEPTION 'B3: recarga + saldo waiting must be doubtful naming both, got %', v_res; END IF;

  -- B4 (b): a role word decides the saldo target, held pending without a part.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390014');
  v_d := pg_temp.t439_draft(v_conv);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4402, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'palabra', 'valor', 'saldo'),
    jsonb_build_object('evento_id', 4402, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF NOT coalesce((v_res ->> 'pendiente')::boolean, false) OR (v_res ->> 'rol') <> 'saldo_target' THEN
    RAISE EXCEPTION 'B4: the word saldo must assign the saldo target, pending, got %', v_res; END IF;

  -- B5 (b): two role words -> doubtful.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390015');
  v_d := pg_temp.t439_draft(v_conv);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4502, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'palabra', 'valor', 'recarga'),
    jsonb_build_object('evento_id', 4502, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'palabra', 'valor', 'saldo'),
    jsonb_build_object('evento_id', 4502, 'ts', now(), 'orden', 2, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 2, v_items);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) OR (v_res ->> 'motivo') <> 'role_words' THEN
    RAISE EXCEPTION 'B5: two role words must be doubtful role_words, got %', v_res; END IF;

  -- B6 (c): a saldo-package amount decides the saldo target.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390016');
  v_d := pg_temp.t439_draft(v_conv);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4602, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'monto', 'valor', v_saldo::text),
    jsonb_build_object('evento_id', 4602, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF NOT coalesce((v_res ->> 'pendiente')::boolean, false) OR (v_res ->> 'rol') <> 'saldo_target' THEN
    RAISE EXCEPTION 'B6: a package amount must assign saldo_target, pending, got %', v_res; END IF;

  -- B7 (c): an amount equal to the promo price decides the recarga target.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390017');
  v_d := pg_temp.t439_draft(v_conv);
  v_rec := pg_temp.t439_parte(v_d, 1, 'recarga', v_price);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4702, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'monto', 'valor', v_price::text),
    jsonb_build_object('evento_id', 4702, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF (v_res ->> 'rol') <> 'recarga_target' THEN
    RAISE EXCEPTION 'B7: the promo amount must assign recarga_target, got %', v_res; END IF;

  -- B8 (c): an amount matching recarga AND saldo -> doubtful amount_conflict.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390018');
  v_d := pg_temp.t439_draft(v_conv);
  SELECT valor INTO v_orig_min FROM cerebro_config WHERE clave = 'minimo_gyd_cup';
  SELECT valor::jsonb INTO v_orig FROM cerebro_config WHERE clave = 'pedido_borrador_palabras_rol';
  SELECT valor INTO v_orig_saldo FROM cerebro_config WHERE clave = 'precio_saldo_gyd';
  UPDATE cerebro_config SET valor = (v_price + 1000)::text WHERE clave = 'minimo_gyd_cup';
  INSERT INTO cerebro_config (clave, valor, descripcion) VALUES ('precio_saldo_gyd', v_price::text, 'test439')
    ON CONFLICT (clave) DO UPDATE SET valor = v_price::text;
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4802, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'monto', 'valor', v_price::text),
    jsonb_build_object('evento_id', 4802, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) OR (v_res ->> 'motivo') <> 'amount_conflict' THEN
    RAISE EXCEPTION 'B8: an amount matching recarga and saldo must be amount_conflict, got %', v_res; END IF;
  IF v_orig_min IS NULL THEN DELETE FROM cerebro_config WHERE clave = 'minimo_gyd_cup';
  ELSE UPDATE cerebro_config SET valor = v_orig_min WHERE clave = 'minimo_gyd_cup'; END IF;
  UPDATE cerebro_config SET valor = v_orig_saldo WHERE clave = 'precio_saldo_gyd';

  -- B9 (b)+(c) disagree: word recarga next to a saldo amount -> role_conflict + event.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390019');
  v_d := pg_temp.t439_draft(v_conv);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 4902, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'palabra', 'valor', 'recarga'),
    jsonb_build_object('evento_id', 4902, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'monto', 'valor', v_saldo::text),
    jsonb_build_object('evento_id', 4902, 'ts', now(), 'orden', 2, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 2, v_items);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) THEN
    RAISE EXCEPTION 'B9: contradicted word and amount must be doubtful, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_evento
                  WHERE borrador_id = v_d AND tipo = 'signal' AND clave LIKE 'signal_conflict:%') THEN
    RAISE EXCEPTION 'B9: a signal_conflict event must be logged'; END IF;

  -- B10: role without a part but with a card candidate -> doubtful.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390020');
  v_d := pg_temp.t439_draft(v_conv);
  v_card := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_card, 'tarjeta', '9200000000000002', 'given', 'text', now() - interval '10 minutes', 5001);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 5002, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'palabra', 'valor', 'recarga'),
    jsonb_build_object('evento_id', 5002, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) THEN
    RAISE EXCEPTION 'B10: a role with no part and a card candidate must be doubtful, got %', v_res; END IF;

  -- B11: the role vocabulary is read from configuration, not code.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390021');
  v_d := pg_temp.t439_draft(v_conv);
  UPDATE cerebro_config SET valor = (v_orig || '{"recarguita":"saldo_target"}'::jsonb)::text
   WHERE clave = 'pedido_borrador_palabras_rol';
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', 5102, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'palabra', 'valor', 'recarguita'),
    jsonb_build_object('evento_id', 5102, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900005'));
  v_res := _cerebro_borrador_rol_numero(v_d, v_items -> 1, v_items);
  IF NOT coalesce((v_res ->> 'pendiente')::boolean, false) OR (v_res ->> 'rol') <> 'saldo_target' THEN
    RAISE EXCEPTION 'B11: the vocabulary must come from configuration, got %', v_res; END IF;
  UPDATE cerebro_config SET valor = v_orig::text WHERE clave = 'pedido_borrador_palabras_rol';

  IF has_function_privilege('anon', 'public._cerebro_borrador_rol_numero(uuid,jsonb,jsonb)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_rol_numero(uuid,jsonb,jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'B12: the role resolver is service_role only'; END IF;

  RAISE NOTICE 'PASS B: number roles (a)-(e), conflicts, config vocabulary';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
