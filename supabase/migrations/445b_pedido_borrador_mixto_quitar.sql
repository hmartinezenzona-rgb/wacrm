-- 445b -- order-draft F3, part 2: post-materialization part removal and edit propagation.
--
--   * _cerebro_borrador_quitar_parte_f3: a materialized part that does not hold the
--     deposit and is editable is cancelled through the existing cancel path
--     (cerebro_modificar_operacion 'cancelar'); the amount becomes surplus. A part
--     holding the deposit keeps part_holds_deposit; a paid operation keeps
--     operation_completed; a group/money refusal reports use_modificar_operacion.
--   * _cerebro_borrador_propagar_parte: an accepted edit updates the part's operation
--     amount (agreed, audited) and its single current order_draft recipient while the
--     operation is not paid or completed.
--   * cerebro_borrador_editar: unchanged entry point, with the two F3 hooks above.
--
-- Rollback: ROLLBACK-445b-pedido_borrador_mixto_quitar.sql restores the 440a
-- cerebro_borrador_editar and drops the two helpers.

-- (445b) F3: remove a materialized part. A part whose operation holds the deposit is
-- refused (part_holds_deposit). A part whose operation is editable and does not hold it
-- is cancelled through the existing cancel path (cerebro_modificar_operacion 'cancelar');
-- when that path refuses (money or a mixed group) the edit reports use_modificar_operacion.
-- The removed amount becomes surplus; it is never redistributed.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_quitar_parte_f3(
  p_borrador uuid, p_edit jsonb, p_exec text, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv   uuid;
  v_rr     jsonb;
  v_pe     jsonb;
  v_parte  uuid;
  v_op_id  uuid;
  v_holder uuid;
  v_cancel jsonb;
  v_sum    jsonb;
BEGIN
  SELECT b.conversation_id INTO v_conv FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
  IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
  v_parte := (v_rr ->> 'parte_id')::uuid;
  v_pe := public._cerebro_borrador_parte_editable(v_parte);
  IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;

  SELECT p.operacion_id INTO v_op_id FROM public.cerebro_borrador_parte p WHERE p.id = v_parte;
  IF v_op_id IS NOT NULL THEN
    v_holder := nullif(public._cerebro_borrador_tiene_deposito(v_conv) ->> 'holder_op', '')::uuid;
    IF v_holder IS NOT NULL AND v_holder = v_op_id THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'part_holds_deposit');
    END IF;
    v_cancel := public.cerebro_modificar_operacion(v_conv, v_op_id, 'cancelar', NULL, p_exec);
    IF NOT coalesce((v_cancel ->> 'ok')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'use_modificar_operacion',
                                'detalle', v_cancel -> 'motivo');
    END IF;
    UPDATE public.cerebro_borrador_parte SET operacion_id = NULL WHERE id = v_parte;
  END IF;

  UPDATE public.cerebro_borrador_parte
     SET estado = 'removed', actualizada_at = now() WHERE id = v_parte;
  IF (SELECT ultima_parte_id FROM public.cerebro_borrador WHERE id = p_borrador) = v_parte THEN
    UPDATE public.cerebro_borrador
       SET ultima_parte_id = (SELECT p.id FROM public.cerebro_borrador_parte p
                               WHERE p.borrador_id = p_borrador AND p.estado = 'active'
                               ORDER BY p.posicion DESC LIMIT 1)
     WHERE id = p_borrador;
  END IF;
  v_sum := public._cerebro_borrador_verificar_suma(p_borrador);
  RETURN jsonb_build_object('ok', true, 'op', 'quitar_parte', 'parte', v_parte,
                            'removed', true, 'sobrante_gyd', v_sum -> 'sobrante_gyd');
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_quitar_parte_f3(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_quitar_parte_f3(uuid, jsonb, text, text) TO service_role;

-- (445b) F3: propagate an accepted edit to the part's operation while it is not paid or
-- completed. The amount is an agreed amount (audited, no money); the single current
-- order_draft recipient takes the new card/phone/name/amount. A completed/transferring/
-- incident operation or an admin-locked one is left untouched (the edit is rejected
-- earlier by _cerebro_borrador_parte_editable).
CREATE OR REPLACE FUNCTION public._cerebro_borrador_propagar_parte(p_parte uuid, p_actor text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p       record;
  v_card    text;
  v_cel     text;
  v_nom     text;
  v_n       int;
BEGIN
  SELECT p.id, p.estado, p.operacion_id, p.monto_gyd,
         o.status AS op_status,
         coalesce(o.admin_locked_fields ? 'beneficiaries', false) AS op_locked
    INTO v_p
    FROM public.cerebro_borrador_parte p
    LEFT JOIN public.remittance_operations o ON o.id = p.operacion_id
   WHERE p.id = p_parte;
  IF NOT FOUND OR v_p.estado <> 'active' OR v_p.operacion_id IS NULL THEN RETURN; END IF;
  IF v_p.op_status IN ('transferring', 'completed', 'incident') THEN RETURN; END IF;
  IF coalesce(v_p.op_locked, false) THEN RETURN; END IF;

  IF coalesce(v_p.monto_gyd, 0) > 0 THEN
    PERFORM public._cerebro_fijar_monto_acordado(
      v_p.operacion_id, v_p.monto_gyd,
      coalesce(nullif(btrim(p_actor), ''), 'agent:editar_pedido'));
  END IF;

  SELECT d.valor INTO v_card FROM public.cerebro_borrador_dato d
   WHERE d.parte_id = p_parte AND d.campo = 'tarjeta'
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
   ORDER BY d.id DESC LIMIT 1;
  SELECT d.valor INTO v_cel FROM public.cerebro_borrador_dato d
   WHERE d.parte_id = p_parte AND d.campo = 'celular'
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
   ORDER BY d.id DESC LIMIT 1;
  SELECT d.valor INTO v_nom FROM public.cerebro_borrador_dato d
   WHERE d.parte_id = p_parte AND d.campo = 'nombre'
     AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
   ORDER BY d.id DESC LIMIT 1;

  -- only a single current order_draft recipient can be updated unambiguously
  SELECT count(*) INTO v_n FROM public.remittance_beneficiaries b
   WHERE b.operation_id = v_p.operacion_id AND b.status = 'vigente' AND b.source = 'order_draft';
  IF v_n = 1 THEN
    UPDATE public.remittance_beneficiaries b
       SET card_number = coalesce(nullif(regexp_replace(coalesce(v_card, ''), '\D', '', 'g'), ''), b.card_number),
           phone       = coalesce(nullif(regexp_replace(coalesce(v_cel, ''), '\D', '', 'g'), ''), b.phone),
           name        = coalesce(nullif(btrim(coalesce(v_nom, '')), ''), b.name),
           amount      = CASE WHEN b.currency = 'CUP' THEN coalesce(v_p.monto_gyd, b.amount) ELSE b.amount END,
           replaced_at = NULL
     WHERE b.operation_id = v_p.operacion_id AND b.status = 'vigente' AND b.source = 'order_draft';
  END IF;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_propagar_parte(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_propagar_parte(uuid, text) TO service_role;

-- (445b) F3: quitar_parte goes through the cancel path when the operation does not
-- hold the deposit, and an accepted edit propagates to its non-paid operation.
CREATE OR REPLACE FUNCTION public.cerebro_borrador_editar(p_conv uuid, p_ediciones jsonb, p_exec text, p_actor text DEFAULT 'agent:editar_pedido'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_edits   jsonb;
  v_clave   text;
  v_draft   uuid;
  v_modo    text;
  v_edit    jsonb;
  v_r       jsonb;
  v_applied jsonb := '[]'::jsonb;
  v_rej     jsonb := '[]'::jsonb;
  v_res     jsonb;
  v_mat     jsonb;
  v_a       jsonb;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  v_modo := public._cerebro_borrador_modo(p_conv);
  v_edits := CASE WHEN jsonb_typeof(p_ediciones) = 'array' THEN p_ediciones
                  WHEN jsonb_typeof(p_ediciones) = 'object' THEN jsonb_build_array(p_ediciones)
                  ELSE '[]'::jsonb END;
  v_clave := 'ed:' || coalesce(nullif(btrim(p_exec), ''), '-') || ':' || md5(v_edits::text);

  -- Idempotency: a replay of the same batch (same exec + same json) changes
  -- nothing and is reported as duplicate_edit.
  IF EXISTS (SELECT 1 FROM public.cerebro_borrador_evento e
              WHERE e.conversation_id = p_conv AND e.clave = v_clave) THEN
    v_res := public.cerebro_borrador_ver(p_conv, p_exec);
    v_res := jsonb_set(v_res, '{modo}', to_jsonb(v_modo));
    v_res := v_res || jsonb_build_object('duplicados', 1, 'cambio', false);
    v_res := jsonb_set(v_res, '{rechazados}',
      coalesce(v_res -> 'rechazados', '[]'::jsonb) ||
      jsonb_build_array(jsonb_build_object('op', 'editar', 'reason', 'duplicate_edit')));
    RETURN v_res;
  END IF;

  v_draft := public._cerebro_borrador_abierto(p_conv, true);
  INSERT INTO public.cerebro_borrador_evento
    (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
  VALUES (p_conv, v_draft, v_clave, 'edit', p_actor, p_exec, v_edits);

  -- Each edit runs in its own subtransaction (a controlled rollback raises
  -- SQLSTATE PB001); an unexpected technical failure escapes.
  FOR v_edit IN SELECT x FROM jsonb_array_elements(v_edits) x LOOP
    BEGIN
      IF lower(btrim(coalesce(v_edit ->> 'op', ''))) = 'quitar_parte' THEN
        v_r := public._cerebro_borrador_quitar_parte_f3(v_draft, v_edit, p_exec, p_actor);
      ELSE
        v_r := public._cerebro_borrador_aplicar_edicion(v_draft, v_edit, p_exec, p_actor);
      END IF;
    EXCEPTION WHEN SQLSTATE 'PB001' THEN
      v_r := jsonb_build_object('ok', false, 'reason', SQLERRM);
    END;
    IF coalesce((v_r ->> 'ok')::boolean, false) THEN
      v_applied := v_applied || jsonb_build_array(v_r);
      -- (445b) propagate an accepted edit to the part's non-paid operation
      IF nullif(v_r ->> 'parte', '') IS NOT NULL THEN
        PERFORM public._cerebro_borrador_propagar_parte((v_r ->> 'parte')::uuid, p_actor);
      END IF;
    ELSE
      v_rej := v_rej || jsonb_build_array(v_r || jsonb_build_object('op', coalesce(v_edit ->> 'op', '?')));
    END IF;
  END LOOP;

  -- (449) An applied edit that set a part's amount explicitly (fijar_monto, or
  -- agregar_parte with an amount; never a 'dudoso' result) settles the doubtful
  -- monto that names that part. Doubts naming other parts stay active.
  FOR v_a IN
    SELECT x FROM jsonb_array_elements(v_applied) x
     WHERE (x ->> 'op') IN ('fijar_monto', 'agregar_parte')
       AND (x ? 'parte')
       AND NOT (x ? 'dudoso')
  LOOP
    PERFORM public._cerebro_borrador_resolver_duda_monto(v_draft, (v_a ->> 'parte')::uuid);
  END LOOP;

  -- (446) The remaining verified deposit fills the single service part with no amount.
  PERFORM public._cerebro_borrador_asignar_total(v_draft);

  IF jsonb_array_length(v_applied) > 0 THEN
    UPDATE public.cerebro_borrador
       SET version = version + 1, actividad_at = now() WHERE id = v_draft;
  END IF;

  UPDATE public.cerebro_borrador_evento
     SET resultado = jsonb_build_object('aplicados', v_applied, 'rechazados', v_rej)
   WHERE conversation_id = p_conv AND clave = v_clave;

  -- Materialization wiring (D-3): only once the materializer exists (441a),
  -- in activo with a verified deposit. 441c owns the writer.
  IF v_modo = 'activo'
     AND to_regprocedure('public._cerebro_borrador_partes_materializables(uuid)') IS NOT NULL
     AND coalesce((public._cerebro_borrador_tiene_deposito(p_conv) ->> 'verificado')::boolean, false) THEN
    v_mat := public.cerebro_registrar_envio(p_conv, NULL, 'automation:pedido_borrador_editar', p_exec);
  END IF;

  v_res := public.cerebro_borrador_ver(p_conv, p_exec);
  v_res := jsonb_set(v_res, '{modo}', to_jsonb(v_modo));
  v_res := jsonb_set(v_res, '{aplicados}', coalesce(v_res -> 'aplicados', '[]'::jsonb) || v_applied);
  v_res := jsonb_set(v_res, '{rechazados}', coalesce(v_res -> 'rechazados', '[]'::jsonb) || v_rej);
  v_res := v_res || jsonb_build_object('cambio', jsonb_array_length(v_applied) > 0);
  IF v_mat IS NOT NULL THEN
    v_res := v_res || jsonb_build_object('materializacion', v_mat);
  END IF;
  RETURN v_res;
END $function$
;

REVOKE ALL ON FUNCTION public.cerebro_borrador_editar(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
