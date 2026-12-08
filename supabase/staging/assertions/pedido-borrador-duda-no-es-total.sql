\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 448: a doubtful amount is never the draft total, and the
-- remaining-deposit assigner waits while the draft has pending doubts.
--
-- Rule under test (owner's words):
--   * a doubtful amount is never money by itself: it is asked, naming the
--     candidate parts by their last four digits, so the customer chooses;
--   * a single amount never splits across parts; splitting needs separate
--     amounts from the customer;
--   * minimums are real (minimo_gyd_cup = 5000, minimo_usd_zelle = 50): a
--     reading below its minimum is discarded.
--
-- Cases:
--   1. mixed shape: Zelle 55 USD bound + two cards, a GYD amount that resolves
--      to both services stays doubtful -> no draft total, no card amount, no
--      'total' assignment; the render lists the doubt with both cards' last 4;
--   1b. the regression as replayed: one bound Zelle part + one card without an
--      amount + the same doubt; the assigner must never fill the card with the
--      deposit remainder (monto_origen never 'total');
--   2. a single amount with two candidate cards -> doubtful, nothing assigned,
--      never split (no two halves);
--   3. the simple owner case: verified deposit 15000 + one unbound amount + one
--      Zelle part and no doubts -> the part takes 15000 'total', surplus 0;
--   4. amount below minimo_gyd_cup (3000 < 5000) -> discarded, the part stays
--      without amount, nothing is assigned from it;
--   5. a correccion item naming a card's last four: the phone is held pending
--      (not doubtful) and mover_dato binds it to that card; fijar_monto binds
--      the amount there too. Neither is doubtful.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t448_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test448') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t448_event(p_conv uuid, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test448', 'text', p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t448_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t448_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T448-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t448_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t448_parte(p_draft uuid, p_pos int, p_serv text,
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

CREATE FUNCTION pg_temp.t448_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t448_ingest_monto(p_conv uuid, p_amount numeric, p_moneda text,
                                           p_orden int) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_ev bigint; v_wamid text := 'wamid.448.monto.' || p_orden::text;
BEGIN
  v_ev := pg_temp.t448_event(p_conv, 'mando ' || p_amount::text, v_wamid);
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'wamid', v_wamid, 'ts', now(), 'orden', p_orden,
                                         'origen', 'text', 'tipo', 'monto',
                                         'valor', p_amount::text, 'moneda', p_moneda)),
    'exec448-monto-' || p_orden::text);
END $f$;

CREATE FUNCTION pg_temp.t448_ingest_zelle(p_conv uuid, p_cuenta text, p_wamid text) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_ev bigint;
BEGIN
  v_ev := pg_temp.t448_event(p_conv, 'mi cuenta zelle es ' || p_cuenta || ' a nombre de Titular Prueba', p_wamid);
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 0,
                                         'origen', 'text', 'tipo', 'zelle_cuenta', 'valor', p_cuenta),
                       jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'zelle_nombre', 'valor', 'Titular Prueba')),
    'exec448-zelle-' || p_wamid);
END $f$;

-- ── §1: mixed shape, two cards, doubtful amount -> no total, no assignment ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid;
  v_res jsonb; v_total numeric; v_n int;
  v_asig jsonb; v_ver jsonb; v_duda text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418101');
  v_d := pg_temp.t448_draft(v_conv);
  -- Zelle 55 USD already bound (14300 GYD at the staging rate).
  v_pz := pg_temp.t448_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'zelle_cuenta', 'cliente448a@example.com');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'nombre', 'Titular Clientea');
  -- Two cards without an amount.
  v_p1 := pg_temp.t448_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t448_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  -- Verified deposit 29300 GYD.
  v_op := pg_temp.t448_op(v_conv, 29300);
  PERFORM pg_temp.t448_dep(v_op, 29300, '1');

  -- One GYD amount resolves to cuban_card and zelle: doubtful between the cards.
  v_res := pg_temp.t448_ingest_monto(v_conv, 15000, 'GYD', 0);

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1: a doubtful amount must not become the draft total, got %', v_total;
  END IF;

  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '1: the amount must stay as one doubtful datum, got %', v_n;
  END IF;

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte
   WHERE id IN (v_p1, v_p2) AND (monto_gyd IS NOT NULL OR monto_origen = 'total');
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: neither card may take an amount from a doubtful reading';
  END IF;

  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '1: the assigner must wait while a doubt is pending, got %', v_asig;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte
   WHERE borrador_id = v_d AND monto_origen = 'total';
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: no part may be filled from the deposit while the amount is doubtful';
  END IF;

  v_ver := public.cerebro_borrador_ver(v_conv, 'exec448-1');
  SELECT x INTO v_duda FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
   WHERE x LIKE 'monto 15000:%' LIMIT 1;
  IF v_duda IS NULL THEN
    RAISE EXCEPTION '1: the render must list the doubtful amount, got %', v_ver -> 'dudas';
  END IF;
  IF position('tarjeta ...0001' in v_duda) = 0 OR position('tarjeta ...0002' in v_duda) = 0 THEN
    RAISE EXCEPTION '1: the doubt must name both cards, got %', v_duda;
  END IF;

  -- A single amount never splits across cards.
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte
   WHERE borrador_id = v_d AND monto_gyd = 7500;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: a single amount must never be split across cards';
  END IF;
