-- =====================================================================
-- 478_enzona_prepare_source_card.sql
--
-- The EnZona payout must come out of the card that the inventory designates (owner, 2026-12-05): the
-- transfer leaves the priority card with room, and the completion must discount the CUP from THAT card.
-- crm_enzona_preparar_intento already picked the paying card by priority; it now also (a) honours a card the
-- operator had chosen on the operation (cup_source_card_id) when it still has room, and (b) records the card
-- it actually pays from on the operation, which calculator_feed_operation already passes to cup_consumir
-- as the start card (migration 257). So the transfer and the inventory discount always land on the same card.
--
-- Replaces the live production body of 450 verbatim plus those two lines; the ACL of the function is kept
-- because CREATE OR REPLACE preserves it. USD cards have no per-operation column yet (follow-up).
-- No BEGIN/COMMIT.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.crm_enzona_preparar_intento(p_operation_id uuid, p_beneficiary_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op       remittance_operations;
  v_ben      remittance_beneficiaries;
  v_digits   text;
  v_service  text;
  v_currency text;
  v_att      enzona_transfer_attempts;
  v_card_id  uuid;
  v_acct     text;
  v_uuid     text;
  v_kind     text;
  v_amount   numeric(14,2);
  v_ref      text;
  v_before   jsonb;
BEGIN
  SELECT * INTO v_op FROM remittance_operations WHERE id = p_operation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_op.account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can pay through EnZona' USING ERRCODE = '42501';
  END IF;
  IF v_op.status IS DISTINCT FROM 'ready_to_transfer' THEN
    RAISE EXCEPTION 'estado_no_listo: the operation is %, not ready_to_transfer', v_op.status USING ERRCODE = '22023';
  END IF;
  IF v_op.pagado_por_tercero THEN
    RAISE EXCEPTION 'pagado_por_tercero: the operation is marked as paid through a third party' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_ben FROM remittance_beneficiaries WHERE id = p_beneficiary_id AND operation_id = p_operation_id AND status = 'vigente';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'beneficiary not found in this operation (or not vigente)' USING ERRCODE = 'P0002';
  END IF;
  v_service := v_ben.beneficiary_type;
  IF v_service NOT IN ('cuban_card', 'clasica', 'tropical') THEN
    RAISE EXCEPTION 'servicio_no_soportado: % cannot be paid through EnZona', v_service USING ERRCODE = '22023';
  END IF;
  v_digits := regexp_replace(coalesce(v_ben.card_number, ''), '\D', '', 'g');
  IF length(v_digits) <> 16 THEN
    RAISE EXCEPTION 'tarjeta_invalida: the destination card must have 16 digits' USING ERRCODE = '22023';
  END IF;
  IF v_ben.amount IS NULL OR v_ben.amount <= 0 THEN
    RAISE EXCEPTION 'monto_invalido: the beneficiary amount must be greater than zero' USING ERRCODE = '22023';
  END IF;
  v_amount := round(v_ben.amount, 2);
  IF v_amount <= 0 THEN
    RAISE EXCEPTION 'monto_invalido: the beneficiary amount must be greater than zero' USING ERRCODE = '22023';
  END IF;

  -- BIN guard: the destination card must belong to the rail being used (MLC 9225 / 9235 is never paid here).
  IF (v_service = 'clasica'  AND v_digits NOT LIKE '9760%')
     OR (v_service = 'tropical' AND v_digits NOT LIKE '9240%')
     OR (v_service = 'cuban_card' AND (v_digits LIKE '9760%' OR v_digits LIKE '9240%' OR v_digits LIKE '9225%' OR v_digits LIKE '9235%')) THEN
    RAISE EXCEPTION 'tarjeta_no_coincide_servicio: the destination card does not match the service %', v_service USING ERRCODE = '22023';
  END IF;

  v_currency := CASE WHEN v_service = 'cuban_card' THEN 'CUP' ELSE 'USD' END;
  IF nullif(btrim(v_ben.currency), '') IS NOT NULL AND upper(btrim(v_ben.currency)) <> v_currency THEN
    RAISE EXCEPTION 'moneda_no_coincide: % is paid in %, the beneficiary says %', v_service, v_currency, v_ben.currency USING ERRCODE = '22023';
  END IF;

  -- An attempt already exists for this beneficiary: never a second send.
  SELECT * INTO v_att FROM enzona_transfer_attempts WHERE operation_id = p_operation_id AND beneficiary_id = p_beneficiary_id FOR UPDATE;
  IF FOUND AND v_att.state = 'sent' THEN
    RETURN enzona_intento_json(v_att, 'ya_enviado');
  ELSIF FOUND AND v_att.state IN ('pending', 'uncertain') THEN
    RETURN enzona_intento_json(v_att, 'bloqueado');
  END IF;

  -- Sending card, among the cards linked to EnZona.
  IF v_currency = 'CUP' THEN
    v_kind := 'cup';
    SELECT c.id, c.enzona_account, c.enzona_card_uuid INTO v_card_id, v_acct, v_uuid
      FROM cup_cards c
     WHERE c.account_id = v_op.account_id AND c.active AND c.enzona_card_uuid IS NOT NULL
       AND c.daily_limit_cup - coalesce((SELECT sum(k.amount_cup) FROM cup_lot_consumptions k
                                          WHERE k.card_id = c.id AND k.cuba_day = cup_cuba_day(now()) AND k.kind <> 'ajuste'), 0) >= v_amount
     ORDER BY (c.id = v_op.cup_source_card_id) DESC, c.priority, c.created_at, c.id
     LIMIT 1;
  ELSE
    v_kind := 'usd';
    SELECT c.id, c.enzona_account, c.enzona_card_uuid INTO v_card_id, v_acct, v_uuid
      FROM usd_cards c
     WHERE c.account_id = v_op.account_id AND c.active AND c.enzona_card_uuid IS NOT NULL AND c.service = upper(v_service)
       AND c.monthly_limit_usd - coalesce((SELECT sum(k.amount_usd) FROM usd_lot_consumptions k
                                            WHERE k.card_id = c.id AND k.cuba_month = usd_cuba_month(now()) AND k.kind <> 'ajuste'), 0) >= v_amount
     ORDER BY c.priority, c.created_at, c.id
     LIMIT 1;
  END IF;
  IF v_card_id IS NULL THEN
    RAISE EXCEPTION 'sin_tarjeta_origen: no active % card linked to EnZona has room for % %', v_kind, v_amount, v_currency USING ERRCODE = '22023';
  END IF;

  -- The card that pays is the card whose inventory must be consumed: persist it on the operation so the
  -- completion starts its CUP consumption there (calculator_feed_operation passes it to cup_consumir).
  -- An earlier choice is replaced: the money left THIS card.
  IF v_kind = 'cup' AND v_op.cup_source_card_id IS DISTINCT FROM v_card_id THEN
    UPDATE remittance_operations SET cup_source_card_id = v_card_id WHERE id = p_operation_id;
    v_op.cup_source_card_id := v_card_id;
  END IF;

  v_ref := 'wc' || substr(md5(p_operation_id::text || ':' || p_beneficiary_id::text), 1, 22);

  IF v_att.id IS NULL THEN
    INSERT INTO enzona_transfer_attempts (account_id, operation_id, beneficiary_id, ref, service, source_card_kind, source_card_id,
                                          enzona_account, enzona_card_uuid, destination_last4, amount, currency, created_by)
    VALUES (v_op.account_id, p_operation_id, p_beneficiary_id, v_ref, v_service, v_kind, v_card_id,
            v_acct, v_uuid, right(v_digits, 4), v_amount, v_currency, auth.uid())
    RETURNING * INTO v_att;
    v_before := NULL;
  ELSE
    -- Retry after 'failed': SAME row and SAME ref, card / amount re-selected.
    v_before := jsonb_build_object('state', v_att.state, 'attempts', v_att.attempts, 'error_code', v_att.error_code);
    UPDATE enzona_transfer_attempts
       SET state = 'pending', attempts = attempts + 1, error_code = NULL, error_detail = NULL,
           service = v_service, source_card_kind = v_kind, source_card_id = v_card_id,
           enzona_account = v_acct, enzona_card_uuid = v_uuid, destination_last4 = right(v_digits, 4),
           amount = v_amount, currency = v_currency, created_by = coalesce(auth.uid(), created_by)
     WHERE id = v_att.id
    RETURNING * INTO v_att;
  END IF;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_op.account_id, 'enzona_transfer_attempts', v_att.id, 'state', 'human_enzona_prepare', wacrm_current_actor(), v_before,
          jsonb_build_object('state', 'pending', 'operation_id', p_operation_id, 'beneficiary_id', p_beneficiary_id, 'ref', v_att.ref,
                             'service', v_service, 'amount', v_amount, 'currency', v_currency, 'attempts', v_att.attempts,
                             'source_card_kind', v_kind, 'source_card_id', v_card_id, 'destination_last4', v_att.destination_last4));

  RETURN enzona_intento_json(v_att, 'enviar', v_digits, v_ben.phone);
END $function$;
