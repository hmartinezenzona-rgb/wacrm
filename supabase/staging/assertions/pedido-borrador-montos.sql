\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft amounts (migration 438). Self-reverting:
-- BEGIN ... ROLLBACK is in this file and the final marker RAISEs, so a run leaves
-- nothing behind. Synthetic data only; the success line is
-- "ALL PASS (rolled back on purpose)".
--
-- Sections: §A minima (WU2.1), §B conversions (WU2.2), §C readings (WU2.3),
-- §D sum vs deposit (WU2.4), §E render surplus (WU2.5, D-1), §F missing rate.
-- §E only runs when the 437c renderer wiring is present in the same transaction.
-- =====================================================================
BEGIN;

-- ── shared fixtures ─────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t438_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test438') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t438_op(p_conv uuid, p_type text, p_rail text, p_amount numeric DEFAULT 0)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', p_type, p_rail, 'GYD', p_amount)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t438_dep(p_conv uuid, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  v_op := pg_temp.t438_op(p_conv, 'remesa', 'cuban_card', p_amount);
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T438-' || gen_random_uuid()::text, p_amount, 'GYD', 'test438', now(), v_op, now());
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t438_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t438_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric, p_estado text DEFAULT 'active')
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, estado)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_estado) RETURNING id INTO v;
  RETURN v;
END $f$;

