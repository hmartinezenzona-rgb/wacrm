\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 449: an explicit amount on a part resolves the doubtful
-- monto that names that part.
--
-- Defect: 448 makes _cerebro_borrador_asignar_total wait while any doubt is
-- active ({asignado:false, motivo:'dudas_pendientes'}). When the agent resolves
-- a doubtful monto (fijar_monto on a part whose amount was doubtful between two
-- cards) there was no resolution path: the doubt stayed vigente, the render kept
-- asking and the deposit assignment stayed blocked forever.
--
-- Rule under test:
--   * a successful edit that sets a part's amount explicitly (fijar_monto, and
--     agregar_parte with an amount) retires every current doubtful monto whose
--     candidatos name THAT part: estado 'confirmed' (the model's resolved
--     state), pareo 'edit' (resolved by an edit), reemplazado_en set; the row,
--     its valor, its candidatos and its duda_motivo stay as the audit trail;
--   * a doubt that does not name the edited part stays active (estado
--     'doubtful', reemplazado_en NULL) and keeps blocking the assigner;
--   * once resolved, the assigner proceeds normally and never overwrites the
--     explicit 'customer' amount; the render stops listing the resolved amount.
--
-- Cases:
--   1. one GYD amount doubtful between two cards + verified deposit -> the
--      assigner returns dudas_pendientes and writes nothing; the render lists
--      the doubt naming both cards;
--   2. fijar_monto on card 1 -> its monto doubt is retired in place with the
--      audit fields; no current doubtful monto; the assigner proceeds and card 2
--      takes the deposit remainder as 'total'; the render stops listing it;
--   3. two doubts: one names card 1 and card 2, one names only card 3 ->
--      fijar_monto on card 1 retires only the first; the card-3 doubt stays
--      active and the assigner is still blocked (448 rule untouched);
--   4. a resolved doubt does not resurrect on a later ingest of an unrelated
--      datum (a card phone);
--   5. the amount set by fijar_monto is never overwritten by the assigner
--      ('customer' wins over 'total'), even on a second assigner call.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t449_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test449') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t449_event(p_conv uuid, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test449', 'text', p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t449_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t449_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T449-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t449_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t449_parte(p_draft uuid, p_pos int, p_serv text,
                                    p_monto numeric DEFAULT NULL,
                                    p_origen text DEFAULT NULL) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_origen,
          CASE WHEN p_monto IS NOT NULL THEN p_monto END,
          CASE WHEN p_monto IS NOT NULL THEN 'GYD' END,
          CASE WHEN p_monto IS NOT NULL THEN 1 END)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t449_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- A current doubtful amount that names exactly the given parts.
CREATE FUNCTION pg_temp.t449_duda(p_draft uuid, p_valor text, p_partes uuid[]) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen,
                                     candidatos, duda_motivo)
  VALUES (p_draft, NULL, 'monto', p_valor, 'doubtful', 'agent',
          (SELECT jsonb_agg(jsonb_build_object('parte_id', x)) FROM unnest(p_partes) x),
          'amount_readings')
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t449_ingest_monto(p_conv uuid, p_amount text, p_moneda text,
                                           p_wamid text) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_ev bigint;
BEGIN
  v_ev := pg_temp.t449_event(p_conv, 'mando ' || p_amount, p_wamid);
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 0,
                                         'origen', 'text', 'tipo', 'monto',
                                         'valor', p_amount, 'moneda', p_moneda)),
    'exec449-monto-' || p_wamid);
END $f$;

CREATE FUNCTION pg_temp.t449_ingest_celular(p_conv uuid, p_phone text, p_wamid text) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_ev bigint;
BEGIN
  v_ev := pg_temp.t449_event(p_conv, 'mi telefono es ' || p_phone, p_wamid);
  RETURN public.cerebro_borrador_ingerir(p_conv,
    jsonb_build_array(jsonb_build_object('evento_id', v_ev, 'wamid', p_wamid, 'ts', now(), 'orden', 0,
                                         'origen', 'text', 'tipo', 'celular', 'valor', p_phone)),
    'exec449-cel-' || p_wamid);
END $f$;

