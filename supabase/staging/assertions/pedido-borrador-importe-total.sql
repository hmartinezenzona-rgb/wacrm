\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 446: a part with a known service and no declared amount
-- takes the remaining verified deposit (monto_origen 'total').
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Rule under test: the remaining deposit (verified deposit minus the other
-- active parts) is assigned only when exactly one active part has a known
-- service and no amount, and only when it reaches that service minimum.
-- Asking about a surplus stays reserved for a customer-stated figure.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t446_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test446') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t446_event(p_conv uuid, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test446', 'text', p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t446_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t446_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T446-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t446_parte(p_draft uuid, p_pos int, p_serv text,
                                   p_monto numeric DEFAULT NULL,
                                   p_origen text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_origen,
          CASE WHEN p_monto IS NOT NULL THEN p_monto END, CASE WHEN p_monto IS NOT NULL THEN 'GYD' END,
          CASE WHEN p_monto IS NOT NULL THEN 1 END)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t446_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- ── §A: deposit 15000 + one Zelle part with no amount -> 15000 'total' ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;  -- 15000 at the staging rate
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_suma jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t446_parte(v_d, 1, 'zelle', NULL);
  PERFORM pg_temp.t446_dato(v_d, v_p, 'zelle_cuenta', 'cliente446a@example.com');
  PERFORM pg_temp.t446_dato(v_d, v_p, 'nombre', 'Titular Clientea');
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'A');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF NOT coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION 'A: a single service part without amount must take the deposit, got %', v_res;
  END IF;
  IF (v_res ->> 'monto_gyd')::numeric <> v_dep_amt OR (v_res ->> 'parte_id')::uuid <> v_p THEN
    RAISE EXCEPTION 'A: unexpected assignment %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd <> v_dep_amt OR v_row.monto_origen <> 'total'
     OR v_row.monto_original <> v_dep_amt OR v_row.moneda_original <> 'GYD'
     OR v_row.tasa <> 1 OR v_row.monto_evento_id IS NOT NULL THEN
    RAISE EXCEPTION 'A: part columns wrong: monto % origen % original % moneda % tasa % evento %',
      v_row.monto_gyd, v_row.monto_origen, v_row.monto_original, v_row.moneda_original, v_row.tasa, v_row.monto_evento_id;
  END IF;

  v_suma := public._cerebro_borrador_verificar_suma(v_d);
  IF (v_suma ->> 'suma_gyd')::numeric <> v_dep_amt
     OR (v_suma ->> 'deposito_gyd')::numeric <> v_dep_amt
     OR (v_suma ->> 'sobrante_gyd')::numeric <> 0
     OR coalesce((v_suma ->> 'excede')::boolean, false) THEN
    RAISE EXCEPTION 'A: sum check after assignment wrong: %', v_suma;
  END IF;

  v_ver := public.cerebro_borrador_ver(v_conv, 'exec446a');
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION 'A: the render must not carry a surplus, got %', v_ver -> 'total';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE 'sobrante%') THEN
    RAISE EXCEPTION 'A: the render lists a surplus line: %', v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §B: deposit below the Zelle minimum -> nothing assigned, amount pending ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_min numeric := public._cerebro_minimo_servicio('zelle', 1);
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) - 1000;  -- 12000 at the staging rate
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE; v_ver jsonb;
BEGIN
  IF NOT (v_dep_amt > 0 AND v_dep_amt < v_min) THEN
    RAISE EXCEPTION 'B: fixture needs 0 < deposit < minimum, got % vs %', v_dep_amt, v_min;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t446_parte(v_d, 1, 'zelle', NULL);
  PERFORM pg_temp.t446_dato(v_d, v_p, 'zelle_cuenta', 'cliente446b@example.com');
  PERFORM pg_temp.t446_dato(v_d, v_p, 'nombre', 'Titular Clienteb');
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'B');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'below_service_minimum' THEN
    RAISE EXCEPTION 'B: a deposit below the service minimum must not be assigned, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS NOT NULL OR v_row.monto_origen IS NOT NULL THEN
    RAISE EXCEPTION 'B: nothing may be written, got monto % origen %', v_row.monto_gyd, v_row.monto_origen;
  END IF;

  v_ver := public.cerebro_borrador_ver(v_conv, 'exec446b');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = 'parte 1: monto') THEN
    RAISE EXCEPTION 'B: the render must list the pending amount, got %', v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §C: two parts with no amount -> ambiguous, nothing assigned ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_op uuid;
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;
  v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417003');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p1 := pg_temp.t446_parte(v_d, 1, 'zelle', NULL);
  v_p2 := pg_temp.t446_parte(v_d, 2, 'zelle', NULL);
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'C');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'varias_partes_sin_monto' THEN
    RAISE EXCEPTION 'C: a split with no amounts must never be guessed, got %', v_res;
  END IF;

  SELECT count(*) INTO v_n FROM public.cerebro_borrador_parte
   WHERE id IN (v_p1, v_p2) AND monto_gyd IS NULL AND monto_origen IS NULL;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'C: no part may be written, got % unchanged of 2', v_n;
  END IF;
END $$;

