-- =====================================================================
-- 428 — Delivery paid through a third party (CUP / Clasica / Tropical)
--
-- WHY
--   Sometimes the admin pays a CUP, Clasica or Tropical delivery through a third party instead of from
--   his own cards. The ledger always assumed the money left the admin's cards: Clasica / Tropical was
--   blocked when the cards had no balance (usd_inventory_insufficient), CUP consumed lots (or costed the
--   shortfall at the global rate), and the cost was a rate result, not what was really paid.
--
-- WHAT
--   * remittance_operations.pagado_por_tercero boolean NOT NULL DEFAULT false and costo_tercero_gyd
--     numeric NULL, tied by a CHECK: the mark needs a cost > 0, no mark means no cost.
--   * crm_entregar_operacion and crm_cerrar_operacion_manual gain p_por_tercero / p_costo_tercero_gyd
--     (old overloads dropped, same ACL). With the mark: single CUP / Clasica / Tropical part only,
--     cost > 0, no sending card, no usd_verificar_saldo; the mark and the cost are written in the SAME
--     UPDATE that completes the operation (the calculator feed trigger reads that row image) and go to
--     the audit row. Machine prefixes (22023): por_tercero_servicio_invalido, por_tercero_costo_invalido,
--     por_tercero_con_tarjeta_origen. p_por_tercero is tri-state: true marks, false clears a stored mark (the balance
--     block and the inventory apply again; a cost together with false is refused), NULL keeps the
--     stored mark and cost (a given cost replaces it), so a revert + re-complete feeds the same cost and
--     still consumes nothing.
--   * calculator_feed_operation: a marked operation takes nothing from the CUP / USD inventory (and
--     raises no alert), invertido_gyd = costo_tercero_gyd, retorno = facturado - cost, cost_gyd = cost.
--     A live line whose figures differ is voided and revived, like the combo cost.
--   * crm_corregir_tasas_entrada_calculadora refuses (por_tercero_sin_tasas) a marked operation's entry.
--
-- GUARD / IDEMPOTENT: ADD COLUMN IF NOT EXISTS, constraint added only when missing, functions by
--   CREATE OR REPLACE; the old overloads are dropped, so a second run fails on the DROP: use the ROLLBACK first.
-- ROLLBACK: ROLLBACK-428-pago-por-tercero.sql
-- =====================================================================

ALTER TABLE public.remittance_operations
  ADD COLUMN IF NOT EXISTS pagado_por_tercero boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS costo_tercero_gyd numeric;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'remittance_operations_tercero_costo_chk' AND conrelid = 'public.remittance_operations'::regclass) THEN
    ALTER TABLE public.remittance_operations
      ADD CONSTRAINT remittance_operations_tercero_costo_chk
      CHECK ((pagado_por_tercero AND coalesce(costo_tercero_gyd, 0) > 0) OR (NOT pagado_por_tercero AND costo_tercero_gyd IS NULL));
  END IF;
END $$;

DROP FUNCTION public.crm_entregar_operacion(uuid, jsonb, boolean, uuid);
DROP FUNCTION public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid);

