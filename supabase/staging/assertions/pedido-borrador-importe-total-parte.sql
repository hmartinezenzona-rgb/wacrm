\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 447: an amount with no service is the draft total, and the
-- surplus line only prints when the gap is a real surplus (Revision 5).
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Rule under test:
--   * an amount item that binds to no service updates the draft total
--     (total_gyd) instead of creating a part with servicio NULL;
--   * _cerebro_borrador_asignar_total pools the verified deposit when one
--     exists, else the draft total, so "15000 then a Zelle account" ends as
--     one part of 15000 'total' with or without a verified deposit;
--   * a gap caused by a part still waiting for its amount prints a pending
--     amount line (naming the minimum when the gap does not reach it), not a
--     surplus line; a real surplus still prints the surplus line.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t447_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test447') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t447_event(p_conv uuid, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test447', 'text', p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t447_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t447_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T447-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t447_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t447_parte(p_draft uuid, p_pos int, p_serv text,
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

CREATE FUNCTION pg_temp.t447_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- The owner's literal order: the amount message, then the Zelle account.
CREATE FUNCTION pg_temp.t447_ingest_amount(p_conv uuid, p_amount numeric, p_orden int) RETURNS jsonb
LANGUAGE plpgsql AS $f$
BEGIN
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('ts', now(), 'orden', p_orden, 'origen', 'text',
                                         'tipo', 'monto', 'valor', p_amount::text, 'moneda', 'GYD')),
    'exec447-monto-' || p_orden::text);
END $f$;

CREATE FUNCTION pg_temp.t447_ingest_zelle(p_conv uuid, p_cuenta text, p_wamid text) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_ev bigint;
BEGIN
  v_ev := pg_temp.t447_event(p_conv, 'mi cuenta zelle es ' || p_cuenta || ' a nombre de Titular Prueba', p_wamid);
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 0,
                                         'origen', 'text', 'tipo', 'zelle_cuenta', 'valor', p_cuenta),
                       jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'zelle_nombre', 'valor', 'Titular Prueba')),
    'exec447-zelle-' || p_wamid);
END $f$;

-- ── §1: amount first, then Zelle, verified deposit 15000 -> one part ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;  -- 15000 at the staging rate
  v_res jsonb; v_n int; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_total numeric; v_suma jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418001');
  v_op := pg_temp.t447_op(v_conv, v_amt);
  PERFORM pg_temp.t447_dep(v_op, v_amt, '1');

  -- the amount arrives first: it is the draft total, never a part
  PERFORM pg_temp.t447_ingest_amount(v_conv, v_amt, 0);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM v_amt THEN
    RAISE EXCEPTION '1: the unbound amount must become the draft total, got %', v_total;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: the unbound amount must not create a part, got % parts', v_n;
  END IF;

  -- then the Zelle account: one part of the whole deposit, 'total'
  PERFORM pg_temp.t447_ingest_zelle(v_conv, 'cliente447a@example.com', 'wamid.447.1');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '1: the Zelle account must leave exactly one part, got %', v_n;
  END IF;
  SELECT * INTO v_row FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_row.servicio <> 'zelle' OR v_row.monto_gyd <> v_amt OR v_row.monto_origen <> 'total' THEN
    RAISE EXCEPTION '1: want one zelle part of % total, got servicio % monto % origen %',
      v_amt, v_row.servicio, v_row.monto_gyd, v_row.monto_origen;
  END IF;

  v_suma := public._cerebro_borrador_verificar_suma(v_row.borrador_id);
  IF (v_suma ->> 'sobrante_gyd')::numeric <> 0 OR coalesce((v_suma ->> 'excede')::boolean, false) THEN
    RAISE EXCEPTION '1: the assigned deposit leaves no surplus, got %', v_suma;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec447-1');
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '1: the render must not carry a surplus, got %', v_ver -> 'total';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE 'sobrante%' OR f LIKE 'parte %') THEN
    RAISE EXCEPTION '1: nothing may stay pending or ask for a surplus, got %', v_ver -> 'faltantes';
  END IF;
END $$;