-- ── §A WU2.1: service minimums (parity with cerebro_minimo_gyd, 307 shape) ────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid;
  v_cc uuid; v_cl uuid; v_tr uuid; v_ze uuid; v_ef uuid; v_mx uuid; v_re uuid; v_sa uuid; v_co uuid; v_vi uuid;
  v_hoy date := (now() AT TIME ZONE 'America/Guyana')::date;
  v_pv numeric; v_pp numeric;
  v_orig text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380001');
  v_cc := pg_temp.t438_op(v_conv, 'remesa', 'cuban_card', 0);
  v_cl := pg_temp.t438_op(v_conv, 'remesa', 'clasica', 0);
  v_tr := pg_temp.t438_op(v_conv, 'remesa', 'tropical', 0);
  v_ze := pg_temp.t438_op(v_conv, 'remesa', 'zelle', 0);
  v_ef := pg_temp.t438_op(v_conv, 'remesa', 'efectivo_usd', 0);
  v_mx := pg_temp.t438_op(v_conv, 'mexico', NULL, 0);
  v_re := pg_temp.t438_op(v_conv, 'recarga', NULL, 0);
  v_sa := pg_temp.t438_op(v_conv, 'saldo', NULL, 0);
  v_co := pg_temp.t438_op(v_conv, 'combo', NULL, 0);
  v_vi := pg_temp.t438_op(v_conv, 'visa', NULL, 0);

  -- Parity with the live 307 helper for every service whose keys are shared.
  IF _cerebro_minimo_servicio('cuban_card') IS DISTINCT FROM cerebro_minimo_gyd(v_cc) THEN
    RAISE EXCEPTION 'A1: cuban_card % vs cerebro_minimo_gyd %', _cerebro_minimo_servicio('cuban_card'), cerebro_minimo_gyd(v_cc); END IF;
  IF _cerebro_minimo_servicio('clasica') IS DISTINCT FROM cerebro_minimo_gyd(v_cl) THEN
    RAISE EXCEPTION 'A1: clasica parity % vs %', _cerebro_minimo_servicio('clasica'), cerebro_minimo_gyd(v_cl); END IF;
  IF _cerebro_minimo_servicio('tropical') IS DISTINCT FROM cerebro_minimo_gyd(v_tr) THEN
    RAISE EXCEPTION 'A1: tropical parity failed'; END IF;
  IF _cerebro_minimo_servicio('zelle') IS DISTINCT FROM cerebro_minimo_gyd(v_ze) THEN
    RAISE EXCEPTION 'A1: zelle parity % vs %', _cerebro_minimo_servicio('zelle'), cerebro_minimo_gyd(v_ze); END IF;
  IF _cerebro_minimo_servicio('efectivo_usd') IS DISTINCT FROM cerebro_minimo_gyd(v_ef) THEN
    RAISE EXCEPTION 'A1: efectivo parity failed'; END IF;
  IF _cerebro_minimo_servicio('mexico') IS DISTINCT FROM cerebro_minimo_gyd(v_mx) THEN
    RAISE EXCEPTION 'A1: mexico parity failed'; END IF;
  IF _cerebro_minimo_servicio('saldo') IS DISTINCT FROM cerebro_minimo_gyd(v_sa) THEN
    RAISE EXCEPTION 'A1: saldo parity failed'; END IF;
  IF _cerebro_minimo_servicio('combo') IS DISTINCT FROM cerebro_minimo_gyd(v_co) THEN
    RAISE EXCEPTION 'A1: combo parity % vs %', _cerebro_minimo_servicio('combo'), cerebro_minimo_gyd(v_co); END IF;
  IF _cerebro_minimo_servicio('visa') IS DISTINCT FROM cerebro_minimo_gyd(v_vi) THEN
    RAISE EXCEPTION 'A1: visa parity % vs %', _cerebro_minimo_servicio('visa'), cerebro_minimo_gyd(v_vi); END IF;

  -- Recarga follows the resolver rule: promo price, then next promo, then config.
  SELECT v.precio_gyd INTO v_pv FROM cerebro_promo_vigente(v_hoy) v;
  SELECT p.precio_gyd INTO v_pp FROM cerebro_promo_proxima(v_hoy) p;
  IF _cerebro_minimo_servicio('recarga') IS DISTINCT FROM
       COALESCE(v_pv, v_pp, NULLIF(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200) THEN
    RAISE EXCEPTION 'A1: recarga must be the promo price (vigente % / proxima %), got %', v_pv, v_pp, _cerebro_minimo_servicio('recarga'); END IF;
  IF v_pv IS NULL AND v_pp IS NULL AND _cerebro_minimo_servicio('recarga') IS DISTINCT FROM cerebro_minimo_gyd(v_re) THEN
    RAISE EXCEPTION 'A1: with no promo, recarga must equal cerebro_minimo_gyd'; END IF;

  -- Combo and visa scale with the number of people.
  IF _cerebro_minimo_servicio('combo', 3) <> 75000 THEN
    RAISE EXCEPTION 'A1: combo x3 must be 75000, got %', _cerebro_minimo_servicio('combo', 3); END IF;
  IF _cerebro_minimo_servicio('visa', 2) <> 10000 THEN
    RAISE EXCEPTION 'A1: visa x2 must be 10000, got %', _cerebro_minimo_servicio('visa', 2); END IF;

  -- Unknown service / NULL -> NULL.
  IF _cerebro_minimo_servicio('no_existe') IS NOT NULL OR _cerebro_minimo_servicio(NULL::text) IS NOT NULL THEN
    RAISE EXCEPTION 'A1: unknown or NULL service must return NULL'; END IF;

  -- Configuration change flips the outcome with no code change.
  SELECT valor INTO v_orig FROM cerebro_config WHERE clave = 'minimo_gyd_cup';
  INSERT INTO cerebro_config (clave, valor, descripcion, actualizado)
  VALUES ('minimo_gyd_cup', '6000', 'test438', clock_timestamp())
  ON CONFLICT (clave) DO UPDATE SET valor = '6000', actualizado = clock_timestamp();
  IF _cerebro_minimo_servicio('cuban_card') <> 6000 THEN
    RAISE EXCEPTION 'A2: minimo_gyd_cup 6000 must be observed, got %', _cerebro_minimo_servicio('cuban_card'); END IF;
  IF v_orig IS NULL THEN
    DELETE FROM cerebro_config WHERE clave = 'minimo_gyd_cup';
  ELSE
    UPDATE cerebro_config SET valor = v_orig, actualizado = clock_timestamp() WHERE clave = 'minimo_gyd_cup';
  END IF;

  -- cerebro_minimo_gyd is NOT redefined by this change.
  IF pg_get_functiondef('public.cerebro_minimo_gyd(uuid)'::regprocedure) LIKE '%_cerebro_minimo_servicio%' THEN
    RAISE EXCEPTION 'A3: cerebro_minimo_gyd must not delegate to the new helper in 438'; END IF;

  IF has_function_privilege('anon', 'public._cerebro_minimo_servicio(text,integer)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._cerebro_minimo_servicio(text,integer)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_minimo_servicio(text,integer)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A4: the minimum helper must be service_role only'; END IF;

  RAISE NOTICE 'PASS A: service minimums and parity';
END $$;

-- ── §B WU2.2: one reading converted to GYD ───────────────────────────────────
DO $$
DECLARE
  v_rate_gyd numeric; v_rate_usd numeric; v_rate_efe numeric; v_rate_zel numeric;
  v_res jsonb;
BEGIN
  v_res := _cerebro_borrador_monto_gyd(5000, 'GYD', NULL);
  IF (v_res ->> 'monto_gyd')::numeric <> 5000 OR (v_res ->> 'tasa') IS NOT NULL THEN
    RAISE EXCEPTION 'B1: GYD 5000 must stay 5000 with no rate, got %', v_res; END IF;

  v_rate_gyd := crm_tasa_vigente('gyd');
  IF v_rate_gyd IS NOT NULL AND v_rate_gyd > 0 THEN
    v_res := _cerebro_borrador_monto_gyd(5000, 'CUP', 'cuban_card');
    IF (v_res ->> 'monto_gyd')::numeric <> ceil(5000 / v_rate_gyd)
       OR (v_res ->> 'tasa')::numeric <> v_rate_gyd OR (v_res ->> 'tasa_at') IS NULL THEN
      RAISE EXCEPTION 'B2: CUP must convert as ceil(value / gyd rate), got % (rate %)', v_res, v_rate_gyd; END IF;
    -- Inverse of the forward round(gyd * rate): never below the CUP written.
    IF round((v_res ->> 'monto_gyd')::numeric * v_rate_gyd) < 5000 THEN
      RAISE EXCEPTION 'B2: the CUP inverse must not lose the customer figure, got %', v_res; END IF;
  END IF;

  v_rate_usd := crm_tasa_vigente('usd');
  IF v_rate_usd IS NOT NULL AND v_rate_usd > 0 THEN
    v_res := _cerebro_borrador_monto_gyd(100, 'USD', 'clasica');
    IF (v_res ->> 'monto_gyd')::numeric <> 100 * v_rate_usd THEN
      RAISE EXCEPTION 'B3: clasica USD must be value * usd rate, got %', v_res; END IF;
    IF floor((v_res ->> 'monto_gyd')::numeric / v_rate_usd) <> 100 THEN
      RAISE EXCEPTION 'B3: the USD inverse must reproduce floor(gyd / rate), got %', v_res; END IF;
    IF (_cerebro_borrador_monto_gyd(100, 'USD', 'mexico') ->> 'monto_gyd')::numeric <> 100 * v_rate_usd THEN
      RAISE EXCEPTION 'B3: mexico USD must use the usd rate'; END IF;
    IF (_cerebro_borrador_monto_gyd(100, 'USD', 'tropical') ->> 'monto_gyd')::numeric <> 100 * v_rate_usd THEN
      RAISE EXCEPTION 'B3: tropical USD must use the usd rate'; END IF;
  END IF;

  v_rate_efe := crm_tasa_vigente('efectivo');
  IF v_rate_efe IS NOT NULL AND v_rate_efe > 0 THEN
    v_res := _cerebro_borrador_monto_gyd(100, 'USD', 'efectivo_usd');
    IF (v_res ->> 'monto_gyd')::numeric <> 100 * v_rate_efe THEN
      RAISE EXCEPTION 'B4: cash must use the 188 rate, got %', v_res; END IF;
  END IF;

  v_rate_zel := cerebro_tasa_zelle(50);
  IF v_rate_zel IS NOT NULL AND v_rate_zel > 0 THEN
    v_res := _cerebro_borrador_monto_gyd(50, 'USD', 'zelle');
    IF (v_res ->> 'monto_gyd')::numeric <> 50 * v_rate_zel THEN
      RAISE EXCEPTION 'B5: zelle must use the tier rate of the value, got %', v_res; END IF;
  END IF;

  IF has_function_privilege('anon', 'public._cerebro_borrador_monto_gyd(numeric,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_monto_gyd(numeric,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'B6: the conversion helper must be service_role only'; END IF;

  RAISE NOTICE 'PASS B: conversions and inverse forward rules';
END $$;

-- ── §C WU2.3: amount readings ────────────────────────────────────────────────
DO $$
DECLARE
  v_price numeric;
  v_hoy date := (now() AT TIME ZONE 'America/Guyana')::date;
  v_pv numeric; v_pp numeric;
  v_res jsonb; v_two numeric; v_n int;
BEGIN
  -- Force the CUP rate so the documented scenario is deterministic: 1.5 CUP per
  -- GYD makes 5,000 CUP = 3,334 GYD, below the 5,000 CUP-card minimum. The rate
  -- table is append-only, so its trigger is disabled for this transaction-local
  -- write (the whole assertion rolls back).
  ALTER TABLE public.calculator_rate_versions DISABLE TRIGGER calculator_rate_versions_append_only;
  UPDATE calculator_rate_versions
     SET cup_global_rate = 1.5
   WHERE id = (SELECT id FROM calculator_rate_versions ORDER BY effective_at DESC, id DESC LIMIT 1);
  ALTER TABLE public.calculator_rate_versions ENABLE TRIGGER calculator_rate_versions_append_only;

  -- C1: "5000" with a card target -> the CUP reading is discarded, GYD stays.
  v_res := _cerebro_borrador_lecturas_monto(5000, NULL, ARRAY['cuban_card']);
  IF jsonb_array_length(v_res -> 'validas') <> 1
     OR (v_res -> 'validas' -> 0 ->> 'moneda') <> 'GYD'
     OR (v_res -> 'validas' -> 0 ->> 'monto_gyd')::numeric <> 5000 THEN
    RAISE EXCEPTION 'C1: 5000 must leave one GYD reading, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'descartadas') d
                  WHERE d ->> 'moneda' = 'CUP' AND d ->> 'servicio' = 'cuban_card'
                    AND d ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION 'C1: the CUP reading must be discarded below the minimum, got %', v_res -> 'descartadas'; END IF;

  -- C2: "2000" -> the card reading is below its minimum, saldo (package multiple) stays.
  v_res := _cerebro_borrador_lecturas_monto(2000, NULL, ARRAY['saldo', 'cuban_card']);
  IF jsonb_array_length(v_res -> 'validas') <> 1
     OR (v_res -> 'validas' -> 0 ->> 'servicio') <> 'saldo'
     OR (v_res -> 'validas' -> 0 ->> 'monto_gyd')::numeric <> 2000 THEN
    RAISE EXCEPTION 'C2: 2000 must resolve to one saldo reading, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'descartadas') d
                  WHERE d ->> 'servicio' = 'cuban_card' AND d ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION 'C2: the card reading must be discarded below the minimum'; END IF;

  -- C4: same currency, several services -> the amount is applied, service missing.
  v_res := _cerebro_borrador_lecturas_monto(5000, NULL, ARRAY['cuban_card', 'visa']);
  IF jsonb_array_length(v_res -> 'validas') <> 2
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'validas') v WHERE v ->> 'moneda' <> 'GYD')
     OR (SELECT count(DISTINCT v ->> 'servicio') FROM jsonb_array_elements(v_res -> 'validas') v) <> 2 THEN
    RAISE EXCEPTION 'C4: two GYD readings of different services expected, got %', v_res -> 'validas'; END IF;

  -- C5: "15" -> the x1000 GYD reading.
  v_res := _cerebro_borrador_lecturas_monto(15, NULL, ARRAY['cuban_card']);
  IF jsonb_array_length(v_res -> 'validas') <> 1
     OR (v_res -> 'validas' -> 0 ->> 'monto_gyd')::numeric <> 15000
     OR (v_res -> 'validas' -> 0 ->> 'multiplicador')::int <> 1000 THEN
    RAISE EXCEPTION 'C5: 15 must be read as 15000 GYD, got %', v_res; END IF;

  -- C6: nothing left -> below_service_minimum (empty validas).
  v_res := _cerebro_borrador_lecturas_monto(1000, NULL, ARRAY['cuban_card']);
  IF jsonb_array_length(v_res -> 'validas') <> 0 THEN
    RAISE EXCEPTION 'C6: 1000 must have no valid card reading, got %', v_res -> 'validas'; END IF;

  -- C7: invalid pairs are skipped (neither valid nor discarded).
  v_res := _cerebro_borrador_lecturas_monto(5000, 'CUP', ARRAY['saldo']);
  IF jsonb_array_length(v_res -> 'validas') <> 0 OR jsonb_array_length(v_res -> 'descartadas') <> 0 THEN
    RAISE EXCEPTION 'C7: CUP with saldo must be skipped, got %', v_res; END IF;
  v_res := _cerebro_borrador_lecturas_monto(100, 'USD', ARRAY['recarga']);
  IF jsonb_array_length(v_res -> 'validas') <> 0 OR jsonb_array_length(v_res -> 'descartadas') <> 0 THEN
    RAISE EXCEPTION 'C7: USD with recarga must be skipped, got %', v_res; END IF;

  -- C3: the promo price matches a recarga reading; a surviving CUP reading makes
  -- it doubtful (two currencies). Force the CUP rate to 1.0 so 5,200 CUP stays.
  SELECT v.precio_gyd INTO v_pv FROM cerebro_promo_vigente(v_hoy) v;
  SELECT p.precio_gyd INTO v_pp FROM cerebro_promo_proxima(v_hoy) p;
  v_price := COALESCE(v_pv, v_pp, NULLIF(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);
  ALTER TABLE public.calculator_rate_versions DISABLE TRIGGER calculator_rate_versions_append_only;
  UPDATE calculator_rate_versions
     SET cup_global_rate = 1.0
   WHERE id = (SELECT id FROM calculator_rate_versions ORDER BY effective_at DESC, id DESC LIMIT 1);
  ALTER TABLE public.calculator_rate_versions ENABLE TRIGGER calculator_rate_versions_append_only;

  v_res := _cerebro_borrador_lecturas_monto(v_price, NULL, ARRAY['recarga']);
  IF jsonb_array_length(v_res -> 'validas') <> 1
     OR (v_res -> 'validas' -> 0 ->> 'servicio') <> 'recarga'
     OR (v_res -> 'validas' -> 0 ->> 'monto_gyd')::numeric <> v_price THEN
    RAISE EXCEPTION 'C3: % must match the promo price, got %', v_price, v_res; END IF;

  -- A second promo multiple keeps the card reading alive, so two currencies
  -- survive: the caller must ask instead of applying.
  v_two := 2 * v_price;
  v_res := _cerebro_borrador_lecturas_monto(v_two, NULL, ARRAY['recarga', 'cuban_card']);
  SELECT count(DISTINCT v ->> 'moneda') INTO v_n FROM jsonb_array_elements(v_res -> 'validas') v;
  IF jsonb_array_length(v_res -> 'validas') < 2 OR v_n < 2 THEN
    RAISE EXCEPTION 'C3: a surviving CUP reading must make the readings doubtful, got %', v_res -> 'validas'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'validas') v WHERE v ->> 'servicio' = 'recarga') THEN
    RAISE EXCEPTION 'C3: the recarga reading must survive'; END IF;

  RAISE NOTICE 'PASS C: amount readings, discards and invalid pairs';
