-- =====================================================================
-- 450 -- EnZona payouts: inventory cards linked to EnZona + transfer attempts + RPCs (staging first)
--
-- odd/tasks/enzona-payouts.md (T1). An admin pays a beneficiary (CUP / Clasica / Tropical) through the EnZona API from the
-- operations panel. The money-moving call lives in a server route; this migration only owns the DATA and the GUARDS:
--   * cup_cards / usd_cards: nullable enzona_account (the EnZona account name, one VPS service per account) and enzona_card_uuid
--     (the EnZona card id, 32 hex). Both null or both set; a card uuid is linked to at most one inventory card per table.
--   * enzona_transfer_attempts: ONE row per (operation, beneficiary), created BEFORE EnZona is called. The ref sent to EnZona is
--     deterministic (wc + md5 of operation:beneficiary) and the row keeps it for life, so a retry after 'failed' reuses the same ref
--     (EnZona deduplicates on it) and a second prepare on pending / uncertain / sent never yields a second send.
--     RLS: admin members SELECT only; there is no write policy, writes go through the SECURITY DEFINER RPCs below.
--   * crm_enzona_preparar_intento(operation, beneficiary): admin only; locks the operation; guards: status ready_to_transfer, not paid
--     through a third party, beneficiary vigente and of a supported service, 16-digit card, amount > 0, destination BIN matches the
--     service (Clasica 9760, Tropical 9240, CUP not 9760 / 9240 / 9225 / 9235), currency matches; picks the sending inventory card
--     (CUP: priority order with room in today's Cuba-day limit; USD: the card of the service, priority order, within its Cuba-month
--     limit) among the cards linked to EnZona. Returns {decision: enviar | bloqueado | ya_enviado, ...}.
--   * crm_enzona_registrar_resultado(attempt, state, error_code, detail): pending -> sent | uncertain | failed; uncertain -> sent.
--   * crm_enzona_registrar_captura(attempt, state, path): capture bookkeeping, only for a 'sent' attempt.
--   * crm_enzona_vincular_tarjeta(kind, card, enzona_account, enzona_card_uuid): link / unlink (null, null) an inventory card.
--   * remittance_admin_audit accepts four new actions: human_enzona_prepare, human_enzona_result, human_enzona_capture,
--     human_enzona_card_link (list = live staging constraint of 2026-12-04 + these four).
-- Machine prefixes of the refusals (SQLSTATE 22023 unless noted): estado_no_listo, pagado_por_tercero, servicio_no_soportado,
--   tarjeta_invalida, monto_invalido, tarjeta_no_coincide_servicio, moneda_no_coincide, sin_tarjeta_origen, transicion_invalida,
--   intento_no_enviado, estado_captura_invalido, tipo_invalido, enzona_uuid_invalido, enzona_cuenta_invalida,
--   enzona_datos_incompletos, enzona_tarjeta_ya_vinculada. Not admin: 42501. Unknown row: P0002.
-- Pre-450: new table, new functions, constraint widened; no existing function is replaced, so there are no md5 notes.
-- Grants: EXECUTE to authenticated and service_role (REVOKE FROM PUBLIC, anon). No BEGIN/COMMIT.
-- Guarded by supabase/staging/assertions/450_enzona_payouts.sql. ROLLBACK: ROLLBACK-450-enzona-payouts.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. Inventory cards linked to EnZona
-- ---------------------------------------------------------------------
ALTER TABLE public.cup_cards
  ADD COLUMN IF NOT EXISTS enzona_account   text,
  ADD COLUMN IF NOT EXISTS enzona_card_uuid text;
ALTER TABLE public.cup_cards
  ADD CONSTRAINT cup_cards_enzona_uuid_chk    CHECK (enzona_card_uuid ~ '^[0-9a-f]{32}$'),
  ADD CONSTRAINT cup_cards_enzona_account_chk CHECK (enzona_account ~ '^[a-z0-9_-]{2,32}$'),
  ADD CONSTRAINT cup_cards_enzona_pair_chk    CHECK ((enzona_account IS NULL) = (enzona_card_uuid IS NULL));
CREATE UNIQUE INDEX cup_cards_enzona_uuid_uidx ON public.cup_cards (enzona_card_uuid) WHERE enzona_card_uuid IS NOT NULL;

ALTER TABLE public.usd_cards
  ADD COLUMN IF NOT EXISTS enzona_account   text,
  ADD COLUMN IF NOT EXISTS enzona_card_uuid text;
ALTER TABLE public.usd_cards
  ADD CONSTRAINT usd_cards_enzona_uuid_chk    CHECK (enzona_card_uuid ~ '^[0-9a-f]{32}$'),
  ADD CONSTRAINT usd_cards_enzona_account_chk CHECK (enzona_account ~ '^[a-z0-9_-]{2,32}$'),
  ADD CONSTRAINT usd_cards_enzona_pair_chk    CHECK ((enzona_account IS NULL) = (enzona_card_uuid IS NULL));