-- ── §D: a customer-stated amount is never overwritten; surplus stays 2000 ────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_min numeric := public._cerebro_minimo_servicio('zelle', 1);
  v_cust numeric := public._cerebro_minimo_servicio('zelle', 1);           -- 13000 at the staging rate
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000; -- 15000 at the staging rate
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_suma jsonb; v_ver jsonb; v_linea text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417004');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t446_parte(v_d, 1, 'zelle', v_cust, 'customer');
  PERFORM pg_temp.t446_dato(v_d, v_p, 'zelle_cuenta', 'cliente446d@example.com');
  PERFORM pg_temp.t446_dato(v_d, v_p, 'nombre', 'Titular Cliented');
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'D');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION 'D: an amount already present leaves nothing to assign, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd <> v_cust OR v_row.monto_origen <> 'customer' THEN
    RAISE EXCEPTION 'D: the customer amount must never be overwritten, got % / %', v_row.monto_gyd, v_row.monto_origen;
  END IF;

  v_suma := public._cerebro_borrador_verificar_suma(v_d);
  IF (v_suma ->> 'sobrante_gyd')::numeric <> (v_dep_amt - v_cust) THEN
    RAISE EXCEPTION 'D: the surplus must be the stated figure difference, got %', v_suma;
  END IF;

  v_linea := 'sobrante ' || trim_scale(v_dep_amt - v_cust) || ' GYD: destino pendiente';
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec446d');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = v_linea) THEN
    RAISE EXCEPTION 'D: the surplus question belongs to a stated figure, want %, got %', v_linea, v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §E: idempotent: a second call changes nothing ────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;
  v_res1 jsonb; v_res2 jsonb;
  v_act1 timestamptz; v_act2 timestamptz;
  v_ver1 bigint; v_ver2 bigint; v_ev1 bigint; v_ev2 bigint;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417005');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t446_parte(v_d, 1, 'zelle', NULL);
  PERFORM pg_temp.t446_dato(v_d, v_p, 'zelle_cuenta', 'cliente446e@example.com');
  PERFORM pg_temp.t446_dato(v_d, v_p, 'nombre', 'Titular Clientee');
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'E');

  v_res1 := public._cerebro_borrador_asignar_total(v_d);
  IF NOT coalesce((v_res1 ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION 'E: first call must assign, got %', v_res1;
  END IF;
  SELECT p.actualizada_at, b.version INTO v_act1, v_ver1
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE p.id = v_p;
  SELECT count(*) INTO v_ev1 FROM public.cerebro_borrador_evento WHERE borrador_id = v_d;

  v_res2 := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res2 ->> 'asignado')::boolean, false) OR (v_res2 ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION 'E: a second call must find nothing pending, got %', v_res2;
  END IF;
  SELECT p.actualizada_at, b.version INTO v_act2, v_ver2
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE p.id = v_p;
  SELECT count(*) INTO v_ev2 FROM public.cerebro_borrador_evento WHERE borrador_id = v_d;

  IF v_act2 IS DISTINCT FROM v_act1 OR v_ver2 IS DISTINCT FROM v_ver1 OR v_ev2 <> v_ev1 THEN
    RAISE EXCEPTION 'E: a second call must change nothing (actualizada %/%, version %/%, eventos %/%)',
      v_act1, v_act2, v_ver1, v_ver2, v_ev1, v_ev2;
  END IF;
END $$;

-- ── §F: the rule runs from ingest: Zelle account + verified deposit ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid;
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;  -- 15000 at the staging rate
  v_items jsonb; v_res jsonb;
  v_p uuid; v_monto numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t446_conv(v_user, v_acc, '59904417006');
  v_ev := pg_temp.t446_event(v_conv, 'mi cuenta zelle es cliente446f@example.com a nombre de Titular Clientef', 'wamid.446.f');
  v_op := pg_temp.t446_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t446_dep(v_op, v_dep_amt, 'F');
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.446.f', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'zelle_cuenta', 'valor', 'cliente446f@example.com'),
                       jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.446.f', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'zelle_nombre', 'valor', 'Titular Clientef'));

  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'exec446f');
  IF jsonb_array_length(coalesce(v_res -> 'rechazados', '[]'::jsonb)) > 0 THEN
    RAISE EXCEPTION 'F: the Zelle account was rejected: %', v_res -> 'rechazados';
  END IF;

  SELECT p.id, p.monto_gyd, p.monto_origen INTO v_p, v_monto, v_origen
    FROM public.cerebro_borrador_parte p JOIN public.cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle'
   ORDER BY p.posicion LIMIT 1;
  IF v_p IS NULL OR v_monto <> v_dep_amt OR v_origen <> 'total' THEN
    RAISE EXCEPTION 'F: ingest must leave the Zelle part with the whole deposit as total, got parte % monto % origen %',
      v_p, v_monto, v_origen;
  END IF;
END $$;

-- ── §G: grant and security shape ──────────────────────────────────────────────
DO $$
DECLARE v_ok boolean;
BEGIN
  SELECT p.prosecdef AND p.proconfig IS NOT NULL AND 'search_path=public' = ANY (p.proconfig)
    INTO v_ok
    FROM pg_proc p
   WHERE p.oid = 'public._cerebro_borrador_asignar_total(uuid)'::regprocedure;
  IF NOT coalesce(v_ok, false) THEN
    RAISE EXCEPTION 'G: the helper must be SECURITY DEFINER with a fixed search_path';
  END IF;
  IF has_function_privilege('anon', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'G: EXECUTE must belong to service_role only';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
