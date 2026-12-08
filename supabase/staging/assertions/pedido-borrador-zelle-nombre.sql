\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 482: a Zelle part needs its holder name
-- (production canary 529de785, 2026-12-08: two Zelle accounts with amounts
-- and no names were judged complete and written as nameless recipients).
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t482_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (p_user, p_acc, p_phone, 'test482') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id) VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid;
  v_c jsonb; v_mat jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- The canary shape: two Zelle parts, 13,000 each, accounts only.
  v_conv := pg_temp.t482_conv(v_user, v_acc, '59904820001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen)
  VALUES (v_d, 1, 'zelle', 13000, 'customer') RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen)
  VALUES (v_d, 2, 'zelle', 13000, 'customer') RETURNING id INTO v_p2;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p1, 'zelle_cuenta', 'prueba482uno@example.com', 'given', 'text'),
         (v_d, v_p2, 'zelle_cuenta', 'prueba482dos@example.com', 'given', 'text');

  -- §1 no name: not complete, the name is what is missing, not materializable.
  v_c := public._cerebro_borrador_parte_completa(v_p1);
  IF coalesce((v_c ->> 'completa')::boolean, true) THEN
    RAISE EXCEPTION '1: a Zelle part without a name must not be complete, got %', v_c; END IF;
  IF NOT (v_c -> 'faltan') ? 'nombre' THEN
    RAISE EXCEPTION '1: faltan must name the missing holder name, got %', v_c; END IF;
  -- The name says who receives, not where the money goes: the deposit may
  -- still fill an account-only Zelle part (473 rule unchanged).
  IF NOT public._cerebro_borrador_parte_datos_completos(v_p1) THEN
    RAISE EXCEPTION '1: the deposit must still be able to fill an account-only Zelle part'; END IF;
  v_mat := public._cerebro_borrador_partes_materializables(v_conv);
  SELECT count(*) INTO v_n FROM jsonb_array_elements(
    CASE WHEN jsonb_typeof(v_mat) = 'array' THEN v_mat ELSE coalesce(v_mat -> 'partes', '[]'::jsonb) END) x;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: nameless Zelle parts must not be materializable, got %', v_mat; END IF;

  -- §2 with the names: complete and materializable.
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p1, 'nombre', 'Juan Prueba', 'given', 'text'),
         (v_d, v_p2, 'nombre', 'Roberto Prueba', 'given', 'text');
  v_c := public._cerebro_borrador_parte_completa(v_p1);
  IF NOT coalesce((v_c ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION '2: a Zelle part with account, name and amount must be complete, got %', v_c; END IF;
  IF NOT public._cerebro_borrador_parte_datos_completos(v_p2) THEN
    RAISE EXCEPTION '2: the data of a named Zelle part must be complete'; END IF;

  -- §3 a doubtful name does not count (a doubtful datum is loose and names
  -- its candidate parts).
  UPDATE cerebro_borrador_dato
     SET estado = 'doubtful', parte_id = NULL,
         candidatos = jsonb_build_array(jsonb_build_object('parte_id', v_p2))
   WHERE parte_id = v_p2 AND campo = 'nombre';
  v_c := public._cerebro_borrador_parte_completa(v_p2);
  IF coalesce((v_c ->> 'completa')::boolean, true) THEN
    RAISE EXCEPTION '3: a doubtful name must not complete the part, got %', v_c; END IF;

  -- §4 other services are unchanged: a card part needs card and phone only.
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (v_d, 3, 'cuban_card', 5000) RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p1, 'tarjeta', '9200000000004821', 'given', 'text'),
         (v_d, v_p1, 'celular', '59904821', 'given', 'text');
  v_c := public._cerebro_borrador_parte_completa(v_p1);
  IF NOT coalesce((v_c ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION '4: a card part must stay complete without a name, got %', v_c; END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
