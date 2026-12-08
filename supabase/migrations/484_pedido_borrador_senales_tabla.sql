-- 484 -- order draft: show pending intents inside the rendered `tabla`
-- (design Revision 32 follow-up; coordinator contract gap, 2026-12-08).
--
-- 483 records a role word as a pending `intencion_servicio` signal and exposes
-- it in `senales`. But the Decisor injects only `borrador.tabla`, a sibling
-- field, so the agent never saw `senales`: a genuine single-word request
-- ("quiero una recarga", no amount yet) became invisible and the bot stopped
-- asking for the amount/number, which the old word-created part did.
--
-- Rule: `cerebro_borrador_ver` appends one final line to `tabla`:
--   SENALES: recarga (mencionado, sin monto ni numero)
-- The service is named exactly as the part lines name it (recarga, saldo,
-- clasica, tropical, efectivo_usd). It never enters `faltantes` or `dudas`: a
-- negated or quoted word must not revive the Mirian false positive. The
-- `senales` field stays. No other render field changes.
--
-- The Decisor, the prompt and n8n are untouched: the agent reads this line and
-- decides with the customer's own text.
--
-- Append-only slice of F1. Rollback restores the 483 body.
--
-- Rollback: ROLLBACK-484-pedido-borrador-senales-tabla.sql

