-- =====================================================================
-- 442a — Panel deposit verification takes the per-conversation lock first.
--
-- WU6.1 (measured before editing, staging 2026-12-03, read-only pg_get_functiondef):
--   crm_verificar_deposito(uuid, jsonb, boolean)  174 lines / 6855 chars
--   crm_forzar_verificacion(uuid, text, boolean)   79 lines / 3120 chars
--   both SECURITY DEFINER, owner postgres, search_path=public,
--   ACL {postgres=X/postgres, service_role=X/postgres, authenticated=X/postgres}
--
-- WU6.2: each body is restated byte for byte from the live definition with
-- exactly ONE added first statement: pg_advisory_xact_lock on
-- 'cerebro_servicio:<conversation of the operation>', taken BEFORE the first
-- row lock. The bot writers already take that lock first; the audit trigger of
-- 442b runs inside the same transaction and re-enters it, so the panel and the
-- bot serialise on one order instead of deadlocking on the operation row.
-- Signature, return type, owner, grants and the is_account_member check are
-- unchanged.
--
-- Rollback: ROLLBACK-442a-pedido-borrador-panel-lock.sql (restores the two
-- live bodies captured above, md5-identical).
-- Guarded by supabase/staging/assertions/pedido-borrador-panel-lock.sql and
-- the two-session harness infra/db/tests/probar_442_lock_panel.sh.
-- =====================================================================

