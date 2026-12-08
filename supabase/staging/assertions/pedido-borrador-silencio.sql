\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for 444_pedido_borrador_silencio.sql (WU12, F2).
--
-- The order draft materializes from ingestion while the bot is SILENT because
-- a human of the team attends the conversation. The single writer (and only
-- it) is exempt from the bot-pause refusal; the pause itself stays on and no
-- customer message is sent.
--
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA silencio N', cards
-- 9200 0000 0000 044N, phones 5994440N / 599444NN. Depends on 390, 437-441
-- applied on staging.
--
-- Cases:
--   1  paused + activo + verified deposit + a burst -> the complete part is
--      materialized through the single writer, no customer message, the pause
--      flag stays on
--   2  the pause helper: still true without the draft-writer marker, false for
--      the conversation the marker names, true for another conversation
--   3  an admin-locked operation's recipient is never overwritten by data
--      captured while silent
--   4  mode 'off' -> no writes even with a verified deposit
--   5  mode 'sombra' -> no writes even with a verified deposit
--   6  no silence flag: no `pedido_borrador*` config key mentions silence
-- =====================================================================

DO $$
BEGIN
  IF to_regprocedure('public.cerebro_borrador_ingerir(uuid,jsonb,text)') IS NULL THEN
    RAISE EXCEPTION 'dependency: 439d cerebro_borrador_ingerir is not applied';
  END IF;
  IF to_regprocedure('public.cerebro_registrar_envio(uuid,jsonb,text,text)') IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_proc p
                     WHERE p.pronamespace = 'public'::regnamespace
                       AND p.proname = 'cerebro_registrar_envio'
                       AND p.prosrc LIKE '%plan_ignorado%') THEN
    RAISE EXCEPTION 'dependency: 441c cerebro_registrar_envio is not applied';
  END IF;
  IF to_regprocedure('public._cerebro_conversacion_pausada(uuid)') IS NULL THEN
    RAISE EXCEPTION 'dependency: 390 _cerebro_conversacion_pausada is not applied';
  END IF;
END $$;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t444_conv(p_user uuid, p_acc uuid, p_phone text, p_nombre text,
                                  p_pausada boolean) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, p_nombre) RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id, ai_autoreply_disabled)
  VALUES (p_user, p_acc, v_ct, coalesce(p_pausada, false)) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t444_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test444', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t444_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t444_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T444-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t444_modo(p_modo text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_config (clave, valor) VALUES ('pedido_borrador_modo', p_modo)
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
  INSERT INTO cerebro_config (clave, valor) VALUES ('pedido_borrador_canario', '')
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
END $f$;

-- ── case 1: silent ingestion materializes the complete part ──────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_amt numeric;
  v_items jsonb; v_res jsonb; v_msgs int; v_bs int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  PERFORM pg_temp.t444_modo('activo');
  v_amt := public._cerebro_minimo_servicio('cuban_card') + 1;
  v_conv := pg_temp.t444_conv(v_user, v_acc, '59944400001', 'PRUEBA silencio 1', true);

  IF NOT public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'F2-1a: fixture broken, the conversation is not paused';
  END IF;

  v_ev := pg_temp.t444_event(v_conv,
            'mi tarjeta 9200 0000 0000 0441 y el telefono 59944401, mando ' || v_amt::text,
            'wamid.444.1');
  v_op := pg_temp.t444_op(v_conv, v_amt);
  PERFORM pg_temp.t444_dep(v_op, v_amt, '1');

  SELECT count(*) INTO v_msgs FROM messages WHERE conversation_id = v_conv;
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.1', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000441'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.1', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59944401'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.1', 'ts', now(), 'orden', 2,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_amt::text, 'moneda', 'GYD'));

  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF2-1');

  IF (v_res -> 'materializacion') IS NULL
     OR (v_res -> 'materializacion' ->> 'resultado') <> 'written' THEN
    RAISE EXCEPTION 'F2-1b: silent ingestion + verified deposit must materialize, got %',
      v_res -> 'materializacion';
  END IF;

  SELECT count(*) INTO v_bs
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente'
     AND b.card_number = '9200000000000441' AND b.phone = '59944401';
  IF v_bs <> 1 THEN
    RAISE EXCEPTION 'F2-1c: the writer must write the card recipient while silent, got %', v_bs;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                   JOIN cerebro_borrador b ON b.id = p.borrador_id
                  WHERE b.conversation_id = v_conv AND p.materializada_at IS NOT NULL
                    AND nullif(p.huella, '') IS NOT NULL) THEN
    RAISE EXCEPTION 'F2-1d: the draft part must be stamped as materialized';
  END IF;
  IF (SELECT count(*) FROM messages WHERE conversation_id = v_conv) <> v_msgs THEN
    RAISE EXCEPTION 'F2-1e: the silent path must not send a customer message';
  END IF;
  IF NOT public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'F2-1f: the pause flag must stay on after the writer ran';
  END IF;
