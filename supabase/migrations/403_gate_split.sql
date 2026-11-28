-- =====================================================================
-- 403 -- gate the mixed split with the persisted resolved parts
--
-- odd/tasks/service-resolution.md. 401 persists the resolver's parts and 402
-- gates the service change; this migration makes the mixed-send split honour
-- the persisted resolution:
--
--   _cerebro_servicio_verificar    redefined with the real parts shape: the
--                                 expected set is the persisted holder service
--                                 plus its persisted additional parts (the
--                                 resolver stores only the adicionales). A
--                                 requested service outside that set is
--                                 rejected; a subset is allowed (partial split).
--   _repartir_envio_core          live body plus a parts gate after the parts
--                                 are parsed and before any write of a part.
--                                 Every requested service must be in the
--                                 expected set above. On mismatch it raises
--                                 'servicio_gate:partes_distintas' (P0001).
--                                 With no state the split is itself the
--                                 resolution.
--   cerebro_repartir_envio        live body plus a P0001 handler that turns a
--                                 'servicio_gate:' rejection into the tool's
--                                 plain-text answer. Every other behaviour and
--                                 message is unchanged.
--
-- Gate insertion point in the live core: after the parts parse loop (live
-- line 76, END LOOP) and before the deposit total computation (live line 78);
-- every write of a part happens later, in the per-part loop (live line 125).
-- Handler insertion point in the live wrapper: before WHEN OTHERS (live line 196).
--
-- Guarded by supabase/staging/assertions/gate-split.sql.
-- Rollback: ROLLBACK-403-gate-split.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- _cerebro_servicio_verificar: 401 gate with the real parts shape.
-- The expected set is the persisted holder service plus every persisted
-- additional part, deduplicated; a requested service outside it is rejected.
-- A subset is allowed (partial splits). No count equality.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._cerebro_servicio_verificar(
  p_conv uuid,
  p_servicio text,
  p_partes text[] DEFAULT NULL,
  p_version bigint DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_e         jsonb;
  v_v         bigint;
  v_serv      text;
  v_duda      jsonb;
  v_partes    jsonb;
  v_abiertas  int;
  v_esperados text[];
BEGIN
  v_e := public.cerebro_servicio_estado(p_conv);
  v_v := coalesce((v_e ->> 'version')::bigint, 0);
  v_serv := nullif(v_e ->> 'servicio', '');
  v_duda := v_e -> 'duda';
  v_partes := coalesce(v_e -> 'partes', '[]'::jsonb);

  SELECT count(*) INTO v_abiertas
    FROM public.remittance_operations o
   WHERE o.conversation_id = p_conv
     AND o.status NOT IN ('completed', 'cancelled');

  IF v_v = 0 AND v_abiertas = 0 THEN
    RETURN jsonb_build_object('ok', true, 'bootstrap', true, 'motivo', NULL, 'version', v_v);
  END IF;

  IF v_duda IS NOT NULL AND v_duda <> 'null'::jsonb THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'declaracion_pendiente', 'version', v_v);
  END IF;

  IF p_version IS NOT NULL AND p_version <> v_v THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'version_obsoleta', 'version', v_v);
  END IF;

  IF p_partes IS NOT NULL THEN
    SELECT coalesce(array_agg(DISTINCT s), ARRAY[]::text[]) INTO v_esperados
      FROM (
        SELECT lower(btrim(v_serv)) AS s WHERE v_serv IS NOT NULL
        UNION
        SELECT lower(btrim(e ->> 'servicio')) AS s
          FROM jsonb_array_elements(v_partes) e
         WHERE nullif(btrim(e ->> 'servicio'), '') IS NOT NULL
      ) q;
    IF cardinality(v_esperados) > 0 THEN
      IF p_servicio IS NOT NULL
         AND NOT (lower(btrim(p_servicio)) = ANY (v_esperados)) THEN
        RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                                  'motivo', 'servicio_distinto', 'version', v_v);
      END IF;
      RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
    END IF;
  END IF;

  IF p_servicio IS NOT NULL AND v_serv IS NOT NULL
     AND lower(btrim(p_servicio)) <> lower(btrim(v_serv)) THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'servicio_distinto', 'version', v_v);
  END IF;

  RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
END
$function$;