CREATE OR REPLACE FUNCTION public.crm_verificar_deposito(p_operation_id uuid, p_items jsonb, p_notify boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_por_verificar CONSTANT uuid := '3cf01654-cd27-47c1-ac92-62abf5435751';
  v_lista         CONSTANT uuid := 'f5cf87f8-b570-4d71-b6ea-a3cafd458c63';
  v_incidencia    CONSTANT uuid := 'da7b3e24-9222-4150-8be8-d7f7378e16aa';

  v_account_id      uuid;
  v_status_before   text;
  v_status_after    text;
  v_deal_id         uuid;
  v_stage           uuid;
  v_final           uuid;

  v_items_len   integer;
  v_i           integer;
  v_item        jsonb;
  v_ref         text;
  v_amount      numeric;
  v_refs        text[] := ARRAY[]::text[];
  v_montos      numeric[] := ARRAY[]::numeric[];
BEGIN
  -- (442) Advisory lock FIRST, before any row lock: the same per-conversation lock the
  -- bot writers (resolver, registrar_envio) take, so this panel verification and a bot
  -- writer on the same conversation can never deadlock on the operation row.
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || coalesce((SELECT o.conversation_id::text FROM public.remittance_operations o WHERE o.id = p_operation_id), ''), 0));
  SELECT account_id, deal_id
    INTO v_account_id, v_deal_id
    FROM remittance_operations
   WHERE id = p_operation_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT is_account_member(v_account_id, 'agent'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to verify deposits on this operation' USING ERRCODE = '42501';
  END IF;

  -- (165) A deal-free operation is verifiable; the old guard is gone. The
  -- deal lock stays, but only while a deal exists, so lock ordering
  -- against concurrent writers on that row is unchanged.
  IF v_deal_id IS NOT NULL THEN
    PERFORM 1 FROM deals WHERE id = v_deal_id FOR UPDATE;
  END IF;

  SELECT status
    INTO v_status_before
    FROM remittance_operations
   WHERE id = p_operation_id
     FOR UPDATE;

  IF v_status_before NOT IN ('deposit_verification', 'incident') THEN
    RAISE EXCEPTION 'operation is not awaiting deposit verification' USING ERRCODE = '22023';
  END IF;

  -- Equivalent "current stage" for the legacy cross-reference engine's
  -- no-op-stage input contract (p_stage_ok = p_stage_incidencia =
  -- p_stage_esperado below): derived from remittance_operations.status,
  -- not read from deals.stage_id (114).
  v_stage := CASE v_status_before
               WHEN 'deposit_verification' THEN v_por_verificar
               WHEN 'incident'             THEN v_incidencia
             END;

  IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
    RAISE EXCEPTION 'items must be a JSON array' USING ERRCODE = '22023';
  END IF;

  v_items_len := jsonb_array_length(p_items);
  IF v_items_len < 1 OR v_items_len > 5 THEN
    RAISE EXCEPTION 'items must contain between 1 and 5 entries' USING ERRCODE = '22023';
  END IF;

  FOR v_i IN 0 .. v_items_len - 1 LOOP
    v_item := p_items -> v_i;

    v_ref := regexp_replace(coalesce(v_item ->> 'ref', ''), '[^0-9]', '', 'g');
    IF v_ref = '' THEN
      RAISE EXCEPTION 'each item ref must contain at least one digit' USING ERRCODE = '22023';
    END IF;

    BEGIN
      v_amount := (v_item ->> 'amount')::numeric;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'each item amount must be a positive number' USING ERRCODE = '22023';
    END;
    IF v_amount IS NULL OR v_amount <= 0 THEN
      RAISE EXCEPTION 'each item amount must be greater than 0' USING ERRCODE = '22023';
    END IF;

    v_refs := v_refs || v_ref;
    v_montos := v_montos || v_amount;
  END LOOP;

  DECLARE
    v_resultado          text;
    v_metodo             text;
    v_todos_verificados  boolean;
    v_total_verificado   numeric;
    v_n_comprobantes     integer;
    v_detalle            jsonb;
    v_objetivo           numeric;
    v_depositado         numeric;
    v_saldo              numeric;
  BEGIN
    -- (165) The crossing engine takes the operation id (160 made it accept
    -- either flavour). For a deal-linked operation cerebro_resolve_op_id
    -- maps the deal to this same operation, so the input is identical.
    SELECT resultado, metodo, todos_verificados, total_verificado, n_comprobantes,
           detalle, objetivo, depositado, saldo
      INTO v_resultado, v_metodo, v_todos_verificados, v_total_verificado, v_n_comprobantes,
           v_detalle, v_objetivo, v_depositado, v_saldo
      FROM cerebro_cruzar_depositos(p_operation_id, v_refs, v_montos, v_stage, v_stage, v_stage, false);

    v_final := CASE v_resultado
                 WHEN 'verificado' THEN v_lista
                 WHEN 'verificado_de_mas' THEN v_incidencia
                 ELSE v_stage
               END;

    -- (165) The notes and updated_at writes stay, unchanged, for a row
    -- that still has a deal — a live workflow reads those notes. A
    -- deal-free operation has no such row to annotate; its trail is the
    -- remittance_admin_audit row below, written either way.
    IF v_deal_id IS NOT NULL THEN
      IF v_final = v_lista AND v_stage <> v_lista THEN
        UPDATE deals
           SET notes = replace(coalesce(notes, ''),
                                'VERIFICADO: casa con el correo de MMG',
                                'VERIFICADO EN PANEL: casa con el correo de MMG')
                       || chr(10) || 'VERIFICADO EN PANEL por un operador del CRM',
               updated_at = now()
         WHERE id = v_deal_id;
      ELSIF v_final <> v_stage THEN
        UPDATE deals SET updated_at = now() WHERE id = v_deal_id;
      END IF;
    END IF;

    IF v_final <> v_stage THEN
      -- (114) Direct write replacing the retired bridge trigger.
      UPDATE remittance_operations
         SET status = cerebro_estado_desde_etapa(v_final),
             -- (191) The panel's notify-customer choice, in the row image the notifier reads.
             customer_notice_muted_for = CASE WHEN p_notify THEN NULL ELSE cerebro_estado_desde_etapa(v_final) END
       WHERE id = p_operation_id;
    END IF;

    SELECT status INTO v_status_after FROM remittance_operations WHERE id = p_operation_id;

    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
    VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_deposit_verification',
            wacrm_current_actor(),
            jsonb_build_object('status', v_status_before),
            jsonb_build_object('status', v_status_after,
                                'resultado', v_resultado, 'metodo', v_metodo, 'detalle', v_detalle,
                                'objetivo', v_objetivo, 'depositado', v_depositado, 'saldo', v_saldo));

    RETURN jsonb_build_object(
      'resultado', v_resultado,
      'metodo', v_metodo,
      'todos_verificados', v_todos_verificados,
      'total_verificado', v_total_verificado,
      'n_comprobantes', v_n_comprobantes,
      'detalle', v_detalle,
      'objetivo', v_objetivo,
      'depositado', v_depositado,
      'saldo', v_saldo,
      'stage_changed', (v_final <> v_stage),
      'new_status', v_status_after
    );
  END;
