\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 472: the deposit remainder decides a bare card figure.
--
-- Real scene f9bc35aa: the customer sends 55 USD to a Zelle account and says
-- "10 000 en tarjetas a esta tarjeta" and "5000 en tarjetas a esta tarjeta".
-- The deposit is 29300 GYD; after the Zelle 14300 the rest is exactly 15000,
-- which is 10000 + 5000. The two figures are the money sent (GYD), not the CUP
-- received: only that reading consumes the deposit the customer paid.
--
-- Rules under test:
--  1. when the doubtful card figures, read in GYD, add up to exactly the money
--     left for their service, they bind as GYD (monto_origen customer, no doubt);
--  2. when they do not add up, nothing is guessed: the figures stay doubtful;
--  3. the same rule works with a single card part;
--  4. an inexact single figure stays doubtful.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t472_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test472') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t472_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test472', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t472_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t472_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t472_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t472_parte(p_draft uuid, p_pos int, p_serv text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_draft, p_pos, p_serv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t472_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t472_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t472_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T472-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: the real f9bc35aa shape -> both cards bind as GYD ───────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_n int; v_sum numeric; v_dudas int; v_mon text; v_orig numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t472_conv(v_user, v_acc, '59904720001');
  v_op := pg_temp.t472_op(v_conv, 29300);
  PERFORM pg_temp.t472_dep(v_op, 29300, '1');

  v_ev := pg_temp.t472_event(v_conv, 'cliente472a@example.com Nombre 1 55 dólares', 'wamid.472.1a');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.1a', 0, 'zelle_cuenta', 'cliente472a@example.com'),
    pg_temp.t472_item(v_ev, 'wamid.472.1a', 1, 'zelle_nombre', 'Nombre 1'),
    pg_temp.t472_item(v_ev, 'wamid.472.1a', 2, 'monto', '55', 'USD')), 'exec472-1a');

  v_ev := pg_temp.t472_event(v_conv, '9200000000007201 10 000 en tarjetas', 'wamid.472.1b');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.1b', 0, 'tarjeta', '9200000000007201'),
    pg_temp.t472_item(v_ev, 'wamid.472.1b', 1, 'monto', '10000')), 'exec472-1b');

  v_ev := pg_temp.t472_event(v_conv, '9200000000007202 5000 en tarjetas', 'wamid.472.1c');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.1c', 0, 'tarjeta', '9200000000007202'),
    pg_temp.t472_item(v_ev, 'wamid.472.1c', 1, 'monto', '5000')), 'exec472-1c');

  -- the phones arrive last, as in the real conversation
  v_ev := pg_temp.t472_event(v_conv, '59900001 y 59900002', 'wamid.472.1d');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.1d', 0, 'celular', '59900001'),
    pg_temp.t472_item(v_ev, 'wamid.472.1d', 1, 'celular', '59900002')), 'exec472-1d');

  SELECT count(*), coalesce(sum(p.monto_gyd), 0) INTO v_n, v_sum
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card';
  IF v_n <> 2 OR v_sum <> 15000 THEN
    RAISE EXCEPTION '1: the two cards must carry 10000 + 5000 GYD, got % parts summing %', v_n, v_sum;
  END IF;
  SELECT count(*) INTO v_dudas
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful'
     AND d.reemplazado_en IS NULL;
  IF v_dudas <> 0 THEN
    RAISE EXCEPTION '1: the deposit settles both card figures, % amounts stay doubtful', v_dudas;
  END IF;
  SELECT p.monto_original, p.moneda_original INTO v_orig, v_mon
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.monto_gyd = 10000;
  IF v_orig IS DISTINCT FROM 10000 OR v_mon IS DISTINCT FROM 'GYD' THEN
    RAISE EXCEPTION '1: the 10000 must keep the customer figure in GYD, got % / %', v_orig, v_mon;
  END IF;
END $$;