CREATE UNIQUE INDEX usd_cards_enzona_uuid_uidx ON public.usd_cards (enzona_card_uuid) WHERE enzona_card_uuid IS NOT NULL;

-- ---------------------------------------------------------------------
-- 2. Audit actions
-- ---------------------------------------------------------------------
ALTER TABLE public.remittance_admin_audit DROP CONSTRAINT IF EXISTS remittance_admin_audit_action_chk;
ALTER TABLE public.remittance_admin_audit ADD CONSTRAINT remittance_admin_audit_action_chk CHECK (action = ANY (ARRAY[
  'automation_write_suppressed'::text, 'automation_completion_suppressed'::text, 'automation_revert_suppressed'::text,
  'human_correction'::text, 'human_reassignment'::text, 'human_deposit_verification'::text, 'human_forced_verification'::text,
  'human_delivery'::text, 'calculator_feed_failed'::text, 'calculator_pending_resolved'::text, 'human_beneficiary_added'::text,
  'automation_reparto_registered'::text, 'human_calculator_correction'::text, 'automation_cash_delivery_data_registered'::text,
  'automation_late_deposit_verification'::text, 'human_manual_close'::text, 'human_operation_deleted'::text,
  'automation_recharge_numbers_registered'::text, 'automation_combo_recipient_registered'::text, 'human_combo_cost_set'::text,
  'automation_visa_registered'::text, 'human_calculator_entry_deleted'::text, 'human_calculator_manual_added'::text,
  'automation_service_change'::text, 'automation_mixed_split'::text, 'agent_service_change'::text,
  'agent_mexico_recipient_registered'::text, 'agent_amount_change'::text, 'agent_operation_cancel'::text,
  'agent_operation_merge'::text, 'agent_recharge_number_removed'::text, 'agent_beneficiary_corrected'::text,
  'agent_deposit_move'::text, 'human_beneficiary_removed'::text, 'human_operation_created'::text, 'human_status_change'::text,
  'human_deposit_move'::text, 'human_deposit_release'::text, 'human_receipt_attached'::text, 'human_closed_operation_edit'::text,
  'migration_reseller_tag_added'::text, 'human_reseller_counter_reset'::text, 'human_reseller_adjustment'::text,
  'human_reseller_tag_added'::text, 'human_reseller_tag_removed'::text,
  'human_enzona_prepare'::text, 'human_enzona_result'::text, 'human_enzona_capture'::text, 'human_enzona_card_link'::text
]));

-- ---------------------------------------------------------------------
-- 3. enzona_transfer_attempts
-- ---------------------------------------------------------------------
-- operation / beneficiary FKs are NO ACTION on purpose: an operation or beneficiary that has an attempt (money may have moved)
-- cannot be deleted from under it. Deleting the whole account still cascades.
CREATE TABLE public.enzona_transfer_attempts (
  id                 uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id         uuid NOT NULL REFERENCES public.accounts(id) ON DELETE CASCADE,
  operation_id       uuid NOT NULL REFERENCES public.remittance_operations(id),
  beneficiary_id     uuid NOT NULL REFERENCES public.remittance_beneficiaries(id),
  ref                text NOT NULL CHECK (ref ~ '^[A-Za-z0-9][A-Za-z0-9_-]{5,63}$'),
  service            text CHECK (service IN ('cuban_card', 'clasica', 'tropical')),
  source_card_kind   text CHECK (source_card_kind IN ('cup', 'usd')),
  source_card_id     uuid NOT NULL,
  enzona_account     text NOT NULL,
  enzona_card_uuid   text NOT NULL,
  destination_last4  text NOT NULL,
  amount             numeric(14,2) NOT NULL CHECK (amount > 0),
  currency           text CHECK (currency IN ('CUP', 'USD')),
  state              text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'sent', 'uncertain', 'failed')),
  attempts           integer NOT NULL DEFAULT 1,
  error_code         text,
  error_detail       text,
  capture_state      text NOT NULL DEFAULT 'none' CHECK (capture_state IN ('none', 'pending', 'ok', 'failed')),
  capture_path       text,
  created_by         uuid,
  created_at         timestamptz NOT NULL DEFAULT now(),
  updated_at         timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT enzona_transfer_attempts_ref_uk UNIQUE (ref),
  CONSTRAINT enzona_transfer_attempts_op_ben_uk UNIQUE (operation_id, beneficiary_id)
);
CREATE INDEX enzona_transfer_attempts_operation_idx ON public.enzona_transfer_attempts (operation_id);
CREATE TRIGGER set_updated_at BEFORE UPDATE ON public.enzona_transfer_attempts FOR EACH ROW EXECUTE FUNCTION update_updated_at_column();

