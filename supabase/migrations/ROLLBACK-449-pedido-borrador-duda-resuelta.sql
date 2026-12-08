-- ROLLBACK for 449_pedido_borrador_duda_resuelta.sql
-- Restores cerebro_borrador_editar to the body captured with pg_get_functiondef
-- on staging BEFORE 449 (the 446 body), and drops the 449 helper. Self-contained:
-- run it inside a transaction; the staging script compares the function md5
-- after the rollback with the md5 taken before 449.
SET search_path TO 'public';

-- ── cerebro_borrador_editar (pre-449) ────────────────────────────────────────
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
      v_r := public._cerebro_borrador_aplicar_edicion(v_draft, v_edit, p_exec, p_actor);
    EXCEPTION WHEN SQLSTATE 'PB001' THEN
      v_r := jsonb_build_object('ok', false, 'reason', SQLERRM);
    END;
    IF coalesce((v_r ->> 'ok')::boolean, false) THEN
      v_applied := v_applied || jsonb_build_array(v_r);
    ELSE
      v_rej := v_rej || jsonb_build_array(v_r || jsonb_build_object('op', coalesce(v_edit ->> 'op', '?')));
    END IF;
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
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_editar(uuid, jsonb, text, text) TO service_role;

-- ── Drop the 449 helper ──────────────────────────────────────────────────────
DROP FUNCTION IF EXISTS public._cerebro_borrador_resolver_duda_monto(uuid, uuid);
