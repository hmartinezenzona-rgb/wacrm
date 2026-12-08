\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 481: the edit contract reads the amount from "valor" too.
--
-- Real case (production canary 529de785, 2026-12-07): the customer asked
-- "100 USD por Zelle a dos cuentas" and then "Es 50 a cada cuenta". The
-- agent sent
--   [{"op":"fijar_monto","ref":{"posicion":1},"valor":13000},
--    {"op":"fijar_monto","ref":{"posicion":2},"valor":13000}]
-- and the editor answered a bare bad_edit for both, so the 50/50 split never
-- landed and the draft kept 26,000 on the first account.
--
-- The fixture reproduces that shape with the customer's own figure and
-- currency ("50" USD), because provenance is checked against what the
-- customer wrote; the expected GYD figure comes from the live Zelle tier, so
-- the check does not pin a rate.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t481_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test481') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t481_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test481', 'text', p_contenido, p_wamid, now());
END $f$;

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid;
  v_res jsonb; v_rate numeric; v_expect numeric; v_n int;
  v_m1 numeric; v_m2 numeric; v_orig1 text; v_orig2 text;
  v_ver bigint; v_ver2 bigint; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- §1 the canary shape: 100 USD across two Zelle accounts, then "50 a cada
  -- cuenta". Both parts carry the customer's figure and currency.
  v_conv := pg_temp.t481_conv(v_user, v_acc, '59904810001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen)
  VALUES (v_d, 1, 'zelle', 26000, 'customer') RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p1, 'zelle_cuenta', 'juan@example.com', 'given', 'text');
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d, 2, 'zelle') RETURNING id INTO v_p2;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p2, 'zelle_cuenta', 'roberto@example.com', 'given', 'text');
  UPDATE cerebro_borrador SET ultima_parte_id = v_p2 WHERE id = v_d;

  v_rate := cerebro_tasa_zelle(50);
  IF v_rate IS NULL OR v_rate <= 0 THEN
    RAISE EXCEPTION '1: the Zelle tier for 50 USD is unavailable, got %', v_rate; END IF;
  v_expect := 50 * v_rate;
  PERFORM pg_temp.t481_event(v_conv, 'Es 50 a cada cuenta', 'wamid.481.1');

  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),
                       'valor','50','moneda','USD'),
    jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',2),
                       'valor','50','moneda','USD')),
    'exec-481-1', 'agent:test');
  IF jsonb_array_length(coalesce(v_res -> 'aplicados', '[]'::jsonb)) <> 2
     OR jsonb_array_length(coalesce(v_res -> 'rechazados', '[]'::jsonb)) <> 0 THEN
    RAISE EXCEPTION '1: both valor edits must apply, got % / %', v_res -> 'aplicados', v_res -> 'rechazados';
  END IF;
  SELECT monto_gyd, monto_origen INTO v_m1, v_orig1 FROM cerebro_borrador_parte WHERE id = v_p1;
  SELECT monto_gyd, monto_origen INTO v_m2, v_orig2 FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_m1 IS DISTINCT FROM v_expect OR v_m2 IS DISTINCT FROM v_expect THEN
    RAISE EXCEPTION '1: each part must carry 50 USD worth (% GYD), got % and %', v_expect, v_m1, v_m2;
  END IF;
  IF v_orig1 <> 'customer' OR v_orig2 <> 'customer' THEN
    RAISE EXCEPTION '1: both parts must carry the customer origin, got % / %', v_orig1, v_orig2;
  END IF;

  -- §2 a numeric "valor" is read as text; with its currency stated it applies.
  v_conv := pg_temp.t481_conv(v_user, v_acc, '59904810002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (v_d, 1, 'zelle', 5000) RETURNING id INTO v_p1;
  PERFORM pg_temp.t481_event(v_conv, 'mando 13000', 'wamid.481.2');
  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),
                       'valor',13000,'moneda','GYD')),
    'exec-481-2', 'agent:test');
  SELECT monto_gyd INTO v_m1 FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_m1 IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION '2: a numeric valor must apply, got % / %', v_m1, v_res -> 'rechazados'; END IF;

  -- §3 an absent amount is still rejected, and the rejection names the field.
  SELECT version INTO v_ver FROM cerebro_borrador WHERE id = v_d;
  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1))),
    'exec-481-3', 'agent:test');
  IF NOT EXISTS (
    SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) x
     WHERE x ->> 'reason' = 'bad_edit' AND x ->> 'missing' = 'monto') THEN
    RAISE EXCEPTION '3: a missing amount must be bad_edit with missing=monto, got %', v_res -> 'rechazados'; END IF;
  SELECT version INTO v_ver2 FROM cerebro_borrador WHERE id = v_d;
  IF v_ver2 <> v_ver THEN
    RAISE EXCEPTION '3: a rejected batch must not bump the version, got % from %', v_ver2, v_ver; END IF;

  -- §4 the canonical "monto" keeps applying.
  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),
                       'monto','13000','moneda','GYD')),
    'exec-481-4', 'agent:test');
  SELECT monto_gyd INTO v_m1 FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_m1 IS DISTINCT FROM 13000 THEN
    RAISE EXCEPTION '4: the canonical monto must keep applying, got % / %', v_m1, v_res -> 'rechazados'; END IF;

  -- §5 fijar_total and agregar_parte read "valor" too.
  v_conv := pg_temp.t481_conv(v_user, v_acc, '59904810003');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (v_d, 1, 'cuban_card', 5000) RETURNING id INTO v_p1;
  PERFORM pg_temp.t481_event(v_conv, 'voy a mandar 15', 'wamid.481.5');
  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','fijar_total','valor','15')),
    'exec-481-5', 'agent:test');
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION '5: fijar_total with valor must store 15000 GYD, got % / %', v_total, v_res -> 'rechazados'; END IF;

  v_conv := pg_temp.t481_conv(v_user, v_acc, '59904810004');
  PERFORM pg_temp.t481_event(v_conv, 'quiero 5000 por la tarjeta', 'wamid.481.6');
  v_res := cerebro_borrador_editar(v_conv, jsonb_build_array(
    jsonb_build_object('op','agregar_parte','servicio','cuban_card','valor','5000','moneda','GYD')),
    'exec-481-6', 'agent:test');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active'
     AND p.servicio = 'cuban_card' AND p.monto_gyd = 5000;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '6: agregar_parte with valor must create the part at 5000, got % / %', v_n, v_res -> 'rechazados'; END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