END $$;

-- ── §1b: one card, the figure equals the remainder -> confirmed as customer ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_res jsonb; v_total numeric;
  v_row public.cerebro_borrador_parte%ROWTYPE; v_asig jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418102');
  v_d := pg_temp.t448_draft(v_conv);
  v_pz := pg_temp.t448_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'zelle_cuenta', 'cliente448b@example.com');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'nombre', 'Titular Clienteb');
  v_p1 := pg_temp.t448_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_op := pg_temp.t448_op(v_conv, 29300);
  PERFORM pg_temp.t448_dep(v_op, 29300, '1b');

  v_res := pg_temp.t448_ingest_monto(v_conv, 15000, 'GYD', 0);

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1b: a doubtful amount must not become the draft total, got %', v_total;
  END IF;
  -- (472) The single figure names the only free card and equals the money left
  -- for that service (29300 - 14300), so the deposit settles it as the customer
  -- figure in GYD. It is never the assigner's 'total' amount: the figure was the
  -- customer's, the deposit only proved it.
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_row.monto_gyd IS DISTINCT FROM 15000 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '1b: the exact figure must be confirmed as customer 15000, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato d
                  WHERE d.borrador_id = v_d AND d.campo = 'monto' AND d.parte_id = v_p1
                    AND d.estado = 'confirmed' AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '1b: the doubtful datum must be confirmed onto the card';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte
              WHERE borrador_id = v_d AND monto_origen = 'total') THEN
    RAISE EXCEPTION '1b: no part may be filled as the deposit total';
  END IF;
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION '1b: nothing may remain to fill after the exact figure, got %', v_asig;
  END IF;
END $$;

-- ── §2: a single amount with two candidate cards -> doubtful, no split ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid;
  v_res jsonb; v_total numeric; v_n int; v_asig jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418103');
  v_d := pg_temp.t448_draft(v_conv);
  v_pz := pg_temp.t448_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'zelle_cuenta', 'cliente448c2@example.com');
  PERFORM pg_temp.t448_dato(v_d, v_pz, 'nombre', 'Titular Clientec');
  v_p1 := pg_temp.t448_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t448_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p2, 'tarjeta', '9200000000000002');

  v_res := pg_temp.t448_ingest_monto(v_conv, 15000, 'GYD', 0);

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '2: a doubtful amount must not become the draft total, got %', v_total;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte
              WHERE id IN (v_p1, v_p2) AND monto_gyd IS NOT NULL) THEN
    RAISE EXCEPTION '2: neither candidate card may take the amount';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte
   WHERE borrador_id = v_d AND monto_gyd = 7500;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '2: a single amount must never be split in halves';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte
   WHERE borrador_id = v_d AND estado = 'active';
  IF v_n <> 3 THEN
    RAISE EXCEPTION '2: the doubtful amount must not create parts, got % active parts', v_n;
  END IF;
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '2: the assigner must wait while a doubt is pending, got %', v_asig;
  END IF;
END $$;

-- ── §3: simple owner case: deposit 15000 + one amount + one Zelle part ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_op uuid;
  v_total numeric; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_suma jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418104');
  v_op := pg_temp.t448_op(v_conv, 15000);
  PERFORM pg_temp.t448_dep(v_op, 15000, '3');

  -- The unbound amount arrives first: it is the draft total (no part can take it).
  PERFORM pg_temp.t448_ingest_monto(v_conv, 15000, 'GYD', 0);
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_total IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION '3: the unbound amount must become the draft total, got %', v_total;
  END IF;

  -- Then the Zelle account: the part takes the whole pool, no doubt involved.
  PERFORM pg_temp.t448_ingest_zelle(v_conv, 'cliente448d@example.com', 'wamid.448.3');
  SELECT p.* INTO v_row
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'zelle';
  IF v_row.monto_gyd IS DISTINCT FROM 15000 OR v_row.monto_origen <> 'total' THEN
    RAISE EXCEPTION '3: the Zelle part must take 15000 total, got monto % origen %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;

  v_suma := public._cerebro_borrador_verificar_suma(v_row.borrador_id);
  IF (v_suma ->> 'sobrante_gyd')::numeric <> 0 OR coalesce((v_suma ->> 'excede')::boolean, false) THEN
    RAISE EXCEPTION '3: the assigned deposit leaves no surplus, got %', v_suma;
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec448-3');
  IF (v_ver -> 'total' ->> 'sobrante_gyd') IS NOT NULL THEN
    RAISE EXCEPTION '3: the render must not carry a surplus, got %', v_ver -> 'total';
  END IF;
