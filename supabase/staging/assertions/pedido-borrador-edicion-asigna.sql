\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 469: an applied edit re-runs the remaining-deposit
-- assignment in cerebro_borrador_editar.
--
-- Real scene f8caacb5: the agent's scripted correction merges three recarga
-- parts into one with two numbers; the part stays without an amount because
-- the customer never stated 12400 (that figure is the verified deposit). Only
-- cerebro_borrador_ingerir runs the pending re-evaluation and the assigner at
-- the end of every ingest; the edit path must run them too when an edit applied.
--
--   §1 a verified deposit of 2 recarga promo units, two recarga parts each with
--      one valid mobile; an edit batch that moves the second mobile onto the
--      first part and removes the other part -> the remaining part carries the
--      full deposit (2 x the runtime recarga promo), monto_origen 'total', and
--      exactly one active recarga part remains.
--   §2 an applied edit that leaves nothing pending (fijar_dato of a card phone
--      when every part has its amount) does not change any part amount.
--   §3 a fully rejected edit batch (v_applied empty) leaves amounts untouched.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t469_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test469') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t469_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t469_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto,
          CASE WHEN p_monto IS NULL THEN NULL ELSE 'customer' END,
          p_monto, CASE WHEN p_monto IS NULL THEN NULL ELSE 'GYD' END,
          CASE WHEN p_monto IS NULL THEN NULL ELSE 1 END)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t469_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- A customer-written text so mover_dato/fijar_dato provenance resolves.
CREATE FUNCTION pg_temp.t469_msg(p_conv uuid, p_text text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, creado_at)
  VALUES (p_conv, '59900000', 'text', p_text, now());
END $f$;

-- An operation whose agreed (quoted) amount is the verified deposit total.
CREATE FUNCTION pg_temp.t469_op(p_conv uuid, p_amount numeric, p_serv text DEFAULT 'recarga') RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', p_serv, 'cuban_card', 'GYD', p_amount)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

-- A consumed MMG deposit makes _cerebro_borrador_tiene_deposito report verificado.
CREATE FUNCTION pg_temp.t469_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T469-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t469_owner(OUT p_user uuid, OUT p_acc uuid) AS $f$
BEGIN
  SELECT p.user_id, p.account_id INTO p_user, p_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
END $f$ LANGUAGE plpgsql;

-- ── §1: two empty recarga parts merge into one that takes the full deposit ──
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_op uuid;
  v_promo numeric; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_active int; v_nums int;
BEGIN
  v_promo := public._cerebro_minimo_servicio('recarga');
  IF v_promo IS NULL OR v_promo <= 0 THEN
    RAISE EXCEPTION '1: the recarga promo price must be positive, got %', v_promo;
  END IF;

  SELECT p_user, p_acc INTO v_user, v_acc FROM pg_temp.t469_owner();
  v_conv := pg_temp.t469_conv(v_user, v_acc, '5994690001');
  v_d := pg_temp.t469_draft(v_conv);
  v_op := pg_temp.t469_op(v_conv, 2 * v_promo);
  PERFORM pg_temp.t469_dep(v_op, 2 * v_promo, '1');

  v_p1 := pg_temp.t469_parte(v_d, 1, 'recarga', NULL);
  v_p2 := pg_temp.t469_parte(v_d, 2, 'recarga', NULL);
  PERFORM pg_temp.t469_dato(v_d, v_p1, 'numero_recarga', '59900011');
  PERFORM pg_temp.t469_dato(v_d, v_p2, 'numero_recarga', '59900012');
  PERFORM pg_temp.t469_msg(v_conv, 'la recarga al 59900012');

  v_res := public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(
      jsonb_build_object('op', 'mover_dato', 'campo', 'numero_recarga',
                         'valor', '59900012', 'a', jsonb_build_object('posicion', 1)),
      jsonb_build_object('op', 'quitar_parte', 'ref', jsonb_build_object('posicion', 2))),
    'exec469-1');

  IF jsonb_array_length(coalesce(v_res -> 'rechazados', '[]'::jsonb)) > 0 THEN
    RAISE EXCEPTION '1: the edit batch must apply, got %', v_res -> 'rechazados';
  END IF;

  SELECT count(*) INTO v_active FROM public.cerebro_borrador_parte
   WHERE borrador_id = v_d AND estado = 'active';
  IF v_active <> 1 THEN
    RAISE EXCEPTION '1: exactly one active part must remain, got %', v_active;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte
   WHERE borrador_id = v_d AND estado = 'active';
  IF v_row.servicio IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '1: the remaining part must be recarga, got %', v_row.servicio;
  END IF;
  IF v_row.monto_gyd IS DISTINCT FROM 2 * v_promo THEN
    RAISE EXCEPTION '1: the edited part must take the full deposit (%), got %', 2 * v_promo, v_row.monto_gyd;
  END IF;
  IF v_row.monto_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '1: the assigner must set the origin to total, got %', v_row.monto_origen;
  END IF;

  SELECT count(*) INTO v_nums FROM public.cerebro_borrador_dato
   WHERE parte_id = v_row.id AND campo = 'numero_recarga'
     AND reemplazado_en IS NULL AND estado <> 'doubtful';
  IF v_nums <> 2 THEN
    RAISE EXCEPTION '1: the remaining part must carry the two mobiles, got %', v_nums;
  END IF;