-- ── §1: amount doubtful between two cards -> assigner waits, render lists it ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid;
  v_res jsonb; v_total numeric; v_n int; v_asig jsonb; v_ver jsonb; v_duda text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t449_conv(v_user, v_acc, '59904419101');
  v_d := pg_temp.t449_draft(v_conv);
  -- Zelle 55 USD already bound (14300 GYD fixture).
  v_pz := pg_temp.t449_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t449_dato(v_d, v_pz, 'zelle_cuenta', 'cliente449a@example.com');
  v_p1 := pg_temp.t449_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t449_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'celular', '59904499002');
  v_op := pg_temp.t449_op(v_conv, 29300);
  PERFORM pg_temp.t449_dep(v_op, 29300, '1');

  -- One GYD amount resolves to zelle and cuban_card: doubtful between the cards.
  v_res := pg_temp.t449_ingest_monto(v_conv, '15000', 'GYD', 'wamid.449.1');

  SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
  IF v_total IS NOT NULL THEN
    RAISE EXCEPTION '1: a doubtful amount must not become the draft total, got %', v_total;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '1: the amount must stay as one current doubtful datum, got %', v_n;
  END IF;
  SELECT count(*) INTO v_n
    FROM cerebro_borrador_dato d,
         jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
   WHERE d.borrador_id = v_d AND d.campo = 'monto'
     AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
     AND c ->> 'parte_id' IN (v_p1::text, v_p2::text);
  IF v_n <> 2 THEN
    RAISE EXCEPTION '1: the doubt must name both cards, named %', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte
              WHERE id IN (v_p1, v_p2) AND monto_gyd IS NOT NULL) THEN
    RAISE EXCEPTION '1: neither card may take an amount from a doubtful reading';
  END IF;

  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '1: the assigner must wait while a doubt is pending, got %', v_asig;
  END IF;

  v_ver := public.cerebro_borrador_ver(v_conv, 'exec449-1');
  SELECT x INTO v_duda FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
   WHERE x LIKE 'monto 15000:%' LIMIT 1;
  IF v_duda IS NULL THEN
    RAISE EXCEPTION '1: the render must list the doubtful amount, got %', v_ver -> 'dudas';
  END IF;
  IF position('tarjeta ...0001' in v_duda) = 0 OR position('tarjeta ...0002' in v_duda) = 0 THEN
    RAISE EXCEPTION '1: the doubt must name both cards, got %', v_duda;
  END IF;
END $$;

-- ── §2: fijar_monto on card 1 retires its monto doubt and unblocks the assigner
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid; v_dd bigint; v_duda jsonb;
  v_estado text; v_pareo text; v_reemplazado timestamptz; v_cands jsonb;
  v_res jsonb; v_row1 public.cerebro_borrador_parte%ROWTYPE;
  v_row2 public.cerebro_borrador_parte%ROWTYPE; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t449_conv(v_user, v_acc, '59904419102');
  v_d := pg_temp.t449_draft(v_conv);
  v_pz := pg_temp.t449_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t449_dato(v_d, v_pz, 'zelle_cuenta', 'cliente449b@example.com');
  v_p1 := pg_temp.t449_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t449_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'celular', '59904499002');
  v_op := pg_temp.t449_op(v_conv, 29300);
  PERFORM pg_temp.t449_dep(v_op, 29300, '2');

  PERFORM pg_temp.t449_ingest_monto(v_conv, '15000', 'GYD', 'wamid.449.2a');
  SELECT id, candidatos INTO v_dd, v_cands FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL;

  -- The customer names 5000; the agent fixes it on card 1.
  PERFORM pg_temp.t449_event(v_conv, 'son 5000 a la tarjeta 0001', 'wamid.449.2b');
  v_res := public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(jsonb_build_object(
      'op', 'fijar_monto', 'ref', jsonb_build_object('ultimos4', '0001'),
      'monto', '5000', 'moneda', 'GYD')),
    'exec449-2');

  -- The doubt row is retired in place: the model's resolved state plus audit.
  SELECT estado, pareo, reemplazado_en, candidatos
    INTO v_estado, v_pareo, v_reemplazado, v_cands
    FROM cerebro_borrador_dato WHERE id = v_dd;
  IF v_estado <> 'confirmed' THEN
    RAISE EXCEPTION '2: the resolved doubt must be confirmed, got %', v_estado;
  END IF;
  IF v_pareo IS DISTINCT FROM 'edit' THEN
    RAISE EXCEPTION '2: the resolved doubt must record it was settled by an edit, got %', v_pareo;
  END IF;
  IF v_reemplazado IS NULL THEN
    RAISE EXCEPTION '2: the resolved doubt must leave the current set (reemplazado_en)';
  END IF;
  IF jsonb_array_length(coalesce(v_cands, '[]'::jsonb)) <> 2 THEN
    RAISE EXCEPTION '2: the audit trail must keep the named parts, got %', v_cands;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'monto'
                AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '2: no current doubtful monto may remain after the explicit amount';
  END IF;

  -- Explicit 'customer' amount survives; the assigner proceeds for card 2.
  SELECT * INTO v_row1 FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_row1.monto_gyd IS DISTINCT FROM 5000 OR v_row1.monto_origen <> 'customer' THEN
    RAISE EXCEPTION '2: card 1 must keep the explicit customer amount, got monto % origen %',
      v_row1.monto_gyd, v_row1.monto_origen;
  END IF;
  SELECT * INTO v_row2 FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_row2.monto_gyd IS DISTINCT FROM 10000 OR v_row2.monto_origen <> 'total' THEN
    RAISE EXCEPTION '2: the assigner must fill card 2 with the deposit remainder, got monto % origen %',
      v_row2.monto_gyd, v_row2.monto_origen;
  END IF;

  -- The render no longer lists the resolved amount.
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec449-2-ver');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
              WHERE x LIKE 'monto 15000:%') THEN
    RAISE EXCEPTION '2: the render must stop listing the resolved amount, got %', v_ver -> 'dudas';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'aplicados', '[]'::jsonb)) a
                  WHERE a ->> 'op' = 'fijar_monto') THEN
    RAISE EXCEPTION '2: the amount edit must be applied, got %', v_res -> 'rechazados';
  END IF;