END $$;

-- ── §D WU2.4: sum of parts against the verified deposit ──────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_draft uuid; v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- D1: sum below the deposit -> surplus.
  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380002');
  PERFORM pg_temp.t438_dep(v_conv, 12000);
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t438_parte(v_draft, 2, 'cuban_card', 5000);
  v_res := _cerebro_borrador_verificar_suma(v_draft);
  IF (v_res ->> 'suma_gyd')::numeric <> 10000 OR (v_res ->> 'deposito_gyd')::numeric <> 12000
     OR (v_res ->> 'sobrante_gyd')::numeric <> 2000 OR (v_res ->> 'excede')::boolean THEN
    RAISE EXCEPTION 'D1: 5000+5000 against 12000 must be surplus 2000, got %', v_res; END IF;

  -- D2: a removed part does not count.
  PERFORM pg_temp.t438_parte(v_draft, 3, 'cuban_card', 9999, 'removed');
  v_res := _cerebro_borrador_verificar_suma(v_draft);
  IF (v_res ->> 'suma_gyd')::numeric <> 10000 THEN
    RAISE EXCEPTION 'D2: a removed part must not count, got %', v_res; END IF;

  -- D3: sum above the deposit -> excede, no surplus.
  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380003');
  PERFORM pg_temp.t438_dep(v_conv, 10000);
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t438_parte(v_draft, 2, 'cuban_card', 8000);
  v_res := _cerebro_borrador_verificar_suma(v_draft);
  IF NOT (v_res ->> 'excede')::boolean OR (v_res ->> 'sobrante_gyd')::numeric <> 0
     OR (v_res ->> 'suma_gyd')::numeric <> 13000 THEN
    RAISE EXCEPTION 'D3: 13000 against 10000 must exceed with no surplus, got %', v_res; END IF;

  -- D4: equal -> no surplus, no exceed.
  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380004');
  PERFORM pg_temp.t438_dep(v_conv, 10000);
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t438_parte(v_draft, 2, 'cuban_card', 5000);
  v_res := _cerebro_borrador_verificar_suma(v_draft);
  IF (v_res ->> 'sobrante_gyd')::numeric <> 0 OR (v_res ->> 'excede')::boolean THEN
    RAISE EXCEPTION 'D4: equal sum must have no surplus, got %', v_res; END IF;

  -- D5: no verified deposit -> no check.
  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380005');
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  v_res := _cerebro_borrador_verificar_suma(v_draft);
  IF (v_res ->> 'deposito_gyd') IS NOT NULL OR (v_res ->> 'excede')::boolean THEN
    RAISE EXCEPTION 'D5: with no deposit there is no check, got %', v_res; END IF;

  RAISE NOTICE 'PASS D: sum against the verified deposit';
