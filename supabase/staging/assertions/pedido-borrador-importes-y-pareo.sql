\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 456: an amount claims a free datum before amount_already_set,
-- and a repeated card datum reuses its part.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t456_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test456') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t456_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test456', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t456_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t456_parte(p_draft uuid, p_pos int, p_serv text,
                                   p_monto numeric DEFAULT NULL, p_origen text DEFAULT NULL) RETURNS uuid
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

CREATE FUNCTION pg_temp.t456_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t456_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

-- ── §1: two amounts and two free datums in one burst -> 200/50 in order ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_pA uuid; v_pB uuid; v_orig numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t456_conv(v_user, v_acc, '59904560001');
  v_ev := pg_temp.t456_event(v_conv,
            'cuenta cliente456a@example.com 200 y cuenta cliente456b@example.com 50', 'wamid.456.1');
  v_res := pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.1', 0, 'zelle_cuenta', 'cliente456a@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.1', 1, 'monto', '200'),
    pg_temp.t456_item(v_ev, 'wamid.456.1', 2, 'zelle_cuenta', 'cliente456b@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.1', 3, 'monto', '50')), 'exec456-1');

  SELECT p.id, p.monto_original INTO v_pA, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente456a@example.com' AND d.reemplazado_en IS NULL;
  IF v_pA IS NULL OR v_orig IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION '1: the first account must take the first amount, got %', v_orig;
  END IF;
  SELECT p.id, p.monto_original INTO v_pB, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente456b@example.com' AND d.reemplazado_en IS NULL;
  IF v_pB IS NULL OR v_orig IS DISTINCT FROM 50 THEN
    RAISE EXCEPTION '1: the second account must take the second amount, got %', v_orig;
  END IF;
END $$;

-- ── §2: one datum already claimed -> the amount claims the free one ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_ev bigint; v_res jsonb;
  v_pA uuid; v_pB uuid; v_orig numeric; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t456_conv(v_user, v_acc, '59904560002');
  v_d := pg_temp.t456_draft(v_conv);
  v_pA := pg_temp.t456_parte(v_d, 1, 'zelle', 100, 'customer');
  v_pB := pg_temp.t456_parte(v_d, 2, 'zelle', NULL, NULL);
  v_ev := pg_temp.t456_event(v_conv, 'cliente456c@example.com cliente456d@example.com 200 50', 'wamid.456.2');
  v_res := pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.2', 0, 'zelle_cuenta', 'cliente456c@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.2', 1, 'zelle_cuenta', 'cliente456d@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.2', 2, 'monto', '200'),
    pg_temp.t456_item(v_ev, 'wamid.456.2', 3, 'monto', '50')), 'exec456-2');

  SELECT monto_original INTO v_orig FROM cerebro_borrador_parte WHERE id = v_pA;
  IF v_orig IS DISTINCT FROM 100 THEN
    RAISE EXCEPTION '2: the already-claimed part must keep 100, got %', v_orig;
  END IF;
  SELECT monto_original INTO v_orig FROM cerebro_borrador_parte WHERE id = v_pB;
  IF v_orig IS DISTINCT FROM 200 THEN
    RAISE EXCEPTION '2: the amount written next to the free datum must reach it (200), got %', v_orig;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) r
                  WHERE r ->> 'reason' = 'amount_already_set') THEN
    RAISE EXCEPTION '2: the second amount must be rejected amount_already_set, got %', v_res -> 'rechazados';
  END IF;
END $$;

-- ── §3: no free datum remains -> amount_already_set ─────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_ev bigint; v_res jsonb;
  v_pA uuid; v_pB uuid; v_res2 jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t456_conv(v_user, v_acc, '59904560003');
  v_d := pg_temp.t456_draft(v_conv);
  v_pA := pg_temp.t456_parte(v_d, 1, 'zelle', 100, 'customer');
  v_pB := pg_temp.t456_parte(v_d, 2, 'zelle', 50, 'customer');
  v_ev := pg_temp.t456_event(v_conv, 'cliente456e@example.com cliente456f@example.com mando 200', 'wamid.456.3');
  v_res := pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.3', 0, 'zelle_cuenta', 'cliente456e@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.3', 1, 'zelle_cuenta', 'cliente456f@example.com'),
    pg_temp.t456_item(v_ev, 'wamid.456.3', 2, 'monto', '200')), 'exec456-3');
  -- (464) A later explicit figure may supersede the paired part; otherwise the
  -- old path rejects it. Either way the other part keeps its amount and no
  -- amount is silently dropped.
  IF NOT (
    EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) r
             WHERE r ->> 'reason' = 'amount_already_set')
    OR ((SELECT monto_original FROM cerebro_borrador_parte WHERE id = v_pA) = 200
        AND (SELECT monto_original FROM cerebro_borrador_parte WHERE id = v_pB) = 50)
    OR ((SELECT monto_original FROM cerebro_borrador_parte WHERE id = v_pA) = 100
        AND (SELECT monto_original FROM cerebro_borrador_parte WHERE id = v_pB) = 200)
  ) THEN
    RAISE EXCEPTION '3: the later figure must bind or supersede one part, the other keeps its amount';
  END IF;