END $$;

-- ── §4: below minimo_gyd_cup -> discarded, part without amount, no assign ────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid;
  v_min numeric; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_total numeric; v_asig jsonb;
BEGIN
  v_min := public._cerebro_minimo_servicio('cuban_card');
  IF v_min IS DISTINCT FROM 5000 THEN
    RAISE EXCEPTION '4: minimo_gyd_cup must be 5000, got %', v_min;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418105');
  v_d := pg_temp.t448_draft(v_conv);
  v_p1 := pg_temp.t448_parte(v_d, 1, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p1, 'tarjeta', '9200000000000001');

  v_res := pg_temp.t448_ingest_monto(v_conv, 3000, 'GYD', 0);

  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_row.monto_gyd IS NOT NULL OR v_row.monto_origen IS NOT NULL THEN
    RAISE EXCEPTION '4: a below-minimum amount must not reach the part, got monto % origen %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '4: a below-minimum amount must not become the draft total, got %', v_total;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) r
                  WHERE r ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION '4: the amount must be rejected below_service_minimum, got %', v_res -> 'rechazados';
  END IF;
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '4: nothing may be assigned from a discarded amount, got %', v_asig;
  END IF;
END $$;

-- ── §5: a correccion naming a card binds the phone and the amount there ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid;
  v_ev bigint; v_res jsonb; v_edit jsonb;
  v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t448_conv(v_user, v_acc, '59904418106');
  v_d := pg_temp.t448_draft(v_conv);
  v_p1 := pg_temp.t448_parte(v_d, 1, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t448_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t448_dato(v_d, v_p2, 'tarjeta', '9200000000000002');

  -- The customer names the card by its last four in the same message.
  v_ev := pg_temp.t448_event(v_conv, 'la tarjeta 0002 lleva el 59904418', 'wamid.448.5a');
  v_res := public.cerebro_borrador_ingerir(v_conv,
    jsonb_build_array(
      jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.448.5a', 'ts', now(), 'orden', 0,
                         'origen', 'text', 'tipo', 'celular', 'valor', '59904418'),
      jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.448.5a', 'ts', now(), 'orden', 1,
                         'origen', 'text', 'tipo', 'correccion', 'valor', '59904418',
                         'ref_ultimos4', '0002')),
    'exec448-5-ingest');

  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'celular' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '5: a correction hint must not make the phone doubtful';
  END IF;

  -- The agent applies the hint: the phone binds to the named card, confirmed.
  v_edit := jsonb_build_array(jsonb_build_object(
    'op', 'mover_dato', 'campo', 'celular', 'valor', '59904418',
    'a', jsonb_build_object('ultimos4', '0002')));
  v_res := public.cerebro_borrador_editar(v_conv, v_edit, 'exec448-5-phone');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato d
                  WHERE d.parte_id = v_p2 AND d.campo = 'celular' AND d.valor = '59904418'
                    AND d.estado = 'confirmed' AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '5: the correction must bind the phone to card 0002, got %', v_res -> 'rechazados';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'celular' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '5: the corrected phone must not stay doubtful';
  END IF;

  -- An amount correction named by the same last four binds without doubt.
  PERFORM pg_temp.t448_event(v_conv, 'son 5000 a la tarjeta 0002', 'wamid.448.5b');
  v_edit := jsonb_build_array(jsonb_build_object(
    'op', 'fijar_monto', 'ref', jsonb_build_object('ultimos4', '0002'),
    'monto', '5000', 'moneda', 'GYD'));
  v_res := public.cerebro_borrador_editar(v_conv, v_edit, 'exec448-5-amount');
  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_row.monto_gyd IS DISTINCT FROM 5000 OR v_row.monto_origen <> 'customer' THEN
    RAISE EXCEPTION '5: the corrected amount must bind to card 0002, got monto % origen %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '5: the corrected amount must not stay doubtful';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