ALTER TABLE public.enzona_transfer_attempts ENABLE ROW LEVEL SECURITY;
CREATE POLICY enzona_transfer_attempts_select ON public.enzona_transfer_attempts FOR SELECT TO authenticated
  USING (is_account_member(account_id, 'admin'::account_role_enum));
REVOKE ALL ON public.enzona_transfer_attempts FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.enzona_transfer_attempts TO authenticated;

-- ---------------------------------------------------------------------
-- 4. Internal helper: the jsonb every RPC returns (not callable by clients)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.enzona_intento_json(p_row enzona_transfer_attempts, p_decision text, p_card text DEFAULT NULL, p_phone text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE sql
 IMMUTABLE
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'attempt_id', p_row.id, 'operation_id', p_row.operation_id, 'beneficiary_id', p_row.beneficiary_id, 'ref', p_row.ref,
    'decision', p_decision, 'state', p_row.state, 'attempts', p_row.attempts,
    'service', p_row.service, 'currency', p_row.currency, 'amount', p_row.amount,
    'destination_last4', p_row.destination_last4,
    'enzona_account', p_row.enzona_account, 'enzona_card_uuid', p_row.enzona_card_uuid,
    'source_card_kind', p_row.source_card_kind, 'source_card_id', p_row.source_card_id,
    'error_code', p_row.error_code, 'error_detail', p_row.error_detail,
    'capture_state', p_row.capture_state, 'capture_path', p_row.capture_path)
    -- The full destination card and phone only travel with the 'enviar' decision (the server route needs them to call EnZona).
    || CASE WHEN p_card IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('destination_card', p_card, 'phone', p_phone) END;
$function$;
REVOKE ALL ON FUNCTION public.enzona_intento_json(enzona_transfer_attempts, text, text, text) FROM PUBLIC, anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. crm_enzona_preparar_intento
-- ---------------------------------------------------------------------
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
     ORDER BY c.priority, c.created_at, c.id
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

-- ---------------------------------------------------------------------
-- 6. crm_enzona_registrar_resultado
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_enzona_registrar_resultado(p_attempt_id uuid, p_state text, p_error_code text DEFAULT NULL, p_detail text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_att enzona_transfer_attempts;
  v_old text;
BEGIN
  SELECT * INTO v_att FROM enzona_transfer_attempts WHERE id = p_attempt_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'attempt not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_att.account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can record an EnZona result' USING ERRCODE = '42501';
  END IF;
  v_old := v_att.state;
  IF NOT ((v_old = 'pending'   AND p_state IN ('sent', 'uncertain', 'failed'))
       OR (v_old = 'uncertain' AND p_state = 'sent')) THEN
    RAISE EXCEPTION 'transicion_invalida: % -> % is not allowed', v_old, coalesce(p_state, 'NULL') USING ERRCODE = '22023';
  END IF;

  UPDATE enzona_transfer_attempts
     SET state = p_state, error_code = left(nullif(btrim(p_error_code), ''), 100), error_detail = left(nullif(btrim(p_detail), ''), 2000)
   WHERE id = p_attempt_id
  RETURNING * INTO v_att;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_att.account_id, 'enzona_transfer_attempts', v_att.id, 'state', 'human_enzona_result', wacrm_current_actor(),
          jsonb_build_object('state', v_old),
          jsonb_build_object('state', p_state, 'error_code', v_att.error_code, 'ref', v_att.ref, 'operation_id', v_att.operation_id));

  RETURN enzona_intento_json(v_att, 'registrado');
END $function$;

-- ---------------------------------------------------------------------
-- 7. crm_enzona_registrar_captura
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_enzona_registrar_captura(p_attempt_id uuid, p_state text, p_path text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_att enzona_transfer_attempts;
  v_old text;
BEGIN
  SELECT * INTO v_att FROM enzona_transfer_attempts WHERE id = p_attempt_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'attempt not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_att.account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can record an EnZona capture' USING ERRCODE = '42501';
  END IF;
  IF p_state IS NULL OR p_state NOT IN ('pending', 'ok', 'failed') THEN
    RAISE EXCEPTION 'estado_captura_invalido: capture state must be pending, ok or failed' USING ERRCODE = '22023';
  END IF;
  IF v_att.state <> 'sent' THEN
    RAISE EXCEPTION 'intento_no_enviado: a capture only applies to a sent attempt (state %)', v_att.state USING ERRCODE = '22023';
  END IF;
  IF p_path IS NOT NULL AND length(p_path) > 500 THEN
    RAISE EXCEPTION 'estado_captura_invalido: the capture path is too long' USING ERRCODE = '22023';
  END IF;
  v_old := v_att.capture_state;

  UPDATE enzona_transfer_attempts
     SET capture_state = p_state, capture_path = coalesce(nullif(btrim(p_path), ''), capture_path)
   WHERE id = p_attempt_id
  RETURNING * INTO v_att;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_att.account_id, 'enzona_transfer_attempts', v_att.id, 'capture_state', 'human_enzona_capture', wacrm_current_actor(),
          jsonb_build_object('capture_state', v_old),
          jsonb_build_object('capture_state', p_state, 'capture_path', v_att.capture_path, 'operation_id', v_att.operation_id));

  RETURN enzona_intento_json(v_att, 'registrado');
