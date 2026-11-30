-- =====================================================================
-- 422 the parts' amounts are applied after every shape is built
--
-- 420 applied _cerebro_partes_con_monto_real before the 'ninguna' branch of the
-- producer; that branch then rebuilt the parts with only the service, so the
-- post-turn producer (Verificar coherencia servicio) wrote the state without the
-- amount (production 2026-11-30, conversation 8afdffb9: partes [{servicio:zelle}]
-- while the operation said 13,000).
--
--   cerebro_resolver_servicio_fijar
--     * the helper call moves after the 'ninguna' branch, so every shape of the
--       parts gets the amount recorded on its operation.
-- Guarded by supabase/staging/assertions/registrar-envio-unico.sql (case E).
-- Rollback: ROLLBACK-422-montos-al-final.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public.cerebro_resolver_servicio_fijar(p_conv uuid, p_declarado text DEFAULT NULL::text, p_intencion text DEFAULT NULL::text, p_monto numeric DEFAULT NULL::numeric, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_r        jsonb;
  v_latest   bigint;
  v_ver      bigint;
  v_servicio text;
  v_intencion text;
  v_partes   jsonb;
  v_duda     jsonb;
  v_origen   text;
  v_motivo   text;
  v_bloqueado boolean;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('version', 0, 'guardado', false, 'motivo', 'sin_conversacion');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  SELECT coalesce(max(r.version), 0) INTO v_latest
    FROM public.cerebro_servicio_resuelto r
   WHERE r.conversation_id = p_conv;

  v_r := public.cerebro_resolver_servicio(p_conv, p_declarado, p_intencion, p_monto, now());
  v_motivo := coalesce(v_r ->> 'motivo', '');

  IF v_motivo = 'error' THEN
    RETURN v_r || jsonb_build_object(
      'resolucion', v_r,
      'resolver_version', coalesce((v_r ->> 'version')::int, 2),
      'version', v_latest,
      'guardado', false);
  END IF;

  -- (405) In a mixed send the persisted `servicio` is the HOLDER's rail (en_curso),
  -- never the declared target: `partes` keeps only the additional services and
  -- the gate's expected set is the union of both. Persisting the target as the
  -- holder lost the anchor service and every real split was rejected.
  -- With no applicable action the resolver reports the CURRENT rail, but the
  -- state must hold what the customer declared: a declared recarga waiting for
  -- its money is still a recarga, and that is what the deposit converts into.
  v_servicio := CASE WHEN v_r ->> 'accion' IN ('mixto', 'aparte')
                     THEN coalesce(nullif(v_r ->> 'en_curso', ''), nullif(v_r ->> 'servicio', ''))
                     WHEN v_r ->> 'accion' = 'ninguna'
                     THEN coalesce(nullif(v_r #>> '{evidencia,declarado}', ''), nullif(v_r ->> 'servicio', ''))
                     ELSE nullif(v_r ->> 'servicio', '') END;
  v_intencion := CASE WHEN lower(coalesce(p_intencion, '')) = 'agregar'
                      THEN 'agregar' ELSE 'cambiar' END;

  v_partes := CASE
    WHEN v_r ->> 'accion' = 'mixto' THEN coalesce(v_r -> 'adicionales', '[]'::jsonb)
    WHEN v_r ->> 'accion' = 'aparte' THEN CASE
      WHEN jsonb_typeof(v_r -> 'adicionales') = 'array'
       AND jsonb_array_length(v_r -> 'adicionales') > 0 THEN v_r -> 'adicionales'
      ELSE jsonb_build_array(jsonb_build_object(
        'servicio', coalesce(nullif(v_r ->> 'convertir_a', ''), nullif(v_r ->> 'servicio', '')),
        'monto_gyd', v_r -> 'minimo_gyd',
        'aparte', true)) END
    ELSE '[]'::jsonb
  END;
  IF v_partes IS NULL OR jsonb_typeof(v_partes) <> 'array' THEN
    v_partes := '[]'::jsonb;
  END IF;

  -- (405) A declaration that cannot be applied yet does not erase the rest of the
  -- send: the other open operations stay writable, so they are kept as parts.
  IF v_r ->> 'accion' = 'ninguna' AND v_servicio IS NOT NULL THEN
    v_partes := coalesce((
      SELECT jsonb_agg(jsonb_build_object('servicio', e ->> 'servicio') ORDER BY e ->> 'servicio')
        FROM jsonb_array_elements(coalesce(v_r -> 'operaciones', '[]'::jsonb)) e
       WHERE nullif(btrim(e ->> 'servicio'), '') IS NOT NULL
         AND lower(btrim(e ->> 'servicio')) <> lower(v_servicio)
         AND coalesce(e ->> 'status', '') NOT IN ('completed', 'cancelled')), '[]'::jsonb);
  END IF;
  -- (422) the amounts are applied AFTER every parts shape is built: the 'ninguna'
  -- branch above rebuilds the list with only the service, and 420 was applied
  -- before it, so the state lost the amount on the post-turn producer.
  v_partes := _cerebro_partes_con_monto_real(p_conv, v_partes);

  -- (405) A doubt is money ambiguity, never a business state and never "several
  -- empty operations": with no money there is nothing to misattribute, each
  -- service keeps its own operation, and freezing the conversation would stop
  -- a customer from building a three-service send before paying.
  v_bloqueado := NOT coalesce((v_r ->> 'permitido')::boolean, false)
    AND v_motivo IN ('grupo_mixto', 'depositos_separados');
  v_duda := CASE WHEN v_bloqueado THEN jsonb_build_object(
      'motivo', v_motivo,
      'mensaje', v_r ->> 'mensaje',
      'minimo_gyd', v_r -> 'minimo_gyd',
      'faltante_gyd', v_r -> 'faltante_gyd')
    ELSE NULL END;

  v_origen := coalesce(nullif(btrim(public.wacrm_current_actor()), ''),
                       'automation:resolver');

  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, ejecucion, version)
  VALUES (p_conv, v_servicio, v_intencion, v_partes, v_duda, v_origen, p_exec, 1)
  ON CONFLICT (conversation_id) DO UPDATE
    SET servicio     = EXCLUDED.servicio,
        intencion    = EXCLUDED.intencion,
        partes       = EXCLUDED.partes,
        duda         = EXCLUDED.duda,
        origen       = EXCLUDED.origen,
        ejecucion    = EXCLUDED.ejecucion,
        version      = public.cerebro_servicio_resuelto.version + 1,
        resuelto_at  = now(),
        consumido_en = NULL
  RETURNING version INTO v_ver;

  RETURN v_r || jsonb_build_object(
    'resolucion', v_r,
    'resolver_version', coalesce((v_r ->> 'version')::int, 2),
    'version', v_ver,
    'intencion', v_intencion,
    'partes', v_partes,
    'duda', v_duda,
    'origen', v_origen,
    'ejecucion', p_exec,
    'guardado', true);
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'version', coalesce(v_latest, 0),
    'guardado', false,
    'motivo', 'error',
    'sqlstate', SQLSTATE,
    'detalle', SQLERRM);
END
$function$;
REVOKE ALL ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  FROM PUBLIC, anon, authenticated;