END $$;

-- ── §3: only the doubt naming the edited part is retired ─────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_dd_a bigint; v_dd_b bigint;
  v_estado text; v_reemplazado timestamptz; v_res jsonb; v_asig jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t449_conv(v_user, v_acc, '59904419103');
  v_d := pg_temp.t449_draft(v_conv);
  v_p1 := pg_temp.t449_parte(v_d, 1, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t449_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  v_p3 := pg_temp.t449_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p3, 'tarjeta', '9200000000000003');

  -- One doubt names cards 1 and 2; a second, independent doubt names card 3.
  v_dd_a := pg_temp.t449_duda(v_d, '15000', ARRAY[v_p1, v_p2]);
  v_dd_b := pg_temp.t449_duda(v_d, '9000', ARRAY[v_p3]);

  PERFORM pg_temp.t449_event(v_conv, 'son 5000 a la tarjeta 0001', 'wamid.449.3a');
  v_res := public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(jsonb_build_object(
      'op', 'fijar_monto', 'ref', jsonb_build_object('ultimos4', '0001'),
      'monto', '5000', 'moneda', 'GYD')),
    'exec449-3');

  SELECT estado, reemplazado_en INTO v_estado, v_reemplazado
    FROM cerebro_borrador_dato WHERE id = v_dd_a;
  IF v_estado <> 'confirmed' OR v_reemplazado IS NULL THEN
    RAISE EXCEPTION '3: the doubt naming card 1 must be retired, got estado % reemplazado %',
      v_estado, v_reemplazado;
  END IF;
  SELECT estado, reemplazado_en INTO v_estado, v_reemplazado
    FROM cerebro_borrador_dato WHERE id = v_dd_b;
  IF v_estado <> 'doubtful' OR v_reemplazado IS NOT NULL THEN
    RAISE EXCEPTION '3: the doubt naming card 3 must stay active, got estado % reemplazado %',
      v_estado, v_reemplazado;
  END IF;

  -- 448 rule untouched: the remaining doubt still blocks the assigner.
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '3: an unresolved doubt must still block the assigner, got %', v_asig;
  END IF;

  -- The render lists the remaining doubt and not the resolved one.
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec449-3-ver');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
                  WHERE x LIKE 'monto 9000:%') THEN
    RAISE EXCEPTION '3: the render must keep listing the remaining doubt, got %', v_ver -> 'dudas';
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
              WHERE x LIKE 'monto 15000:%') THEN
    RAISE EXCEPTION '3: the render must stop listing the resolved doubt, got %', v_ver -> 'dudas';
  END IF;
END $$;

