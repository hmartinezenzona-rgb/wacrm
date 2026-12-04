\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 450: amounts bind to the right part, never split, and never
-- create a phantom part (gate-fix block 1, design Revision 8).
--
-- Rules under test:
--  1. an amount next to a card, a Zelle account or a phone binds to THAT part
--     when the message makes the owner unambiguous; it does not stay doubtful
--     merely because other parts also lack an amount;
--  2. a single amount is never split; separate amounts bind to their own parts;
--  3. an amount with no candidate never creates a phantom part: it goes to the
--     draft total when unambiguous;
--  4. a doubtful amount keeps blocking the deposit assignment (448 unchanged);
--  5. amounts and accounts arriving together bind in the customer's order and
--     the monto datum records `pareo` for the audit trail.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t450_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test450') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t450_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test450', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t450_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t450_parte(p_draft uuid, p_pos int, p_serv text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_draft, p_pos, p_serv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t450_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t450_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t450_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

-- ── §1: two Zelle accounts, each amount in its own message -> 100 and 50 ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_evA bigint; v_evB bigint;
  v_pA uuid; v_pB uuid; v_monto numeric; v_orig numeric; v_mon text; v_origen text;
  v_dato_val text; v_dato_pareo text; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500001');
  v_evA := pg_temp.t450_event(v_conv, 'cuenta cliente450a@example.com mando 100', 'wamid.450.1a');
  PERFORM pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_evA, 'wamid.450.1a', 0, 'zelle_cuenta', 'cliente450a@example.com'),
    pg_temp.t450_item(v_evA, 'wamid.450.1a', 1, 'monto', '100')), 'exec450-1a');
  v_evB := pg_temp.t450_event(v_conv, 'cuenta cliente450b@example.com mando 50', 'wamid.450.1b');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_evB, 'wamid.450.1b', 0, 'zelle_cuenta', 'cliente450b@example.com'),
    pg_temp.t450_item(v_evB, 'wamid.450.1b', 1, 'monto', '50')), 'exec450-1b');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 2 THEN
    RAISE EXCEPTION '1: want two Zelle parts, got %', v_n;
  END IF;

  SELECT p.id, p.monto_gyd, p.monto_original, p.moneda_original, p.monto_origen
    INTO v_pA, v_monto, v_orig, v_mon, v_origen
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente450a@example.com' AND d.reemplazado_en IS NULL;
  IF v_pA IS NULL OR v_orig IS DISTINCT FROM 100 OR v_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '1: account A must carry 100 customer, got part % orig % origen %', v_pA, v_orig, v_origen;
  END IF;
  SELECT d.valor, d.pareo INTO v_dato_val, v_dato_pareo
    FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_pA AND d.campo = 'monto' AND d.reemplazado_en IS NULL;
  IF v_dato_pareo IS DISTINCT FROM 'same_message' THEN
    RAISE EXCEPTION '1: the bound amount must record pareo same_message, got %', v_dato_pareo;
  END IF;

  SELECT p.id, p.monto_original INTO v_pB, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente450b@example.com' AND d.reemplazado_en IS NULL;
  IF v_pB IS NULL OR v_orig IS DISTINCT FROM 50 THEN
    RAISE EXCEPTION '1: account B must carry 50, got part % orig %', v_pB, v_orig;
  END IF;

  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = (SELECT borrador_id FROM cerebro_borrador_parte WHERE id = v_pA)
                AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '1: a bound amount must not stay doubtful';
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte
              WHERE id IN (v_pA, v_pB) AND monto_gyd = 150) THEN
    RAISE EXCEPTION '1: a single amount must never become the split total';
  END IF;
END $$;

-- ── §2: two accounts and their amounts in ONE message -> bind in order ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_pA uuid; v_pB uuid; v_orig numeric; v_pareo text; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500002');
  v_ev := pg_temp.t450_event(v_conv,
            'cuenta cliente450c@example.com 100 y cuenta cliente450d@example.com 50', 'wamid.450.2');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_ev, 'wamid.450.2', 0, 'zelle_cuenta', 'cliente450c@example.com'),
    pg_temp.t450_item(v_ev, 'wamid.450.2', 1, 'monto', '100'),
    pg_temp.t450_item(v_ev, 'wamid.450.2', 2, 'zelle_cuenta', 'cliente450d@example.com'),
    pg_temp.t450_item(v_ev, 'wamid.450.2', 3, 'monto', '50')), 'exec450-2');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 2 THEN
    RAISE EXCEPTION '2: want two Zelle parts, got %', v_n;
  END IF;

  SELECT p.id, p.monto_original INTO v_pA, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente450c@example.com' AND d.reemplazado_en IS NULL;
  IF v_pA IS NULL OR v_orig IS DISTINCT FROM 100 THEN
    RAISE EXCEPTION '2: the first account must take the first amount (100), got %', v_orig;
  END IF;
  SELECT d.pareo INTO v_pareo FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_pA AND d.campo = 'monto' AND d.reemplazado_en IS NULL;
  IF v_pareo IS DISTINCT FROM 'same_message' THEN
    RAISE EXCEPTION '2: the first amount must record pareo same_message, got %', v_pareo;
  END IF;

  SELECT p.id, p.monto_original INTO v_pB, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente450d@example.com' AND d.reemplazado_en IS NULL;
  IF v_pB IS NULL OR v_orig IS DISTINCT FROM 50 THEN
    RAISE EXCEPTION '2: the second account must take the second amount (50), got %', v_orig;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = (SELECT borrador_id FROM cerebro_borrador_parte WHERE id = v_pB)
                AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '2: an amount bound in order must not stay doubtful';
  END IF;