END $function$;

CREATE OR REPLACE FUNCTION public.crm_forzar_verificacion(p_operation_id uuid, p_reason text DEFAULT NULL::text, p_notify boolean DEFAULT true)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id     uuid;
  v_status_before  text;
  v_status_after   text;
  v_deal_id        uuid;
  v_reason         text;
BEGIN
  -- (442) Advisory lock FIRST, before any row lock: the same per-conversation lock the
  -- bot writers (resolver, registrar_envio) take, so this panel verification and a bot
  -- writer on the same conversation can never deadlock on the operation row.
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || coalesce((SELECT o.conversation_id::text FROM public.remittance_operations o WHERE o.id = p_operation_id), ''), 0));
  SELECT account_id, deal_id
    INTO v_account_id, v_deal_id
    FROM remittance_operations
   WHERE id = p_operation_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;

  IF NOT is_account_member(v_account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'not authorized to force-verify this operation' USING ERRCODE = '42501';
  END IF;

  -- (192) No typed reason any more (the panel confirms with a check icon): a fixed note is audited unless one is given.
  v_reason := coalesce(nullif(btrim(p_reason), ''), 'Verified manually from the panel');
  IF length(v_reason) > 500 THEN
    RAISE EXCEPTION 'the reason must be at most 500 characters' USING ERRCODE = '22023';
  END IF;

  -- (165) A deal-free operation is force-verifiable; the old guard is gone.
  -- The deal lock stays, but only while a deal exists.
  IF v_deal_id IS NOT NULL THEN
    PERFORM 1 FROM deals WHERE id = v_deal_id FOR UPDATE;
  END IF;

  SELECT status
    INTO v_status_before
    FROM remittance_operations
   WHERE id = p_operation_id
     FOR UPDATE;

  IF v_status_before NOT IN ('deposit_verification', 'incident') THEN
    RAISE EXCEPTION 'operation is not awaiting deposit verification' USING ERRCODE = '22023';
  END IF;

  -- (165) The notes write stays, unchanged, for a row that still has a deal.
  -- The status write and the audit row below are the operation-keyed
  -- equivalent and run either way.
  IF v_deal_id IS NOT NULL THEN
    UPDATE deals
       SET notes = replace(coalesce(notes, ''),
                            'VERIFICADO: casa con el correo de MMG',
                            'VERIFICADO EN PANEL: casa con el correo de MMG')
                   || chr(10) || 'VERIFICACION FORZADA EN PANEL: ' || v_reason,
           updated_at = now()
     WHERE id = v_deal_id;
  END IF;

  -- (114) Direct write replacing the retired bridge trigger.
  UPDATE remittance_operations
     SET status = 'ready_to_transfer',
         -- (191) The panel's notify-customer choice, in the row image the notifier reads.
         customer_notice_muted_for = CASE WHEN p_notify THEN NULL ELSE 'ready_to_transfer' END
   WHERE id = p_operation_id;

  SELECT status INTO v_status_after FROM remittance_operations WHERE id = p_operation_id;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_forced_verification',
          wacrm_current_actor(), v_reason,
          jsonb_build_object('status', v_status_before),
          jsonb_build_object('status', v_status_after));

  RETURN jsonb_build_object('new_status', v_status_after);
END $function$;