END $$;

-- ── case 2: the pause helper and the draft-writer marker ─────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_other uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t444_conv(v_user, v_acc, '59944400002', 'PRUEBA silencio 2', true);
  v_other := pg_temp.t444_conv(v_user, v_acc, '59944400003', 'PRUEBA silencio 3', true);

  IF NOT public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'F2-2a: a paused conversation without the marker must report paused';
  END IF;

  PERFORM set_config('cerebro.escritor_borrador', v_conv::text, true);
  IF public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'F2-2b: the draft-writer marker must exempt the pause for its conversation';
  END IF;
  IF NOT public._cerebro_conversacion_pausada(v_other) THEN
    RAISE EXCEPTION 'F2-2c: the marker must not exempt another conversation';
  END IF;

  PERFORM set_config('cerebro.escritor_borrador', '', true);
  IF NOT public._cerebro_conversacion_pausada(v_conv) THEN
    RAISE EXCEPTION 'F2-2d: clearing the marker must restore the pause refusal';
  END IF;
END $$;

-- ── case 3: an admin-locked recipient is never overwritten ───────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_d uuid; v_p uuid;
  v_items jsonb; v_res jsonb; v_h text; v_phone text; v_amt numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  PERFORM pg_temp.t444_modo('activo');
  v_amt := public._cerebro_minimo_servicio('cuban_card') + 1;
  v_conv := pg_temp.t444_conv(v_user, v_acc, '59944400004', 'PRUEBA silencio 4', true);
  v_op := pg_temp.t444_op(v_conv, v_amt);
  PERFORM set_config('wacrm.origin', 'admin', true);
  UPDATE remittance_operations SET admin_locked_fields = '{"beneficiaries": true}' WHERE id = v_op;
  PERFORM set_config('wacrm.origin', '', true);
  INSERT INTO remittance_beneficiaries
    (operation_id, beneficiary_type, name, card_number, phone, amount, currency,
     position, block_index, source, status)
  VALUES (v_op, 'cuban_card', NULL, '9200000000000442', '59944402', v_amt, 'CUP',
          1, 1, 'admin', 'vigente');
  PERFORM pg_temp.t444_dep(v_op, v_amt, '3');

  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, operacion_id)
  VALUES (v_d, 1, 'cuban_card', v_amt, v_op) RETURNING id INTO v_p;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_d, v_p, 'tarjeta', '9200000000000442', 'given', 'vision'),
    (v_d, v_p, 'celular', '59944402', 'given', 'text');

  SELECT md5(row_to_json(b)::text) INTO v_h
    FROM remittance_beneficiaries b WHERE b.operation_id = v_op AND b.status = 'vigente';

  -- the customer sends a different phone for the locked card while silent
  v_ev := pg_temp.t444_event(v_conv,
            'mi tarjeta 9200 0000 0000 0442 y el telefono 59944492',
            'wamid.444.3');
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.3', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59944492'));

  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF2-3');

  IF (v_res -> 'materializacion') IS NULL
     OR (v_res -> 'materializacion' ->> 'resultado') <> 'unchanged' THEN
    RAISE EXCEPTION 'F2-3a: a locked operation must report unchanged, got %',
      v_res -> 'materializacion';
  END IF;
  IF (SELECT md5(row_to_json(b)::text) FROM remittance_beneficiaries b
       WHERE b.operation_id = v_op AND b.status = 'vigente') <> v_h THEN
    RAISE EXCEPTION 'F2-3b: data captured while silent overwrote an admin recipient';
  END IF;
  SELECT b.phone INTO v_phone FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.status = 'vigente';
  IF v_phone IS DISTINCT FROM '59944402' THEN
    RAISE EXCEPTION 'F2-3c: the admin recipient phone changed to %', v_phone;
  END IF;