END $$;

-- ── §E WU2.5 (D-1): the renderer lists the surplus in faltantes ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_draft uuid; v_ver jsonb;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_ver(uuid,text)') IS NULL
     OR to_regprocedure('public._cerebro_borrador_verificar_suma(uuid)') IS NULL THEN
    RAISE NOTICE 'SKIP E: 437c/438 not both present in this slot'; RETURN;
  END IF;
  IF (SELECT pg_get_functiondef('public.cerebro_borrador_ver(uuid,text)'::regprocedure)
        NOT LIKE '%_cerebro_borrador_verificar_suma%') THEN
    RAISE NOTICE 'SKIP E: WU2.5 renderer wiring not applied in this slot'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380006');
  PERFORM pg_temp.t438_dep(v_conv, 12000);
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t438_parte(v_draft, 2, 'cuban_card', 5000);
  v_ver := cerebro_borrador_ver(v_conv);
  IF (v_ver -> 'total' ->> 'sobrante_gyd')::numeric <> 2000 THEN
    RAISE EXCEPTION 'E1: total.sobrante_gyd must be 2000, got %', v_ver -> 'total'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ver -> 'faltantes') f
                  WHERE f = 'sobrante 2000 GYD: destino pendiente') THEN
    RAISE EXCEPTION 'E1: faltantes must carry the surplus line, got %', v_ver -> 'faltantes'; END IF;

  -- No surplus -> the field stays null and no line is added.
  v_conv := pg_temp.t438_conv(v_user, v_acc, '59904380007');
  PERFORM pg_temp.t438_dep(v_conv, 10000);
  v_draft := pg_temp.t438_draft(v_conv);
  PERFORM pg_temp.t438_parte(v_draft, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t438_parte(v_draft, 2, 'cuban_card', 5000);
  v_ver := cerebro_borrador_ver(v_conv);
  IF jsonb_typeof(v_ver -> 'total' -> 'sobrante_gyd') IS DISTINCT FROM 'null' THEN
    RAISE EXCEPTION 'E2: with no surplus the field must stay null, got %', v_ver -> 'total'; END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_ver -> 'faltantes') f WHERE f LIKE 'sobrante %') THEN
    RAISE EXCEPTION 'E2: no surplus line expected, got %', v_ver -> 'faltantes'; END IF;

  RAISE NOTICE 'PASS E: render surplus line and total';
