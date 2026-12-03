-- 437c -- order draft renderer: part completeness and cerebro_borrador_ver.
--
--   * _cerebro_borrador_parte_completa(parte): the 436 per-service rules as a
--     draft predicate. Required fields must be current and non-doubtful; recarga
--     needs cerebro_recarga_unidades(monto) numbers, saldo exactly one, and any
--     current doubtful datum that names the part blocks it (a doubtful datum is
--     stored loose, so each candidate card lacks its phone).
--   * cerebro_borrador_ver(conv): the read-only render contract (parts, loose
--     data, missing and doubtful items, customer messages, correction hints, the
--     compact table and the customer summary). Cards are shown by last-4 only;
--     phones in full; audio-origin values marked "(audio, confirma)". The surplus
--     is read at run time from _cerebro_borrador_verificar_suma (438): while 438
--     is absent the check is skipped and sobrante_gyd stays null.

CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_completa(p_parte uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p public.cerebro_borrador_parte%ROWTYPE;
  v_borrador uuid; v_serv text; v_faltan text[] := ARRAY[]::text[];
  v_campo text; v_req text[]; v_n_num int; v_uni int; v_tipo text; v_dudo boolean;
  v_rec record;
BEGIN
  SELECT * INTO v_p FROM public.cerebro_borrador_parte WHERE id = p_parte;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('completa', false, 'faltan', jsonb_build_array('parte'));
  END IF;
  v_borrador := v_p.borrador_id;
  v_serv := v_p.servicio;
  IF v_serv IS NULL THEN v_faltan := v_faltan || 'servicio'::text; END IF;
  IF v_p.monto_gyd IS NULL OR v_p.monto_gyd <= 0 THEN v_faltan := v_faltan || 'monto'::text; END IF;

  IF v_serv IS NOT NULL THEN
    v_req := CASE v_serv
               WHEN 'cuban_card' THEN ARRAY['tarjeta','celular']
               WHEN 'clasica' THEN ARRAY['tarjeta','celular']
               WHEN 'tropical' THEN ARRAY['tarjeta','celular']
               WHEN 'zelle' THEN ARRAY['zelle_cuenta']
               WHEN 'efectivo_usd' THEN ARRAY['celular','direccion']
               WHEN 'mexico' THEN ARRAY['tipo_mexico']
               WHEN 'recarga' THEN ARRAY[]::text[]
               WHEN 'saldo' THEN ARRAY[]::text[]
               WHEN 'combo' THEN ARRAY[]::text[]
               WHEN 'visa' THEN ARRAY[]::text[]
               ELSE ARRAY[]::text[] END;
    FOREACH v_campo IN ARRAY v_req LOOP
      IF NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                      WHERE d.parte_id = p_parte AND d.campo = v_campo
                        AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_dudo := EXISTS (
          SELECT 1 FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_borrador AND d.campo = v_campo
             AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
             AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                          WHERE c ->> 'parte_id' = p_parte::text));
        v_faltan := v_faltan || (CASE WHEN v_dudo THEN v_campo || ' (en duda)' ELSE v_campo END)::text;
      END IF;
    END LOOP;

    -- mexico: a cuenta also needs its CLABE
    IF v_serv = 'mexico' THEN
      SELECT lower(btrim(d.valor)) INTO v_tipo
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'tipo_mexico'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       ORDER BY d.id DESC LIMIT 1;
      IF v_tipo = 'cuenta' AND NOT EXISTS (
            SELECT 1 FROM public.cerebro_borrador_dato d
             WHERE d.parte_id = p_parte AND d.campo = 'clabe'
               AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'clabe'::text;
      END IF;
    END IF;

    -- recarga / saldo: their numbers and no card
    IF v_serv IN ('recarga', 'saldo') THEN
      IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                  WHERE d.parte_id = p_parte AND d.campo = 'tarjeta'
                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'tarjeta (no aplica)'::text;
      END IF;
      SELECT count(*) INTO v_n_num FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'numero_recarga'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
      v_dudo := EXISTS (
        SELECT 1 FROM public.cerebro_borrador_dato d
         WHERE d.borrador_id = v_borrador AND d.campo = 'numero_recarga'
           AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
           AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                        WHERE c ->> 'parte_id' = p_parte::text));
      IF v_serv = 'saldo' THEN
        IF v_n_num <> 1 THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      ELSE
        v_uni := greatest(1, coalesce(public.cerebro_recarga_unidades(v_p.monto_gyd), 1));
        IF v_n_num < v_uni THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      END IF;
    END IF;
  END IF;

  -- any current doubtful datum of the draft that names this part blocks it
  FOR v_rec IN
    SELECT DISTINCT d.campo
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = v_borrador AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                    WHERE c ->> 'parte_id' = p_parte::text)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM unnest(v_faltan) f WHERE f = v_rec.campo OR f LIKE v_rec.campo || ' %') THEN
      v_faltan := v_faltan || ('en duda: ' || v_rec.campo)::text;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('completa', cardinality(v_faltan) = 0, 'faltan', to_jsonb(v_faltan));
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_parte_completa(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_parte_completa(uuid) TO service_role;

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
  v_suma_chk jsonb; v_sobrante numeric := 0;
  v_estado text; v_linea text; v_tabla text; v_resumen text;
  v_f text; v_dd record; v_c record; v_opts text; v_opt text;
  v_nums text; v_ultima int;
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
  IF v_sobrante > 0 THEN
    v_faltantes := v_faltantes || ('sobrante ' || trim_scale(v_sobrante) || ' GYD: destino pendiente')::text;
  END IF;

  FOR v_p IN SELECT * FROM public.cerebro_borrador_dato
              WHERE borrador_id = v_d.id AND parte_id IS NULL
                AND reemplazado_en IS NULL AND estado <> 'doubtful' ORDER BY id LOOP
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
                                'sobrante_gyd', CASE WHEN v_sobrante > 0 THEN v_sobrante ELSE NULL END),
    'ultima_parte', v_ultima,
    'partes', v_partes, 'sueltos', v_sueltos,
    'faltantes', to_jsonb(v_faltantes), 'dudas', to_jsonb(v_dudas),
    'mensajes_cliente', v_msgs, 'pistas_correccion', v_pistas,
    'aplicados', '[]'::jsonb, 'rechazados', '[]'::jsonb,
    'materializacion', jsonb_build_object('resultado', 'unchanged', 'detalle', '{}'::jsonb),
    'tabla', v_tabla, 'resumen_cliente', v_resumen);
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_ver(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_ver(uuid, text) TO service_role;
