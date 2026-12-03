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

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
