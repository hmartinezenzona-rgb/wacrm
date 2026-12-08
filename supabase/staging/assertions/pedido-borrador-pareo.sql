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
  v_ev text; v_ev_old bigint; v_ev_audio bigint; v_ev_img bigint; v_ev_card bigint;
  v_res jsonb; v_draft uuid; v_reg jsonb; v_n int; v_parte uuid;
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

  -- A second set of the same (part, field) supersedes the previous value: the
  -- old row must stop being current BEFORE the insert, or the partial unique
  -- index cerebro_borrador_dato_actual rejects it.
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (v_draft, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  v_ev_card := pg_temp.t439_event(v_conv2, 'text',
                 '9200 0000 0000 0001 y tambien 9200 0000 0000 0002', 'wamid.439a.cards');
  v_reg := _cerebro_borrador_registrar_dato(v_draft, v_parte, 'tarjeta', '9200000000000001', 'given',
             'text', NULL, NULL, NULL, v_ev_card, now(), 0, NULL);
  IF NOT coalesce((v_reg ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A5: the first card set must be stored, got %', v_reg; END IF;
  v_reg := _cerebro_borrador_registrar_dato(v_draft, v_parte, 'tarjeta', '9200000000000002', 'given',
             'text', NULL, NULL, NULL, v_ev_card, now(), 1, NULL);
  IF NOT coalesce((v_reg ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A5: a second set of the same (part, field) must supersede, got %', v_reg; END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE parte_id = v_parte AND campo = 'tarjeta' AND reemplazado_en IS NULL;
  IF v_n <> 1
     OR (SELECT valor FROM cerebro_borrador_dato
          WHERE parte_id = v_parte AND campo = 'tarjeta' AND reemplazado_en IS NULL) <> '9200000000000002' THEN
    RAISE EXCEPTION 'A5: exactly one current card (...0002) must remain, got % rows', v_n; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato
                  WHERE parte_id = v_parte AND campo = 'tarjeta' AND valor = '9200000000000001'
                    AND reemplazado_en IS NOT NULL AND reemplazado_por = (v_reg ->> 'id')::bigint) THEN
    RAISE EXCEPTION 'A5: the previous card must be superseded and point to the new datum'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato
                  WHERE parte_id = v_parte AND campo = 'tarjeta' AND valor = '9200000000000002'
                    AND evento_id = v_ev_card) THEN
    RAISE EXCEPTION 'A5: the new card must keep its provenance (evento_id)'; END IF;

  IF has_function_privilege('anon', 'public._cerebro_borrador_dato_del_cliente(uuid,text,text,bigint)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_borrador_registrar_dato(uuid,uuid,text,text,text,text,text,jsonb,text,bigint,timestamptz,integer,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_dato_del_cliente(uuid,text,text,bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A6: the provenance helpers are service_role only'; END IF;

  RAISE NOTICE 'PASS A: provenance, formats, audio upgrade, supersede on set';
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

-- ── fixtures for the pairing case (§C) ──────────────────────────────────────
CREATE FUNCTION pg_temp.t439_op(p_conv uuid, p_amount numeric DEFAULT 0, p_locked jsonb DEFAULT '{}'::jsonb)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount, admin_locked_fields)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', 'remesa', 'cuban_card', 'GYD', p_amount, p_locked)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

-- ── §C WU3.3 (439c): D1 pairing and burst invariance ────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_a uuid; v_b uuid; v_op uuid; v_phone bigint; v_res jsonb;
  v_t timestamptz := now() - interval '1 hour';
  v_end_x text; v_end_y text;
BEGIN
  IF to_regprocedure('public._cerebro_borrador_pareo_d1(uuid,bigint)') IS NULL THEN
    RAISE NOTICE 'SKIP C: 439c not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- C1: phone before the second card attaches to the OLDER card.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390031');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t - interval '10 minutes', 6101);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'text', v_t + interval '10 minutes', 6102);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6103);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (SELECT parte_id FROM cerebro_borrador_dato WHERE id = v_phone) <> v_a
     OR (SELECT pareo FROM cerebro_borrador_dato WHERE id = v_phone) <> 'earlier_oldest' THEN
    RAISE EXCEPTION 'C1: the older card must win, got %', v_res; END IF;

  -- C2: a card in the phone's message still loses to an older card lacking a phone.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390032');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t - interval '10 minutes', 6201);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'vision', v_t, 6202, 1);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900002', 'given', 'text', v_t, 6202, 2);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (SELECT parte_id FROM cerebro_borrador_dato WHERE id = v_phone) <> v_a THEN
    RAISE EXCEPTION 'C2: the older card must win over the same-message card, got %', v_res; END IF;

  -- C3: a phone and its only card in one message attach same_message.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390033');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'vision', v_t, 6301);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6301);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (SELECT pareo FROM cerebro_borrador_dato WHERE id = v_phone) <> 'same_message' THEN
    RAISE EXCEPTION 'C3: one card in the same message must be same_message, got %', v_res; END IF;

  -- C4: two cards from one vision reading -> doubtful (tie).
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390034');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'vision', v_t, 6401);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'vision', v_t, 6401, 1);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t + interval '1 minute', 6402);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) OR (v_res ->> 'motivo') <> 'tie'
     OR (SELECT estado FROM cerebro_borrador_dato WHERE id = v_phone) <> 'doubtful' THEN
    RAISE EXCEPTION 'C4: two cards from one vision reading must be doubtful (tie), got %', v_res; END IF;

  -- C5: a phone before exactly one later card attaches later_single.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390035');
  v_d := pg_temp.t439_draft(v_conv);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6501);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t + interval '1 minute', 6502);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (SELECT parte_id FROM cerebro_borrador_dato WHERE id = v_phone) <> v_a
     OR (SELECT pareo FROM cerebro_borrador_dato WHERE id = v_phone) <> 'later_single' THEN
    RAISE EXCEPTION 'C5: one later card must attach later_single, got %', v_res; END IF;

  -- C6: phone before two later cards -> doubtful; burst invariance with a split.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390036');
  v_d := pg_temp.t439_draft(v_conv);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6601);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t + interval '1 minute', 6602);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'text', v_t + interval '2 minutes', 6603);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF NOT coalesce((v_res ->> 'doubtful')::boolean, false) OR (v_res ->> 'motivo') <> 'later_cards' THEN
    RAISE EXCEPTION 'C6: two later cards must be doubtful, got %', v_res; END IF;
  SELECT estado || '/' || coalesce(parte_id::text, 'null') INTO v_end_x FROM cerebro_borrador_dato WHERE id = v_phone;

  -- split: attach to the first later card, then the second card arrives.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390037');
  v_d := pg_temp.t439_draft(v_conv);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6701);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t + interval '1 minute', 6702);
  PERFORM _cerebro_borrador_pareo_d1(v_d, v_phone);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'text', v_t + interval '2 minutes', 6703);
  PERFORM _cerebro_borrador_reevaluar_pendientes(v_d);
  SELECT estado || '/' || coalesce(parte_id::text, 'null') INTO v_end_y FROM cerebro_borrador_dato WHERE id = v_phone;
  IF v_end_x IS DISTINCT FROM v_end_y OR v_end_y NOT LIKE 'doubtful/%' THEN
    RAISE EXCEPTION 'C6: one burst and split bursts must reach the same doubtful state, got % vs %', v_end_x, v_end_y; END IF;

  -- C7: a provisional attachment survives materialization and logs the event.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390038');
  v_d := pg_temp.t439_draft(v_conv);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6801);
  v_op := pg_temp.t439_op(v_conv, 5000);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000, v_op);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t + interval '1 minute', 6802);
  PERFORM _cerebro_borrador_pareo_d1(v_d, v_phone);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'text', v_t + interval '2 minutes', 6803);
  PERFORM _cerebro_borrador_reevaluar_pendientes(v_d);
  IF (SELECT parte_id FROM cerebro_borrador_dato WHERE id = v_phone) <> v_a
     OR NOT EXISTS (SELECT 1 FROM cerebro_borrador_evento
                     WHERE borrador_id = v_d AND clave LIKE 'later_card_after_materialization:%') THEN
    RAISE EXCEPTION 'C7: a materialized provisional attachment must stand and log the event'; END IF;

  -- C8: the same phone on a second card without confirmation is refused.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390039');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t - interval '5 minutes', 6901);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'celular', '59900001', 'given', 'text', v_t - interval '4 minutes', 6902);
  v_b := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_b, 'tarjeta', '9200000000000002', 'given', 'text', v_t - interval '3 minutes', 6903);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 6904);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (v_res ->> 'reason') <> 'duplicate_phone_unconfirmed'
     OR (SELECT estado FROM cerebro_borrador_dato WHERE id = v_phone) <> 'doubtful' THEN
    RAISE EXCEPTION 'C8: an unconfirmed duplicate phone must be refused, got %', v_res; END IF;

  -- C9: a confirmed phone is never overwritten.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390040');
  v_d := pg_temp.t439_draft(v_conv);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t - interval '5 minutes', 7001);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'celular', '59900009', 'confirmed', 'text', v_t - interval '4 minutes', 7002);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 7003);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (SELECT valor FROM cerebro_borrador_dato WHERE parte_id = v_a AND campo = 'celular') <> '59900009' THEN
    RAISE EXCEPTION 'C9: a confirmed phone must not be overwritten, got %', v_res; END IF;

  -- C10: an admin-locked part is never overwritten (protected_recipient).
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390041');
  v_d := pg_temp.t439_draft(v_conv);
  v_op := pg_temp.t439_op(v_conv, 5000, '{"beneficiaries": true}'::jsonb);
  v_a := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000, v_op);
  PERFORM pg_temp.t439_dato(v_d, v_a, 'tarjeta', '9200000000000001', 'given', 'text', v_t - interval '5 minutes', 7101);
  v_phone := pg_temp.t439_dato(v_d, NULL, 'celular', '59900001', 'given', 'text', v_t, 7102);
  v_res := _cerebro_borrador_pareo_d1(v_d, v_phone);
  IF (v_res ->> 'reason') <> 'protected_recipient' THEN
    RAISE EXCEPTION 'C10: an admin-locked part must be protected_recipient, got %', v_res; END IF;

  IF has_function_privilege('anon', 'public._cerebro_borrador_pareo_d1(uuid,bigint)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_pareo_d1(uuid,bigint)', 'EXECUTE') THEN
    RAISE EXCEPTION 'C11: the pairing helper is service_role only'; END IF;

  RAISE NOTICE 'PASS C: D1 pairing, later cards, burst invariance, protections';