END $$;

-- ── §2: an applied edit with nothing pending leaves amounts untouched ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p_card uuid; v_p_rec uuid; v_op uuid;
  v_promo numeric; v_card numeric := 5000; v_res jsonb;
  v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  v_promo := public._cerebro_minimo_servicio('recarga');
  SELECT p_user, p_acc INTO v_user, v_acc FROM pg_temp.t469_owner();
  v_conv := pg_temp.t469_conv(v_user, v_acc, '5994690002');
  v_d := pg_temp.t469_draft(v_conv);
  v_op := pg_temp.t469_op(v_conv, v_card + v_promo);
  PERFORM pg_temp.t469_dep(v_op, v_card + v_promo, '2');

  v_p_card := pg_temp.t469_parte(v_d, 1, 'cuban_card', v_card);
  v_p_rec  := pg_temp.t469_parte(v_d, 2, 'recarga', v_promo);
  PERFORM pg_temp.t469_dato(v_d, v_p_rec, 'numero_recarga', '59900021');
  PERFORM pg_temp.t469_msg(v_conv, 'el celular 59900099');

  v_res := public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(
      jsonb_build_object('op', 'fijar_dato', 'campo', 'celular', 'valor', '59900099',
                         'ref', jsonb_build_object('posicion', 1))),
    'exec469-2');

  IF (v_res ->> 'cambio')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION '2: the batch must apply, got %', v_res -> 'rechazados';
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p_card;
  IF v_row.monto_gyd IS DISTINCT FROM v_card OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '2: the card part must stay %/customer, got %/%', v_card, v_row.monto_gyd, v_row.monto_origen;
  END IF;
  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p_rec;
  IF v_row.monto_gyd IS DISTINCT FROM v_promo OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '2: the recarga part must stay %/customer, got %/%', v_promo, v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

-- ── §3: a fully rejected edit batch leaves amounts untouched ────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_promo numeric; v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  v_promo := public._cerebro_minimo_servicio('recarga');
  SELECT p_user, p_acc INTO v_user, v_acc FROM pg_temp.t469_owner();
  v_conv := pg_temp.t469_conv(v_user, v_acc, '5994690003');
  v_d := pg_temp.t469_draft(v_conv);
  v_op := pg_temp.t469_op(v_conv, v_promo);
  PERFORM pg_temp.t469_dep(v_op, v_promo, '3');

  v_p := pg_temp.t469_parte(v_d, 1, 'recarga', v_promo);
  PERFORM pg_temp.t469_dato(v_d, v_p, 'numero_recarga', '59900031');

  v_res := public.cerebro_borrador_editar(v_conv,
    jsonb_build_array(jsonb_build_object('op', 'not_an_edit')),
    'exec469-3');

  IF jsonb_array_length(coalesce(v_res -> 'aplicados', '[]'::jsonb)) > 0 THEN
    RAISE EXCEPTION '3: the whole batch must be rejected, got % applied', jsonb_array_length(v_res -> 'aplicados');
  END IF;
  IF (v_res ->> 'cambio')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION '3: a rejected batch must report no change, got %', v_res ->> 'cambio';
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM v_promo OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '3: the part must stay %/customer, got %/%', v_promo, v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