END $$;

-- ── case 4: mode off writes nothing even with a verified deposit ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_items jsonb; v_res jsonb;
  v_amt numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  PERFORM pg_temp.t444_modo('off');
  v_amt := public._cerebro_minimo_servicio('cuban_card') + 1;
  v_conv := pg_temp.t444_conv(v_user, v_acc, '59944400005', 'PRUEBA silencio 5', true);
  v_ev := pg_temp.t444_event(v_conv,
            'tarjeta 9200 0000 0000 0445 telefono 59944405, ' || v_amt::text,
            'wamid.444.4');
  v_op := pg_temp.t444_op(v_conv, v_amt);
  PERFORM pg_temp.t444_dep(v_op, v_amt, '4');
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.4', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000445'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.4', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59944405'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.4', 'ts', now(), 'orden', 2,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_amt::text, 'moneda', 'GYD'));
  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF2-4');

  IF (v_res ->> 'modo') <> 'off' THEN
    RAISE EXCEPTION 'F2-4a: expected modo off, got %', v_res ->> 'modo';
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'F2-4b: mode off must not write a recipient';
  END IF;
  IF (SELECT count(*) FROM remittance_operations WHERE conversation_id = v_conv) <> 1 THEN
    RAISE EXCEPTION 'F2-4c: mode off must not open another operation';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
               JOIN cerebro_borrador b ON b.id = p.borrador_id
              WHERE b.conversation_id = v_conv AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'F2-4d: mode off must not materialize the part';
  END IF;
END $$;

-- ── case 5: mode sombra writes nothing even with a verified deposit ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_items jsonb; v_res jsonb;
  v_amt numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  PERFORM pg_temp.t444_modo('sombra');
  v_amt := public._cerebro_minimo_servicio('cuban_card') + 1;
  v_conv := pg_temp.t444_conv(v_user, v_acc, '59944400006', 'PRUEBA silencio 6', true);
  v_ev := pg_temp.t444_event(v_conv,
            'tarjeta 9200 0000 0000 0446 telefono 59944406, ' || v_amt::text,
            'wamid.444.5');
  v_op := pg_temp.t444_op(v_conv, v_amt);
  PERFORM pg_temp.t444_dep(v_op, v_amt, '5');
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.5', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000446'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.5', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59944406'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.444.5', 'ts', now(), 'orden', 2,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_amt::text, 'moneda', 'GYD'));
  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF2-5');

  IF (v_res ->> 'modo') <> 'sombra' THEN
    RAISE EXCEPTION 'F2-5a: expected modo sombra, got %', v_res ->> 'modo';
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'F2-5b: mode sombra must not write a recipient';
  END IF;
  IF (SELECT count(*) FROM remittance_operations WHERE conversation_id = v_conv) <> 1 THEN
    RAISE EXCEPTION 'F2-5c: mode sombra must not open another operation';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
               JOIN cerebro_borrador b ON b.id = p.borrador_id
              WHERE b.conversation_id = v_conv AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'F2-5d: mode sombra must not materialize the part';
  END IF;
END $$;

-- ── case 6: F2 ships as a migration, not as a config flag ────────────────────
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM cerebro_config
              WHERE clave LIKE 'pedido_borrador%' AND clave ILIKE '%silencio%') THEN
    RAISE EXCEPTION 'F2-6: F2 must not introduce a silence flag in cerebro_config';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