END $$;

-- ── §D WU3.4 (439d): ingestion ──────────────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid;
  v_m1 bigint; v_m2 bigint; v_ev bigint; v_ev2 bigint;
  v_items jsonb; v_res jsonb;
  v_h_p text; v_h_d text; v_h_p2 text; v_h_d2 text; v_ver bigint;
  v_modo_orig text; v_price numeric;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_ingerir(uuid,jsonb,text)') IS NULL THEN
    RAISE NOTICE 'SKIP D: 439d not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- D1: c4606f95 replay -- phone before photo B attaches to card A.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390051');
  v_d := pg_temp.t439_draft(v_conv);
  v_p1 := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_p1, 'tarjeta', '9200000000000001', 'given', 'text', now() - interval '20 minutes', 8101);
  v_m1 := pg_temp.t439_event(v_conv, 'text', 'el telefono es 59900001', 'wamid.d1.m1', now() - interval '10 minutes');
  v_m2 := pg_temp.t439_event(v_conv, 'image', NULL, 'wamid.d1.img', now());
  INSERT INTO cerebro_lecturas_vision (conversation_id, wamid, numero_tarjeta, creado, datos)
  VALUES (v_conv, 'wamid.d1.img', '9200000000000002', now(), '{}'::jsonb);
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_m1, 'ts', now() - interval '10 minutes', 'orden', 0,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59900001'),
    jsonb_build_object('evento_id', v_m2, 'ts', now(), 'orden', 0,
                       'origen', 'vision', 'tipo', 'tarjeta', 'valor', '9200000000000002'));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d1');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato
                  WHERE borrador_id = v_d AND campo = 'celular' AND valor = '59900001' AND parte_id = v_p1) THEN
    RAISE EXCEPTION 'D1: the phone must attach to card A, got %', v_res -> 'aplicados'; END IF;
  SELECT p.id INTO v_p2 FROM cerebro_borrador_parte p
   JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'tarjeta' AND right(d.valor, 4) = '0002'
   WHERE p.borrador_id = v_d AND p.posicion = 2;
  IF v_p2 IS NULL OR EXISTS (SELECT 1 FROM cerebro_borrador_dato
                              WHERE borrador_id = v_d AND parte_id = v_p2 AND campo = 'celular') THEN
    RAISE EXCEPTION 'D1: card B must exist without a phone'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_res -> 'faltantes') f WHERE f LIKE 'parte 2: celular%') THEN
    RAISE EXCEPTION 'D1: the render must list card B phone missing, got %', v_res -> 'faltantes'; END IF;

  -- D2: 4afda26a replay -- the pending phone attaches to card #2, not #3.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390052');
  v_d := pg_temp.t439_draft(v_conv);
  v_p1 := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_p1, 'tarjeta', '9200000000000001', 'given', 'text', now() - interval '30 minutes', 8201);
  PERFORM pg_temp.t439_dato(v_d, v_p1, 'celular', '59900001', 'given', 'text', now() - interval '30 minutes', 8201, 1);
  v_p2 := pg_temp.t439_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_p2, 'tarjeta', '9200000000000002', 'given', 'text', now() - interval '20 minutes', 8202);
  v_p3 := pg_temp.t439_parte(v_d, 3, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_p3, 'tarjeta', '9200000000000003', 'given', 'text', now() - interval '10 minutes', 8203);
  v_ev := pg_temp.t439_event(v_conv, 'text', 'el 59900002', 'wamid.d2', now());
  v_items := jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59900002'));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d2');
  IF (SELECT parte_id FROM cerebro_borrador_dato
       WHERE borrador_id = v_d AND campo = 'celular' AND valor = '59900002' AND reemplazado_en IS NULL) <> v_p2 THEN
    RAISE EXCEPTION 'D2: the pending phone must attach to card #2, got %', v_res -> 'aplicados'; END IF;

  -- D3: a correction hint keeps the datum pending and surfaces the hint.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390053');
  v_d := pg_temp.t439_draft(v_conv);
  v_p1 := pg_temp.t439_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t439_dato(v_d, v_p1, 'tarjeta', '9200000000000002', 'given', 'text', now() - interval '10 minutes', 8301);
  v_ev := pg_temp.t439_event(v_conv, 'text', 'el 59900003 es para la 0002', 'wamid.d3', now());
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'celular', 'valor', '59900003'),
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'correccion',
                       'valor', '59900003', 'ref_ultimos4', '0002'));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d3');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato
                  WHERE borrador_id = v_d AND campo = 'celular' AND valor = '59900003'
                    AND parte_id IS NULL AND duda_motivo = 'correction_hint') THEN
    RAISE EXCEPTION 'D3: the correction-hint datum must stay pending'; END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p1 AND campo = 'celular') THEN
    RAISE EXCEPTION 'D3: the named card must not be paired by a correction hint'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'pistas_correccion') x WHERE x ->> 'ultimos4' = '0002') THEN
    RAISE EXCEPTION 'D3: pistas_correccion must list the hint, got %', v_res -> 'pistas_correccion'; END IF;

  -- D4: an unknown item kind is ignored and reported.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390054');
  v_items := jsonb_build_array(jsonb_build_object('evento_id', 8401, 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'desconocido', 'valor', 'x'));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d4');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') r WHERE r ->> 'reason' = 'unknown_item') THEN
    RAISE EXCEPTION 'D4: an unknown item must be reported unknown_item, got %', v_res -> 'rechazados'; END IF;

  -- D5: replaying the same items changes nothing and reports duplicate_edit.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390055');
  v_ev := pg_temp.t439_event(v_conv, 'text', 'tarjeta 9200000000000001 telefono 59900001', 'wamid.d5', now());
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000001'),
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900001'));
  PERFORM cerebro_borrador_ingerir(v_conv, v_items, 'exec-d5');
  SELECT id, version INTO v_d, v_ver FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_p
    FROM cerebro_borrador_parte b WHERE b.borrador_id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_d
    FROM cerebro_borrador_dato b WHERE b.borrador_id = v_d;
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d5');
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_p2
    FROM cerebro_borrador_parte b WHERE b.borrador_id = v_d;
  SELECT md5(coalesce(string_agg(row_to_json(b)::text, '|' ORDER BY b.id), '')) INTO v_h_d2
    FROM cerebro_borrador_dato b WHERE b.borrador_id = v_d;
  IF v_h_p IS DISTINCT FROM v_h_p2 OR v_h_d IS DISTINCT FROM v_h_d2 THEN
    RAISE EXCEPTION 'D5: a replay must not change parts or datums'; END IF;
  IF (SELECT version FROM cerebro_borrador WHERE id = v_d) <> v_ver THEN
    RAISE EXCEPTION 'D5: a replay must not bump the version'; END IF;
  IF coalesce((v_res ->> 'duplicados')::int, 0) < 2 THEN
    RAISE EXCEPTION 'D5: a replay must report duplicate_edit, got %', v_res -> 'duplicados'; END IF;

  -- D6: sombra writes draft rows only, never operations or recipients.
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390056');
  SELECT valor INTO v_modo_orig FROM cerebro_config WHERE clave = 'pedido_borrador_modo';
  UPDATE cerebro_config SET valor = 'sombra' WHERE clave = 'pedido_borrador_modo';
  v_ev := pg_temp.t439_event(v_conv, 'text', 'tarjeta 9200000000000001 telefono 59900001', 'wamid.d6', now());
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000001'),
    jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'celular', 'valor', '59900001'));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d6');
  IF (v_res ->> 'modo') <> 'sombra' THEN
    RAISE EXCEPTION 'D6: sombra must be reported, got %', v_res ->> 'modo'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open')
     OR NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
                     WHERE b.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'D6: sombra must still write the draft'; END IF;
  IF EXISTS (SELECT 1 FROM remittance_operations WHERE conversation_id = v_conv)
     OR EXISTS (SELECT 1 FROM remittance_beneficiaries ben JOIN remittance_operations o ON o.id = ben.operation_id
                 WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'D6: sombra must not write operations or recipients'; END IF;
  UPDATE cerebro_config SET valor = v_modo_orig WHERE clave = 'pedido_borrador_modo';

  -- D7: an amount applies to the waiting part's service (amounts are interpreted).
  v_conv := pg_temp.t439_conv(v_user, v_acc, '59904390057');
  v_d := pg_temp.t439_draft(v_conv);
  v_price := _cerebro_minimo_servicio('recarga');
  v_p1 := pg_temp.t439_parte(v_d, 1, 'recarga', NULL);
  v_ev := pg_temp.t439_event(v_conv, 'text', 'la recarga de ' || v_price::text, 'wamid.d7', now());
  v_items := jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_price::text));
  v_res := cerebro_borrador_ingerir(v_conv, v_items, 'exec-d7');
  IF (SELECT monto_gyd FROM cerebro_borrador_parte WHERE id = v_p1) IS DISTINCT FROM v_price THEN
    RAISE EXCEPTION 'D7: the promo amount must be applied to the recarga part, got %', v_res -> 'aplicados'; END IF;

  IF has_function_privilege('anon', 'public.cerebro_borrador_ingerir(uuid,jsonb,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.cerebro_borrador_ingerir(uuid,jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'D8: ingestion is service_role only'; END IF;

  RAISE NOTICE 'PASS D: ingestion, replays, correction, sombra, amounts';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
