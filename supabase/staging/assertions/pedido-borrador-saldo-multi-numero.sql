\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 467: a saldo part may carry several Cuban mobiles.
--
-- Owner decision 2026-12-04: "por que amarrarse a un numero si el cliente
-- quiere enviar mil recargas de mil a mil numeros, se debe poder". Real
-- evidence: production op d871481f (11-nov, saldo 3000) ended with THREE
-- vigente phone beneficiaries (51646546, 51646545, 59559528); production
-- cerebro_saldo_precio() = 1000, so 3000 = 3 packages.
--
-- The draft part and the writer stop forcing exactly one saldo number:
--   §1 one saldo part, 3000 GYD, three valid mobiles -> complete.
--   §2 a saldo part with zero numbers -> incomplete, names numero_recarga.
--   §3 the writer creates ONE saldo operation with THREE phone-only vigente
--      recipients; a second call adds none (added 0).
--   §4 a 7-digit phone is refused by cerebro_registrar_numero_saldo.
--   §5 a recarga part keeps cerebro_recarga_unidades(monto_gyd) numbers.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t467_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test467') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t467_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t467_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen,
                                      monto_original, moneda_original, tasa)
  VALUES (p_draft, p_pos, p_serv, p_monto, 'customer', p_monto, 'GYD', 1)
  RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t467_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (p_draft, p_parte, p_campo, p_valor, 'given', 'text');
END $f$;