-- ---------------------------------------------------------------------
-- _repartir_envio_core: live body plus the persisted-parts gate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._repartir_envio_core(p_operation_id uuid, p_partes jsonb, p_audit_action text, p_actor text, p_reason text, p_parcial boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_services   constant text[] := ARRAY['cuban_card', 'zelle', 'clasica', 'tropical', 'efectivo_usd', 'recarga', 'combo', 'visa', 'saldo', 'mexico'];
  v_op         remittance_operations%ROWTYPE;
  v_anchor     remittance_operations%ROWTYPE;
  v_anchor_id  uuid;
  v_anchor_key text;
  v_el         jsonb;
  v_keys       text[] := ARRAY[]::text[];
  v_amts       numeric[] := ARRAY[]::numeric[];
  v_total      numeric;
  v_sum        numeric := 0;
  v_member     record;
  v_i          integer;
  v_key        text;
  v_target     uuid;
  v_created    boolean;
  v_type       text;
  v_dm         text;
  v_before     remittance_operations%ROWTYPE;
  v_mv_b record; v_mv_rail text; v_mv_target uuid; v_mv_pos integer;
  v_dsum numeric; v_dcur text; v_dnull integer; v_dncur integer;
  v_after      remittance_operations%ROWTYPE;
  v_b_sum      numeric; v_b_cur text; v_b_null integer; v_b_ncur integer;
  v_ids        uuid[] := ARRAY[]::uuid[];
  v_new        boolean[] := ARRAY[]::boolean[];
  v_obj        numeric;
  v_dep        numeric;
  v_saldo      numeric;
  v_partes     jsonb := '[]'::jsonb;
  v_dep0       numeric;
  v_min        numeric;
  v_single     boolean := false;
BEGIN
  SELECT * INTO v_op FROM remittance_operations WHERE id = p_operation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;

  -- The anchor is the group's anchor when the operation is already a member, else the operation itself.
  v_anchor_id := COALESCE(v_op.mixed_group_id, v_op.id);
  SELECT * INTO v_anchor FROM remittance_operations WHERE id = v_anchor_id FOR UPDATE;
  PERFORM 1 FROM remittance_operations WHERE mixed_group_id = v_anchor_id ORDER BY id FOR UPDATE;

  IF v_anchor.status IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'operation is closed' USING ERRCODE = '22023';
  END IF;

  -- Parts: an array of at least two {servicio, monto_gyd}, distinct services, positive amounts.
  IF p_partes IS NULL OR jsonb_typeof(p_partes) <> 'array' OR jsonb_array_length(p_partes) < (2 - p_parcial::int) THEN
    RAISE EXCEPTION 'at least two parts are required' USING ERRCODE = '22023';
  END IF;
  FOR v_el IN SELECT * FROM jsonb_array_elements(p_partes) LOOP
    IF jsonb_typeof(v_el) <> 'object' OR jsonb_typeof(v_el -> 'servicio') <> 'string'
       OR jsonb_typeof(v_el -> 'monto_gyd') <> 'number' THEN
      RAISE EXCEPTION 'each part needs a servicio (text) and a monto_gyd (number)' USING ERRCODE = '22023';
    END IF;
    v_key := lower(btrim(v_el ->> 'servicio'));
    IF NOT (v_key = ANY (v_services)) THEN
      RAISE EXCEPTION 'unknown service: %', v_el ->> 'servicio' USING ERRCODE = '22023';
    END IF;
    IF v_key = ANY (v_keys) THEN
      RAISE EXCEPTION 'service % appears more than once', v_key USING ERRCODE = '22023';
    END IF;
    IF (v_el ->> 'monto_gyd')::numeric <= 0 THEN
      RAISE EXCEPTION 'every part must be greater than 0' USING ERRCODE = '22023';
    END IF;
    v_keys := v_keys || v_key;
    v_amts := v_amts || (v_el ->> 'monto_gyd')::numeric;
    v_sum  := v_sum + (v_el ->> 'monto_gyd')::numeric;
  END LOOP;

  -- (403) The persisted state stores the holder in `servicio` and only the
  -- additional services in `partes`. The expected set is their union; every
  -- requested service must be in it. No count equality: a partial split sends
  -- a subset. With no state the split itself is the resolution.
  DECLARE
    v_estado jsonb := public.cerebro_servicio_estado(v_anchor.conversation_id);
    v_pers   jsonb := coalesce(v_estado -> 'partes', '[]'::jsonb);
    v_holder text  := nullif(v_estado ->> 'servicio', '');
    v_esperados text[];
  BEGIN
    IF v_holder IS NOT NULL
       OR (jsonb_typeof(v_pers) = 'array' AND jsonb_array_length(v_pers) > 0) THEN
      SELECT coalesce(array_agg(DISTINCT s), ARRAY[]::text[]) INTO v_esperados
        FROM (
          SELECT lower(btrim(v_holder)) AS s WHERE v_holder IS NOT NULL
          UNION
          SELECT lower(btrim(e ->> 'servicio')) AS s
            FROM jsonb_array_elements(v_pers) e
           WHERE nullif(btrim(e ->> 'servicio'), '') IS NOT NULL
        ) q;
      IF EXISTS (
        SELECT 1 FROM unnest(v_keys) AS k(servicio)
         WHERE NOT (k.servicio = ANY (v_esperados))) THEN
        RAISE EXCEPTION 'servicio_gate:partes_distintas' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END;

  -- The money being split: the group's total (non-cancelled members), or the lone operation's own amount.
  IF v_op.mixed_group_id IS NOT NULL THEN
    SELECT sum(quoted_source_amount) INTO v_total
      FROM remittance_operations WHERE mixed_group_id = v_anchor_id AND status <> 'cancelled';
  ELSE
    v_total := v_anchor.quoted_source_amount;
  END IF;
  IF p_parcial THEN
    -- (280) Partial deposit: the parts are the ones to apply now. They must fit inside the verified deposit; the rest of the plan stays pending.
    SELECT s.depositado INTO v_dep0 FROM cerebro_saldo_operacion(v_anchor_id) s;
    IF COALESCE(v_dep0, 0) <= 0 THEN
      RAISE EXCEPTION 'there is no verified deposit to cover the parts' USING ERRCODE = '22023';
    END IF;
    IF v_sum > v_dep0 THEN
      RAISE EXCEPTION 'the parts add up to % but the verified deposit is only %', v_sum, v_dep0 USING ERRCODE = '22023';
    END IF;
    v_single := array_length(v_keys, 1) = 1;
  ELSE
    IF v_total IS NULL OR v_total <= 0 THEN
      RAISE EXCEPTION 'there is no money to split: the total is %', COALESCE(v_total::text, 'empty') USING ERRCODE = '22023';
    END IF;
    IF v_sum <> v_total THEN
      RAISE EXCEPTION 'the parts add up to % but the total to split is %', v_sum, v_total USING ERRCODE = '22023';
    END IF;
  END IF;

  -- The anchor's own service must be one of the parts.
  v_anchor_key := cerebro_riel_op(v_anchor_id);
  IF v_anchor_key IS NULL OR NOT (v_anchor_key = ANY (v_keys)) THEN
    RAISE EXCEPTION 'the operation''s own service (%) must be one of the parts', COALESCE(v_anchor_key, 'unknown') USING ERRCODE = '22023';
  END IF;

  -- Every open member of the group needs its part; a completed member cannot be re-priced.
  FOR v_member IN SELECT id, status FROM remittance_operations
                   WHERE mixed_group_id = v_anchor_id AND status <> 'cancelled' LOOP
    IF v_member.status = 'completed' THEN
      RAISE EXCEPTION 'group member % is completed and cannot be re-split', v_member.id USING ERRCODE = '22023';
    END IF;
    IF NOT (COALESCE(cerebro_riel_op(v_member.id), '') = ANY (v_keys)) THEN
      RAISE EXCEPTION 'group member % (service %) has no part', v_member.id, cerebro_riel_op(v_member.id) USING ERRCODE = '22023';
    END IF;
  END LOOP;
  IF (SELECT count(*) - count(DISTINCT cerebro_riel_op(id)) FROM remittance_operations
       WHERE mixed_group_id = v_anchor_id AND status <> 'cancelled') > 0 THEN
    RAISE EXCEPTION 'two group members share one service' USING ERRCODE = '22023';
  END IF;

  FOR v_i IN 1 .. array_length(v_keys, 1) LOOP
    v_key := v_keys[v_i];
    v_created := false;

    IF v_key = v_anchor_key THEN
      v_target := v_anchor_id;
    ELSE
      -- An open operation of that service in the conversation, not in another group: the group's own first, then the newest.
      -- An ungrouped one that already holds money of its own (a deposit or a receipt) is never reused: its money would
      -- join the group and be re-priced. A fresh operation is created instead.
      SELECT o.id INTO v_target
        FROM remittance_operations o
       WHERE o.conversation_id = v_anchor.conversation_id
         AND o.status NOT IN ('completed', 'cancelled')
         AND (o.mixed_group_id = v_anchor_id
              OR (o.mixed_group_id IS NULL
                  AND NOT EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.anulado_en IS NULL)
                  AND NOT EXISTS (SELECT 1 FROM remittance_operation_receipts rr WHERE rr.operation_id = o.id)))
         AND (cerebro_riel_op(o.id) = v_key
              OR (v_key = 'cuban_card' AND cerebro_riel_op(o.id) = 'multiple_distribution'))
       ORDER BY (o.mixed_group_id IS NOT NULL) DESC, o.created_at DESC
       LIMIT 1
       FOR UPDATE;

      IF v_target IS NULL THEN
        -- Same mapping as _cambiar_servicio_core; the destination amount and currency come from the calculation.
        v_type := CASE WHEN v_key IN ('recarga', 'combo', 'visa', 'saldo', 'mexico') THEN v_key ELSE 'remesa' END;
        v_dm   := CASE WHEN v_type = 'remesa' THEN v_key END;
        INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                           deposit_method, source_country, source_currency, destination_currency)
        VALUES (v_anchor.account_id, v_anchor.conversation_id, v_anchor.contact_id, 'collecting_information', v_type, v_dm,
                v_anchor.deposit_method, v_anchor.source_country, v_anchor.source_currency,
                CASE WHEN v_type = 'mexico' THEN 'MXN' END)
        RETURNING id INTO v_target;
        v_created := true;
      END IF;
    END IF;

    SELECT * INTO v_before FROM remittance_operations WHERE id = v_target;

    -- (280) every part sent in a partial application must reach the minimum of its service.
    IF p_parcial THEN
      v_min := cerebro_minimo_gyd(v_target);
      IF v_min IS NOT NULL AND v_amts[v_i] < v_min THEN
        RAISE EXCEPTION 'part % (%) is below its minimum of %', v_key, v_amts[v_i], v_min USING ERRCODE = '22023';
      END IF;
    END IF;

    -- The share is written by a human, so the 096 guard locks quoted_source_amount; the explicit lock covers an
    -- unchanged amount. The remesa recalculation then writes the destination as a human too: release those locks unless
    -- an earlier correction had set them.
    UPDATE remittance_operations
       SET quoted_source_amount = v_amts[v_i],
           mixed_group_id = CASE WHEN v_single THEN v_op.mixed_group_id ELSE v_anchor_id END,
           admin_locked_fields = COALESCE(admin_locked_fields, '{}'::jsonb)
             || jsonb_build_object('quoted_source_amount', jsonb_build_object('by', wacrm_current_actor(), 'at', now()))
     WHERE id = v_target;

    UPDATE remittance_operations
       SET admin_locked_fields = admin_locked_fields
             - CASE WHEN v_before.admin_locked_fields ? 'quoted_destination_amount' THEN '' ELSE 'quoted_destination_amount' END
             - CASE WHEN v_before.admin_locked_fields ? 'destination_currency' THEN '' ELSE 'destination_currency' END
     WHERE id = v_target
       AND admin_locked_fields ?| ARRAY['quoted_destination_amount', 'destination_currency'];

    -- (338) Show each part's destination total when its recipients already carry
    -- their amounts in one currency (the CUP reparto operation leaves it empty).
    -- Never overwrite an admin lock.
    SELECT sum(b.amount), min(b.currency),
           count(*) FILTER (WHERE b.amount IS NULL), count(DISTINCT b.currency)
      INTO v_b_sum, v_b_cur, v_b_null, v_b_ncur
      FROM remittance_beneficiaries b
     WHERE b.operation_id = v_target AND b.status = 'vigente';
    IF coalesce(v_b_sum, 0) > 0 AND v_b_null = 0 AND v_b_ncur = 1 AND v_b_cur IS NOT NULL THEN
      UPDATE remittance_operations
         SET quoted_destination_amount = v_b_sum,
             destination_currency = v_b_cur
       WHERE id = v_target
         AND quoted_destination_amount IS NULL
         AND NOT (coalesce(admin_locked_fields, '{}'::jsonb) ? 'quoted_destination_amount');
    END IF;

    SELECT * INTO v_after FROM remittance_operations WHERE id = v_target;

    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
    VALUES (v_after.account_id, 'remittance_operations', v_target, 'mixed_split', p_audit_action,
            p_actor, p_reason,
            jsonb_build_object('quoted_source_amount', v_before.quoted_source_amount, 'mixed_group_id', v_before.mixed_group_id),
            jsonb_build_object('quoted_source_amount', v_after.quoted_source_amount, 'mixed_group_id', v_after.mixed_group_id,
                               'service', v_key, 'created', v_created));

    v_ids := v_ids || v_target;
    v_new := v_new || v_created;
  END LOOP;

  -- (340) Every card recipient lives on the operation of its own rail: a card
  -- reparto saved on ONE operation (Clasica + Tropical, or Clasica + CUP) is
  -- spread over the group members the split just created, so each part keeps
  -- its own recipients. Only the rail-typed card rows move; everything else
  -- stays. The destination total of both sides is recomputed afterwards.
  FOR v_mv_b IN
    SELECT b.id, b.operation_id, b.beneficiary_type
      FROM remittance_beneficiaries b
      JOIN remittance_operations o ON o.id = b.operation_id
     WHERE o.mixed_group_id = v_anchor_id AND b.status = 'vigente'
       AND b.beneficiary_type IN ('multiple_distribution', 'clasica', 'tropical')
  LOOP
    v_mv_rail := CASE v_mv_b.beneficiary_type
                   WHEN 'multiple_distribution' THEN 'cuban_card'
                   ELSE v_mv_b.beneficiary_type END;
    CONTINUE WHEN cerebro_riel_op(v_mv_b.operation_id) = v_mv_rail;
    SELECT o2.id INTO v_mv_target
      FROM remittance_operations o2
     WHERE o2.mixed_group_id = v_anchor_id
       AND o2.id <> v_mv_b.operation_id
       AND cerebro_riel_op(o2.id) = v_mv_rail
     ORDER BY o2.created_at, o2.id LIMIT 1;
    CONTINUE WHEN v_mv_target IS NULL;
    -- the same card already sits on the target: drop this duplicate instead of moving it
    IF EXISTS (SELECT 1 FROM remittance_beneficiaries x
                WHERE x.operation_id = v_mv_target AND x.status = 'vigente'
                  AND x.beneficiary_type = v_mv_b.beneficiary_type
                  AND x.card_number IS NOT NULL
                  AND x.card_number = (SELECT y.card_number FROM remittance_beneficiaries y WHERE y.id = v_mv_b.id)) THEN
      UPDATE remittance_beneficiaries SET status = 'reemplazado', replaced_at = now() WHERE id = v_mv_b.id;
      CONTINUE;
    END IF;
    SELECT coalesce(max(position), 0) + 1 INTO v_mv_pos
      FROM remittance_beneficiaries WHERE operation_id = v_mv_target AND status = 'vigente';
    UPDATE remittance_beneficiaries
       SET operation_id = v_mv_target, position = v_mv_pos
     WHERE id = v_mv_b.id;
  END LOOP;

  -- Recompute the destination of every group member whose recipients all share
  -- one currency (the moved rows change the sums on both sides).
  FOR v_mv_target IN SELECT o3.id FROM remittance_operations o3 WHERE o3.mixed_group_id = v_anchor_id LOOP
    SELECT sum(b.amount), min(b.currency),
           count(*) FILTER (WHERE b.amount IS NULL), count(DISTINCT b.currency)
      INTO v_dsum, v_dcur, v_dnull, v_dncur
      FROM remittance_beneficiaries b
     WHERE b.operation_id = v_mv_target AND b.status = 'vigente';
    IF coalesce(v_dsum, 0) > 0 AND v_dnull = 0 AND v_dncur = 1 AND v_dcur IS NOT NULL THEN
      -- 338 wrote the destination with the split's automation actor, which locks
      -- the field; release only that lock (never a human's) so the new sum sticks.
      UPDATE remittance_operations
         SET admin_locked_fields = admin_locked_fields
               - CASE WHEN admin_locked_fields #>> '{quoted_destination_amount,by}' LIKE 'automation:%' THEN 'quoted_destination_amount' ELSE '' END
               - CASE WHEN admin_locked_fields #>> '{destination_currency,by}' LIKE 'automation:%' THEN 'destination_currency' ELSE '' END
       WHERE id = v_mv_target
         AND admin_locked_fields ?| ARRAY['quoted_destination_amount', 'destination_currency'];
      UPDATE remittance_operations
         SET quoted_destination_amount = v_dsum, destination_currency = v_dcur
       WHERE id = v_mv_target
         AND NOT (coalesce(admin_locked_fields, '{}'::jsonb) ? 'quoted_destination_amount');
    END IF;
  END LOOP;

  -- A fully deposited group is ready: every open member, with its objective closed.
  SELECT s.objetivo, s.depositado, s.saldo INTO v_obj, v_dep, v_saldo FROM cerebro_saldo_operacion(v_anchor_id) s;
  IF v_dep > 0 AND v_saldo = 0 THEN
    UPDATE remittance_operations
       SET status = 'ready_to_transfer', incident_reason = NULL, updated_at = now()
     WHERE mixed_group_id = v_anchor_id
       AND status IN ('incident', 'collecting_information', 'deposit_verification');
    FOR v_member IN SELECT id FROM remittance_operations WHERE mixed_group_id = v_anchor_id LOOP
      PERFORM cerebro_objetivo_cerrar_op(v_member.id);
    END LOOP;
  END IF;

  FOR v_i IN 1 .. array_length(v_ids, 1) LOOP
    SELECT * INTO v_after FROM remittance_operations WHERE id = v_ids[v_i];
    v_partes := v_partes || jsonb_build_object('operation_id', v_ids[v_i], 'servicio', v_keys[v_i], 'monto_gyd', v_amts[v_i],
                                                'creada', v_new[v_i], 'status', v_after.status);
  END LOOP;

  -- (331) The split is the instruction: the engine assigns the parts against the funding case.
  BEGIN
    PERFORM funding_reconciliar(v_anchor.conversation_id, 'automation:reparto');
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'funding_reconciliar failed after split for conversation %: %', v_anchor.conversation_id, SQLERRM;
  END;

  RETURN jsonb_build_object('grupo', v_anchor_id, 'depositado', v_dep, 'saldo', v_saldo, 'partes', v_partes,
                            'parcial', p_parcial, 'asignado', v_sum,
                            'deposito_verificado', v_dep0,
                            'sobrante', CASE WHEN p_parcial THEN v_dep0 - v_sum END);
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_repartir_envio: live body plus the servicio_gate text mapping.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_repartir_envio(p_conv uuid, p_partes text, p_execution text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_actor       constant text := 'automation:cerebro_repartir_envio';
  v_parse       jsonb;
  v_op          uuid;
  v_res         jsonb;
  v_text        text;
  v_outcome     text;
  v_prev_origin text;
  v_prev_actor  text;
  v_p           jsonb;
  v_o           remittance_operations%ROWTYPE;
  v_lista       text[] := ARRAY[]::text[];
  v_dep         numeric;
  v_saldo       numeric;
  v_motivo      text;
  v_a           text;
  v_b           text;
  v_plan        jsonb;
  v_dverif      numeric;
  v_totop       numeric;
  v_sum         numeric;
  v_parcial     boolean := false;
  v_npartes     int;
  v_pl          cerebro_reparto_planeado%ROWTYPE;
  v_pend        jsonb := '[]'::jsonb;
  v_pend_txt    text;
  v_pend_tot    numeric := 0;
  v_e           jsonb;
  v_target      uuid;
  v_mv          jsonb;
  v_core_op     uuid;
  v_gasto       timestamptz;
BEGIN
  v_parse := _cerebro_partes_envio_parse(p_partes);

  IF NOT (v_parse ->> 'ok')::boolean THEN
    v_outcome := 'no_entendido';
    v_text := CASE WHEN v_parse ->> 'segmento' = '' THEN 'No entendi el reparto: no vi ninguna parte.'
                   ELSE 'No entendi esta parte: "' || (v_parse ->> 'segmento') || '".' END
              || ' Indica cada parte con servicio y monto en GYD, por ejemplo: "clasica 18200, recarga 6200".';
  ELSE
    -- One splitter at a time per conversation.
    PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_repartir_envio:' || p_conv::text, 0));

    -- The operation holding the deposit: grouped first, then deposit/receipt holder, newest first; else the newest with an amount.
    SELECT o.id INTO v_op
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status NOT IN ('completed', 'cancelled')
       AND (o.mixed_group_id IS NOT NULL
            OR EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
            OR EXISTS (SELECT 1 FROM remittance_operation_receipts rr WHERE rr.operation_id = o.id)
            OR (coalesce(o.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(o.id)))
     ORDER BY -- (280) with a plan waiting, the operation whose amount is the plan's total holds the deposit being split
              coalesce((SELECT o.quoted_source_amount = pl.total_gyd FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = o.conversation_id), false) DESC,
              -- (280) a group already fully covered (a partial application) is not the holder of the next deposit
              (o.mixed_group_id IS NOT NULL
               AND coalesce((SELECT s.depositado > 0 AND s.saldo <= 0 FROM cerebro_saldo_operacion(o.id) s), false)) ASC,
              (o.mixed_group_id IS NOT NULL) DESC,
              (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
               OR EXISTS (SELECT 1 FROM remittance_operation_receipts rr WHERE rr.operation_id = o.id)) DESC,
              o.created_at DESC
     LIMIT 1;

    -- (367) The deposit of a send completed within the window was already applied to it: planning would open empty operations for money
    -- that is spent. Nothing is planned or opened; the case goes to a person and the bot is told not to say the deposit is missing.
    v_gasto := NULL;
    IF v_op IS NULL AND _cerebro_completada_reciente(p_conv) IS NOT NULL THEN
      SELECT sum((e ->> 'monto_gyd')::numeric) INTO v_sum FROM jsonb_array_elements(v_parse -> 'partes') e;
      SELECT x.fin INTO v_gasto
        FROM (SELECT coalesce(o.completed_at, o.status_changed_at, o.updated_at) AS fin,
                     (SELECT coalesce(sum(d.monto), 0) FROM depositos_mmg d
                       WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL AND d.moneda = 'GYD') AS usado
                FROM remittance_operations o
               WHERE o.conversation_id = p_conv AND o.status = 'completed'
                 AND coalesce(o.completed_at, o.status_changed_at, o.updated_at)
                     > now() - make_interval(hours => COALESCE(NULLIF(cerebro_config_get('envio_completado_ventana_horas'), '')::int, 6))) x
       WHERE x.usado > 0 AND x.usado >= coalesce(v_sum, 0)
       ORDER BY x.fin DESC LIMIT 1;
    END IF;

    IF v_gasto IS NOT NULL THEN
      PERFORM cerebro_registrar_derivacion(p_conv,
        'El deposito ya se aplico al envio completado a las ' || to_char(v_gasto AT TIME ZONE 'America/Guyana', 'HH24:MI')
          || '; el cliente pidio repartirlo otra vez (' || _cerebro_texto_partes(v_parse -> 'partes') || '). No se creo ninguna operacion.',
        'deposito_ya_aplicado', true);
      v_outcome := 'derivado';
      v_text := 'NO SE CREO NADA: el deposito de este cliente ya se aplico al envio que se completo a las '
                || to_char(v_gasto AT TIME ZONE 'America/Guyana', 'HH24:MI') || ' (hace '
                || greatest(0, round(extract(epoch FROM now() - v_gasto) / 3600)::int) || ' h). No se abrio ninguna operacion ni se guardo ningun reparto. '
                || 'No digas que falta el deposito ni que no aparece. Dile al cliente que un companero esta revisando su caso enseguida y no prometas ninguna entrega.';
    ELSIF v_op IS NULL THEN
      -- (277) No deposit yet: the split is PLANNED (parts persisted, one empty operation per part) and applied when a deposit of
      -- exactly the planned total arrives (cerebro_registrar_deposito).
      v_plan := _cerebro_reparto_planear(p_conv, v_parse -> 'partes', true, 'agent:repartir_envio');
      v_outcome := CASE WHEN (v_plan ->> 'ok')::boolean THEN 'planeado' ELSE 'rechazado' END;
      v_text := v_plan ->> 'texto';
    ELSE
      -- (280) Partial deposit: when the parts do not add up to the operation's total but fit inside the verified deposit, the bot is
      -- applying only what is covered now. The rest of the plan stays pending (own empty operation, own data) for the next deposit.
      SELECT s.depositado INTO v_dverif FROM cerebro_saldo_operacion(v_op) s;
      SELECT sum((e ->> 'monto_gyd')::numeric), count(*) INTO v_sum, v_npartes FROM jsonb_array_elements(v_parse -> 'partes') e;
      SELECT CASE WHEN o.mixed_group_id IS NOT NULL
                  THEN (SELECT sum(x.quoted_source_amount) FROM remittance_operations x WHERE x.mixed_group_id = o.mixed_group_id AND x.status <> 'cancelled')
                  ELSE o.quoted_source_amount END
        INTO v_totop FROM remittance_operations o WHERE o.id = v_op;
      v_parcial := coalesce(v_dverif, 0) > 0 AND (v_sum IS DISTINCT FROM v_totop OR v_npartes = 1) AND v_sum <= v_dverif;
      IF v_parcial AND v_npartes = 1 THEN
        -- a single part only makes sense when the plan still has other parts waiting
        SELECT * INTO v_pl FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
        IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pl.partes) e
                                     WHERE e ->> 'servicio' <> (v_parse -> 'partes' -> 0 ->> 'servicio')) THEN
          v_parcial := false;
        END IF;
      END IF;

      -- (291) The holder of the deposit need not be one of the parts (the customer's parts name the services he wants; the operation the money
      -- landed on may be another one of the same conversation, e.g. a recarga the customer then drops). When the holder is not grouped and its
      -- service is not a part, the verified deposit moves WHOLE to the first part that has an open, ungrouped operation without money
      -- (cerebro_modificar_operacion 'mover_deposito' validates the move: locks left by a person, states, minimum of the target) and the holder
      -- keeps 0 (no money: the bot may cancel it). The move runs inside the block below: a refused split rolls it back.
      v_target := NULL;
      IF NOT EXISTS (SELECT 1 FROM remittance_operations h WHERE h.id = v_op AND h.mixed_group_id IS NOT NULL)
         AND NOT (coalesce(cerebro_riel_op(v_op), '') = ANY (ARRAY(SELECT lower(btrim(e ->> 'servicio')) FROM jsonb_array_elements(v_parse -> 'partes') e))) THEN
        SELECT o.id INTO v_target
          FROM jsonb_array_elements(v_parse -> 'partes') WITH ORDINALITY t(e, ord)
          JOIN remittance_operations o ON o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled', 'transferring')
                                      AND o.mixed_group_id IS NULL AND o.id <> v_op AND cerebro_riel_op(o.id) = lower(btrim(t.e ->> 'servicio'))
                                      AND NOT _cerebro_op_tiene_dinero(o.id)
         ORDER BY t.ord, o.created_at, o.id LIMIT 1;
      END IF;

      v_core_op := v_op;
      v_prev_origin := coalesce(current_setting('wacrm.origin', true), '');
      v_prev_actor  := coalesce(current_setting('wacrm.actor', true), '');
      BEGIN
        IF v_target IS NOT NULL THEN
          v_mv := cerebro_modificar_operacion(p_conv, v_op, 'mover_deposito', jsonb_build_object('a', v_target), 'agent:repartir_envio');
          IF coalesce((v_mv ->> 'ok')::boolean, false) THEN
            -- the holder keeps no money: its request amount goes with the money (293: it gets back the amount agreed for it, if any)
            PERFORM set_config('wacrm.origin', 'admin', true);
            PERFORM set_config('wacrm.actor', c_actor, true);
            UPDATE remittance_operations SET quoted_source_amount = coalesce(_cerebro_monto_acordado_previo(v_op), 0), updated_at = now() WHERE id = v_op AND NOT _cerebro_op_tiene_dinero(v_op);
            v_core_op := v_target;
          END IF;
        END IF;
        PERFORM set_config('wacrm.origin', 'admin', true);
        PERFORM set_config('wacrm.actor', c_actor, true);
        v_res := _repartir_envio_core(v_core_op, v_parse -> 'partes', 'automation_mixed_split', c_actor,
                                      'n8n execution ' || coalesce(nullif(btrim(p_execution), ''), 'unknown'), v_parcial);
        PERFORM set_config('wacrm.origin', v_prev_origin, true);
        PERFORM set_config('wacrm.actor', v_prev_actor, true);
      EXCEPTION
        WHEN SQLSTATE '22023' THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          v_outcome := 'rechazado';
          IF SQLERRM LIKE 'part % is below its minimum of %' THEN
            v_a := substring(SQLERRM from '^part ([a-z_]+) ');
            v_text := 'REPARTO NO APLICADO: la parte ' || CASE v_a WHEN 'cuban_card' THEN 'tarjeta CUP' WHEN 'efectivo_usd' THEN 'efectivo USD' ELSE v_a END
                      || ' (' || _cerebro_fmt_monto(substring(SQLERRM from '\(([0-9.]+)\)')::numeric) || ' GYD) esta por debajo de su minimo ('
                      || _cerebro_fmt_monto(substring(SQLERRM from 'minimum of ([0-9.]+)$')::numeric) || ' GYD). No se cambio nada. '
                      || 'Preguntale al cliente si sube esa parte o la deja fuera del reparto.';
          ELSIF SQLERRM LIKE 'the parts add up to % but the total to split is %' THEN
            v_a := substring(SQLERRM from 'add up to ([0-9.]+) but');
            v_b := substring(SQLERRM from 'total to split is ([0-9.]+)$');
            -- (277) Facts instead of a bare refusal: the plan is kept and the answer carries what the Decisor needs.
            -- (280) an existing plan is never overwritten by a refused attempt (the bot may have sent only some of its parts)
            IF NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado WHERE conversation_id = p_conv) THEN
              v_plan := _cerebro_reparto_planear(p_conv, v_parse -> 'partes', false, 'agent:repartir_envio');
            END IF;
            v_text := 'REPARTO NO APLICADO: las partes suman ' || _cerebro_fmt_monto(v_a::numeric) || ' GYD y el deposito a repartir es '
                      || _cerebro_fmt_monto(v_b::numeric) || ' GYD ('
                      || CASE WHEN v_a::numeric > v_b::numeric THEN 'faltan ' || _cerebro_fmt_monto(v_a::numeric - v_b::numeric) || ' GYD para cubrir las partes'
                              ELSE 'sobran ' || _cerebro_fmt_monto(v_b::numeric - v_a::numeric) || ' GYD del deposito' END
                      || '). Partes planeadas: ' || _cerebro_texto_partes(v_parse -> 'partes') || '. No se cambio nada. '
                      || 'Preguntale al cliente que parte cambia (o si deposita el resto) y vuelve a llamar con montos que sumen exactamente '
                      || _cerebro_fmt_monto(v_b::numeric) || ' GYD, o con solo las partes que el deposito verificado cubre (el resto queda pendiente). No prometas ninguna entrega hasta entonces.';
          ELSE
            v_motivo := CASE
              WHEN SQLERRM LIKE 'at least two parts%' THEN 'hacen falta al menos dos servicios'
              WHEN SQLERRM LIKE 'service % appears more than once' THEN 'hay un servicio repetido'
              WHEN SQLERRM LIKE 'the operation''s own service%' THEN 'el servicio de la operacion actual debe ser una de las partes'
              WHEN SQLERRM = 'operation is closed' THEN 'la operacion ya esta cerrada'
              WHEN SQLERRM LIKE 'there is no money to split%' THEN 'la operacion no tiene un monto registrado'
              WHEN SQLERRM LIKE 'group member % is completed%' THEN 'un servicio del grupo ya esta completado'
              ELSE 'el reparto no es valido' END;
            v_text := 'No se pudo repartir: ' || v_motivo || ' (detalle: ' || SQLERRM || '). No cambie nada.';
          END IF;
        WHEN SQLSTATE 'P0001' THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          IF SQLERRM LIKE 'servicio_gate:%' THEN
            v_outcome := 'rechazado';
            v_text := 'No se puede repartir: las partes no coinciden con el servicio resuelto.';
          ELSE
            RAISE;
          END IF;
        WHEN OTHERS THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          RAISE;
      END;

      IF v_res IS NOT NULL THEN
        v_outcome := CASE WHEN v_parcial THEN 'parcial' ELSE 'repartido' END;
        IF v_parcial THEN
          -- (280) The plan keeps only the parts not applied; their operations stay open (and keep their data).
          SELECT * INTO v_pl FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
          IF FOUND THEN
            SELECT coalesce(jsonb_agg(e ORDER BY ord), '[]'::jsonb), coalesce(sum((e ->> 'monto_gyd')::numeric), 0)
              INTO v_pend, v_pend_tot
              FROM jsonb_array_elements(v_pl.partes) WITH ORDINALITY t(e, ord)
             WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_parse -> 'partes') x WHERE x ->> 'servicio' = e ->> 'servicio');
            IF jsonb_array_length(v_pend) = 0 THEN
              DELETE FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
            ELSE
              UPDATE cerebro_reparto_planeado SET partes = v_pend, total_gyd = v_pend_tot, creado_at = now() WHERE conversation_id = p_conv;
              FOR v_e IN SELECT e FROM jsonb_array_elements(v_pend) e LOOP
                PERFORM _cerebro_op_parte(p_conv, v_e ->> 'servicio', 'agent:repartir_envio', 'pending part after partial deposit');
              END LOOP;
              v_pend_txt := _cerebro_texto_partes(v_pend);
            END IF;
          END IF;
        ELSE
          DELETE FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
        END IF;
        FOR v_p IN SELECT * FROM jsonb_array_elements(v_res -> 'partes') LOOP
          SELECT * INTO v_o FROM remittance_operations WHERE id = (v_p ->> 'operation_id')::uuid;
          v_lista := v_lista || (
            CASE v_p ->> 'servicio' WHEN 'cuban_card' THEN 'tarjeta CUP' WHEN 'efectivo_usd' THEN 'efectivo USD' ELSE v_p ->> 'servicio' END
            || ' ' || _cerebro_fmt_monto((v_p ->> 'monto_gyd')::numeric) || ' GYD'
            || CASE WHEN v_o.quoted_destination_amount IS NOT NULL AND v_o.destination_currency IS NOT NULL
                    THEN ' (' || trim_scale(v_o.quoted_destination_amount)::text || ' ' || v_o.destination_currency || ')' ELSE '' END);
        END LOOP;
        v_dep   := (v_res ->> 'depositado')::numeric;
        v_saldo := (v_res ->> 'saldo')::numeric;
        IF v_parcial THEN
          v_text := 'Reparto parcial hecho: ' || array_to_string(v_lista, ', ') || '. Deposito verificado ' || _cerebro_fmt_monto(v_dep)
            || ' GYD; asignado ' || _cerebro_fmt_monto((v_res ->> 'asignado')::numeric) || ' GYD'
            || CASE WHEN (v_res ->> 'sobrante')::numeric > 0
                    THEN ' (sobran ' || _cerebro_fmt_monto((v_res ->> 'sobrante')::numeric) || ' GYD del deposito sin asignar)' ELSE '' END
            || '. ' || CASE WHEN v_pend_txt IS NOT NULL
                            THEN 'Pendiente, con su operacion y sus datos esperando deposito: ' || v_pend_txt || ' (total ' || _cerebro_fmt_monto(v_pend_tot) || ' GYD). '
                                 || 'Cuando el cliente deposite se unira a su operacion.'
                            ELSE 'No quedan partes pendientes.' END;
        ELSE
        v_text := 'Reparto hecho: ' || array_to_string(v_lista, ', ') || '. ' ||
          CASE
            WHEN v_dep > 0 AND v_saldo = 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, todo listo para transferir.'
            WHEN v_dep > 0 AND v_saldo > 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, faltan ' ||
                                                _cerebro_fmt_monto(v_saldo) || ' GYD por depositar para completar.'
            WHEN v_dep > 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, sobran ' ||
                                _cerebro_fmt_monto(-v_saldo) || ' GYD frente al reparto; un operador debe revisarlo.'
            ELSE 'Todavia no hay deposito verificado: queda pendiente el comprobante de ' || _cerebro_fmt_monto(v_dep + v_saldo) || ' GYD.'
          END;
        END IF;
      END IF;
    END IF;
  END IF;

  INSERT INTO tool_execution_log (idempotency_key, tool_name, execution_id, conversation_id, operation_id, arguments, outcome)
  VALUES (coalesce(nullif(btrim(p_execution), ''), gen_random_uuid()::text) || ':repartir_envio:' || md5(coalesce(p_partes, '')),
          'repartir_envio', p_execution, p_conv, v_op, jsonb_build_array(to_jsonb(p_partes)), v_outcome)
  ON CONFLICT (idempotency_key) DO NOTHING;

  RETURN v_text;
END $function$;

-- ACLs of the redefined functions, copied from the live database:
-- core owner-only; the tool wrapper is owner plus service_role.
REVOKE ALL ON FUNCTION public._repartir_envio_core(uuid, jsonb, text, text, text, boolean)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cerebro_repartir_envio(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_repartir_envio(uuid, text, text)
  TO service_role;