-- ── §2: same order, NO verified deposit (draft total 15000) -> one part ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;  -- 15000 at the staging rate
  v_n int; v_row public.cerebro_borrador_parte%ROWTYPE; v_total numeric;
  v_suma jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418002');
  PERFORM pg_temp.t447_ingest_amount(v_conv, v_amt, 0);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM v_amt THEN
    RAISE EXCEPTION '2: the unbound amount must become the draft total, got %', v_total;
  END IF;

  PERFORM pg_temp.t447_ingest_zelle(v_conv, 'cliente447b@example.com', 'wamid.447.2');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '2: want exactly one part, got %', v_n;
  END IF;
  SELECT * INTO v_row FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_row.monto_gyd <> v_amt OR v_row.monto_origen <> 'total' THEN
    RAISE EXCEPTION '2: the part must take the draft total %, got monto % origen %',
      v_amt, v_row.monto_gyd, v_row.monto_origen;
  END IF;
  v_suma := public._cerebro_borrador_verificar_suma(v_row.borrador_id);
  IF (v_suma ->> 'sobrante_gyd')::numeric <> 0 THEN
    RAISE EXCEPTION '2: a draft-total assignment must not leave a surplus, got %', v_suma;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec447-2');
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '2: the render must not carry a surplus, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §3: deposit below the minimum, no figure -> pending minimum, no surplus ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_min numeric := public._cerebro_minimo_servicio('zelle', 1);        -- 13000 at the staging rate
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) - 1000;  -- 12000 at the staging rate
  v_res jsonb; v_ver jsonb; v_esperada text;
BEGIN
  IF NOT (v_dep_amt > 0 AND v_dep_amt < v_min) THEN
    RAISE EXCEPTION '3: fixture needs 0 < deposit < minimum, got % vs %', v_dep_amt, v_min;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418003');
  v_d := pg_temp.t447_draft(v_conv);
  v_p := pg_temp.t447_parte(v_d, 1, 'zelle', NULL);
  PERFORM pg_temp.t447_dato(v_d, v_p, 'zelle_cuenta', 'cliente447c@example.com');
  PERFORM pg_temp.t447_dato(v_d, v_p, 'nombre', 'Titular Clientec');
  v_op := pg_temp.t447_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t447_dep(v_op, v_dep_amt, '3');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'below_service_minimum' THEN
    RAISE EXCEPTION '3: a deposit below the minimum must not be assigned, got %', v_res;
  END IF;

  v_esperada := 'parte 1: monto pendiente, minimo ' || trim_scale(v_min) || ' GYD';
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec447-3');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = v_esperada) THEN
    RAISE EXCEPTION '3: the render must name the service minimum (%), got %', v_esperada, v_ver -> 'faltantes';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = 'parte 1: monto') THEN
    RAISE EXCEPTION '3: the render must keep the pending amount line, got %', v_ver -> 'faltantes';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE 'sobrante%') THEN
    RAISE EXCEPTION '3: the surplus line must not appear while a part awaits its amount, got %', v_ver -> 'faltantes';
  END IF;
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '3: the structured surplus must be null while a part awaits its amount, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §3b: draft total below the minimum, no deposit -> pending minimum, no surplus
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid;
  v_min numeric := public._cerebro_minimo_servicio('zelle', 1);          -- 13000 at the staging rate
  v_total numeric := public._cerebro_minimo_servicio('zelle', 1) - 1000; -- 12000 at the staging rate
  v_p uuid; v_monto numeric; v_ver jsonb; v_esperada text;