END $$;

-- ── §3: amount with no adjacent datum and two amount-less parts -> doubtful ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_ev bigint;
  v_res jsonb; v_n int; v_asig jsonb; v_cands int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500003');
  v_d := pg_temp.t450_draft(v_conv);
  v_p1 := pg_temp.t450_parte(v_d, 1, 'zelle');
  PERFORM pg_temp.t450_dato(v_d, v_p1, 'zelle_cuenta', 'cliente450e@example.com');
  v_p2 := pg_temp.t450_parte(v_d, 2, 'zelle');
  PERFORM pg_temp.t450_dato(v_d, v_p2, 'zelle_cuenta', 'cliente450f@example.com');
  v_ev := pg_temp.t450_event(v_conv, 'mando 200', 'wamid.450.3');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_ev, 'wamid.450.3', 0, 'monto', '200')), 'exec450-3');

  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte WHERE id IN (v_p1, v_p2) AND monto_gyd IS NOT NULL) THEN
    RAISE EXCEPTION '3: a single amount must not pick or split one of two parts';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '3: the amount must stay as one current doubtful datum, got %', v_n;
  END IF;
  SELECT count(*) INTO v_cands
    FROM cerebro_borrador_dato d, jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
   WHERE d.borrador_id = v_d AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
     AND c ->> 'parte_id' IN (v_p1::text, v_p2::text);
  IF v_cands <> 2 THEN
    RAISE EXCEPTION '3: the doubt must name both parts, named %', v_cands;
  END IF;
  v_asig := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_asig ->> 'asignado')::boolean, false) OR (v_asig ->> 'motivo') <> 'dudas_pendientes' THEN
    RAISE EXCEPTION '3: a doubtful amount must keep blocking the assigner, got %', v_asig;
  END IF;
END $$;

-- ── §4: the same case with ONE part -> the amount binds, no phantom part ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_ev bigint;
  v_res jsonb; v_n int; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_val text; v_pareo text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500004');
  v_d := pg_temp.t450_draft(v_conv);
  v_p := pg_temp.t450_parte(v_d, 1, 'zelle');
  PERFORM pg_temp.t450_dato(v_d, v_p, 'zelle_cuenta', 'cliente450g@example.com');
  v_ev := pg_temp.t450_event(v_conv, 'mando 200', 'wamid.450.4');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_ev, 'wamid.450.4', 0, 'monto', '200')), 'exec450-4');

  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_original IS DISTINCT FROM 200 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '4: the single part must take the amount, got orig % origen %',
      v_row.monto_original, v_row.monto_origen;
  END IF;
  IF v_row.moneda_original IS DISTINCT FROM 'USD' THEN
    RAISE EXCEPTION '4: the Zelle reading must keep USD, got %', v_row.moneda_original;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 1 THEN
    RAISE EXCEPTION '4: the amount must not create a phantom part, got % active parts', v_n;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato
              WHERE borrador_id = v_d AND campo = 'monto' AND estado = 'doubtful' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '4: a bound amount must not stay doubtful';
  END IF;
  SELECT d.valor, d.pareo INTO v_val, v_pareo FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'monto' AND d.reemplazado_en IS NULL;
  IF v_val IS DISTINCT FROM '200' OR v_pareo IS DISTINCT FROM 'later_single' THEN
    RAISE EXCEPTION '4: the audit datum must keep 200 and pareo later_single, got % / %', v_val, v_pareo;
  END IF;
END $$;