-- ── §2: figures that do not consume the remainder stay doubtful (R = 12000) ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_n int; v_dudas int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t472_conv(v_user, v_acc, '59904720002');
  v_op := pg_temp.t472_op(v_conv, 26300);
  PERFORM pg_temp.t472_dep(v_op, 26300, '2');

  v_ev := pg_temp.t472_event(v_conv, 'cliente472b@example.com 55 dólares', 'wamid.472.2a');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.2a', 0, 'zelle_cuenta', 'cliente472b@example.com'),
    pg_temp.t472_item(v_ev, 'wamid.472.2a', 1, 'monto', '55', 'USD')), 'exec472-2a');
  v_ev := pg_temp.t472_event(v_conv, '9200000000007211 10 000', 'wamid.472.2b');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.2b', 0, 'tarjeta', '9200000000007211'),
    pg_temp.t472_item(v_ev, 'wamid.472.2b', 1, 'monto', '10000')), 'exec472-2b');
  v_ev := pg_temp.t472_event(v_conv, '9200000000007212 5000', 'wamid.472.2c');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.2c', 0, 'tarjeta', '9200000000007212'),
    pg_temp.t472_item(v_ev, 'wamid.472.2c', 1, 'monto', '5000')), 'exec472-2c');

  SELECT count(*) INTO v_n
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active'
     AND p.servicio = 'cuban_card' AND p.monto_gyd IS NOT NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '2: neither 10000 nor 15000 consumes the 12000 remainder, % card parts must stay free', v_n;
  END IF;
  SELECT count(*) INTO v_dudas
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful';
  IF v_dudas <> 2 THEN
    RAISE EXCEPTION '2: both figures must stay doubtful, got %', v_dudas;
  END IF;
END $$;

-- ── §3: one card, figure equal to the remainder -> binds ────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint; v_op uuid;
  v_monto numeric; v_mon text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t472_conv(v_user, v_acc, '59904720003');
  v_op := pg_temp.t472_op(v_conv, 10000);
  PERFORM pg_temp.t472_dep(v_op, 10000, '3');
  v_ev := pg_temp.t472_event(v_conv, '9200000000007221 mando 10 000', 'wamid.472.3');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.3', 0, 'tarjeta', '9200000000007221'),
    pg_temp.t472_item(v_ev, 'wamid.472.3', 1, 'monto', '10000')), 'exec472-3');

  SELECT p.monto_gyd, p.moneda_original INTO v_monto, v_mon
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card';
  IF v_monto IS DISTINCT FROM 10000 OR v_mon IS DISTINCT FROM 'GYD' THEN
    RAISE EXCEPTION '3: a single 10000 consuming a 10000 deposit must bind GYD 10000, got % / %',
      v_monto, v_mon;
  END IF;
END $$;

-- ── §4: one card, figure not equal to the remainder -> stays doubtful ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint; v_op uuid;
  v_monto numeric; v_dudas int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t472_conv(v_user, v_acc, '59904720004');
  v_op := pg_temp.t472_op(v_conv, 12000);
  PERFORM pg_temp.t472_dep(v_op, 12000, '4');
  v_ev := pg_temp.t472_event(v_conv, '9200000000007231 mando 10 000', 'wamid.472.4');
  PERFORM pg_temp.t472_ingest(v_conv, jsonb_build_array(
    pg_temp.t472_item(v_ev, 'wamid.472.4', 0, 'tarjeta', '9200000000007231'),
    pg_temp.t472_item(v_ev, 'wamid.472.4', 1, 'monto', '10000')), 'exec472-4');

  SELECT p.monto_gyd INTO v_monto
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card';
  IF v_monto IS NOT NULL THEN
    RAISE EXCEPTION '4: 10000 does not consume a 12000 deposit, the part must stay free, got %', v_monto;
  END IF;
  SELECT count(*) INTO v_dudas
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful';
  IF v_dudas <> 1 THEN
    RAISE EXCEPTION '4: the figure must stay doubtful, got %', v_dudas;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