CREATE OR REPLACE FUNCTION public.cerebro_borrador_ver(p_conv uuid, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_d public.cerebro_borrador%ROWTYPE;
  v_modo text; v_dep jsonb;
  v_partes jsonb := '[]'::jsonb; v_sueltos jsonb := '[]'::jsonb;
  v_faltantes text[] := ARRAY[]::text[]; v_dudas text[] := ARRAY[]::text[];
  v_msgs jsonb := '[]'::jsonb; v_pistas jsonb := '[]'::jsonb;
  v_suma numeric := 0; v_p record; v_datos jsonb; v_comp jsonb;
  v_suma_chk jsonb; v_sobrante numeric := 0; v_min_pend numeric; v_min_serv numeric;
  v_espera_monto boolean := false;
  v_estado text; v_linea text; v_tabla text; v_resumen text;
  v_f text; v_dd record; v_c record; v_opts text; v_opt text;
  v_nums text; v_ultima int;
  v_senales jsonb := '[]'::jsonb;
BEGIN
  v_modo := public._cerebro_borrador_modo(p_conv);
  SELECT * INTO v_d FROM public.cerebro_borrador
   WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC LIMIT 1;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'modo', v_modo, 'motivo', 'sin_borrador');
  END IF;
  v_dep := public._cerebro_borrador_tiene_deposito(p_conv);
  v_tabla := 'PEDIDO (v' || v_d.version || ')';
  v_resumen := 'Tu pedido:';
  SELECT p.posicion INTO v_ultima FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = v_d.id AND p.id = v_d.ultima_parte_id;

  FOR v_p IN SELECT * FROM public.cerebro_borrador_parte
              WHERE borrador_id = v_d.id AND estado = 'active' ORDER BY posicion LOOP
    v_suma := v_suma + coalesce(v_p.monto_gyd, 0);
    v_comp := public._cerebro_borrador_parte_completa(v_p.id);
    SELECT coalesce(jsonb_object_agg(campo, val), '{}'::jsonb) INTO v_datos FROM (
      SELECT d.campo,
             CASE WHEN d.campo = 'numero_recarga'
                  THEN jsonb_build_object('valores', jsonb_agg(d.valor ORDER BY d.id), 'estado', 'given')
                  WHEN d.campo = 'tarjeta'
                  THEN jsonb_build_object('ult4', right(max(d.valor), 4), 'estado', max(d.estado))
                  ELSE jsonb_build_object('valor', max(d.valor), 'estado', max(d.estado), 'origen', max(d.origen))
             END AS val
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = v_p.id AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       GROUP BY d.campo
    ) x;
    v_estado := CASE WHEN v_p.operacion_id IS NOT NULL THEN 'materialized'
                     WHEN coalesce((v_comp ->> 'completa')::boolean, false) THEN 'complete'
                     ELSE 'incomplete' END;
    v_partes := v_partes || jsonb_build_array(jsonb_build_object(
      'n', v_p.posicion, 'servicio', v_p.servicio, 'monto_gyd', v_p.monto_gyd,
      'monto_original', CASE WHEN v_p.monto_original IS NOT NULL
                             THEN trim_scale(v_p.monto_original)::text || ' ' || coalesce(v_p.moneda_original, 'GYD')
                             ELSE NULL END,
      'datos', v_datos, 'faltan', v_comp -> 'faltan', 'estado', v_estado,
      'operacion_id', v_p.operacion_id));
    FOR v_f IN SELECT * FROM jsonb_array_elements_text(v_comp -> 'faltan') LOOP
      v_faltantes := v_faltantes || ('parte ' || v_p.posicion || ': ' || v_f)::text;
    END LOOP;
    v_linea := v_p.posicion || '. ' || coalesce(v_p.servicio, '?') ||
               CASE WHEN v_p.monto_gyd IS NOT NULL THEN ' ' || trim_scale(v_p.monto_gyd) || ' GYD' ELSE '' END;
    IF v_datos ? 'tarjeta' THEN
      v_linea := v_linea || ' | tarjeta ...' || (v_datos -> 'tarjeta' ->> 'ult4');
    END IF;
    IF v_datos ? 'celular' THEN
      v_linea := v_linea || ' | celular ' || (v_datos -> 'celular' ->> 'valor');
      IF (v_datos -> 'celular' ->> 'origen') = 'audio' THEN
        v_linea := v_linea || ' (audio, confirma)';
      END IF;
    END IF;
    IF v_datos ? 'numero_recarga' THEN
      SELECT string_agg(x, ', ') INTO v_nums FROM jsonb_array_elements_text(v_datos -> 'numero_recarga' -> 'valores') x;
      v_linea := v_linea || ' | numeros ' || v_nums;
    END IF;
    IF jsonb_array_length(coalesce(v_comp -> 'faltan', '[]'::jsonb)) > 0 THEN
      SELECT string_agg(x, ', ') INTO v_nums FROM jsonb_array_elements_text(v_comp -> 'faltan') x;
      v_linea := v_linea || ' | falta ' || v_nums;
    END IF;
    v_linea := v_linea || ' | ' || v_estado;
    v_tabla := v_tabla || E'\n' || v_linea;
    v_resumen := v_resumen || E'\n' || v_linea;
  END LOOP;

  -- (WU2.5 / D-1) The surplus is resolved at run time: 438 creates the checker.
  IF to_regprocedure('public._cerebro_borrador_verificar_suma(uuid)') IS NOT NULL THEN
    v_suma_chk := public._cerebro_borrador_verificar_suma(v_d.id);
    v_sobrante := coalesce((v_suma_chk ->> 'sobrante_gyd')::numeric, 0);
  END IF;
  v_espera_monto := EXISTS (SELECT 1 FROM public.cerebro_borrador_parte p
              WHERE p.borrador_id = v_d.id AND p.estado = 'active'
                AND p.monto_gyd IS NULL AND p.servicio IS NOT NULL);
  IF v_espera_monto THEN
    -- (447) A gap caused by a service part still waiting for its amount is that
    -- part's pending amount, never a surplus to ask about. The available pool is
    -- the verified deposit, else the draft total; name the service minimum when
    -- the pool does not reach it.
    IF coalesce((v_dep ->> 'verificado')::boolean, false)
       AND (v_dep ->> 'monto_gyd') IS NOT NULL THEN
      v_min_pend := v_sobrante;
    ELSE
      SELECT coalesce(v_d.total_gyd, 0) - coalesce(sum(p.monto_gyd), 0) INTO v_min_pend
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_d.id AND p.estado = 'active';
    END IF;
    FOR v_p IN SELECT * FROM public.cerebro_borrador_parte
                WHERE borrador_id = v_d.id AND estado = 'active'
                  AND monto_gyd IS NULL AND servicio IS NOT NULL
                ORDER BY posicion LOOP
      v_min_serv := public._cerebro_minimo_servicio(v_p.servicio, v_p.personas);
      IF v_min_serv IS NOT NULL AND v_min_pend < v_min_serv THEN
        v_faltantes := v_faltantes || ('parte ' || v_p.posicion || ': monto pendiente, minimo ' ||
                                       trim_scale(v_min_serv) || ' GYD')::text;
      END IF;
    END LOOP;
  ELSIF v_sobrante > 0 THEN
    v_faltantes := v_faltantes || ('sobrante ' || trim_scale(v_sobrante) || ' GYD: destino pendiente')::text;
  END IF;

  -- (483) A pending service intent is a SIGNAL, not a missing datum: it is
  -- exposed in `senales` for the agent to decide, never in `faltantes`.
  SELECT coalesce(jsonb_agg(x.serv ORDER BY x.id), '[]'::jsonb) INTO v_senales
    FROM (SELECT DISTINCT ON (d.valor) d.valor AS serv, d.id
            FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_d.id AND d.campo = 'intencion_servicio'
             AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.estado = 'given'
           ORDER BY d.valor, d.id) x;

  FOR v_p IN SELECT * FROM public.cerebro_borrador_dato
              WHERE borrador_id = v_d.id AND parte_id IS NULL
                AND reemplazado_en IS NULL AND estado <> 'doubtful'
                AND campo <> 'intencion_servicio' ORDER BY id LOOP
    v_sueltos := v_sueltos || jsonb_build_array(jsonb_build_object(
      'campo', v_p.campo, 'valor', v_p.valor, 'estado', v_p.estado, 'rol', v_p.rol, 'pendiente', true));
    v_faltantes := v_faltantes || (v_p.campo || ' ' || v_p.valor || ': dueno pendiente')::text;
    v_linea := 'Pendiente: ' || v_p.campo || ' ' || v_p.valor || ' (dueno pendiente)';
    v_tabla := v_tabla || E'\n' || v_linea;
    v_resumen := v_resumen || E'\n' || v_linea;
  END LOOP;

  FOR v_dd IN SELECT * FROM public.cerebro_borrador_dato
               WHERE borrador_id = v_d.id AND estado = 'doubtful' AND reemplazado_en IS NULL ORDER BY id LOOP
    v_opts := '';
    FOR v_c IN SELECT value FROM jsonb_array_elements(coalesce(v_dd.candidatos, '[]'::jsonb)) LOOP
      IF v_c.value ? 'parte_id' THEN
        SELECT 'tarjeta ...' || right(dt.valor, 4) INTO v_opt
          FROM public.cerebro_borrador_dato dt
         WHERE dt.parte_id = (v_c.value ->> 'parte_id')::uuid AND dt.campo = 'tarjeta'
           AND dt.reemplazado_en IS NULL AND dt.estado <> 'doubtful'
         ORDER BY dt.id DESC LIMIT 1;
        v_opt := coalesce(v_opt, 'parte ' || (v_c.value ->> 'parte_id'));
      ELSIF v_c.value ? 'rol' THEN
        v_opt := v_c.value ->> 'rol';
      ELSIF v_c.value ? 'lectura' THEN
        v_opt := coalesce(v_c.value -> 'lectura' ->> 'servicio', v_c.value -> 'lectura' ->> 'moneda', 'lectura');
      ELSE
        v_opt := 'opcion';
      END IF;
      v_opts := CASE WHEN v_opts = '' THEN v_opt ELSE v_opts || ', ' || v_opt END;
    END LOOP;
    v_linea := v_dd.campo || ' ' || v_dd.valor || ': ' || coalesce(nullif(v_opts, ''), 'sin opciones');
    v_dudas := v_dudas || v_linea;
    v_tabla := v_tabla || E'\n' || 'Duda: ' || v_linea;
    v_resumen := v_resumen || E'\n' || 'Duda: ' || v_linea;
  END LOOP;

  v_tabla := v_tabla || E'\n' || 'DEPOSITO: ' ||
    CASE WHEN coalesce((v_dep ->> 'verificado')::boolean, false)
              THEN coalesce((v_dep ->> 'monto_gyd'), '?') || ' GYD verificado'
         WHEN coalesce((v_dep ->> 'adjunto')::boolean, false) THEN 'adjunto, sin verificar'
         ELSE 'sin deposito' END;
  v_tabla := v_tabla || E'\n' || 'ULTIMA PARTE: ' || coalesce(v_ultima::text, '-');

  -- (484) The Decisor injects only `borrador.tabla`, so a pending intent must
  -- be visible here as a SIGNAL line: the agent reads it and decides with the
  -- customer's own text. It never enters faltantes or dudas (a negated or
  -- quoted word must not revive the Mirian false positive).
  IF jsonb_array_length(v_senales) > 0 THEN
    SELECT string_agg(x, ', ') INTO v_nums FROM jsonb_array_elements_text(v_senales) x;
    v_tabla := v_tabla || E'\n' || 'SENALES: ' || v_nums || ' (mencionado, sin monto ni numero)';
  END IF;

  SELECT coalesce(jsonb_agg(jsonb_build_object(
           'id', m.id,
           'hora', to_char(m.creado_at AT TIME ZONE 'America/Guyana', 'HH24:MI'),
           'texto', left(coalesce(m.contenido, ''), 80)) ORDER BY m.creado_at, m.id), '[]'::jsonb)
    INTO v_msgs
    FROM (SELECT * FROM public.session_events
           WHERE conversation_id = p_conv AND contenido IS NOT NULL
             AND creado_at > now() - interval '24 hours'
           ORDER BY creado_at DESC, id DESC LIMIT 5) m;

  SELECT coalesce(jsonb_agg(e.entrada ORDER BY e.id), '[]'::jsonb) INTO v_pistas
    FROM public.cerebro_borrador_evento e
   WHERE e.borrador_id = v_d.id AND e.tipo = 'signal' AND e.clave LIKE 'corr:%';

  RETURN jsonb_build_object(
    'ok', true, 'modo', v_modo, 'borrador_id', v_d.id, 'version', v_d.version,
    'estado', v_d.estado, 'cambio', false,
    'deposito', jsonb_build_object('adjunto', coalesce((v_dep ->> 'adjunto')::boolean, false),
                                   'verificado', coalesce((v_dep ->> 'verificado')::boolean, false),
                                   'monto_gyd', v_dep -> 'monto_gyd'),
    'total', jsonb_build_object('total_gyd', v_d.total_gyd, 'suma_partes_gyd', v_suma,
                                'sobrante_gyd', CASE WHEN v_sobrante > 0 AND NOT v_espera_monto THEN v_sobrante ELSE NULL END),
    'ultima_parte', v_ultima,
    'partes', v_partes, 'sueltos', v_sueltos, 'senales', v_senales,
    'faltantes', to_jsonb(v_faltantes), 'dudas', to_jsonb(v_dudas),
    'mensajes_cliente', v_msgs, 'pistas_correccion', v_pistas,
    'aplicados', '[]'::jsonb, 'rechazados', '[]'::jsonb,
    'materializacion', jsonb_build_object('resultado', 'unchanged', 'detalle', '{}'::jsonb),
    'tabla', v_tabla, 'resumen_cliente', v_resumen);
END $function$;