-- ── §1: one saldo part, 3000 GYD, three valid mobiles -> complete ────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid;
  v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t467_conv(v_user, v_acc, '5994670001');
  v_d := pg_temp.t467_draft(v_conv);
  v_p := pg_temp.t467_parte(v_d, 1, 'saldo', 3000);
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900011');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900012');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900013');

  v_res := public._cerebro_borrador_parte_completa(v_p);
  IF NOT coalesce((v_res ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION '1: a saldo part with three numbers and 3000 GYD must be complete, got %', v_res;
  END IF;
END $$;

-- ── §2: a saldo part with zero numbers -> incomplete ─────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid;
  v_res jsonb;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t467_conv(v_user, v_acc, '5994670002');
  v_d := pg_temp.t467_draft(v_conv);
  v_p := pg_temp.t467_parte(v_d, 1, 'saldo', 1000);

  v_res := public._cerebro_borrador_parte_completa(v_p);
  IF coalesce((v_res ->> 'completa')::boolean, true) THEN
    RAISE EXCEPTION '2: a saldo part without a number must be incomplete, got %', v_res;
  END IF;
  IF NOT ((v_res -> 'faltan') ? 'numero_recarga') THEN
    RAISE EXCEPTION '2: the missing datum must be numero_recarga, got %', v_res;
  END IF;
END $$;

-- ── §3: materializing writes ONE saldo op with THREE phone-only recipients ───
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid;
  v_partes jsonb; v_res jsonb; v_add jsonb;
  v_ops int; v_ben int; v_phones text[];
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t467_conv(v_user, v_acc, '5994670003');
  v_d := pg_temp.t467_draft(v_conv);
  v_p := pg_temp.t467_parte(v_d, 1, 'saldo', 3000);
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900011');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900012');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900013');

  v_partes := jsonb_build_array(jsonb_build_object(
    'servicio', 'saldo', 'monto_gyd', 3000,
    'numeros_recarga', jsonb_build_array('59900011', '59900012', '59900013')));

  v_res := public._cerebro_escribir_envio(v_conv, v_partes, 'test467', 'exec467-3a');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION '3: the three-number saldo part must be written, got %', v_res;
  END IF;

  SELECT count(*) INTO v_ops
    FROM remittance_operations o
   WHERE o.conversation_id = v_conv AND o.service_type = 'saldo'
     AND o.status NOT IN ('completed', 'cancelled');
  IF v_ops <> 1 THEN
    RAISE EXCEPTION '3: one saldo part must leave ONE saldo operation, got %', v_ops;
  END IF;

  SELECT count(*), array_agg(b.phone ORDER BY b.phone) INTO v_ben, v_phones
    FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente'
     AND b.beneficiary_type = 'recarga';
  IF v_ben <> 3 THEN
    RAISE EXCEPTION '3: the three numbers must be three vigente recipients, got %', v_ben;
  END IF;
  IF v_phones IS DISTINCT FROM ARRAY['59900011', '59900012', '59900013']::text[] THEN
    RAISE EXCEPTION '3: the recipients must be the three phones, got %', v_phones;
  END IF;
  IF EXISTS (
    SELECT 1
      FROM remittance_beneficiaries b
      JOIN remittance_operations o ON o.id = b.operation_id
     WHERE o.conversation_id = v_conv AND b.status = 'vigente'
       AND (b.name IS NOT NULL OR b.card_number IS NOT NULL OR b.zelle_account IS NOT NULL)) THEN
    RAISE EXCEPTION '3: every saldo recipient must be phone-only';
  END IF;

  -- a second call is idempotent: no new recipients
  v_res := public._cerebro_escribir_envio(v_conv, v_partes, 'test467', 'exec467-3b');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION '3: the replayed saldo part must stay ok, got %', v_res;
  END IF;
  SELECT count(*) INTO v_ben
    FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente'
     AND b.beneficiary_type = 'recarga';
  IF v_ben <> 3 THEN
    RAISE EXCEPTION '3: a replay must not add recipients, got %', v_ben;
  END IF;

  -- the existing phone is a no-op at the helper, as the writer relies on
  v_add := public.cerebro_registrar_numero_saldo(v_conv, '59900011', 'test467');
  IF NOT coalesce((v_add ->> 'ok')::boolean, false)
     OR coalesce((v_add ->> 'added')::int, -1) <> 0 THEN
    RAISE EXCEPTION '3: an existing saldo phone must report added 0, got %', v_add;
  END IF;
END $$;

-- ── §4: a 7-digit phone is refused and not added ─────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_ct uuid; v_conv uuid; v_op uuid;
  v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t467_conv(v_user, v_acc, '5994670004');
  SELECT contact_id INTO v_ct FROM conversations WHERE id = v_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, v_conv, v_ct, 'collecting_information', 'saldo', 'cuban_card', 'GYD', 1000)
  RETURNING id INTO v_op;

  v_res := public.cerebro_registrar_numero_saldo(v_conv, '5990000', 'test467');
  IF coalesce((v_res ->> 'ok')::boolean, true)
     OR (v_res ->> 'motivo') IS DISTINCT FROM 'numero_invalido' THEN
    RAISE EXCEPTION '4: a 7-digit phone must be refused as numero_invalido, got %', v_res;
  END IF;
  SELECT count(*) INTO v_n
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.status = 'vigente';
  IF v_n <> 0 THEN
    RAISE EXCEPTION '4: a refused phone must not be added, got %', v_n;
  END IF;
END $$;

-- ── §5: a recarga part still needs cerebro_recarga_unidades numbers ──────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid;
  v_res jsonb; v_uni int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_uni := public.cerebro_recarga_unidades(26000);
  IF v_uni <> 5 THEN
    RAISE EXCEPTION '5: fixture needs 5 recarga units at 26000 GYD, got %', v_uni;
  END IF;

  v_conv := pg_temp.t467_conv(v_user, v_acc, '5994670005');
  v_d := pg_temp.t467_draft(v_conv);
  v_p := pg_temp.t467_parte(v_d, 1, 'recarga', 26000);
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900021');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900022');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900023');
  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900024');

  v_res := public._cerebro_borrador_parte_completa(v_p);
  IF coalesce((v_res ->> 'completa')::boolean, true) THEN
    RAISE EXCEPTION '5: a recarga part with 4 of its 5 numbers must be incomplete, got %', v_res;
  END IF;

  PERFORM pg_temp.t467_dato(v_d, v_p, 'numero_recarga', '59900025');
  v_res := public._cerebro_borrador_parte_completa(v_p);
  IF NOT coalesce((v_res ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION '5: a recarga part with its 5 numbers must be complete, got %', v_res;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