BEGIN
  IF NOT (v_total > 0 AND v_total < v_min) THEN
    RAISE EXCEPTION '3b: fixture needs 0 < draft total < minimum, got % vs %', v_total, v_min;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418031');
  PERFORM pg_temp.t447_ingest_amount(v_conv, v_total, 0);
  PERFORM pg_temp.t447_ingest_zelle(v_conv, 'cliente447c2@example.com', 'wamid.447.3b');

  SELECT p.id, p.monto_gyd INTO v_p, v_monto
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle';
  IF v_p IS NULL OR v_monto IS NOT NULL THEN
    RAISE EXCEPTION '3b: a draft total below the minimum must leave the part unassigned, got part % monto %', v_p, v_monto;
  END IF;

  v_esperada := 'parte 1: monto pendiente, minimo ' || trim_scale(v_min) || ' GYD';
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec447-3b');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = v_esperada) THEN
    RAISE EXCEPTION '3b: the draft-total remainder must name the service minimum (%), got %', v_esperada, v_ver -> 'faltantes';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE 'sobrante%') THEN
    RAISE EXCEPTION '3b: no surplus line may appear while a part awaits its amount, got %', v_ver -> 'faltantes';
  END IF;
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '3b: the structured surplus must be null while a part awaits its amount, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §4: a stated figure with a complete part keeps the real surplus line ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_cust numeric := public._cerebro_minimo_servicio('zelle', 1);            -- 13000 at the staging rate
  v_dep_amt numeric := public._cerebro_minimo_servicio('zelle', 1) + 2000;  -- 15000 at the staging rate
  v_res jsonb; v_ver jsonb; v_linea text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418004');
  v_d := pg_temp.t447_draft(v_conv);
  v_p := pg_temp.t447_parte(v_d, 1, 'zelle', v_cust, 'customer');
  PERFORM pg_temp.t447_dato(v_d, v_p, 'zelle_cuenta', 'cliente447d@example.com');
  PERFORM pg_temp.t447_dato(v_d, v_p, 'nombre', 'Titular Cliented');
  v_op := pg_temp.t447_op(v_conv, v_dep_amt);
  PERFORM pg_temp.t447_dep(v_op, v_dep_amt, '4');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION '4: a stated figure leaves nothing to assign, got %', v_res;
  END IF;

  v_linea := 'sobrante ' || trim_scale(v_dep_amt - v_cust) || ' GYD: destino pendiente';
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec447-4');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = v_linea) THEN
    RAISE EXCEPTION '4: a real surplus must still print, want %, got %', v_linea, v_ver -> 'faltantes';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
              WHERE f LIKE '%monto pendiente%') THEN
    RAISE EXCEPTION '4: a complete draft must not show a pending minimum, got %', v_ver -> 'faltantes';
  END IF;
  IF (v_ver -> 'total' ->> 'sobrante_gyd')::numeric <> (v_dep_amt - v_cust) THEN
    RAISE EXCEPTION '4: the structured surplus must stay for a real surplus, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §5: amounts bound to card parts keep today's behaviour, no assignment ────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid;
  v_items jsonb; v_res jsonb; v_n int; v_suma numeric; v_total numeric;
  v_act1 timestamptz; v_act2 timestamptz;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t447_conv(v_user, v_acc, '59904418005');
  v_d := pg_temp.t447_draft(v_conv);
  v_p1 := pg_temp.t447_parte(v_d, 1, 'cuban_card', NULL);
  PERFORM pg_temp.t447_dato(v_d, v_p1, 'tarjeta', '9200000000004471');
  PERFORM pg_temp.t447_dato(v_d, v_p1, 'celular', '59900471');
  v_p2 := pg_temp.t447_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t447_dato(v_d, v_p2, 'tarjeta', '9200000000004472');
  PERFORM pg_temp.t447_dato(v_d, v_p2, 'celular', '59900472');

  v_items := jsonb_build_array(
    jsonb_build_object('ts', now(), 'orden', 0, 'origen', 'text', 'tipo', 'monto', 'valor', '6000', 'moneda', 'GYD'),
    jsonb_build_object('ts', now(), 'orden', 1, 'origen', 'text', 'tipo', 'monto', 'valor', '7000', 'moneda', 'GYD'));
  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'exec447-5');
  IF jsonb_array_length(coalesce(v_res -> 'rechazados', '[]'::jsonb)) > 0 THEN
    RAISE EXCEPTION '5: the bound amounts were rejected: %', v_res -> 'rechazados';
  END IF;

  SELECT count(*), sum(monto_gyd) INTO v_n, v_suma
    FROM public.cerebro_borrador_parte
   WHERE id IN (v_p1, v_p2) AND monto_origen = 'customer' AND monto_gyd IS NOT NULL;
  IF v_n <> 2 OR v_suma <> 13000 THEN
    RAISE EXCEPTION '5: each card part must keep its own customer amount, got % parts sum %', v_n, v_suma;
  END IF;
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '5: a bound amount must not become the draft total, got %', v_total;
  END IF;

  SELECT actualizada_at INTO v_act1 FROM cerebro_borrador_parte WHERE id = v_p1;
  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION '5: bound amounts leave nothing to assign, got %', v_res;
  END IF;
  SELECT actualizada_at INTO v_act2 FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_act2 IS DISTINCT FROM v_act1 THEN
    RAISE EXCEPTION '5: the assignment must not touch a part with an amount';
  END IF;
END $$;

-- ── §6: grant and security shape ──────────────────────────────────────────────
DO $$
DECLARE v_ok boolean;
BEGIN
  SELECT p.prosecdef AND p.proconfig IS NOT NULL AND 'search_path=public' = ANY (p.proconfig)
    INTO v_ok
    FROM pg_proc p
   WHERE p.oid = 'public._cerebro_borrador_asignar_total(uuid)'::regprocedure;
  IF NOT coalesce(v_ok, false) THEN
    RAISE EXCEPTION '6: the helper must be SECURITY DEFINER with a fixed search_path';
  END IF;
  IF has_function_privilege('anon', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_asignar_total(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION '6: EXECUTE must belong to service_role only';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
