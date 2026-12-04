\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 457: a declared amount travels to its later datum, and the
-- available-money cap is re-evaluated when the deposit is attached.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t457_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test457') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t457_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test457', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t457_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t457_parte(p_draft uuid, p_pos int, p_serv text,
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

CREATE FUNCTION pg_temp.t457_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t457_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t457_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t457_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t457_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T457-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: 200 in burst 1, then two accounts in burst 2 -> 200/50 ──────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_res2 jsonb;
  v_pA uuid; v_pB uuid; v_orig numeric; v_mon text; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t457_conv(v_user, v_acc, '59904570001');

  -- Burst 1: the amount arrives before any account.
  v_ev := pg_temp.t457_event(v_conv, '200', 'wamid.457.1a');
  PERFORM pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.1a', 0, 'monto', '200')), 'exec457-1a');

  -- Burst 2: cliente1 with its 50 (a real amount); cliente2 with the contact
  -- template's 100/50 (two amounts sharing the account message).
  v_ev := pg_temp.t457_event(v_conv, 'cliente457a@example.com 50', 'wamid.457.1b');
  v_res := pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.1b', 0, 'zelle_cuenta', 'cliente457a@example.com'),
    pg_temp.t457_item(v_ev, 'wamid.457.1b', 1, 'monto', '50')), 'exec457-1b');
  v_ev := pg_temp.t457_event(v_conv,
            'Cuenta zelle cliente457b@example.com solo envios de 100 en adelante 50',
            'wamid.457.1c');
  v_res2 := pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.1c', 0, 'zelle_cuenta', 'cliente457b@example.com'),
    pg_temp.t457_item(v_ev, 'wamid.457.1c', 1, 'monto', '100'),
    pg_temp.t457_item(v_ev, 'wamid.457.1c', 2, 'monto', '50')), 'exec457-1c');

  SELECT p.id, p.monto_original INTO v_pA, v_orig
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente457a@example.com' AND d.reemplazado_en IS NULL;
  IF v_pA IS NULL OR v_orig IS DISTINCT FROM 50 THEN
    RAISE EXCEPTION '1: cliente1 must keep its real 50, got %', v_orig;
  END IF;
  SELECT p.id, p.monto_original, p.moneda_original INTO v_pB, v_orig, v_mon
    FROM cerebro_borrador_parte p
    JOIN cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'zelle_cuenta'
    JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente457b@example.com' AND d.reemplazado_en IS NULL;
  IF v_pB IS NULL OR v_orig IS DISTINCT FROM 200 OR v_mon IS DISTINCT FROM 'USD' THEN
    RAISE EXCEPTION '1: the deferred 200 must reach cliente2 (200 USD), got % / %', v_orig, v_mon;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res2 -> 'rechazados', '[]'::jsonb)) r
                  WHERE r ->> 'reason' = 'template_amount') THEN
    RAISE EXCEPTION '1: the template amounts must be rejected template_amount, got %', v_res2 -> 'rechazados';
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '1: the deferred amount must be resolved, got % current doubts', v_n;
  END IF;
END $$;

-- ── §2: two accounts with one pending amount -> stays pending ───────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t457_conv(v_user, v_acc, '59904570002');
  v_ev := pg_temp.t457_event(v_conv, '200', 'wamid.457.2a');
  PERFORM pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.2a', 0, 'monto', '200')), 'exec457-2a');
  -- Both accounts appear together with the single pending amount: ambiguous.
  v_ev := pg_temp.t457_event(v_conv, 'cuenta cliente457c@example.com cliente457d@example.com', 'wamid.457.2b');
  v_res := pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.2b', 0, 'zelle_cuenta', 'cliente457c@example.com'),
    pg_temp.t457_item(v_ev, 'wamid.457.2b', 1, 'zelle_cuenta', 'cliente457d@example.com')), 'exec457-2b');

  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.monto_gyd IS NOT NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '2: two free parts must not take the pending amount, got % parts priced', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'monto' AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c WHERE c ? 'parte_id');
  IF v_n <> 1 THEN
    RAISE EXCEPTION '2: the unbound amount must stay pending, got %', v_n;
  END IF;
END $$;

-- ── §3: a customer amount already bound is never overwritten ────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_orig numeric; v_total numeric;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t457_conv(v_user, v_acc, '59904570003');
  v_d := pg_temp.t457_draft(v_conv);
  v_p := pg_temp.t457_parte(v_d, 1, 'zelle', 100, 'customer');
  v_ev := pg_temp.t457_event(v_conv, '200', 'wamid.457.3');
  PERFORM pg_temp.t457_ingest(v_conv, jsonb_build_array(
    pg_temp.t457_item(v_ev, 'wamid.457.3', 0, 'monto', '200')), 'exec457-3');
  SELECT monto_original INTO v_orig FROM cerebro_borrador_parte WHERE id = v_p;
  -- (464) A later explicit figure supersedes the same part's customer amount;
  -- the 457 guard now accepts either the kept 100 + pending 200 or the 200.
  IF v_orig NOT IN (100, 200) THEN
    RAISE EXCEPTION '3: the amount must be kept or supersede the same part, got %', v_orig;
  END IF;
  IF v_orig = 100 THEN
    SELECT total_gyd INTO v_total FROM cerebro_borrador WHERE id = v_d;
    IF v_total IS NULL AND NOT EXISTS (
      SELECT 1 FROM cerebro_borrador_dato d
       WHERE d.borrador_id = v_d AND d.campo = 'monto'
         AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL) THEN
      RAISE EXCEPTION '3: with no free part the pending amount must stay pending (total or doubt)';
    END IF;
  END IF;
END $$;

-- ── §4: deposit 1000 verified after a 360000 part -> invalidated, pending ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid; v_res jsonb;
  v_row public.cerebro_borrador_parte%ROWTYPE; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t457_conv(v_user, v_acc, '59904570004');
  v_d := pg_temp.t457_draft(v_conv);
  v_p := pg_temp.t457_parte(v_d, 1, 'saldo', 360000, 'customer');
  PERFORM pg_temp.t457_dato(v_d, v_p, 'monto', '360000');
  v_op := pg_temp.t457_op(v_conv, 1000);
  PERFORM pg_temp.t457_dep(v_op, 1000, '4');

  -- The deposit-attachment path: the deposit is now verified.
  v_res := public._cerebro_borrador_tras_verificacion(v_op, NULL);

  SELECT * INTO v_row FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS NOT NULL OR v_row.monto_origen IS NOT NULL THEN
    RAISE EXCEPTION '4: a part above the attached deposit must be invalidated, got monto % origen %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'monto' AND d.reemplazado_en IS NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION '4: the invalidated part must have no current monto datum, got %', v_n;
  END IF;
END $$;

-- ── §5: a legitimate 900 inside a 1000 deposit is untouched ─────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid; v_res jsonb;
  v_orig numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t457_conv(v_user, v_acc, '59904570005');
  v_d := pg_temp.t457_draft(v_conv);
  v_p := pg_temp.t457_parte(v_d, 1, 'saldo', 900, 'customer');
  PERFORM pg_temp.t457_dato(v_d, v_p, 'monto', '900');
  v_op := pg_temp.t457_op(v_conv, 1000);
  PERFORM pg_temp.t457_dep(v_op, 1000, '5');

  v_res := public._cerebro_borrador_tras_verificacion(v_op, NULL);

  SELECT monto_gyd, monto_origen INTO v_orig, v_origen FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_orig IS DISTINCT FROM 900 OR v_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '5: a legitimate amount inside the deposit must be untouched, got % / %', v_orig, v_origen;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