-- ── §4: a resolved doubt does not resurrect on a later unrelated ingest ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid; v_dd bigint;
  v_estado text; v_reemplazado timestamptz; v_res jsonb; v_ver jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t449_conv(v_user, v_acc, '59904419104');
  v_d := pg_temp.t449_draft(v_conv);
  v_pz := pg_temp.t449_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t449_dato(v_d, v_pz, 'zelle_cuenta', 'cliente449d@example.com');
  v_p1 := pg_temp.t449_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t449_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  v_op := pg_temp.t449_op(v_conv, 29300);
  PERFORM pg_temp.t449_dep(v_op, 29300, '4');

  PERFORM pg_temp.t449_ingest_monto(v_conv, '15000', 'GYD', 'wamid.449.4a');
  SELECT id INTO v_dd FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL;

  PERFORM pg_temp.t449_event(v_conv, 'son 5000 a la tarjeta 0001', 'wamid.449.4b');
  PERFORM public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(jsonb_build_object(
      'op', 'fijar_monto', 'ref', jsonb_build_object('ultimos4', '0001'),
      'monto', '5000', 'moneda', 'GYD')),
    'exec449-4');

  -- An unrelated datum arrives afterwards: a phone for the oldest card.
  v_res := pg_temp.t449_ingest_celular(v_conv, '59904418', 'wamid.449.4c');

  SELECT estado, reemplazado_en INTO v_estado, v_reemplazado
    FROM cerebro_borrador_dato WHERE id = v_dd;
  IF v_estado <> 'confirmed' OR v_reemplazado IS NULL THEN
    RAISE EXCEPTION '4: the resolved doubt must not resurrect, got estado % reemplazado %',
      v_estado, v_reemplazado;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'monto'
                AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '4: the unrelated ingest must not revive the amount doubt';
  END IF;
  v_ver := public.cerebro_borrador_ver(v_conv, 'exec449-4-ver');
  IF EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'dudas', '[]'::jsonb)) x
              WHERE x LIKE 'monto 15000:%') THEN
    RAISE EXCEPTION '4: the render must not list the retired amount, got %', v_ver -> 'dudas';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'aplicados', '[]'::jsonb)) a
                  WHERE a ->> 'op' = 'celular') THEN
    RAISE EXCEPTION '4: the unrelated phone must be ingested, got %', v_res -> 'rechazados';
  END IF;
END $$;

-- ── §5: the explicit 'customer' amount is never overwritten by the assigner ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid;
  v_pz uuid; v_p1 uuid; v_p2 uuid; v_asig jsonb;
  v_row1 public.cerebro_borrador_parte%ROWTYPE;
  v_row2 public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t449_conv(v_user, v_acc, '59904419105');
  v_d := pg_temp.t449_draft(v_conv);
  v_pz := pg_temp.t449_parte(v_d, 1, 'zelle', 14300, 'customer');
  PERFORM pg_temp.t449_dato(v_d, v_pz, 'zelle_cuenta', 'cliente449e@example.com');
  v_p1 := pg_temp.t449_parte(v_d, 2, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t449_dato(v_d, v_p1, 'celular', '59904499001');
  v_p2 := pg_temp.t449_parte(v_d, 3, 'cuban_card', NULL);
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  PERFORM pg_temp.t449_dato(v_d, v_p2, 'celular', '59904499002');
  v_op := pg_temp.t449_op(v_conv, 29300);
  PERFORM pg_temp.t449_dep(v_op, 29300, '5');

  PERFORM pg_temp.t449_ingest_monto(v_conv, '15000', 'GYD', 'wamid.449.5a');
  PERFORM pg_temp.t449_event(v_conv, 'son 5000 a la tarjeta 0001', 'wamid.449.5b');
  PERFORM public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(jsonb_build_object(
      'op', 'fijar_monto', 'ref', jsonb_build_object('ultimos4', '0001'),
      'monto', '5000', 'moneda', 'GYD')),
    'exec449-5');

  -- A second assigner call must not touch the explicit customer amount.
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  SELECT * INTO v_row1 FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_row1.monto_gyd IS DISTINCT FROM 5000 OR v_row1.monto_origen <> 'customer' THEN
    RAISE EXCEPTION '5: the assigner overwrote the explicit customer amount, got monto % origen %',
      v_row1.monto_gyd, v_row1.monto_origen;
  END IF;
  SELECT * INTO v_row2 FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_row2.monto_origen <> 'total' OR v_row2.monto_gyd IS DISTINCT FROM 10000 THEN
    RAISE EXCEPTION '5: card 2 must hold the deposit remainder as total, got monto % origen %',
      v_row2.monto_gyd, v_row2.monto_origen;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