END $$;

-- ── §F missing rate -> rate_unavailable (must run last: it clears the rates) ──
DO $$
DECLARE v_res jsonb;
BEGIN
  ALTER TABLE public.calculator_rate_versions DISABLE TRIGGER calculator_rate_versions_append_only;
  UPDATE calculator_rate_versions SET usdt_sell_gyd = NULL, cup_global_rate = NULL;
  ALTER TABLE public.calculator_rate_versions ENABLE TRIGGER calculator_rate_versions_append_only;
  IF crm_tasa_vigente('usd') IS NOT NULL OR crm_tasa_vigente('gyd') IS NOT NULL THEN
    RAISE EXCEPTION 'F1: rates must be absent for this check'; END IF;

  v_res := _cerebro_borrador_monto_gyd(100, 'USD', 'clasica');
  IF v_res ->> 'monto_gyd' IS NOT NULL OR v_res ->> 'reason' <> 'rate_unavailable' THEN
    RAISE EXCEPTION 'F1: a missing USD rate must be non-computable, got %', v_res; END IF;
  v_res := _cerebro_borrador_monto_gyd(5000, 'CUP', 'cuban_card');
  IF v_res ->> 'monto_gyd' IS NOT NULL OR v_res ->> 'reason' <> 'rate_unavailable' THEN
    RAISE EXCEPTION 'F2: a missing GYD rate must be non-computable, got %', v_res; END IF;

  RAISE NOTICE 'PASS F: missing rate is rate_unavailable, never guessed';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