END $function$;

-- ---------------------------------------------------------------------
-- 8. crm_enzona_vincular_tarjeta
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_enzona_vincular_tarjeta(p_kind text, p_card_id uuid, p_enzona_account text, p_enzona_card_uuid text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_acct_id uuid;
  v_before_a text;
  v_before_u text;
  v_acct    text := nullif(btrim(p_enzona_account), '');
  v_uuid    text := nullif(lower(btrim(p_enzona_card_uuid)), '');
  v_table   text;
BEGIN
  IF p_kind = 'cup' THEN
    SELECT account_id, enzona_account, enzona_card_uuid INTO v_acct_id, v_before_a, v_before_u FROM cup_cards WHERE id = p_card_id FOR UPDATE;
    v_table := 'cup_cards';
  ELSIF p_kind = 'usd' THEN
    SELECT account_id, enzona_account, enzona_card_uuid INTO v_acct_id, v_before_a, v_before_u FROM usd_cards WHERE id = p_card_id FOR UPDATE;
    v_table := 'usd_cards';
  ELSE
    RAISE EXCEPTION 'tipo_invalido: the card kind must be cup or usd' USING ERRCODE = '22023';
  END IF;
  IF v_acct_id IS NULL THEN
    RAISE EXCEPTION 'card not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_acct_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can link an inventory card to EnZona' USING ERRCODE = '42501';
  END IF;
  IF (v_acct IS NULL) <> (v_uuid IS NULL) THEN
    RAISE EXCEPTION 'enzona_datos_incompletos: send both the EnZona account and the card uuid, or neither to unlink' USING ERRCODE = '22023';
  END IF;
  IF v_uuid IS NOT NULL AND v_uuid !~ '^[0-9a-f]{32}$' THEN
    RAISE EXCEPTION 'enzona_uuid_invalido: the EnZona card uuid must be 32 hex characters' USING ERRCODE = '22023';
  END IF;
  IF v_acct IS NOT NULL AND v_acct !~ '^[a-z0-9_-]{2,32}$' THEN
    RAISE EXCEPTION 'enzona_cuenta_invalida: the EnZona account name must be 2 to 32 lowercase letters, digits, - or _' USING ERRCODE = '22023';
  END IF;

  BEGIN
    IF p_kind = 'cup' THEN
      UPDATE cup_cards SET enzona_account = v_acct, enzona_card_uuid = v_uuid WHERE id = p_card_id;
    ELSE
      UPDATE usd_cards SET enzona_account = v_acct, enzona_card_uuid = v_uuid WHERE id = p_card_id;
    END IF;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION 'enzona_tarjeta_ya_vinculada: that EnZona card is already linked to another inventory card' USING ERRCODE = '22023';
  END;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_acct_id, v_table, p_card_id, 'enzona_card_uuid', 'human_enzona_card_link', wacrm_current_actor(),
          jsonb_build_object('enzona_account', v_before_a, 'enzona_card_uuid', v_before_u),
          jsonb_build_object('enzona_account', v_acct, 'enzona_card_uuid', v_uuid));

  RETURN jsonb_build_object('kind', p_kind, 'card_id', p_card_id, 'enzona_account', v_acct, 'enzona_card_uuid', v_uuid, 'linked', v_uuid IS NOT NULL);
END $function$;

-- ---------------------------------------------------------------------
-- 9. Grants (same pattern as 428)
-- ---------------------------------------------------------------------
REVOKE ALL ON FUNCTION public.crm_enzona_preparar_intento(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_enzona_registrar_resultado(uuid, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_enzona_registrar_captura(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_enzona_vincular_tarjeta(text, uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_enzona_preparar_intento(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.crm_enzona_registrar_resultado(uuid, text, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.crm_enzona_registrar_captura(uuid, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.crm_enzona_vincular_tarjeta(text, uuid, text, text) TO authenticated, service_role;

COMMENT ON TABLE public.enzona_transfer_attempts IS '(450) One EnZona payout attempt per (operation, beneficiary), created before EnZona is called; ref is deterministic and kept for retries. Writes only through the crm_enzona_* RPCs.';
COMMENT ON FUNCTION public.crm_enzona_preparar_intento(uuid, uuid) IS
  '(450) Admin only. Guards + source card selection; returns {decision: enviar | bloqueado | ya_enviado, ref, ...}. The full destination card travels only with enviar.';
