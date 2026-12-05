\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 473: the deposit fills a part only when its data are ready.
--
-- Real case 5beab76f: the deposit (10000) arrived with the first card number,
-- before the phone and before any amount. The assigner filled that single
-- part with the whole deposit as 'total'; when the customer then said 5000
-- and 5000 for two cards, the money was already committed and both figures
-- ended doubtful on the second card.
--
-- Rules under test:
--  1. a part missing a required datum (here the phone) is not filled from the
--     deposit: the assigner answers datos_pendientes and the part stays free;
--  2. once the required data are present, the assigner fills it as before;
--  3. the whole 5beab76f sequence: card, "5 mil", second card, "los otros 5
--     mil" -> two card parts of 5000 GYD each, no doubts, deposit consumed.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t473_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test473') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t473_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test473', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t473_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t473_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t473_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t473_parte(p_draft uuid, p_pos int, p_serv text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_draft, p_pos, p_serv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t473_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t473_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t473_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T473-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: an incomplete part is not filled from the deposit ───────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t473_conv(v_user, v_acc, '59904730001');
  v_d := pg_temp.t473_draft(v_conv);
  v_p := pg_temp.t473_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t473_dato(v_d, v_p, 'tarjeta', '9200000000007301');
  v_op := pg_temp.t473_op(v_conv, 10000);
  PERFORM pg_temp.t473_dep(v_op, 10000, '1');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'datos_pendientes' THEN
    RAISE EXCEPTION '1: a card without its phone must not take the deposit, got %', v_res;
  END IF;
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_monto IS NOT NULL THEN
    RAISE EXCEPTION '1: the part must stay free, got monto %', v_monto;
  END IF;
END $$;

-- ── §2: complete data -> the assigner fills as before ───────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_monto numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t473_conv(v_user, v_acc, '59904730002');
  v_d := pg_temp.t473_draft(v_conv);
  v_p := pg_temp.t473_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t473_dato(v_d, v_p, 'tarjeta', '9200000000007311');
  PERFORM pg_temp.t473_dato(v_d, v_p, 'celular', '59904731');
  v_op := pg_temp.t473_op(v_conv, 10000);
  PERFORM pg_temp.t473_dep(v_op, 10000, '2');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF NOT coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '2: a complete card part must take the deposit, got %', v_res;
  END IF;
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_monto IS DISTINCT FROM 10000 THEN
    RAISE EXCEPTION '2: the part must carry the full deposit, got %', v_monto;
  END IF;
END $$;

-- ── §3: the 5beab76f sequence ends with two cards of 5000, no doubts ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_n int; v_sum numeric; v_dudas int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t473_conv(v_user, v_acc, '59904730003');
  v_op := pg_temp.t473_op(v_conv, 10000);
  PERFORM pg_temp.t473_dep(v_op, 10000, '3');

  v_ev := pg_temp.t473_event(v_conv, '9200000000007321', 'wamid.473.3a');
  PERFORM pg_temp.t473_ingest(v_conv, jsonb_build_array(
    pg_temp.t473_item(v_ev, 'wamid.473.3a', 0, 'tarjeta', '9200000000007321')), 'exec473-3a');

  v_ev := pg_temp.t473_event(v_conv, '59900001 5000', 'wamid.473.3b');
  PERFORM pg_temp.t473_ingest(v_conv, jsonb_build_array(
    pg_temp.t473_item(v_ev, 'wamid.473.3b', 0, 'celular', '59900001'),
    pg_temp.t473_item(v_ev, 'wamid.473.3b', 1, 'monto', '5000')), 'exec473-3b');

  v_ev := pg_temp.t473_event(v_conv, '9200000000007322', 'wamid.473.3c');
  PERFORM pg_temp.t473_ingest(v_conv, jsonb_build_array(
    pg_temp.t473_item(v_ev, 'wamid.473.3c', 0, 'tarjeta', '9200000000007322')), 'exec473-3c');

  v_ev := pg_temp.t473_event(v_conv, '59900002 5000', 'wamid.473.3d');
  PERFORM pg_temp.t473_ingest(v_conv, jsonb_build_array(
    pg_temp.t473_item(v_ev, 'wamid.473.3d', 0, 'celular', '59900002'),
    pg_temp.t473_item(v_ev, 'wamid.473.3d', 1, 'monto', '5000')), 'exec473-3d');

  SELECT count(*), coalesce(sum(p.monto_gyd), 0) INTO v_n, v_sum
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'cuban_card';
  IF v_n <> 2 OR v_sum <> 10000 THEN
    RAISE EXCEPTION '3: want two cards summing 10000, got % summing %', v_n, v_sum;
  END IF;
  SELECT count(*) INTO v_dudas
    FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful'
     AND d.reemplazado_en IS NULL;
  IF v_dudas <> 0 THEN
    RAISE EXCEPTION '3: the two figures must settle on their cards, % doubts left', v_dudas;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
