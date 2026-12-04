\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 468: the verified deposit is the total of a single
-- top-up part that already carries an amount.
--
-- Owner model 2026-12-04: "el deposito te va a decir si es para saldo o
-- para una promocion" — the deposit is the money the customer sent and
-- the numbers are destinations. Real case 6eda4396: after 467 the draft
-- builds ONE saldo part with three numbers (51646546/51646545/59559528)
-- but keeps 1000 read from the customer's "1" against a verified deposit
-- of 3000 = 3 packages of cerebro_saldo_precio() (1000).
--
-- Rule under test: `_cerebro_borrador_asignar_total`, when NO active part
-- waits for an amount, looks for the top-up parts that already carry a
-- customer amount and a current number. When EXACTLY ONE exists and the
-- verified deposit is present, R = deposit - the other active parts. The
-- part takes R only when R > its amount, R is a whole number of units and
-- the number count fits:
--   §1 one saldo part 1000 with three mobiles + deposit 3000 -> 3000,
--      monto_origen 'total', the previous monto datum superseded.
--   §2 one recarga part of ONE promo + two mobiles + deposit 2x promo
--      -> the part becomes 2x promo.
--   §3 two top-up parts each carrying an amount -> nothing overridden.
--   §4 one saldo part 1000 with three mobiles + deposit 2500 -> nothing
--      overridden (3 numbers need 3 packages and 2500 is not 3 packages).
--   §5 a card part with an amount + a larger deposit -> unchanged.
--   §6 a top-up part whose monto_origen is already 'total' -> untouched.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t468_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test468') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t468_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t468_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric,
                                   p_origen text DEFAULT 'customer') RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_origen, p_monto, 'GYD', 1)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t468_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- An operation whose agreed (quoted) amount is the verified deposit total.
CREATE FUNCTION pg_temp.t468_op(p_conv uuid, p_amount numeric, p_serv text DEFAULT 'saldo') RETURNS uuid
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

-- A consummed MMG deposit makes _cerebro_borrador_tiene_deposito report verificado.
CREATE FUNCTION pg_temp.t468_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T468-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: deposit 3000 + one saldo part 1000 with three mobiles -> 3000 ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_current int; v_rows int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668001');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 3000);
  PERFORM pg_temp.t468_dep(v_op, 3000, '1');
  v_p := pg_temp.t468_parte(v_d, 1, 'saldo', 1000);
  PERFORM pg_temp.t468_dato(v_d, v_p, 'monto', '1000');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '51646546');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '51646545');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59559528');

  v_res := public._cerebro_borrador_asignar_total(v_d);

  IF NOT coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '1: a single saldo part with three mobiles and a verified deposit of 3000 must take the deposit total, got %', v_res;
  END IF;
  IF (v_res ->> 'motivo') IS DISTINCT FROM 'deposito_total' THEN
    RAISE EXCEPTION '1: the assignment must name the deposito_total reason, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 3000 THEN
    RAISE EXCEPTION '1: the verified deposit must be the part total, got %', v_row.monto_gyd;
  END IF;
  IF v_row.monto_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '1: the assigner must set the origin to total, got %', v_row.monto_origen;
  END IF;
  IF v_row.monto_original IS DISTINCT FROM 3000 OR v_row.moneda_original IS DISTINCT FROM 'GYD'
     OR v_row.tasa IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION '1: the total provenance must match the assigner total shape, got % / % / %',
      v_row.monto_original, v_row.moneda_original, v_row.tasa;
  END IF;

  SELECT count(*) INTO v_current FROM public.cerebro_borrador_dato
   WHERE parte_id = v_p AND campo = 'monto' AND reemplazado_en IS NULL;
  IF v_current <> 0 THEN
    RAISE EXCEPTION '1: the previous monto datum must be superseded, got % current', v_current;
  END IF;
  SELECT count(*) INTO v_rows FROM public.cerebro_borrador_dato
   WHERE parte_id = v_p AND campo = 'monto';
  IF v_rows <> 1 THEN
    RAISE EXCEPTION '1: the superseded datum must stay as audit, got % rows', v_rows;
  END IF;
END $$;

-- ── §2: one recarga part of ONE promo + two mobiles + deposit 2x promo ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_promo numeric;
BEGIN
  v_promo := public._cerebro_minimo_servicio('recarga');
  IF v_promo IS NULL OR v_promo <= 0 THEN
    RAISE EXCEPTION '2: the recarga promo price must be positive, got %', v_promo;
  END IF;

  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668002');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 2 * v_promo, 'recarga');
  PERFORM pg_temp.t468_dep(v_op, 2 * v_promo, '2');
  v_p := pg_temp.t468_parte(v_d, 1, 'recarga', v_promo);
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900031');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900032');

  v_res := public._cerebro_borrador_asignar_total(v_d);

  IF NOT coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '2: a single recarga part of one promo with two mobiles must take two promos, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 2 * v_promo THEN
    RAISE EXCEPTION '2: the part must be two promo prices (%), got %', 2 * v_promo, v_row.monto_gyd;
  END IF;
  IF v_row.monto_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '2: the assigner must set the origin to total, got %', v_row.monto_origen;
  END IF;
END $$;

-- ── §3: two top-up parts each carrying an amount -> nothing overridden ──────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668003');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 4000);
  PERFORM pg_temp.t468_dep(v_op, 4000, '3');
  v_p1 := pg_temp.t468_parte(v_d, 1, 'saldo', 1000);
  v_p2 := pg_temp.t468_parte(v_d, 2, 'saldo', 1000);
  PERFORM pg_temp.t468_dato(v_d, v_p1, 'numero_recarga', '59900041');
  PERFORM pg_temp.t468_dato(v_d, v_p2, 'numero_recarga', '59900042');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '3: two candidate top-up parts must never be overridden, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p1;
  IF v_row.monto_gyd IS DISTINCT FROM 1000 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '3: the first part must stay 1000/customer, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p2;
  IF v_row.monto_gyd IS DISTINCT FROM 1000 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '3: the second part must stay 1000/customer, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

-- ── §4: one saldo part 1000 + three mobiles + deposit 2500 -> unchanged ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668004');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 2500);
  PERFORM pg_temp.t468_dep(v_op, 2500, '4');
  v_p := pg_temp.t468_parte(v_d, 1, 'saldo', 1000);
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900051');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900052');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900053');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '4: three mobiles cannot receive 2500 GYD (3 packages), got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 1000 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '4: the part must stay 1000/customer, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

-- ── §5: a card part with an amount and a larger deposit -> unchanged ────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668005');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 6000, 'remesa');
  PERFORM pg_temp.t468_dep(v_op, 6000, '5');
  v_p := pg_temp.t468_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t468_dato(v_d, v_p, 'tarjeta', '1234567890123456');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'celular', '59904660099');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '5: the deposit-total rule is top-up only, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 5000 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '5: the card part must stay 5000/customer, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

-- ── §6: a top-up part already carrying 'total' -> untouched ─────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t468_conv(v_user, v_acc, '59904668006');
  v_d := pg_temp.t468_draft(v_conv);
  v_op := pg_temp.t468_op(v_conv, 3000);
  PERFORM pg_temp.t468_dep(v_op, 3000, '6');
  v_p := pg_temp.t468_parte(v_d, 1, 'saldo', 1000, 'total');
  PERFORM pg_temp.t468_dato(v_d, v_p, 'numero_recarga', '59900061');

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '6: a part whose origin is not customer must never be overridden, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 1000 OR v_row.monto_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '6: the total-origin part must stay 1000/total, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