CREATE OR REPLACE FUNCTION public.crm_entregar_operacion(p_operation_id uuid, p_evidence jsonb, p_notify boolean DEFAULT true, p_cup_source_card_id uuid DEFAULT NULL::uuid, p_por_tercero boolean DEFAULT NULL::boolean, p_costo_tercero_gyd numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id    uuid;
  v_deal_id       uuid;

  v_status_before text;
  v_status_after  text;
  v_completed_at  timestamptz;

  v_mode          text;
  v_wamid         text;
  v_path          text;
  v_n             int;
  v_nnull         int;
  v_sum           numeric;
  v_dest          numeric;
  v_cur           text;
  v_cur_ok        boolean;
  v_riel          text;
  v_req           numeric;
  v_dep           numeric;
  v_cov           boolean;
  v_forced        boolean := false;
  v_op_usd        remittance_operations;
  v_tercero       boolean;     -- (428) paid through a third party: this call says so, or the operation already carries the mark
  v_nserv         integer;
  v_serv          text;
BEGIN
  SELECT account_id, deal_id
    INTO v_account_id, v_deal_id
    FROM remittance_operations
   WHERE id = p_operation_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT is_account_member(v_account_id, 'agent'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to deliver this operation' USING ERRCODE = '42501';
  END IF;

  IF p_evidence IS NULL OR jsonb_typeof(p_evidence) <> 'object' THEN
    RAISE EXCEPTION 'evidence must be a JSON object' USING ERRCODE = '22023';
  END IF;

  -- (428) Paid through a third party: a positive real GYD cost is required and no CUP sending card applies (the admin's cards were not used).
  -- p_por_tercero is tri-state: true marks it, false clears a stored mark, NULL keeps what the row has (a given cost then replaces the stored one).
  IF p_por_tercero IS FALSE AND p_costo_tercero_gyd IS NOT NULL THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: a cost cannot be given together with clearing the third-party mark' USING ERRCODE = '22023';
  END IF;
  IF p_costo_tercero_gyd IS NOT NULL AND NOT (p_costo_tercero_gyd > 0 AND p_costo_tercero_gyd < 1e15) THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: the third-party cost in GYD must be greater than zero' USING ERRCODE = '22023';
  END IF;
  IF p_por_tercero IS TRUE THEN
    IF p_costo_tercero_gyd IS NULL THEN
      RAISE EXCEPTION 'por_tercero_costo_invalido: a delivery paid through a third party needs its real cost in GYD, greater than zero' USING ERRCODE = '22023';
    END IF;
    IF p_cup_source_card_id IS NOT NULL THEN
      RAISE EXCEPTION 'por_tercero_con_tarjeta_origen: a delivery paid through a third party uses no sending card' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- (257) The optional CUP sending card: one of this account's active cards, else refused before anything changes.
  PERFORM cup_validar_tarjeta_origen(v_account_id, p_cup_source_card_id);

  v_mode := p_evidence ->> 'mode';
  IF v_mode IS NULL OR v_mode NOT IN ('proof_sent', 'no_proof', 'skip_proof') THEN
    RAISE EXCEPTION 'evidence mode must be proof_sent, no_proof or skip_proof' USING ERRCODE = '22023';
  END IF;

  IF p_evidence ? 'wamid' AND (p_evidence -> 'wamid') IS DISTINCT FROM 'null'::jsonb THEN
    IF jsonb_typeof(p_evidence -> 'wamid') <> 'string' THEN
      RAISE EXCEPTION 'evidence wamid must be a string' USING ERRCODE = '22023';
    END IF;
    v_wamid := p_evidence ->> 'wamid';
    IF v_wamid = '' OR length(v_wamid) > 500 THEN
      RAISE EXCEPTION 'evidence wamid must be non-empty and at most 500 characters' USING ERRCODE = '22023';
    END IF;
  END IF;

  IF p_evidence ? 'path' AND (p_evidence -> 'path') IS DISTINCT FROM 'null'::jsonb THEN
    IF jsonb_typeof(p_evidence -> 'path') <> 'string' THEN
      RAISE EXCEPTION 'evidence path must be a string' USING ERRCODE = '22023';
    END IF;
    v_path := p_evidence ->> 'path';
    IF v_path = '' OR length(v_path) > 500 THEN
      RAISE EXCEPTION 'evidence path must be non-empty and at most 500 characters' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- (164) The ordering lock that stood here — a `FOR UPDATE` on the legacy
  -- deal row — was removed with the legacy table. It only serialized
  -- against retired n8n notes/value writes and touched no result.

  SELECT status
    INTO v_status_before
    FROM remittance_operations
   WHERE id = p_operation_id
     FOR UPDATE;

  IF v_status_before IS DISTINCT FROM 'ready_to_transfer' THEN
    RAISE EXCEPTION 'operation is not ready to transfer' USING ERRCODE = '22023';
  END IF;

  IF NOT crm_beneficiarios_completos(p_operation_id) THEN
    RAISE EXCEPTION 'beneficiary data is incomplete' USING ERRCODE = '22023';
  END IF;

  -- (331) A case in incident blocks delivery: a confirmed card-prefix conflict or an over-allocated
  -- case after a void. An operator resolves it with funding_case_resolver. The case is found through
  -- the conversation because an operation may still have case_id NULL (no allocation yet).
  IF EXISTS (SELECT 1 FROM funding_case fc
              WHERE fc.status = 'incident'
                AND fc.conversation_id = (SELECT o.conversation_id
                                            FROM remittance_operations o
                                           WHERE o.id = p_operation_id)) THEN
    RAISE EXCEPTION 'the funding case has a conflict: %',
      COALESCE((SELECT fc.note FROM funding_case fc
                 WHERE fc.status = 'incident'
                   AND fc.conversation_id = (SELECT o.conversation_id
                                               FROM remittance_operations o
                                              WHERE o.id = p_operation_id)
                 ORDER BY fc.opened_at DESC LIMIT 1), 'resolve it before delivering')
      USING ERRCODE = '22023';
  END IF;

  -- (329) No delivery with unverified money: the operation, or its mixed group as a whole, must be
  -- covered by consumed, unvoided MMG deposits. Over-funding is allowed in phase 1 and stays visible
  -- as a negative balance in cerebro_saldo_operacion.
  SELECT s.requerido, s.depositado, s.cubierto INTO v_req, v_dep, v_cov
    FROM cerebro_fondos_operacion(p_operation_id) s;
  IF coalesce(v_req, 0) <= 0 THEN
    RAISE EXCEPTION 'the operation has no source amount to fund' USING ERRCODE = '22023';
  END IF;
  -- (352) An admin's forced verification counts as verified funding (rule in the header). Evaluated only
  -- when the deposits do not already cover the scope, so a funded operation never pays for the audit lookup.
  IF NOT coalesce(v_cov, false) THEN
    v_forced := NOT EXISTS (
      SELECT 1
        FROM remittance_operations b
        JOIN remittance_operations m
          ON (b.mixed_group_id IS NOT NULL AND m.mixed_group_id = b.mixed_group_id AND m.status <> 'cancelled')
          OR (b.mixed_group_id IS NULL AND m.id = b.id)
       WHERE b.id = p_operation_id
         AND NOT EXISTS (
           SELECT 1
             FROM remittance_admin_audit a
            WHERE a.table_name = 'remittance_operations'
              AND a.row_id = m.id
              AND a.action = 'human_forced_verification'
              AND NOT EXISTS (
                SELECT 1
                  FROM remittance_admin_audit s
                 WHERE s.table_name = 'remittance_operations'
                   AND s.row_id = m.id
                   AND s.created_at > a.created_at
                   AND (s.action = 'human_deposit_verification'
                        OR s.after ->> 'status' IN ('deposit_verification', 'incident', 'cancelled')))));
  END IF;
  IF NOT coalesce(v_cov, false) AND NOT v_forced THEN
    RAISE EXCEPTION 'the operation has % GYD of verified funding but needs % GYD: verify the deposit before delivering',
      v_dep, v_req USING ERRCODE = '22023';
  END IF;

  -- (329) EVERY RAIL: the recipients' amounts must add up to what the operation sends. The gate only
  -- applies when every vigente recipient has an amount and all their currencies equal the destination
  -- currency (a null destination only accepts null currencies). Zelle compares whole dollars; the
  -- other rails compare cents. Yoandrys 2026-10-26: a 1,100 USD Zelle was delivered with 800 + 200.
  SELECT o.quoted_destination_amount, o.destination_currency
    INTO v_dest, v_cur
    FROM remittance_operations o WHERE o.id = p_operation_id;
  SELECT count(*),
         count(*) FILTER (WHERE b.amount IS NULL),
         coalesce(sum(b.amount), 0),
         coalesce(bool_and(b.currency IS NOT DISTINCT FROM v_cur), true)
    INTO v_n, v_nnull, v_sum, v_cur_ok
    FROM remittance_beneficiaries b
   WHERE b.operation_id = p_operation_id AND b.status = 'vigente';
  v_riel := cerebro_riel_op(p_operation_id);
  IF coalesce(v_dest, 0) > 0 AND v_n > 0 AND v_nnull = 0 AND v_cur_ok THEN
    IF (v_riel = 'zelle' AND round(v_sum) <> round(v_dest))
       OR (v_riel IS DISTINCT FROM 'zelle' AND round(v_sum, 2) <> round(v_dest, 2)) THEN
      RAISE EXCEPTION 'the recipients add up to % % but the operation sends % %: complete them before delivering',
        round(v_sum, 2)::text, coalesce(v_cur, ''), round(v_dest, 2)::text, coalesce(v_cur, '')
        USING ERRCODE = '22023';
    END IF;
  END IF;

  -- (143) With proof and 2+ current beneficiaries, every beneficiary needs
  -- its own proof (crm_registrar_prueba_beneficiario) before delivering.
  IF v_mode = 'proof_sent' AND crm_pruebas_faltantes(p_operation_id) > 0 THEN
    RAISE EXCEPTION 'every beneficiary needs its delivery proof before delivering (% missing)',
      crm_pruebas_faltantes(p_operation_id)
      USING ERRCODE = '22023';
  END IF;

  -- (356) Clasica / Tropical balance: when the account has an active USD card of a service this operation needs, the cards must cover it
  -- (22023 usd_inventory_insufficient:<SERVICE>:<missing>). Per OPERATION, like the feed that consumes it; an account without a card of
  -- that service is never blocked. After every older check so their refusals keep their order.
  SELECT * INTO v_op_usd FROM remittance_operations WHERE id = p_operation_id;
  -- (428) A third-party delivery (this call, or the mark an earlier completion left on the row) needs a single CUP / Clasica / Tropical part and
  -- skips the balance block: nothing is taken from the inventory (the feed skips it too).
  v_tercero := coalesce(p_por_tercero, v_op_usd.pagado_por_tercero);
  IF p_por_tercero IS NULL AND p_costo_tercero_gyd IS NOT NULL AND NOT v_op_usd.pagado_por_tercero THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: a cost was given but the operation is not marked as paid through a third party' USING ERRCODE = '22023';
  END IF;
  IF v_tercero THEN
    SELECT count(*), min(p.service) INTO v_nserv, v_serv
      FROM calculator_operation_parts(v_op_usd, calculator_rates_vigentes(v_account_id)) p;
    IF v_nserv <> 1 OR v_serv NOT IN ('CUP', 'CLASICA', 'TROPICAL') THEN
      RAISE EXCEPTION 'por_tercero_servicio_invalido: only a CUP, Clasica or Tropical delivery with a single service can be paid through a third party'
        USING ERRCODE = '22023';
    END IF;
  ELSE
    PERFORM usd_verificar_saldo(v_op_usd);
  END IF;

  -- (114) One statement: status, evidence, completed_at (the latter set
  -- automatically by trg_remittance_operations_touch, 040) all land in
  -- the same NEW row image the calculator feed trigger reads.
  UPDATE remittance_operations
     SET status = 'completed',
         -- (191) The panel's notify-customer choice, in the row image the notifier reads.
         customer_notice_muted_for = CASE WHEN p_notify THEN NULL ELSE 'completed' END,
         delivery_mode = v_mode,
         delivery_proof_wamid = v_wamid,
         delivery_proof_path = v_path,
         delivered_by = auth.uid(),
         -- (257) In the SAME statement, so the calculator feed (AFTER UPDATE OF status) sees the chosen card.
         cup_source_card_id = p_cup_source_card_id,
         -- (428) In the SAME statement too. NULL keeps the stored mark and cost (revert + re-complete keeps them), false clears them.
         pagado_por_tercero = coalesce(p_por_tercero, pagado_por_tercero),
         costo_tercero_gyd = CASE WHEN p_por_tercero IS FALSE THEN NULL
                                  ELSE coalesce(p_costo_tercero_gyd, costo_tercero_gyd) END
   WHERE id = p_operation_id
     AND status = 'ready_to_transfer'
  RETURNING status, completed_at INTO v_status_after, v_completed_at;

  IF v_status_after IS DISTINCT FROM 'completed' THEN
    RAISE EXCEPTION 'delivery did not complete the operation' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_delivery',
          wacrm_current_actor(),
          jsonb_build_object('status', 'ready_to_transfer'),
          jsonb_build_object('status', 'completed', 'evidence', p_evidence)
            || CASE WHEN p_cup_source_card_id IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('cup_source_card_id', p_cup_source_card_id) END
            -- (428) The third-party mark and the cost the admin paid are visible in the audit row.
            || CASE WHEN NOT v_tercero AND v_op_usd.pagado_por_tercero THEN jsonb_build_object('por_tercero', false)
                    WHEN NOT v_tercero THEN '{}'::jsonb
                    ELSE jsonb_build_object('por_tercero', true,
                           'costo_tercero_gyd', (SELECT o.costo_tercero_gyd FROM remittance_operations o WHERE o.id = p_operation_id)) END);

  RETURN jsonb_build_object('new_status', 'completed', 'completed_at', v_completed_at);
END $function$;

REVOKE ALL ON FUNCTION public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.crm_cerrar_operacion_manual(p_operation_id uuid, p_motivo text DEFAULT NULL::text, p_notify boolean DEFAULT false, p_delivery_method text DEFAULT NULL::text, p_cup_source_card_id uuid DEFAULT NULL::uuid, p_por_tercero boolean DEFAULT NULL::boolean, p_costo_tercero_gyd numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id    uuid;
  v_status_before text;
  v_service_before text;
  v_service_after text;
  v_completed_at  timestamptz;
  v_motivo        text := coalesce(nullif(btrim(p_motivo), ''), 'Closed manually from the panel');
  v_op_usd        remittance_operations;
  v_tercero       boolean;     -- (428) paid through a third party: this call says so, or the operation already carries the mark
  v_nserv         integer;
  v_serv          text;
BEGIN
  SELECT account_id, status, service_type INTO v_account_id, v_status_before, v_service_before
    FROM remittance_operations WHERE id = p_operation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can close an operation manually' USING ERRCODE = '42501';
  END IF;
  -- (191) No typed reason any more: the fixed note above is audited unless one is given.
  IF length(v_motivo) > 500 THEN
    RAISE EXCEPTION 'the reason must be at most 500 characters' USING ERRCODE = '22023';
  END IF;
  -- (428) Paid through a third party: a positive real GYD cost is required and no CUP sending card applies (the admin's cards were not used).
  -- p_por_tercero is tri-state: true marks it, false clears a stored mark, NULL keeps what the row has (a given cost then replaces the stored one).
  IF p_por_tercero IS FALSE AND p_costo_tercero_gyd IS NOT NULL THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: a cost cannot be given together with clearing the third-party mark' USING ERRCODE = '22023';
  END IF;
  IF p_costo_tercero_gyd IS NOT NULL AND NOT (p_costo_tercero_gyd > 0 AND p_costo_tercero_gyd < 1e15) THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: the third-party cost in GYD must be greater than zero' USING ERRCODE = '22023';
  END IF;
  IF p_por_tercero IS TRUE THEN
    IF p_costo_tercero_gyd IS NULL THEN
      RAISE EXCEPTION 'por_tercero_costo_invalido: a delivery paid through a third party needs its real cost in GYD, greater than zero' USING ERRCODE = '22023';
    END IF;
    IF p_cup_source_card_id IS NOT NULL THEN
      RAISE EXCEPTION 'por_tercero_con_tarjeta_origen: a delivery paid through a third party uses no sending card' USING ERRCODE = '22023';
    END IF;
  END IF;

  -- (257) The optional CUP sending card: one of this account's active cards, else refused before anything changes.
  PERFORM cup_validar_tarjeta_origen(v_account_id, p_cup_source_card_id);
  -- (196) The service chosen in the panel when the remesa has no beneficiary, so the calculator can price it.
  IF p_delivery_method IS NOT NULL THEN
    IF p_delivery_method NOT IN ('cuban_card', 'zelle', 'clasica', 'tropical', 'efectivo_usd', 'recarga', 'combo', 'visa', 'saldo') THEN
      RAISE EXCEPTION 'unknown service: %', p_delivery_method USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = p_operation_id AND b.status = 'vigente') THEN
      RAISE EXCEPTION 'this remesa already has a beneficiary: its service comes from it' USING ERRCODE = '22023';
    END IF;
  END IF;
  IF v_status_before NOT IN ('ready_to_transfer', 'transferring') THEN
    RAISE EXCEPTION 'only a verified operation can be closed manually (status %)', v_status_before USING ERRCODE = '22023';
  END IF;

  -- (249) The chosen service IS the operation's service, as in _cambiar_servicio_core (222): a remesa rail makes a remesa.
  v_service_after := CASE WHEN p_delivery_method IS NULL THEN v_service_before
                          WHEN p_delivery_method IN ('recarga', 'combo', 'visa', 'saldo') THEN p_delivery_method
                          ELSE 'remesa' END;

  -- (356) Clasica / Tropical balance, on the operation as the UPDATE below will leave it (the service chosen in the panel counts).
  -- 22023 usd_inventory_insufficient:<SERVICE>:<missing> when an active USD card of the service cannot cover it; no card = no block.
  SELECT * INTO v_op_usd FROM remittance_operations WHERE id = p_operation_id;
  v_op_usd.delivery_method := CASE WHEN p_delivery_method IN ('recarga', 'combo', 'visa', 'saldo') THEN v_op_usd.delivery_method
                                   ELSE coalesce(p_delivery_method, v_op_usd.delivery_method) END;
  v_op_usd.service_type := v_service_after;
  -- (428) A third-party close (this call, or the mark an earlier completion left on the row) needs a single CUP / Clasica / Tropical part, as the
  -- UPDATE below will leave the operation, and skips the balance block: nothing is taken from the inventory (the feed skips it too).
  v_tercero := coalesce(p_por_tercero, v_op_usd.pagado_por_tercero);
  IF p_por_tercero IS NULL AND p_costo_tercero_gyd IS NOT NULL AND NOT v_op_usd.pagado_por_tercero THEN
    RAISE EXCEPTION 'por_tercero_costo_invalido: a cost was given but the operation is not marked as paid through a third party' USING ERRCODE = '22023';
  END IF;
  IF v_tercero THEN
    SELECT count(*), min(p.service) INTO v_nserv, v_serv
      FROM calculator_operation_parts(v_op_usd, calculator_rates_vigentes(v_account_id)) p;
    IF v_nserv <> 1 OR v_serv NOT IN ('CUP', 'CLASICA', 'TROPICAL') THEN
      RAISE EXCEPTION 'por_tercero_servicio_invalido: only a CUP, Clasica or Tropical operation with a single service can be paid through a third party'
        USING ERRCODE = '22023';
    END IF;
  ELSE
    PERFORM usd_verificar_saldo(v_op_usd);
  END IF;

  -- One statement, like crm_entregar_operacion: completed_at (040) and the calculator feed read this row image.
  UPDATE remittance_operations
     SET status = 'completed', delivery_mode = 'closed_manually', delivered_by = auth.uid(),
         -- (196) In the same UPDATE, so the calculator feed (AFTER UPDATE OF status) sees the service.
         -- (200) 'recarga' is a kind of operation, not a delivery method: it sets service_type. (208) So is 'combo'. (213) And 'visa'. (223) And 'saldo'.
         delivery_method = CASE WHEN p_delivery_method IN ('recarga', 'combo', 'visa', 'saldo') THEN delivery_method ELSE coalesce(p_delivery_method, delivery_method) END,
         service_type = v_service_after,
         -- (249) A combo cost belongs to a combo only.
         combo_costo_gyd = CASE WHEN v_service_after = 'combo' THEN combo_costo_gyd END,
         -- (191) Silent by default (p_notify false); the bell on the panel can turn the notice on.
         customer_notice_muted_for = CASE WHEN p_notify THEN NULL ELSE 'completed' END,
         -- (257) In the SAME statement, so the calculator feed (AFTER UPDATE OF status) sees the chosen card.
         cup_source_card_id = p_cup_source_card_id,
         -- (428) In the SAME statement too. NULL keeps the stored mark and cost (revert + re-complete keeps them), false clears them.
         pagado_por_tercero = coalesce(p_por_tercero, pagado_por_tercero),
         costo_tercero_gyd = CASE WHEN p_por_tercero IS FALSE THEN NULL
                                  ELSE coalesce(p_costo_tercero_gyd, costo_tercero_gyd) END
   WHERE id = p_operation_id
  RETURNING completed_at INTO v_completed_at;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_manual_close', wacrm_current_actor(),
          v_motivo, jsonb_build_object('status', v_status_before),
          jsonb_build_object('status', 'completed', 'delivery_mode', 'closed_manually', 'notify', p_notify)
            || CASE WHEN p_delivery_method IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('delivery_method', p_delivery_method) END
            || CASE WHEN p_cup_source_card_id IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('cup_source_card_id', p_cup_source_card_id) END
            -- (249) A change of service is visible in the audit row.
            || CASE WHEN v_service_after IS DISTINCT FROM v_service_before
                    THEN jsonb_build_object('service_type', v_service_after, 'service_type_before', v_service_before)
                    ELSE '{}'::jsonb END
            -- (428) The third-party mark and the cost the admin paid are visible in the audit row.
            || CASE WHEN NOT v_tercero AND v_op_usd.pagado_por_tercero THEN jsonb_build_object('por_tercero', false)
                    WHEN NOT v_tercero THEN '{}'::jsonb
                    ELSE jsonb_build_object('por_tercero', true,
                           'costo_tercero_gyd', (SELECT o.costo_tercero_gyd FROM remittance_operations o WHERE o.id = p_operation_id)) END);

  RETURN jsonb_build_object('new_status', 'completed', 'completed_at', v_completed_at);
END $function$;

REVOKE ALL ON FUNCTION public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.calculator_feed_operation(p_operation_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op        remittance_operations;
  v_rates     calculator_rate_versions;
  v_sell      numeric;
  v_zrate     numeric;
  v_part      record;
  v_missing   text[];
  v_basis     numeric;
  v_amount    numeric;
  v_facturado numeric;
  v_invertido numeric;
  v_currency  text;
  v_customer  text;
  v_entry_id  uuid;
  v_first_id  uuid;
  v_cup_rate  numeric;   -- (240) CUP chat line: the rate the consumed lots cost, combined with the global rate for any shortfall
  v_cup_done  boolean;   -- (240) CUP was taken from the inventory for this part and still has to be linked to its entry
  v_inv       record;
  v_rcost     numeric;   -- (242) USDT cost of ONE recharge of this line, by its promotion tier
  v_usd_done  boolean;   -- (356) Clasica / Tropical USD was taken from the inventory for this part and still has to be linked to its entry
  v_usd_inv   record;
  v_tercero   boolean;   -- (428) this operation was paid through a third party: no inventory, its real cost is the investment
BEGIN
  SELECT * INTO v_op FROM remittance_operations WHERE id = p_operation_id;
  IF NOT FOUND OR v_op.status <> 'completed' THEN
    RETURN NULL;
  END IF;

  IF v_op.quoted_source_amount IS NULL OR v_op.quoted_source_amount <= 0 THEN
    RETURN NULL;
  END IF;

  v_rates := calculator_rates_vigentes(v_op.account_id);
  v_tercero := v_op.pagado_por_tercero;
  -- (215) The Zelle sale rate is the tier of the deposit's TOTAL (also for a part of a split deposit).
  SELECT z.tasa INTO v_zrate FROM cerebro_zelle_cotizar_op(v_op.id, v_op.quoted_source_amount) z;

  SELECT c.name INTO v_customer
    FROM conversations conv JOIN contacts c ON c.id = conv.contact_id
   WHERE conv.id = v_op.conversation_id;

  FOR v_part IN SELECT * FROM calculator_operation_parts(v_op, v_rates) LOOP
    v_basis     := v_part.basis;
    v_amount    := NULL;
    v_facturado := NULL;
    v_invertido := NULL;
    v_cup_rate  := NULL;
    v_cup_done  := false;
    v_usd_done  := false;
    v_missing   := calculator_missing_rates(v_part.service, v_rates) || coalesce(v_part.missing, ARRAY[]::text[]);
    -- (199) a recharge whose deposit matches no recharge price cannot be priced
    IF v_part.service = 'RECARGA' AND cerebro_recarga_precio(v_basis) IS NULL THEN
      v_missing := v_missing || ARRAY['recargaPrecioGyd'];
    END IF;
    -- (223) a mobile balance whose deposit is not a whole number of packages cannot be priced: no silent rounding
    IF v_part.service = 'SALDO_MOVIL' AND cerebro_saldo_paquetes(v_basis) IS NULL THEN
      v_missing := v_missing || ARRAY['saldoPaquetes'];
    END IF;
    -- (209) a combo whose cost the admin has not entered yet stays pending
    IF v_part.service = 'COMBO' AND v_op.combo_costo_gyd IS NULL THEN
      v_missing := v_missing || ARRAY['comboCosto'];
    END IF;
    v_currency  := CASE WHEN v_part.service = 'CUP' THEN 'CUP' WHEN v_part.service IN ('RECARGA', 'SALDO_MOVIL') THEN 'REC'
                        WHEN v_part.service IN ('COMBO', 'VISA') THEN 'GYD' ELSE 'USD' END;
    -- (193) The sale rate of the line: a cash dollar sells at efectivo_usd_gyd; every other USD service at
    -- usdt_sell_gyd. The cost (usdt_buy_gyd) is shared. Snapshotted in usdt_sell_gyd (= the sale rate used).
    v_sell      := CASE WHEN v_part.service = 'EFECTIVO' THEN v_rates.efectivo_usd_gyd
                        -- (199) a recharge sells at the price its deposit pays (198 cerebro_recarga_precio)
                        WHEN v_part.service = 'RECARGA' THEN cerebro_recarga_precio(v_basis)
                        -- (223) a mobile balance sells at the package price (cerebro_saldo_precio)
                        WHEN v_part.service = 'SALDO_MOVIL' THEN cerebro_saldo_precio()
                        -- (215) Zelle: tiered (still pending while the calculator has no sell rate); Clasica, Tropical and the rest keep usdt_sell_gyd
                        WHEN v_part.service = 'ZELLE' AND v_rates.usdt_sell_gyd IS NOT NULL THEN coalesce(v_zrate, v_rates.usdt_sell_gyd)
                        ELSE v_rates.usdt_sell_gyd END;

    -- (242) A recharge is costed by the promotion tier of its price: the precio_recarga row the price belongs to (min_cup 500 = "starts
    -- at 500 CUP", 5,200 GYD; min_cup 600 = 6,200 GYD). The 500 tier takes recarga_costo_usdt_500; every other tier (600 and any
    -- future one) and a 500 tier whose rate is not set yet keep recarga_costo_usdt, i.e. the behaviour before 242.
    v_rcost := v_rates.recarga_costo_usdt;
    IF v_part.service = 'RECARGA' AND v_rates.recarga_costo_usdt_500 IS NOT NULL
       AND (SELECT min(r.min_cup) FROM precio_recarga r WHERE r.precio_gyd = v_sell) = 500 THEN
      v_rcost := v_rates.recarga_costo_usdt_500;
    END IF;

    IF v_part.service = 'COMBO' THEN
      -- (209) facturado = the verified deposit (GYD), invertido = the cost entered on the operation.
      IF v_basis IS NOT NULL AND v_basis > 0 AND coalesce(array_length(v_missing, 1), 0) = 0 THEN
        v_amount    := v_basis;
        v_facturado := v_basis;
        v_invertido := v_op.combo_costo_gyd;
      END IF;
    ELSIF v_part.service = 'VISA' THEN
      -- (213) facturado = the verified deposit (GYD), invertido = 0 (owner: all of it is profit). No rate, never pending.
      IF v_basis IS NOT NULL AND v_basis > 0 AND coalesce(array_length(v_missing, 1), 0) = 0 THEN
        v_amount    := v_basis;
        v_facturado := v_basis;
        v_invertido := 0;
      END IF;
    ELSIF v_basis IS NOT NULL AND coalesce(array_length(v_missing, 1), 0) = 0 THEN
      v_amount    := calculator_amount_from_basis(v_part.service, v_basis, v_rates.cup_global_rate, v_sell);
      v_facturado := calculator_facturado(v_part.service, v_amount, v_rates.cup_global_rate, v_sell);
      -- (235) facturado is the money that came in for this line (its GYD share of the operation: v_basis), not delivered units x price.
      -- The rounding leftover of a dollar rail (deposit - floor(deposit / price) x price, always below one price unit) is therefore
      -- billed and, since invertido (what the delivery costs) is untouched, lands in retorno. Where facturado already was the deposit
      -- (CUP, recarga, saldo: amount x price = basis exactly) nothing changes. A line still pending keeps NULL.
      IF v_facturado IS NOT NULL THEN
        v_facturado := v_basis;
      END IF;
      v_invertido := CASE WHEN v_part.service = 'RECARGA'
                          -- (199) units x USDT cost per recharge x USDT buy rate (the guide's "rec promo" line); (242) cost by tier
                          THEN v_amount * v_rcost * v_rates.usdt_buy_gyd
                          -- (223) packages x USDT cost per package x USDT buy rate
                          WHEN v_part.service = 'SALDO_MOVIL' THEN v_amount * v_rates.saldo_costo_usdt * v_rates.usdt_buy_gyd
                          ELSE calculator_invertido(v_part.service, v_amount, v_rates.usdt_sell_cup, v_rates.usdt_buy_gyd) END;
    END IF;

    IF v_basis IS NULL AND coalesce(array_length(v_missing, 1), 0) = 0 THEN
      v_missing := ARRAY['beneficiaryAmounts'];
    END IF;

    IF v_amount IS NULL OR v_amount <= 0 THEN
      v_amount := v_part.placeholder_amount;
      v_facturado := NULL;
      v_invertido := NULL;
      IF coalesce(array_length(v_missing, 1), 0) = 0 THEN
        v_missing := ARRAY['beneficiaryAmounts'];
      END IF;
    END IF;

    -- (223) The amount of a mobile balance line is the saldo itself (packages x saldo per package) in 'SM'; without an exact
    -- package count there is no saldo to show, so the raw deposit stays, labelled GYD (never SM). facturado/invertido
    -- above were already computed from the package count.
    IF v_part.service = 'SALDO_MOVIL' THEN
      IF cerebro_saldo_paquetes(v_basis) IS NOT NULL THEN
        v_amount   := cerebro_saldo_paquetes(v_basis) * cerebro_saldo_unidad();
        v_currency := 'SM';
      ELSE
        v_currency := 'GYD';
      END IF;
    END IF;

    -- (428) A third-party line: the admin paid someone else, so the investment is the real cost typed at completion, whatever the rates say.
    IF v_tercero AND v_part.service IN ('CUP', 'CLASICA', 'TROPICAL') AND v_facturado IS NOT NULL THEN
      v_invertido := v_op.costo_tercero_gyd;
    END IF;

    -- (209) The cost of a combo is entered by hand and can change. Completed lines are append-only (149), so a live COMBO
    -- line whose figures differ is VOIDED here (figures untouched) and the upsert below revives that row with the new
    -- ones, the way a reverted-then-completed operation is re-fed. Identical figures: nothing is touched (idempotent).
    IF v_part.service = 'COMBO' THEN
      UPDATE remittance_calculator_entries e
         SET status = 'void', voided_at = clock_timestamp(), void_reason = 'combo cost or deposit changed; re-fed'
       WHERE e.account_id = v_op.account_id AND e.operation_id = v_op.id AND e.source = 'completed_operation'
         AND e.service = 'COMBO' AND e.status <> 'void'
         AND (e.status IS DISTINCT FROM CASE WHEN coalesce(array_length(v_missing, 1), 0) = 0 THEN 'completed' ELSE 'verified_pending' END
              OR e.amount IS DISTINCT FROM v_amount OR e.facturado_gyd IS DISTINCT FROM v_facturado
              OR e.invertido_gyd IS DISTINCT FROM v_invertido OR e.basis_gyd IS DISTINCT FROM v_basis);
    END IF;

    -- (428) The cost of a third-party line is fixed when the operation is completed. Like the combo above, a live line whose figures differ
    -- is VOIDED here and the upsert below revives that row with the new ones (a plain re-feed with the same figures touches nothing).
    IF v_tercero AND v_part.service IN ('CUP', 'CLASICA', 'TROPICAL') THEN
      UPDATE remittance_calculator_entries e
         SET status = 'void', voided_at = clock_timestamp(), void_reason = 'third-party cost or deposit changed; re-fed'
       WHERE e.account_id = v_op.account_id AND e.operation_id = v_op.id AND e.source = 'completed_operation'
         AND e.service = v_part.service AND e.status <> 'void'
         AND (e.status IS DISTINCT FROM CASE WHEN coalesce(array_length(v_missing, 1), 0) = 0 THEN 'completed' ELSE 'verified_pending' END
              OR e.amount IS DISTINCT FROM v_amount OR e.facturado_gyd IS DISTINCT FROM v_facturado
              OR e.invertido_gyd IS DISTINCT FROM v_invertido OR e.basis_gyd IS DISTINCT FROM v_basis);
    END IF;

    -- (240) CUP inventory. A CUP chat line that is about to be WRITTEN (no live or deliberately deleted row exists for this
    -- operation: a fresh insert or the revival of a void row) and is fully priced takes its CUP from the owner's sending cards
    -- (cup_consumir: cards by priority, lots FIFO, daily limit per Cuba day, split across cards). The line's cup_rate becomes
    -- amount / (consumed / lot-rate + shortfall / global usdt_sell_cup), so invertido = amount / cup_rate * usdt_buy_gyd is
    -- exactly what that CUP cost. Consumption happens BEFORE the insert so no completed row is ever updated (149 guard untouched)
    -- and is linked to the entry right after it. A re-feed of a live line never gets here (no double consumption). Any failure
    -- of the inventory part is caught HERE (its own subtransaction rolls back what it did): the line keeps the global rate and a
    -- notification is raised, so the feed (and the delivery behind it) is never aborted and an inventory failure is never silent.
    IF v_part.service = 'CUP' AND coalesce(array_length(v_missing, 1), 0) = 0 AND v_facturado IS NOT NULL AND v_amount > 0
       AND NOT v_tercero   -- (428) a third party paid it: nothing comes out of the CUP inventory and no alert is raised
       AND NOT EXISTS (SELECT 1 FROM remittance_calculator_entries e
                        WHERE e.account_id = v_op.account_id AND e.operation_id = v_op.id AND e.source = 'completed_operation'
                          AND e.service = 'CUP' AND (e.status <> 'void' OR e.deleted_at IS NOT NULL))
    THEN
      v_cup_done := true;
      BEGIN
        SELECT * INTO v_inv
          FROM cup_consumir(v_op.account_id, v_amount, NULL, v_op.id, coalesce(v_op.completed_at, clock_timestamp()),
                            cup_cuba_day(coalesce(v_op.completed_at, clock_timestamp())),
                            -- (257) the sending card the operator chose when completing the operation (NULL = by priority)
                            v_op.cup_source_card_id);
        IF v_inv.missing_cup > 0 THEN
          PERFORM cup_alertar(v_op.account_id, v_op.id, 'Inventario CUP insuficiente',
            format('La operacion de %s no se cubrio por completo con el inventario CUP: faltan %s CUP (limite diario o saldo agotado). '
                   'Esa parte usa la tasa global. Revise las tarjetas y lotes en Inventario CUP.',
                   coalesce(v_customer, 'un cliente'), to_char(v_inv.missing_cup, 'FM999G999G999G990')));
        END IF;
        IF v_inv.consumed_cup > 0 THEN
          v_cup_rate  := v_amount / (v_inv.consumed_cup / v_inv.effective_rate + v_inv.missing_cup / v_rates.usdt_sell_cup);
          v_invertido := calculator_invertido('CUP', v_amount, v_cup_rate, v_rates.usdt_buy_gyd);
        END IF;
      EXCEPTION WHEN OTHERS THEN
        v_cup_rate := NULL;
        v_cup_done := false;
        PERFORM cup_alertar(v_op.account_id, v_op.id, 'Error en el inventario CUP',
          format('No se pudo descontar el inventario CUP de la operacion de %s (%s). La linea quedo con la tasa global; revise el inventario.',
                 coalesce(v_customer, 'un cliente'), left(SQLERRM, 200)));
      END;
    END IF;

    -- (356) Clasica / Tropical USD inventory. Same shape as the CUP block above: a priced Clasica / Tropical line about to be WRITTEN
    -- (no live or deliberately deleted row exists for this operation + service) takes its USD from the owner's cards of that service
    -- (usd_consumir: cards by priority, lots FIFO, split across cards). invertido = (USDT those lots cost + any shortfall at par) x
    -- usdt_buy_gyd, so retorno follows; a shortfall (only possible when the hard block was bypassed) is billed at par exactly as before
    -- and raises a notification. Only when the account HAS an active card of the service: otherwise today's cost is untouched. A Mexico
    -- operation (priced as CLASICA) never takes from the cards. Any failure is caught HERE (its own subtransaction rolls back what it did):
    -- the line keeps today's cost and an alert is raised, so the feed is never aborted and a failure is never silent.
    IF v_part.service IN ('CLASICA', 'TROPICAL') AND coalesce(array_length(v_missing, 1), 0) = 0 AND v_facturado IS NOT NULL AND v_amount > 0
       AND EXISTS (SELECT 1 FROM usd_cards c WHERE c.account_id = v_op.account_id AND c.service = v_part.service AND c.active)
       AND NOT usd_operacion_es_mexico(v_op.id, v_op.service_type)
       AND NOT v_tercero   -- (428) a third party paid it: nothing comes out of the USD inventory and no alert is raised
       AND NOT EXISTS (SELECT 1 FROM remittance_calculator_entries e
                        WHERE e.account_id = v_op.account_id AND e.operation_id = v_op.id AND e.source = 'completed_operation'
                          AND e.service = v_part.service AND (e.status <> 'void' OR e.deleted_at IS NOT NULL))
    THEN
      v_usd_done := true;
      BEGIN
        SELECT * INTO v_usd_inv
          FROM usd_consumir(v_op.account_id, v_part.service, v_amount, NULL, v_op.id, coalesce(v_op.completed_at, clock_timestamp()), 'operacion');
        IF v_usd_inv.missing_usd > 0 THEN
          PERFORM usd_alertar(v_op.account_id, v_op.id, 'Inventario Clasica/Tropical insuficiente',
            format('La operacion de %s no se cubrio por completo con el inventario %s: faltan %s USD (saldo agotado). '
                   'Esa parte se costea a la tasa global. Revise las tarjetas y lotes en Inventario.',
                   coalesce(v_customer, 'un cliente'), v_part.service, to_char(v_usd_inv.missing_usd, 'FM999G999G999G990')));
        END IF;
        v_invertido := (coalesce(v_usd_inv.invested_usdt, 0) + v_usd_inv.missing_usd) * v_rates.usdt_buy_gyd;
      EXCEPTION WHEN OTHERS THEN
        v_usd_done := false;
        PERFORM usd_alertar(v_op.account_id, v_op.id, 'Error en el inventario Clasica/Tropical',
          format('No se pudo descontar el inventario %s de la operacion de %s (%s). La linea quedo con el costo global; revise el inventario.',
                 v_part.service, coalesce(v_customer, 'un cliente'), left(SQLERRM, 200)));
      END;
    END IF;

    INSERT INTO remittance_calculator_entries (
      account_id, source, status, operation_id, entry_date, customer_name,
      service, amount, amount_currency, basis_gyd,
      cup_global_rate, cup_rate, usdt_buy_gyd, usdt_sell_gyd, rate_version_id,
      facturado_gyd, invertido_gyd, retorno_gyd,
      missing_inputs, delivery_mode, actor_user_id, completed_at, cost_gyd, sale_gyd
    ) VALUES (
      v_op.account_id, 'completed_operation',
      CASE WHEN coalesce(array_length(v_missing, 1), 0) = 0 THEN 'completed' ELSE 'verified_pending' END,
      v_op.id, coalesce(v_op.completed_at, clock_timestamp())::date, v_customer,
      v_part.service, v_amount, v_currency, v_basis,
      -- (199) A RECARGA line reads like a manual "rec promo" one: cup_rate = USDT rate, cost_gyd = USDT cost, sale_gyd = price.
      -- (209) A COMBO line snapshots no rate (it does not depend on them). (213) Nor does a VISA line.
      CASE WHEN v_part.service IN ('COMBO', 'VISA') THEN NULL ELSE v_rates.cup_global_rate END,
      CASE WHEN v_part.service IN ('COMBO', 'VISA') THEN NULL
           WHEN v_part.service IN ('RECARGA', 'SALDO_MOVIL') THEN v_rates.usdt_buy_gyd
           -- (240) a CUP line taken from the inventory snapshots the combined lot rate
           WHEN v_part.service = 'CUP' AND v_cup_rate IS NOT NULL THEN v_cup_rate ELSE v_rates.usdt_sell_cup END,
      CASE WHEN v_part.service IN ('COMBO', 'VISA') THEN NULL ELSE v_rates.usdt_buy_gyd END,
      CASE WHEN v_part.service IN ('COMBO', 'VISA') THEN NULL ELSE v_sell END, v_rates.id,
      v_facturado, v_invertido,
      CASE WHEN v_facturado IS NULL THEN NULL ELSE v_facturado - v_invertido END,
      nullif(v_missing, ARRAY[]::text[]), v_op.delivery_mode, v_op.delivered_by,
      coalesce(v_op.completed_at, clock_timestamp()),
      CASE WHEN v_part.service = 'RECARGA' THEN v_rcost
           WHEN v_part.service = 'SALDO_MOVIL' THEN v_rates.saldo_costo_usdt
           WHEN v_part.service = 'COMBO' THEN v_op.combo_costo_gyd
           -- (428) a third-party line records the real cost it was paid with
           WHEN v_tercero AND v_part.service IN ('CUP', 'CLASICA', 'TROPICAL') THEN v_op.costo_tercero_gyd
           WHEN v_part.service = 'VISA' THEN 0 END,
      CASE WHEN v_part.service IN ('RECARGA', 'SALDO_MOVIL') THEN v_sell
           WHEN v_part.service IN ('COMBO', 'VISA') THEN v_facturado END
    )
    ON CONFLICT (account_id, operation_id, service) WHERE source = 'completed_operation'
    DO UPDATE SET
      status          = EXCLUDED.status,
      entry_date      = EXCLUDED.entry_date,
      customer_name   = EXCLUDED.customer_name,
      amount          = EXCLUDED.amount,
      amount_currency = EXCLUDED.amount_currency,
      basis_gyd       = EXCLUDED.basis_gyd,
      cup_global_rate = EXCLUDED.cup_global_rate,
      cup_rate        = EXCLUDED.cup_rate,
      usdt_buy_gyd    = EXCLUDED.usdt_buy_gyd,
      usdt_sell_gyd   = EXCLUDED.usdt_sell_gyd,
      rate_version_id = EXCLUDED.rate_version_id,
      facturado_gyd   = EXCLUDED.facturado_gyd,
      invertido_gyd   = EXCLUDED.invertido_gyd,
      retorno_gyd     = EXCLUDED.retorno_gyd,
      missing_inputs  = EXCLUDED.missing_inputs,
      delivery_mode   = EXCLUDED.delivery_mode,
      actor_user_id   = EXCLUDED.actor_user_id,
      completed_at    = EXCLUDED.completed_at,
      cost_gyd        = EXCLUDED.cost_gyd,
      sale_gyd        = EXCLUDED.sale_gyd,
      voided_at       = NULL,
      void_reason     = NULL
    -- (226) a row the admin deleted on purpose (deleted_at) is never revived: only a reverted operation's void row is
    WHERE remittance_calculator_entries.status = 'void'
      AND remittance_calculator_entries.deleted_at IS NULL
    RETURNING id INTO v_entry_id;

    -- (240) link the CUP taken above to the line it priced (or give it back if, against expectation, no row was written)
    IF v_cup_done THEN
      IF v_entry_id IS NOT NULL THEN
        UPDATE cup_lot_consumptions SET calculator_entry_id = v_entry_id
         WHERE account_id = v_op.account_id AND operation_id = v_op.id AND calculator_entry_id IS NULL;
      ELSE
        PERFORM cup_devolver(NULL, v_op.id);
      END IF;
    END IF;

    -- (356) link the USD taken above to the line it priced (or give it back if, against expectation, no row was written)
    IF v_usd_done THEN
      IF v_entry_id IS NOT NULL THEN
        UPDATE usd_lot_consumptions k SET calculator_entry_id = v_entry_id
         WHERE k.account_id = v_op.account_id AND k.operation_id = v_op.id AND k.calculator_entry_id IS NULL
           AND k.card_id IN (SELECT c.id FROM usd_cards c WHERE c.account_id = v_op.account_id AND c.service = v_part.service);
      ELSE
        PERFORM usd_devolver(NULL, v_op.id, v_part.service);
      END IF;
    END IF;

    v_first_id := coalesce(v_first_id, v_entry_id);
  END LOOP;

  RETURN v_first_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.crm_corregir_tasas_entrada_calculadora(p_entry_id uuid, p_usdt_buy_gyd numeric DEFAULT NULL::numeric, p_cup_rate numeric DEFAULT NULL::numeric, p_costo_usdt numeric DEFAULT NULL::numeric)
 RETURNS remittance_calculator_entries
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_entry     remittance_calculator_entries;
  v_buy       numeric;
  v_cup       numeric;
  v_invertido numeric;
  v_detail    text;
  v_slot      text;
  v_pct_text  text;
  v_pct       numeric := 0;
  v_cost      numeric;
  v_cost_text text;
BEGIN
  SELECT * INTO v_entry FROM remittance_calculator_entries WHERE id = p_entry_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'ledger entry not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT is_account_member(v_entry.account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to correct calculator entries' USING ERRCODE = '42501';
  END IF;

  IF v_entry.source NOT IN ('completed_operation', 'manual') THEN
    RAISE EXCEPTION 'only a chat-fed or a manual entry has investment rates to correct' USING ERRCODE = '22023';
  END IF;

  IF v_entry.status <> 'completed' THEN
    RAISE EXCEPTION 'entry is % and its rates cannot be corrected here', v_entry.status USING ERRCODE = '22023';
  END IF;

  -- (428) The cost of a delivery paid through a third party is the real amount the admin paid, not a rate result: re-costing it from rates
  -- would overwrite it. The figures stay editable by hand (crm_corregir_entrada_calculadora).
  IF v_entry.operation_id IS NOT NULL
     AND EXISTS (SELECT 1 FROM remittance_operations o WHERE o.id = v_entry.operation_id AND o.pagado_por_tercero) THEN
    RAISE EXCEPTION 'por_tercero_sin_tasas: the entry was paid through a third party; its cost is the real amount paid and is not derived from rates'
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (SELECT 1 FROM remittance_calculator_week_entries we WHERE we.entry_id = v_entry.id) THEN
    RAISE EXCEPTION 'entry belongs to an archived week and cannot be corrected' USING ERRCODE = '22023';
  END IF;

  IF p_usdt_buy_gyd IS NULL AND p_cup_rate IS NULL AND p_costo_usdt IS NULL THEN
    RAISE EXCEPTION 'at least one rate is required' USING ERRCODE = '22023';
  END IF;

  -- (242) The USDT cost of one recharge / of one saldo package of an entry.
  IF p_costo_usdt IS NOT NULL AND NOT (p_costo_usdt > 0 AND p_costo_usdt < 1e6) THEN
    RAISE EXCEPTION 'costo_usdt must be greater than zero' USING ERRCODE = '22023';
  END IF;
  IF p_costo_usdt IS NOT NULL AND v_entry.service NOT IN ('RECARGA', 'SALDO_MOVIL') THEN
    RAISE EXCEPTION 'costo_usdt only applies to the RECARGA and SALDO_MOVIL services' USING ERRCODE = '22023';
  END IF;

  IF p_usdt_buy_gyd IS NOT NULL AND NOT (p_usdt_buy_gyd > 0 AND p_usdt_buy_gyd < 1e9) THEN
    RAISE EXCEPTION 'usdt_buy_gyd must be greater than zero' USING ERRCODE = '22023';
  END IF;

  IF p_cup_rate IS NOT NULL AND NOT (p_cup_rate > 0 AND p_cup_rate < 1e9) THEN
    RAISE EXCEPTION 'cup_rate must be greater than zero' USING ERRCODE = '22023';
  END IF;

  IF v_entry.service IN ('COMBO', 'VISA') THEN
    RAISE EXCEPTION '% entries have no investment rates', v_entry.service USING ERRCODE = '22023';
  END IF;

  -- (237) A manual row is typed with the manual calculator's formulas. Only the plain ones are rebuilt here: CUP (amount / cup) * buy and
  -- amount * buy. DIRECTO has no investment: refused. (A manual RECARGA / SALDO_MOVIL was refused here until 242.)
  -- (238) A ZELLE / MLC / CLASICA / TROPICAL line may carry a leading "N%" discount in its typed text: read it from raw_line with the
  -- calculator's rule (see the header) and divide the amount by (1 + pct / 100) first. An unreadable discount form is refused, not guessed.
  -- (242) A manual RECARGA / SALDO_MOVIL is now accepted: its unit cost is the first slot of the typed detail ("rec promo(23.1/6.2k/240)":
  -- cost / sale / buy), read with the calculator's own rule (parseFloat of the leading decimal) when the caller sends none and none is stored.
  IF v_entry.source = 'manual' THEN
    IF v_entry.service NOT IN ('CUP', 'ZELLE', 'MLC', 'CLASICA', 'TROPICAL', 'USDT', 'RECARGA', 'SALDO_MOVIL') THEN
      RAISE EXCEPTION 'a manual % entry has no investment rates to correct', v_entry.service USING ERRCODE = '22023';
    END IF;
    IF v_entry.service IN ('ZELLE', 'MLC', 'CLASICA', 'TROPICAL') THEN
      v_detail := substring(coalesce(v_entry.raw_line, '') from '\((.*)\)\s*$');
      v_slot   := split_part(coalesce(v_detail, ''), '/', 1);
      IF position('%' IN v_slot) > 0 THEN
        -- parseFloat of the slot without its "%": an unsigned decimal at the start, not followed by an exponent.
        v_pct_text := substring(replace(v_slot, '%', '') from '^\s*([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?![0-9eE])');
        IF v_pct_text IS NULL THEN
          RAISE EXCEPTION 'a manual entry whose discount cannot be read from its line cannot be re-costed from its rates' USING ERRCODE = '22023';
        END IF;
        v_pct := v_pct_text::numeric;
      END IF;
    END IF;
  END IF;

  IF p_cup_rate IS NOT NULL AND v_entry.service <> 'CUP' THEN
    RAISE EXCEPTION 'cup_rate only applies to the CUP service' USING ERRCODE = '22023';
  END IF;

  IF v_entry.source = 'manual' AND v_entry.service IN ('RECARGA', 'SALDO_MOVIL') THEN
    v_detail    := substring(coalesce(v_entry.raw_line, '') from '\((.*)\)\s*$');
    v_cost_text := substring(split_part(coalesce(v_detail, ''), '/', 1) from '^\s*([0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?![0-9eE])');
  END IF;
  v_cost := coalesce(p_costo_usdt, v_entry.cost_gyd, nullif(v_cost_text, '')::numeric);

  v_buy := coalesce(p_usdt_buy_gyd, v_entry.usdt_buy_gyd);
  v_cup := coalesce(p_cup_rate, v_entry.cup_rate);

  IF v_buy IS NULL THEN
    RAISE EXCEPTION 'the entry has no usdt_buy_gyd snapshot' USING ERRCODE = '22023';
  END IF;

  IF v_entry.service = 'CUP' THEN
    IF v_cup IS NULL OR v_cup = 0 THEN
      RAISE EXCEPTION 'the entry has no cup_rate snapshot' USING ERRCODE = '22023';
    END IF;
    v_invertido := calculator_invertido('CUP', v_entry.amount, v_cup, v_buy);
  ELSIF v_entry.service = 'RECARGA' THEN
    IF v_cost IS NULL OR v_cost <= 0 THEN
      RAISE EXCEPTION 'the entry has no USDT cost per recharge' USING ERRCODE = '22023';
    END IF;
    v_invertido := v_entry.amount * v_cost * v_buy;
  ELSIF v_entry.service = 'SALDO_MOVIL' THEN
    IF v_entry.source = 'manual' THEN
      -- (242) a manual saldo line is costed like the calculator does: typed number x unit cost x buy rate
      IF v_cost IS NULL OR v_cost <= 0 THEN
        RAISE EXCEPTION 'the entry has no USDT cost per saldo package' USING ERRCODE = '22023';
      END IF;
      v_invertido := v_entry.amount * v_cost * v_buy;
    ELSE
      IF v_cost IS NULL OR v_entry.basis_gyd IS NULL OR v_entry.sale_gyd IS NULL OR v_entry.sale_gyd <= 0
         OR mod(v_entry.basis_gyd, v_entry.sale_gyd) <> 0 THEN
        RAISE EXCEPTION 'the entry has no usable package count to cost' USING ERRCODE = '22023';
      END IF;
      v_invertido := (v_entry.basis_gyd / v_entry.sale_gyd) * v_cost * v_buy;
    END IF;
  ELSIF v_pct > 0 THEN
    -- (238) discounted manual line: amount / (1 + pct / 100) * buy (web-calculator.ts calculateLine, formulas.ts calculateEntry).
    v_invertido := v_entry.amount / (1 + v_pct / 100) * v_buy;
  ELSE
    v_invertido := calculator_invertido(v_entry.service, v_entry.amount, NULL, v_buy);
  END IF;

  IF v_invertido IS NULL OR v_invertido < 0 OR v_invertido >= 1e15 OR v_entry.facturado_gyd IS NULL THEN
    RAISE EXCEPTION 'the entry cannot be costed with these rates' USING ERRCODE = '22023';
  END IF;

  -- Open the append-only guard's narrow hole (149) for exactly this UPDATE.
  PERFORM set_config('wacrm.calculator_correction', 'true', true);

  UPDATE remittance_calculator_entries
     SET usdt_buy_gyd  = v_buy,
         cup_rate      = CASE WHEN service IN ('RECARGA', 'SALDO_MOVIL') THEN v_buy
                              WHEN service = 'CUP' THEN v_cup
                              ELSE cup_rate END,
         -- (242) the unit cost used is stored on a RECARGA / SALDO_MOVIL row (chat: the snapshot, manual: first time it is stored)
         cost_gyd      = CASE WHEN service IN ('RECARGA', 'SALDO_MOVIL') THEN v_cost ELSE cost_gyd END,
         invertido_gyd = v_invertido,
         retorno_gyd   = facturado_gyd - v_invertido
   WHERE id = p_entry_id
  RETURNING * INTO v_entry;

  PERFORM set_config('wacrm.calculator_correction', '', true);

  RETURN v_entry;
END;
$function$;