-- ── §5: one amount next to a card with three cards present -> that card ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_p3 uuid;
  v_p4 uuid; v_ev bigint; v_res jsonb; v_n int; v_orig numeric;
  v_pareo text; v_monto numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500005');
  v_d := pg_temp.t450_draft(v_conv);
  v_p1 := pg_temp.t450_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t450_dato(v_d, v_p1, 'tarjeta', '9200000000004501');
  PERFORM pg_temp.t450_dato(v_d, v_p1, 'celular', '59904501');
  v_p2 := pg_temp.t450_parte(v_d, 2, 'cuban_card');
  PERFORM pg_temp.t450_dato(v_d, v_p2, 'tarjeta', '9200000000004502');
  PERFORM pg_temp.t450_dato(v_d, v_p2, 'celular', '59904502');
  v_p3 := pg_temp.t450_parte(v_d, 3, 'cuban_card');
  PERFORM pg_temp.t450_dato(v_d, v_p3, 'tarjeta', '9200000000004503');
  PERFORM pg_temp.t450_dato(v_d, v_p3, 'celular', '59904503');

  v_ev := pg_temp.t450_event(v_conv, 'la tarjeta 9200000000004504 lleva 5000', 'wamid.450.5');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_ev, 'wamid.450.5', 0, 'tarjeta', '9200000000004504'),
    pg_temp.t450_item(v_ev, 'wamid.450.5', 1, 'monto', '5000')), 'exec450-5');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 4 THEN
    RAISE EXCEPTION '5: want the three cards plus the new one, got % active parts', v_n;
  END IF;

  SELECT p.id INTO v_p4
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'tarjeta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = '9200000000004504' AND d.reemplazado_en IS NULL;
  IF v_p4 IS NULL THEN
    RAISE EXCEPTION '5: the new card part must exist';
  END IF;
  SELECT monto_gyd, monto_original, monto_origen INTO v_monto, v_orig, v_origen
    FROM cerebro_borrador_parte WHERE id = v_p4;
  IF v_orig IS NOT DISTINCT FROM 5000 AND v_origen = 'customer' THEN
    SELECT d.pareo INTO v_pareo FROM cerebro_borrador_dato d
     WHERE d.parte_id = v_p4 AND d.campo = 'monto' AND d.reemplazado_en IS NULL;
    IF v_pareo IS DISTINCT FROM 'same_message' THEN
      RAISE EXCEPTION '5: the card binding must record pareo same_message, got %', v_pareo;
    END IF;
  ELSIF EXISTS (SELECT 1 FROM cerebro_borrador_dato d, jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                 WHERE d.borrador_id = v_d AND d.campo = 'monto'
                   AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
                   AND c ->> 'parte_id' = v_p4::text) THEN
    -- (451) a bare card number without a valid CUP reading stays doubtful
    NULL;
  ELSE
    RAISE EXCEPTION '5: the amount must bind to the new card or stay doubtful, got orig % / %', v_orig, v_origen;
  END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte WHERE id IN (v_p1, v_p2, v_p3) AND monto_gyd IS NOT NULL) THEN
    RAISE EXCEPTION '5: the other three cards must keep no amount';
  END IF;
END $$;

-- ── §6: the adjacent part is below its minimum -> not bound anywhere ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_ev bigint;
  v_res jsonb; v_n int; v_ver jsonb; v_linea text; v_min numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t450_conv(v_user, v_acc, '59904500006');
  v_d := pg_temp.t450_draft(v_conv);
  v_p1 := pg_temp.t450_parte(v_d, 1, 'cuban_card');
  PERFORM pg_temp.t450_dato(v_d, v_p1, 'tarjeta', '9200000000004506');
  PERFORM pg_temp.t450_dato(v_d, v_p1, 'celular', '59904506');
  v_min := public._cerebro_minimo_servicio('zelle', 1);  -- 13000 at the staging rate

  v_ev := pg_temp.t450_event(v_conv, 'cuenta cliente450h@example.com mando 6000', 'wamid.450.6');
  v_res := pg_temp.t450_ingest(v_conv, jsonb_build_array(
    pg_temp.t450_item(v_ev, 'wamid.450.6', 0, 'zelle_cuenta', 'cliente450h@example.com'),
    pg_temp.t450_item(v_ev, 'wamid.450.6', 1, 'monto', '6000', 'GYD')), 'exec450-6');

  SELECT p.id INTO v_p2
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente450h@example.com' AND d.reemplazado_en IS NULL;
  IF v_p2 IS NULL THEN
    RAISE EXCEPTION '6: the Zelle part must exist';
  END IF;

  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte WHERE id IN (v_p1, v_p2) AND monto_gyd IS NOT NULL) THEN
    RAISE EXCEPTION '6: an amount below the adjacent service minimum must not bind to any part';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 2 THEN
    RAISE EXCEPTION '6: the amount must not create a phantom part, got % active parts', v_n;
  END IF;

  v_ver := public.cerebro_borrador_ver(v_conv, 'exec450-6');
  v_linea := 'parte 2: monto pendiente, minimo ' || trim_scale(v_min) || ' GYD';
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(coalesce(v_ver -> 'faltantes', '[]'::jsonb)) f
                  WHERE f = v_linea) THEN
    RAISE EXCEPTION '6: the render must name the Zelle minimum (%), got %', v_linea, v_ver -> 'faltantes';
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
