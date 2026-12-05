\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 466: the available money caps every part amount, including
-- during a normal ingest.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Rule under test: `_cerebro_borrador_asignar_total` re-validates every
-- active part against the available money (`_cerebro_borrador_disponible`)
-- before it counts the parts waiting for an amount. A part above the
-- available money is discarded (never clamped) and its current `monto`
-- datum superseded; the freed part can then take the remaining deposit.
-- The 457 rule was enforced only on the post-verification path, so a bad
-- reading survived a normal ingest (real case f3355ff8: 360000 GYD against
-- a verified deposit of 1000).
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t466_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test466') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t466_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t466_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric,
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

CREATE FUNCTION pg_temp.t466_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

CREATE FUNCTION pg_temp.t466_op(p_conv uuid, p_amount numeric) RETURNS uuid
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

CREATE FUNCTION pg_temp.t466_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T466-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: deposit 1000 + saldo part 360000 with a monto datum -> capped, filled ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_current int; v_rows int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t466_conv(v_user, v_acc, '59904660001');
  v_d := pg_temp.t466_draft(v_conv);
  v_op := pg_temp.t466_op(v_conv, 1000);
  PERFORM pg_temp.t466_dep(v_op, 1000, '1');
  v_p := pg_temp.t466_parte(v_d, 1, 'saldo', 360000);
  PERFORM pg_temp.t466_dato(v_d, v_p, 'monto', '360000');
  PERFORM pg_temp.t466_dato(v_d, v_p, 'numero_recarga', '5990466001');

  v_res := public._cerebro_borrador_asignar_total(v_d);

  IF v_res ->> 'motivo' = 'varias_partes_sin_monto' THEN
    RAISE EXCEPTION '1: the capped part must be assignable, got %', v_res;
  END IF;
  IF NOT coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '1: the freed part must take the available money, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 1000 THEN
    RAISE EXCEPTION '1: the available money must cap the part, got %', v_row.monto_gyd;
  END IF;
  IF v_row.monto_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '1: the assigner must set the origin, got %', v_row.monto_origen;
  END IF;

  SELECT count(*) INTO v_current FROM public.cerebro_borrador_dato
   WHERE parte_id = v_p AND campo = 'monto' AND reemplazado_en IS NULL;
  IF v_current <> 0 THEN
    RAISE EXCEPTION '1: the discarded amount datum must be superseded, got % current', v_current;
  END IF;
  SELECT count(*) INTO v_rows FROM public.cerebro_borrador_dato
   WHERE parte_id = v_p AND campo = 'monto';
  IF v_rows <> 1 THEN
    RAISE EXCEPTION '1: the superseded datum must stay as audit, got % rows', v_rows;
  END IF;
END $$;

-- ── §2: deposit 1000 + part 500 -> stays 500, nothing else assigned ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t466_conv(v_user, v_acc, '59904660002');
  v_d := pg_temp.t466_draft(v_conv);
  v_op := pg_temp.t466_op(v_conv, 1000);
  PERFORM pg_temp.t466_dep(v_op, 1000, '2');
  v_p := pg_temp.t466_parte(v_d, 1, 'saldo', 500);

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) OR (v_res ->> 'motivo') <> 'nada_pendiente' THEN
    RAISE EXCEPTION '2: a part inside the available money leaves nothing to assign, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 500 OR v_row.monto_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '2: a part inside the available money must stay, got % / %',
      v_row.monto_gyd, v_row.monto_origen;
  END IF;
  SELECT count(*) INTO v_n FROM public.cerebro_borrador_parte WHERE borrador_id = v_d;
  IF v_n <> 1 THEN
    RAISE EXCEPTION '2: nothing new may be created, got % parts', v_n;
  END IF;
END $$;

-- ── §3: no available money + part 360000 -> no-op, stays 360000 ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t466_conv(v_user, v_acc, '59904660003');
  v_d := pg_temp.t466_draft(v_conv);
  v_p := pg_temp.t466_parte(v_d, 1, 'saldo', 360000);

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '3: without available money nothing may be assigned, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p;
  IF v_row.monto_gyd IS DISTINCT FROM 360000 THEN
    RAISE EXCEPTION '3: without available money the amount must stay, got %', v_row.monto_gyd;
  END IF;
END $$;

-- ── §4: deposit 1000 + two parts 700+700 -> per-part rule, none assigned ────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p1 uuid; v_p2 uuid; v_op uuid;
  v_res jsonb; v_row public.cerebro_borrador_parte%ROWTYPE;
  v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t466_conv(v_user, v_acc, '59904660004');
  v_d := pg_temp.t466_draft(v_conv);
  v_op := pg_temp.t466_op(v_conv, 1000);
  PERFORM pg_temp.t466_dep(v_op, 1000, '4');
  v_p1 := pg_temp.t466_parte(v_d, 1, 'saldo', 700);
  v_p2 := pg_temp.t466_parte(v_d, 2, 'saldo', 700);

  v_res := public._cerebro_borrador_asignar_total(v_d);
  IF coalesce((v_res ->> 'asignado')::boolean, false) THEN
    RAISE EXCEPTION '4: nothing waits for an amount, got %', v_res;
  END IF;

  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p1;
  IF v_row.monto_gyd IS DISTINCT FROM 700 THEN
    RAISE EXCEPTION '4: the first part is below the available money and must stay, got %', v_row.monto_gyd;
  END IF;
  SELECT * INTO v_row FROM public.cerebro_borrador_parte WHERE id = v_p2;
  IF v_row.monto_gyd IS DISTINCT FROM 700 THEN
    RAISE EXCEPTION '4: the second part is below the available money and must stay, got %', v_row.monto_gyd;
  END IF;
  SELECT count(*) INTO v_n FROM public.cerebro_borrador_parte
   WHERE borrador_id = v_d AND monto_gyd = 700;
  IF v_n <> 2 THEN
    RAISE EXCEPTION '4: the sum guard stays separate; both parts keep 700, got % of 2', v_n;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
