\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft model (migrations 437a-437d). Self-reverting:
-- BEGIN ... ROLLBACK is in this file and the final marker RAISEs, so a run leaves
-- nothing behind. Each section is guarded on its own slice, so the same file can
-- run in every staging queue slot (Q01 437a, Q02 437b, Q03 437c, Q04 437d) and
-- against the full model. Synthetic data only; the success line is
-- "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── §A 437a: tables, indexes, constraints, RLS/grants, mode and vocabulary ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_contact uuid; v_conv uuid;
  v_d1 uuid; v_p1 uuid; v_p2 uuid;
  v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (v_user, v_acc, '59904370001', 'test437') RETURNING id INTO v_contact;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (v_user, v_acc, v_contact) RETURNING id INTO v_conv;

  -- one open draft per conversation
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d1;
  BEGIN
    INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv);
    RAISE EXCEPTION 'A1: a second open draft must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- a closed row needs both cerrado_at and motivo_cierre
  BEGIN
    INSERT INTO cerebro_borrador (conversation_id, estado) VALUES (v_conv, 'closed');
    RAISE EXCEPTION 'A2: a closed row without cerrado_at/motivo must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d1, 1, 'cuban_card') RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (v_d1, 2, 'cuban_card') RETURNING id INTO v_p2;

  -- a doubtful datum never sits on a part
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p1, 'tarjeta', '9200000000000001', 'doubtful', 'text');
    RAISE EXCEPTION 'A3: a doubtful datum with parte_id must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- a confirmed duplicate needs the cited customer message
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, duplicado_confirmado)
    VALUES (v_d1, v_p1, 'celular', '59900001', 'confirmed', 'text', true);
    RAISE EXCEPTION 'A4: duplicado_confirmado without confirmacion_evento_id must violate the CHECK';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- one current datum per (part, field)
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d1, v_p1, 'celular', '59900001', 'given', 'text');
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p1, 'celular', '59900002', 'given', 'text');
    RAISE EXCEPTION 'A5: a second current datum per (part, field) must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- the same phone on two parts is rejected until the customer confirms it
  BEGIN
    INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
    VALUES (v_d1, v_p2, 'celular', '59900001', 'given', 'text');
    RAISE EXCEPTION 'A6: the same phone on a second part must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- a repeated event key is rejected
  INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
  VALUES (v_conv, v_d1, 'k1', 'ingest', 'test', '{}'::jsonb);
  BEGIN
    INSERT INTO cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, v_d1, 'k1', 'ingest', 'test', '{}'::jsonb);
    RAISE EXCEPTION 'A7: a repeated event key must violate the unique index';
  EXCEPTION WHEN unique_violation THEN NULL; END;

  -- RLS on, no policies; anon/authenticated denied; service_role DML (event SELECT/INSERT only)
  IF NOT (SELECT bool_and(relrowsecurity) FROM pg_class
           WHERE oid IN ('public.cerebro_borrador'::regclass, 'public.cerebro_borrador_parte'::regclass,
                         'public.cerebro_borrador_dato'::regclass, 'public.cerebro_borrador_evento'::regclass)) THEN
    RAISE EXCEPTION 'A8: RLS must be enabled on all four draft tables'; END IF;
  IF has_table_privilege('anon', 'public.cerebro_borrador', 'SELECT')
     OR has_table_privilege('authenticated', 'public.cerebro_borrador_dato', 'SELECT')
     OR has_table_privilege('anon', 'public.cerebro_borrador_parte', 'SELECT')
     OR has_table_privilege('authenticated', 'public.cerebro_borrador_evento', 'SELECT') THEN
    RAISE EXCEPTION 'A8: anon/authenticated must not read the draft tables'; END IF;
  IF NOT has_table_privilege('service_role', 'public.cerebro_borrador', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_parte', 'UPDATE')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_dato', 'DELETE')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'SELECT')
     OR NOT has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'INSERT') THEN
    RAISE EXCEPTION 'A8: service_role needs DML on the draft tables'; END IF;
  IF has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'UPDATE')
     OR has_table_privilege('service_role', 'public.cerebro_borrador_evento', 'DELETE') THEN
    RAISE EXCEPTION 'A8: the edit log must be append-only for service_role'; END IF;

  -- mode: data, not code
  IF coalesce((SELECT valor FROM cerebro_config WHERE clave = 'pedido_borrador_modo'), '') <> 'off' THEN
    RAISE EXCEPTION 'A9: pedido_borrador_modo must default to off'; END IF;
  IF NOT (SELECT valor::jsonb ->> 'saldo' = 'saldo_target' AND valor::jsonb ->> 'tarjeta' = 'card_contact'
            FROM cerebro_config WHERE clave = 'pedido_borrador_palabras_rol') THEN
    RAISE EXCEPTION 'A9: pedido_borrador_palabras_rol must carry the role vocabulary'; END IF;
  IF _cerebro_borrador_modo(v_conv) <> 'off' THEN
    RAISE EXCEPTION 'A9: default mode must be off, got %', _cerebro_borrador_modo(v_conv); END IF;
  UPDATE cerebro_config SET valor = 'sombra' WHERE clave = 'pedido_borrador_modo';
  IF _cerebro_borrador_modo(v_conv) <> 'sombra' THEN
    RAISE EXCEPTION 'A9: global sombra must be observed'; END IF;
  UPDATE cerebro_config SET valor = '  ' || v_conv::text || '  ' WHERE clave = 'pedido_borrador_canario';
  IF _cerebro_borrador_modo(v_conv) <> 'activo' THEN
    RAISE EXCEPTION 'A9: a canary conversation must be activo while global is sombra (spaces tolerated)'; END IF;
  UPDATE cerebro_config SET valor = 'off' WHERE clave = 'pedido_borrador_modo';
  IF _cerebro_borrador_modo(v_conv) <> 'off' THEN
    RAISE EXCEPTION 'A9: off must win over the canary list'; END IF;
  UPDATE cerebro_config SET valor = '' WHERE clave = 'pedido_borrador_canario';
  UPDATE cerebro_config SET valor = 'off' WHERE clave = 'pedido_borrador_modo';

  IF has_function_privilege('anon', 'public._cerebro_borrador_modo(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_modo(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A10: mode helper is service_role only'; END IF;
  RAISE NOTICE 'PASS A: model tables/constraints/RLS and the mode flag';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