END $$;

-- ── §4: three cards and three phones in order -> no extra part, paired ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
  v_pair int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t456_conv(v_user, v_acc, '59904560004');
  v_ev := pg_temp.t456_event(v_conv,
            '9200000000004601 59904601 9200000000004602 59904602 9200000000004603 59904603',
            'wamid.456.4');
  v_res := pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.4', 0, 'tarjeta', '9200000000004601'),
    pg_temp.t456_item(v_ev, 'wamid.456.4', 1, 'celular', '59904601'),
    pg_temp.t456_item(v_ev, 'wamid.456.4', 2, 'tarjeta', '9200000000004602'),
    pg_temp.t456_item(v_ev, 'wamid.456.4', 3, 'celular', '59904602'),
    pg_temp.t456_item(v_ev, 'wamid.456.4', 4, 'tarjeta', '9200000000004603'),
    pg_temp.t456_item(v_ev, 'wamid.456.4', 5, 'celular', '59904603')), 'exec456-4');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 3 THEN
    RAISE EXCEPTION '4: three cards and three phones must leave three parts, got %', v_n;
  END IF;
  SELECT count(*) INTO v_pair
    FROM (VALUES ('9200000000004601', '59904601'),
                 ('9200000000004602', '59904602'),
                 ('9200000000004603', '59904603')) v(card, phone)
   WHERE EXISTS (
     SELECT 1 FROM cerebro_borrador_parte p
      JOIN cerebro_borrador b ON b.id = p.borrador_id
      JOIN cerebro_borrador_dato dt ON dt.parte_id = p.id AND dt.campo = 'tarjeta'
                                    AND dt.reemplazado_en IS NULL AND dt.valor = v.card
      JOIN cerebro_borrador_dato dc ON dc.parte_id = p.id AND dc.campo = 'celular'
                                    AND dc.reemplazado_en IS NULL AND dc.valor = v.phone
     WHERE b.conversation_id = v_conv AND p.estado = 'active');
  IF v_pair <> 3 THEN
    RAISE EXCEPTION '4: the phones must pair as written (card/phone), matched % of 3', v_pair;
  END IF;
END $$;

-- ── §5: a repeated card datum does not create a second part ─────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
  v_p uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t456_conv(v_user, v_acc, '59904560005');
  v_ev := pg_temp.t456_event(v_conv,
            '9200000000004611 59904611 9200000000004612 59904612 9200000000004613 59904613',
            'wamid.456.5a');
  PERFORM pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 0, 'tarjeta', '9200000000004611'),
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 1, 'celular', '59904611'),
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 2, 'tarjeta', '9200000000004612'),
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 3, 'celular', '59904612'),
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 4, 'tarjeta', '9200000000004613'),
    pg_temp.t456_item(v_ev, 'wamid.456.5a', 5, 'celular', '59904613')), 'exec456-5a');
  -- The repeated card 0002 in a later burst.
  v_ev := pg_temp.t456_event(v_conv, '9200000000004612 otra vez', 'wamid.456.5b');
  v_res := pg_temp.t456_ingest(v_conv, jsonb_build_array(
    pg_temp.t456_item(v_ev, 'wamid.456.5b', 0, 'tarjeta', '9200000000004612')), 'exec456-5b');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 3 THEN
    RAISE EXCEPTION '5: a repeated card datum must not create a second part, got % active parts', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'tarjeta' AND d.valor = '9200000000004612'
     AND d.reemplazado_en IS NULL;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '5: the repeated card must keep one current datum, got %', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
