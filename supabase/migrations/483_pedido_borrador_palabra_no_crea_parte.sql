-- 483 -- order draft: a role word is a signal, never a part
-- (design Revision 32, owner-approved 2026-12-08).
--
-- Rule: a `palabra` item NEVER creates a part. It records one pending intent
-- on the draft (`cerebro_borrador_dato` with campo='intencion_servicio',
-- valor = the service, rol = the mapped role, parte_id NULL, estado='given',
-- plus the item's origen/evento_id/mensaje_ts/orden). A later intent
-- supersedes the earlier ones; the last explicit word wins.
--
-- A part is born only from data: the phone a recarga/saldo intent needs, the
-- card a clasica/tropical intent needs, the phone an efectivo_usd intent
-- needs, an amount with a computable reading for the intent's service, or the
-- agent's agregar_parte/cambiar_servicio edit. Whenever a part of service S is
-- created by any route, the pending intents of S are consumed.
--
-- Root cause: the ingest created a part from a role word (465: a `palabra`
-- item with a recarga/saldo/variant role called
-- _cerebro_borrador_nueva_parte). Two production incidents came from that: a
-- banned-words list containing "Recarga" and the phrase "no le cobren
-- recarga" each became a phantom service. This fixes the structure, not the
-- phrases.
--
-- `cerebro_borrador_ver` exposes pending intents in `senales` (service names)
-- and never in `faltantes`; the agent decides whether to ask.
--
-- Functions redefined: cerebro_borrador_ingerir, cerebro_borrador_ver,
-- _cerebro_borrador_aplicar_edicion. The dato checks widen to accept the new
-- campo and its mapped roles.
--
-- Append-only slice of F1; production untouched (staging only).
--
-- Rollback: ROLLBACK-483-pedido-borrador-palabra-senal.sql

ALTER TABLE public.cerebro_borrador_dato
  DROP CONSTRAINT cerebro_borrador_dato_campo_check;
ALTER TABLE public.cerebro_borrador_dato
  ADD CONSTRAINT cerebro_borrador_dato_campo_check
  CHECK (campo = ANY (ARRAY['tarjeta'::text, 'celular'::text, 'nombre'::text,
                            'zelle_cuenta'::text, 'zelle_nombre'::text, 'clabe'::text,
                            'banco'::text, 'direccion'::text, 'tipo_mexico'::text,
                            'numero_recarga'::text, 'monto'::text,
                            'intencion_servicio'::text]));

ALTER TABLE public.cerebro_borrador_dato
  DROP CONSTRAINT cerebro_borrador_dato_rol_check;
ALTER TABLE public.cerebro_borrador_dato
  ADD CONSTRAINT cerebro_borrador_dato_rol_check
  CHECK (rol = ANY (ARRAY['card_contact'::text, 'recarga_target'::text,
                          'saldo_target'::text, 'clasica_target'::text,
                          'tropical_target'::text, 'efectivo_usd_target'::text]));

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

CREATE OR REPLACE FUNCTION public.cerebro_borrador_ingerir(p_conv uuid, p_items jsonb, p_exec text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_draft    uuid;
  v_modo     text;
  v_item     jsonb;
  v_tipo     text;
  v_origen   text;
  v_ev       bigint;
  v_orden    int;
  v_val      text;
  v_moneda   text;
  v_ts       timestamptz;
  v_wamid    text;
  v_rc       int;
  v_clave    text;
  v_dup      int := 0;
  v_prov     jsonb;
  v_reg      jsonb;
  v_role     jsonb;
  v_parte    uuid;
  v_applied  jsonb := '[]'::jsonb;
  v_rej      jsonb := '[]'::jsonb;
  v_amt      numeric;
  v_reads    jsonb;
  v_valids   jsonb;
  v_n        int;
  v_serv     text;
  v_monto    numeric;
  v_services text[];
  v_sum      jsonb;
  v_cands    jsonb;
  v_corr     jsonb;
  v_res      jsonb;
  v_mat      jsonb;
  v_items_ord jsonb;
  v_pos       int;
  v_montos    jsonb := '[]'::jsonb;
  v_monto_tot int;
  v_mrec      jsonb;
  v_mpos      int;
  v_mseq      int;
  v_mapa      jsonb := '{}'::jsonb;
  v_target    uuid;
  v_target_tx text;
  v_activas   int;
  v_restantes int;
  v_cands_n   int;
  v_lectura   jsonb;
  v_valids_serv jsonb;
  v_pareo     text;
  v_serv_t    text;
  v_parte_monto numeric;
  v_datos_burst jsonb := '[]'::jsonb;
  v_n_datos   int;
  v_pair      jsonb := '{}'::jsonb;
  v_pairseq   int;
  v_drec      jsonb;
  v_cands_all int;
  v_cands_free int;
  v_nombres   jsonb := '[]'::jsonb;
  v_cuentas_burst jsonb := '[]'::jsonb;
  v_nrec      jsonb;
  v_npos      int;
  v_nseq      int;
  v_ntarget   uuid;
  v_npareo    text;
  v_nombre_tot int;
  v_pending_id bigint;
  v_numval    text;
  v_numev     bigint;
  v_disp      numeric;
  v_palabras  jsonb;
  v_word_ok   boolean;
  v_rol_word  text;
  v_serv_card text;
  v_pv       numeric;
  v_pp       numeric;
  v_price    numeric;
  v_saldo_p  numeric;
  v_serv_amt text;
  v_top      text;
  v_intent_serv text;
  v_has_intent boolean;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  v_modo := public._cerebro_borrador_modo(p_conv);
  v_draft := public._cerebro_borrador_abierto(p_conv, true);

  -- (465) The live top-up signals: a whole multiple of the promo price is a
  -- recarga, a whole multiple of the saldo price is saldo (owner rule
  -- 2026-12-04). Read live so a promo/price change needs no code change.
  SELECT v.precio_gyd INTO v_pv
    FROM public.cerebro_promo_vigente((now() AT TIME ZONE 'America/Guyana')::date) v;
  SELECT p.precio_gyd INTO v_pp
    FROM public.cerebro_promo_proxima((now() AT TIME ZONE 'America/Guyana')::date) p;
  v_price := coalesce(v_pv, v_pp, nullif(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);
  v_saldo_p := public.cerebro_saldo_precio();

  -- (450) One ordered view of the burst: an amount binds to the part of the
  -- nearest datum before it in the order the customer wrote the message.
  SELECT coalesce(jsonb_agg(x.val ORDER BY coalesce(nullif(x.val ->> 'ts', '')::timestamptz, now()),
                                                 nullif(x.val ->> 'evento_id', '')::bigint NULLS LAST,
                                                 coalesce(nullif(x.val ->> 'orden', '')::int, 0),
                                                 x.ord), '[]'::jsonb)
    INTO v_items_ord
    FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) WITH ORDINALITY x(val, ord);

  FOR v_pos IN
    SELECT g FROM generate_series(0, jsonb_array_length(v_items_ord) - 1) g
  LOOP
    v_item := v_items_ord -> v_pos;
    v_tipo := lower(coalesce(v_item ->> 'tipo', ''));
    v_origen := lower(coalesce(nullif(v_item ->> 'origen', ''), 'text'));
    v_ev := nullif(v_item ->> 'evento_id', '')::bigint;
    v_orden := coalesce(nullif(v_item ->> 'orden', '')::int, 0);
    v_val := v_item ->> 'valor';
    v_moneda := nullif(v_item ->> 'moneda', '');
    v_ts := coalesce(nullif(v_item ->> 'ts', '')::timestamptz, now());
    v_wamid := nullif(v_item ->> 'wamid', '');

    -- Idempotency: one ingest event per item.
    v_clave := 'ing:' || coalesce(v_wamid, v_ev::text, '-') || ':' || v_orden::text
               || ':' || v_tipo || ':' || left(coalesce(v_val, ''), 64);
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv, v_draft, v_clave, 'ingest', 'automation', p_exec, v_item)
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    GET DIAGNOSTICS v_rc = ROW_COUNT;
    IF v_rc = 0 THEN
      v_dup := v_dup + 1;
      INSERT INTO public.cerebro_borrador_evento
        (conversation_id, borrador_id, clave, tipo, actor, entrada, resultado)
      VALUES (p_conv, v_draft, 'dup:' || v_clave, 'ingest', 'automation', v_item,
              jsonb_build_object('duplicate_edit', true))
      ON CONFLICT (conversation_id, clave) DO NOTHING;
      CONTINUE;
    END IF;

    IF v_tipo = 'tarjeta' THEN
      v_prov := public._cerebro_borrador_dato_del_cliente(p_conv, 'tarjeta', v_val, v_ev);
      IF NOT coalesce((v_prov ->> 'ok')::boolean, false) THEN
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'tarjeta', 'reason', v_prov ->> 'reason'));
        CONTINUE;
      END IF;
      -- (456) A repeated card datum reuses its part; it never creates a second.
      SELECT p.id INTO v_parte
        FROM public.cerebro_borrador_parte p
        JOIN public.cerebro_borrador_dato d ON d.parte_id = p.id AND d.campo = 'tarjeta'
                                           AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       WHERE p.borrador_id = v_draft AND p.estado = 'active'
         AND d.valor = (v_prov ->> 'valor')
       ORDER BY p.posicion LIMIT 1;
      IF v_parte IS NULL THEN
        -- (461/462) A pending card-variant intent names the new card part.
        -- The intent may already carry an amount; it is still the placeholder
        -- for the card datum, never a separate order line.
        SELECT p.id INTO v_parte
          FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active'
           AND p.servicio IN ('clasica', 'tropical')
           AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                            WHERE d.parte_id = p.id AND d.campo = 'tarjeta'
                              AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
         ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
        IF v_parte IS NOT NULL THEN
          -- (462) Several waiting intents for the same family: the oldest
          -- takes the datum and the rest are removed. A part that already
          -- carries a card datum is never merged.
          UPDATE public.cerebro_borrador_parte p
             SET estado = 'removed', actualizada_at = now()
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.id <> v_parte
             AND p.servicio IN ('clasica', 'tropical')
             AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                              WHERE d.parte_id = p.id AND d.campo = 'tarjeta'
                                AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful');
        ELSE
          -- (460) A card-variant word in the same burst names the card's
          -- service. Only at creation: a repeated card reusing its part never
          -- overrides a service already set, and the scan only feeds the card
          -- branch (a variant word never retypes a Zelle account).
          SELECT CASE (public._cerebro_borrador_palabras_rol() ->> lower(btrim(x.item ->> 'valor')))
                   WHEN 'clasica_target' THEN 'clasica'
                   WHEN 'tropical_target' THEN 'tropical'
                   WHEN 'efectivo_usd_target' THEN 'efectivo_usd'
                 END
            INTO v_serv_card
            FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) WITH ORDINALITY AS x(item, ord)
           WHERE lower(coalesce(x.item ->> 'tipo', '')) = 'palabra'
             AND (public._cerebro_borrador_palabras_rol() ->> lower(btrim(x.item ->> 'valor')))
                 IN ('clasica_target', 'tropical_target', 'efectivo_usd_target')
           ORDER BY x.ord
           LIMIT 1;
          -- (483) No variant word in this burst: a pending clasica/tropical
          -- intent from an earlier burst names the card's service.
          IF v_serv_card IS NULL THEN
            SELECT d.valor INTO v_serv_card
              FROM public.cerebro_borrador_dato d
             WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
               AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
               AND d.valor IN ('clasica', 'tropical')
             ORDER BY d.id DESC LIMIT 1;
          END IF;
          v_serv_card := coalesce(v_serv_card, 'cuban_card');
          v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv_card);
        END IF;
        -- (483) The datum satisfies any pending intent of the part's service.
        UPDATE public.cerebro_borrador_dato d
           SET reemplazado_en = now()
         WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
           AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
           AND d.valor = (SELECT p.servicio FROM public.cerebro_borrador_parte p WHERE p.id = v_parte);
      END IF;
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'tarjeta', v_val, 'given',
                 v_origen, NULL, NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
      IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
        v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'tarjeta', 'parte', v_parte, 'ult4', right(v_reg ->> 'valor', 4)));
      ELSE
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'tarjeta', 'reason', v_reg ->> 'reason'));
      END IF;

    ELSIF v_tipo = 'celular' THEN
      v_intent_serv := NULL;
      -- A correction hint in the same message keeps the named datum pending.
      SELECT x INTO v_corr FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
       WHERE lower(coalesce(x ->> 'tipo', '')) = 'correccion'
         AND nullif(x ->> 'evento_id', '')::bigint = v_ev
         AND regexp_replace(coalesce(x ->> 'valor', ''), '\D', '', 'g')
             = regexp_replace(coalesce(v_val, ''), '\D', '', 'g')
       LIMIT 1;
      IF v_corr IS NOT NULL THEN
        INSERT INTO public.cerebro_borrador_evento
          (conversation_id, borrador_id, clave, tipo, actor, entrada)
        VALUES (p_conv, v_draft, 'corr:' || coalesce(v_ev::text, '-') || ':' || v_orden::text,
                'signal', 'system',
                jsonb_build_object('ultimos4', v_corr ->> 'ref_ultimos4', 'campo', 'celular',
                                   'valor', v_val, 'mensaje_id', v_ev))
        ON CONFLICT (conversation_id, clave) DO NOTHING;
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                   v_origen, NULL, NULL, 'correction_hint', v_ev, v_ts, v_orden, v_wamid);
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], 'null'::jsonb);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'celular', 'pendiente', 'correction_hint'));
        CONTINUE;
      END IF;

      v_role := public._cerebro_borrador_rol_numero(v_draft, v_item, p_items);
      IF coalesce((v_role ->> 'doubtful')::boolean, false) THEN
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'doubtful',
                   v_origen, NULL, v_role -> 'candidatos', v_role ->> 'motivo', v_ev, v_ts, v_orden, v_wamid);
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], 'null'::jsonb);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'celular', 'doubtful', v_role ->> 'motivo'));
      ELSIF (v_role ? 'pendiente') THEN
        -- (483) A word or amount role is a SIGNAL, never a part. The phone is
        -- the datum that births the part only when a pending intent of that
        -- service exists (a word in this burst, or one from an earlier burst).
        IF (v_role ->> 'rol') IN ('recarga_target', 'saldo_target') THEN
          -- The last top-up word in THIS burst (with the 465 amount reading)
          -- is newer than any recorded intent; otherwise use the pending one.
          v_palabras := public._cerebro_borrador_palabras_rol();
          SELECT CASE (v_palabras ->> lower(btrim(x.item ->> 'valor')))
                   WHEN 'recarga_target' THEN 'recarga'
                   WHEN 'saldo_target' THEN 'saldo'
                 END
            INTO v_intent_serv
            FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) WITH ORDINALITY x(item, ord)
           WHERE lower(coalesce(x.item ->> 'tipo', '')) = 'palabra'
             AND (v_palabras ->> lower(btrim(x.item ->> 'valor'))) IN ('recarga_target', 'saldo_target')
           ORDER BY x.ord DESC
           LIMIT 1;
          IF v_intent_serv IS NOT NULL THEN
            SELECT CASE WHEN count(DISTINCT r) = 1 THEN min(r) END INTO v_serv_amt
              FROM (
                SELECT (regexp_replace(x ->> 'valor', '[^0-9.]', '', 'g'))::numeric AS a
                  FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
                 WHERE lower(coalesce(x ->> 'tipo', '')) = 'monto'
                   AND coalesce(x ->> 'valor', '') ~ '[0-9]'
              ) mi
              CROSS JOIN LATERAL (VALUES
                (CASE WHEN v_price IS NOT NULL AND v_price > 0
                           AND mod(mi.a, v_price) = 0 THEN 'recarga' END),
                (CASE WHEN v_saldo_p IS NOT NULL AND v_saldo_p > 0
                           AND mod(mi.a, v_saldo_p) = 0 THEN 'saldo' END)
              ) rr(r)
             WHERE r IS NOT NULL;
            IF v_serv_amt IS NOT NULL THEN
              v_intent_serv := v_serv_amt;
            END IF;
          ELSE
            SELECT d.valor INTO v_intent_serv
              FROM public.cerebro_borrador_dato d
             WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
               AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
               AND d.valor IN ('recarga', 'saldo')
             ORDER BY d.id DESC LIMIT 1;
          END IF;
        ELSIF (v_role ->> 'rol') = 'efectivo_usd_target' THEN
          v_intent_serv := 'efectivo_usd';
        END IF;

        IF v_intent_serv IN ('recarga', 'saldo') THEN
          v_serv := v_intent_serv;
          -- (477) The same number already held by a part of this service is the
          -- same intention: never a second part, never a duplicated number.
          SELECT p.id INTO v_parte
            FROM public.cerebro_borrador_parte p
            JOIN public.cerebro_borrador_dato d ON d.parte_id = p.id
           WHERE p.borrador_id = v_draft AND p.estado = 'active'
             AND p.servicio = v_serv
             AND d.campo IN ('numero_recarga', 'celular')
             AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
             AND public._cerebro_borrador_normalizar('celular', d.valor)
               = public._cerebro_borrador_normalizar('celular', v_val)
           ORDER BY p.posicion
           LIMIT 1;
          IF v_parte IS NOT NULL THEN
            v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'celular', 'repetido', v_parte));
            CONTINUE;
          END IF;
          v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'numero_recarga', v_val, 'given',
                     v_origen, CASE v_serv WHEN 'recarga' THEN 'recarga_target' ELSE 'saldo_target' END,
                     NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          -- (483) The phone satisfies the pending intent of this service.
          UPDATE public.cerebro_borrador_dato d
             SET reemplazado_en = now()
           WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
             AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_serv;
          UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
          v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
          v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'celular', 'rol', CASE v_serv WHEN 'recarga' THEN 'recarga_target' ELSE 'saldo_target' END,
            'parte', v_parte, 'creada', true));

        ELSIF v_intent_serv = 'efectivo_usd' THEN
          -- (483) The phone is the datum an efectivo_usd intent needs.
          v_parte := NULL;
          SELECT p.id INTO v_parte
            FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active'
             AND p.servicio = 'efectivo_usd'
             AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                              WHERE d.parte_id = p.id AND d.campo = 'celular'
                                AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
                                AND d.valor IS DISTINCT FROM v_val)
           ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
          IF v_parte IS NULL THEN
            v_parte := public._cerebro_borrador_nueva_parte(v_draft, 'efectivo_usd');
          ELSE
            UPDATE public.cerebro_borrador_parte p
               SET estado = 'removed', actualizada_at = now()
             WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.id <> v_parte
               AND p.servicio = 'efectivo_usd'
               AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                                WHERE d.parte_id = p.id AND d.campo = 'celular'
                                  AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful');
          END IF;
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'celular', v_val, 'given',
                     v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
            UPDATE public.cerebro_borrador_dato d
               SET reemplazado_en = now()
             WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
               AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = 'efectivo_usd';
            UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
            v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
            v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'celular', 'rol', 'card_contact', 'parte', v_parte, 'efectivo_intent', true));
          ELSE
            v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
          END IF;

        ELSE
          -- No intent: a loose number stays generic until another route claims
          -- it. A number with no service word or intent still creates nothing.
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                     v_origen, 'card_contact',
                     NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], 'null'::jsonb);
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'celular', 'pendiente', v_role ->> 'rol'));
        END IF;
      ELSIF (v_role ->> 'rol') IN ('recarga_target', 'saldo_target') THEN
        v_parte := (v_role ->> 'parte_id')::uuid;
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'numero_recarga', v_val, 'given',
                   v_origen, v_role ->> 'rol', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
        IF v_parte IS NOT NULL THEN
          UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
        END IF;
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text],
                   CASE WHEN v_parte IS NOT NULL THEN to_jsonb(v_parte) ELSE 'null'::jsonb END);
        IF v_parte IS NOT NULL THEN
          v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
        END IF;
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'celular', 'rol', v_role ->> 'rol', 'parte', v_parte));
      ELSE
        -- (461) A pending efectivo_usd intent takes the loose phone: the
        -- service requires the phone, not a card.
        v_parte := NULL;
        SELECT p.id INTO v_parte
          FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active'
           AND p.servicio = 'efectivo_usd'
           AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                            WHERE d.parte_id = p.id AND d.campo = 'celular'
                              AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
                              AND d.valor IS DISTINCT FROM v_val)
         ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
        IF v_parte IS NOT NULL THEN
          -- (462) The oldest waiting intent takes the phone; the rest are removed.
          UPDATE public.cerebro_borrador_parte p
             SET estado = 'removed', actualizada_at = now()
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.id <> v_parte
             AND p.servicio = 'efectivo_usd'
             AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                              WHERE d.parte_id = p.id AND d.campo = 'celular'
                                AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful');
        END IF;
        -- (483) A pending intent from an earlier burst is a signal; the phone
        -- is the datum that births its part.
        IF v_parte IS NULL THEN
          SELECT d.valor INTO v_intent_serv
            FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
             AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
             AND d.valor IN ('recarga', 'saldo', 'efectivo_usd')
           ORDER BY d.id DESC LIMIT 1;
          IF v_intent_serv IN ('recarga', 'saldo') THEN
            v_serv := v_intent_serv;
            v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
            v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'numero_recarga', v_val, 'given',
                       v_origen, CASE v_serv WHEN 'recarga' THEN 'recarga_target' ELSE 'saldo_target' END,
                       NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
            IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
              UPDATE public.cerebro_borrador_dato d
                 SET reemplazado_en = now()
               WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
                 AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_serv;
              UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
              v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
              v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
              v_applied := v_applied || jsonb_build_array(jsonb_build_object(
                'op', 'celular', 'rol', CASE v_serv WHEN 'recarga' THEN 'recarga_target' ELSE 'saldo_target' END,
                'parte', v_parte, 'creada', true));
            ELSE
              v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
            END IF;
            CONTINUE;
          ELSIF v_intent_serv = 'efectivo_usd' THEN
            v_parte := public._cerebro_borrador_nueva_parte(v_draft, 'efectivo_usd');
          END IF;
        END IF;
        IF v_parte IS NOT NULL THEN
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'celular', v_val, 'given',
                     v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
            IF v_intent_serv = 'efectivo_usd' THEN
              UPDATE public.cerebro_borrador_dato d
                 SET reemplazado_en = now()
               WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
                 AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = 'efectivo_usd';
            END IF;
            UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
            v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
            v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'celular', 'rol', 'card_contact', 'parte', v_parte, 'efectivo_intent', true));
          ELSE
            v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
          END IF;
        ELSE
          -- card_contact: store loose, then D1 pairing decides.
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                     v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
            v_role := public._cerebro_borrador_pareo_d1(v_draft, (v_reg ->> 'id')::bigint);
            SELECT d.parte_id INTO v_parte FROM public.cerebro_borrador_dato d
             WHERE d.id = (v_reg ->> 'id')::bigint;
            v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text],
                       CASE WHEN v_parte IS NOT NULL THEN to_jsonb(v_parte) ELSE 'null'::jsonb END);
            IF v_parte IS NOT NULL THEN
              v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
            END IF;
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'celular', 'pareo', coalesce(v_role ->> 'pareo', v_role ->> 'pendiente', 'ok')));
          ELSE
            v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
          END IF;
        END IF;
      END IF;

    ELSIF v_tipo = 'monto' THEN
      -- (450) Amount items are applied after the loop, once every datum of the
      -- burst has its part, so adjacency is resolved in the customer's order.
      v_montos := v_montos || jsonb_build_array(jsonb_build_object(
        'item', v_item, 'pos', v_pos, 'seq', jsonb_array_length(v_montos) + 1));

    ELSIF v_tipo = 'palabra' THEN
      -- (483) A role word is a SIGNAL, never a part (design Revision 32): it
      -- records one pending `intencion_servicio` datum on the draft. The last
      -- explicit word supersedes the earlier ones.
      v_rol_word := (public._cerebro_borrador_palabras_rol() ->> lower(btrim(coalesce(v_val, ''))));
      v_serv := CASE v_rol_word
                  WHEN 'recarga_target' THEN 'recarga'
                  WHEN 'saldo_target' THEN 'saldo'
                  WHEN 'clasica_target' THEN 'clasica'
                  WHEN 'tropical_target' THEN 'tropical'
                  WHEN 'efectivo_usd_target' THEN 'efectivo_usd'
                END;
      IF v_serv IS NOT NULL THEN
        -- (465) A generic top-up word carries intent, not a service: when the
        -- call's own amount items have exactly one top-up reading, that reading
        -- decides recarga vs saldo. Ambiguous (both) or absent -> the word's
        -- mapped role stands.
        IF v_rol_word IN ('recarga_target', 'saldo_target') THEN
          SELECT CASE WHEN count(DISTINCT r) = 1 THEN min(r) END INTO v_serv_amt
            FROM (
              SELECT (regexp_replace(x ->> 'valor', '[^0-9.]', '', 'g'))::numeric AS a
                FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
               WHERE lower(coalesce(x ->> 'tipo', '')) = 'monto'
                 AND coalesce(x ->> 'valor', '') ~ '[0-9]'
            ) mi
            CROSS JOIN LATERAL (VALUES
              (CASE WHEN v_price IS NOT NULL AND v_price > 0
                         AND mod(mi.a, v_price) = 0 THEN 'recarga' END),
              (CASE WHEN v_saldo_p IS NOT NULL AND v_saldo_p > 0
                         AND mod(mi.a, v_saldo_p) = 0 THEN 'saldo' END)
            ) rr(r)
           WHERE r IS NOT NULL;
          IF v_serv_amt IS NOT NULL THEN
            v_serv := v_serv_amt;
            v_rol_word := CASE v_serv WHEN 'recarga' THEN 'recarga_target' ELSE 'saldo_target' END;
          END IF;
        END IF;
        -- One pending intent: this word supersedes every earlier one.
        UPDATE public.cerebro_borrador_dato
           SET reemplazado_en = now()
         WHERE borrador_id = v_draft AND campo = 'intencion_servicio'
           AND parte_id IS NULL AND reemplazado_en IS NULL;
        INSERT INTO public.cerebro_borrador_dato
          (borrador_id, parte_id, campo, valor, estado, origen, rol,
           evento_id, wamid, mensaje_ts, orden)
        VALUES (v_draft, NULL, 'intencion_servicio', v_serv, 'given', v_origen,
                v_rol_word, v_ev, v_wamid, v_ts, v_orden);

        v_has_intent := false;
        -- (477/483) A single data-born top-up part with no amount takes the
        -- last explicit word; the word never opens a second intention.
        IF v_serv IN ('recarga', 'saldo') THEN
          SELECT p.id INTO v_parte
            FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active'
             AND p.servicio IN ('recarga', 'saldo') AND p.monto_gyd IS NULL
             AND (
               NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                            WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
                              AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
               OR EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d2
                           WHERE d2.parte_id = p.id AND d2.campo = 'numero_recarga'
                             AND d2.reemplazado_en IS NULL AND d2.estado <> 'doubtful'
                             AND d2.evento_id IN (SELECT nullif(x ->> 'evento_id', '')::bigint
                                                    FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
                                                   WHERE nullif(x ->> 'evento_id', '') IS NOT NULL))
             )
           ORDER BY p.posicion, p.creada_at, p.id
           LIMIT 1;
          IF v_parte IS NOT NULL
             AND (SELECT count(*) FROM public.cerebro_borrador_parte p
                   WHERE p.borrador_id = v_draft AND p.estado = 'active'
                     AND p.servicio IN ('recarga', 'saldo') AND p.monto_gyd IS NULL) = 1 THEN
            UPDATE public.cerebro_borrador_parte
               SET servicio = v_serv, actualizada_at = now()
             WHERE id = v_parte;
            UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
            v_has_intent := true;
          END IF;
        END IF;
        -- Data already present satisfies the intent: a loose phone from an
        -- earlier burst joins the recarga/saldo/efectivo intent that needs it.
        IF NOT v_has_intent AND v_serv IN ('recarga', 'saldo', 'efectivo_usd') THEN
          SELECT d.id INTO v_pending_id
            FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_draft AND d.campo = 'celular' AND d.parte_id IS NULL
             AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
             AND (d.rol IS NULL OR d.rol IN ('card_contact', v_rol_word))
           ORDER BY d.id LIMIT 1;
          IF v_pending_id IS NOT NULL THEN
            v_parte := NULL;
            IF v_serv = 'saldo' THEN
              SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
               WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.servicio = 'saldo'
               ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
            ELSIF v_serv = 'recarga' THEN
              SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
               WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.servicio = 'recarga'
                 AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                                  WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
                                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
               ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
            ELSE
              SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
               WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.servicio = 'efectivo_usd'
                 AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                                  WHERE d.parte_id = p.id AND d.campo = 'celular'
                                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
               ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
            END IF;
            IF v_parte IS NULL THEN
              v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
            END IF;
            UPDATE public.cerebro_borrador_dato
               SET campo = CASE WHEN v_serv = 'efectivo_usd' THEN 'celular' ELSE 'numero_recarga' END,
                   parte_id = v_parte,
                   rol = CASE v_serv WHEN 'recarga' THEN 'recarga_target'
                                     WHEN 'saldo' THEN 'saldo_target'
                                     ELSE 'card_contact' END,
                   pareo = 'later_single', duda_motivo = NULL
             WHERE id = v_pending_id;
            UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
            v_has_intent := true;
          END IF;
        END IF;
        -- A re-serviced part or an adopted phone satisfies the signal. A word
        -- that arrives AFTER a part already exists stays a new signal: only a
        -- creation consumes an intent (the signal may be a second request).
        IF v_has_intent THEN
          UPDATE public.cerebro_borrador_dato d
             SET reemplazado_en = now()
           WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
             AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_serv;
        END IF;
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'palabra', 'senal', v_serv));
      END IF;

    ELSIF v_tipo = 'correccion' THEN
      INSERT INTO public.cerebro_borrador_evento
        (conversation_id, borrador_id, clave, tipo, actor, entrada)
      VALUES (p_conv, v_draft, 'corr:' || coalesce(v_ev::text, '-') || ':' || v_orden::text || ':hint',
              'signal', 'system',
              jsonb_build_object('ultimos4', v_item ->> 'ref_ultimos4', 'campo', 'celular',
                                 'valor', v_val, 'mensaje_id', v_ev))
      ON CONFLICT (conversation_id, clave) DO NOTHING;

    ELSIF v_tipo = 'zelle_cuenta' THEN
      v_prov := public._cerebro_borrador_dato_del_cliente(p_conv, 'zelle_cuenta', v_val, v_ev);
      IF NOT coalesce((v_prov ->> 'ok')::boolean, false) THEN
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'zelle_cuenta', 'reason', v_prov ->> 'reason'));
        CONTINUE;
      END IF;
      -- (451) A second part with the same account is a data problem: surface it,
      -- never silently merge the two parts.
      SELECT d.parte_id INTO v_parte
        FROM public.cerebro_borrador_dato d
       WHERE d.borrador_id = v_draft AND d.campo = 'zelle_cuenta'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
         AND d.valor = (v_prov ->> 'valor')
       ORDER BY d.id LIMIT 1;
      IF v_parte IS NOT NULL THEN
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'zelle_cuenta', v_val, 'doubtful',
                   v_origen, NULL, jsonb_build_array(jsonb_build_object('parte_id', v_parte)),
                   'duplicate_zelle_account', v_ev, v_ts, v_orden, v_wamid);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'zelle_cuenta', 'doubtful', 'duplicate_zelle_account', 'parte', v_parte));
        CONTINUE;
      END IF;
      SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.servicio = 'zelle'
         AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                          WHERE d.parte_id = p.id AND d.campo = 'zelle_cuenta'
                            AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
       ORDER BY p.posicion LIMIT 1;
      IF v_parte IS NULL THEN v_parte := public._cerebro_borrador_nueva_parte(v_draft, 'zelle'); END IF;
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'zelle_cuenta', v_val, 'given',
                 v_origen, NULL, NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
      UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
      IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
        v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
        v_cuentas_burst := v_cuentas_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
        -- (452) A Zelle name from an earlier burst attaches to this new account.
        SELECT d.id INTO v_pending_id
          FROM public.cerebro_borrador_dato d
         WHERE d.borrador_id = v_draft AND d.campo = 'nombre' AND d.parte_id IS NULL
           AND d.reemplazado_en IS NULL AND d.duda_motivo = 'zelle_nombre_pending'
         ORDER BY d.id LIMIT 1;
        IF v_pending_id IS NOT NULL THEN
          UPDATE public.cerebro_borrador_dato
             SET reemplazado_en = now()
           WHERE parte_id = v_parte AND campo = 'nombre' AND reemplazado_en IS NULL;
          UPDATE public.cerebro_borrador_dato
             SET parte_id = v_parte, duda_motivo = NULL, pareo = 'later_single'
           WHERE id = v_pending_id;
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'zelle_nombre', 'parte', v_parte, 'pendiente_adjunto', true));
        END IF;
      END IF;
      v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'zelle_cuenta', 'parte', v_parte));

    ELSIF v_tipo IN ('zelle_nombre', 'nombre') THEN
      -- (452) Names are deferred like amounts: attach after the burst's accounts
      -- have their parts, so a name written before the account still lands.
      v_nombres := v_nombres || jsonb_build_array(jsonb_build_object(
        'item', v_item, 'pos', v_pos, 'seq', jsonb_array_length(v_nombres) + 1));

    ELSE
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', coalesce(nullif(v_tipo, ''), '?'), 'reason', 'unknown_item'));
    END IF;
  END LOOP;

  -- ── (452) Apply the deferred Zelle names ───────────────────────────────────
  v_nombre_tot := jsonb_array_length(v_nombres);
  FOR v_nrec IN SELECT x FROM jsonb_array_elements(v_nombres) x ORDER BY (x ->> 'seq')::int LOOP
    v_item := v_nrec -> 'item';
    v_pos := (v_nrec ->> 'pos')::int;
    v_nseq := (v_nrec ->> 'seq')::int;
    v_tipo := lower(coalesce(v_item ->> 'tipo', ''));
    v_origen := lower(coalesce(nullif(v_item ->> 'origen', ''), 'text'));
    v_ev := nullif(v_item ->> 'evento_id', '')::bigint;
    v_orden := coalesce(nullif(v_item ->> 'orden', '')::int, 0);
    v_val := v_item ->> 'valor';
    v_ts := coalesce(nullif(v_item ->> 'ts', '')::timestamptz, now());
    v_wamid := nullif(v_item ->> 'wamid', '');
    v_ntarget := NULL; v_npareo := 'same_message';

    IF jsonb_array_length(v_cuentas_burst) > 0 THEN
      IF v_nombre_tot = jsonb_array_length(v_cuentas_burst) THEN
        -- Two names and two accounts: pair the i-th name with the i-th account.
        v_ntarget := (v_cuentas_burst -> (v_nseq - 1) ->> 'parte')::uuid;
      ELSE
        -- Otherwise the closest account in the burst (ties to the following).
        SELECT (c ->> 'parte')::uuid INTO v_ntarget
          FROM jsonb_array_elements(v_cuentas_burst) c
         ORDER BY abs((c ->> 'pos')::int - v_pos),
                  CASE WHEN (c ->> 'pos')::int > v_pos THEN 0 ELSE 1 END,
                  (c ->> 'pos')::int
         LIMIT 1;
      END IF;
    END IF;
    IF v_ntarget IS NULL THEN
      -- Account in an earlier burst: the oldest Zelle part still lacking a name.
      SELECT p.id INTO v_ntarget
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.servicio = 'zelle'
         AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                          WHERE d.parte_id = p.id AND d.campo = 'nombre'
                            AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
       ORDER BY p.posicion LIMIT 1;
      v_npareo := 'later_single';
    END IF;
    IF v_ntarget IS NULL AND v_tipo = 'nombre' THEN
      SELECT ultima_parte_id INTO v_ntarget FROM public.cerebro_borrador WHERE id = v_draft;
      v_npareo := 'later_single';
    END IF;

    IF v_ntarget IS NOT NULL THEN
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_ntarget, 'nombre', v_val, 'given',
                 v_origen, NULL, NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
      IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
        UPDATE public.cerebro_borrador_dato SET pareo = v_npareo WHERE id = (v_reg ->> 'id')::bigint;
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', v_tipo, 'parte', v_ntarget, 'pareo', v_npareo));
      ELSE
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', v_tipo, 'reason', v_reg ->> 'reason'));
      END IF;
    ELSE
      -- No Zelle part: pending, never attached to a card for a zelle_nombre.
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'nombre', v_val, 'given',
                 v_origen, NULL, NULL,
                 CASE WHEN v_tipo = 'zelle_nombre' THEN 'zelle_nombre_pending' END,
                 v_ev, v_ts, v_orden, v_wamid);
      IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
        v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', v_tipo, 'pendiente', true));
      ELSE
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', v_tipo, 'reason', v_reg ->> 'reason'));
      END IF;
    END IF;
  END LOOP;

  -- ── (450) Apply the deferred amount items ──────────────────────────────────
  v_monto_tot := jsonb_array_length(v_montos);
  -- (483) An amount applied to a service with a pending intent births the part
  -- (design Revision 32), BEFORE the amount loop so the existing pairing and
  -- ambiguity rules see exactly the state the old word-created part produced.
  -- Template amounts (the 457 rule) are not data: they never birth a part.
  SELECT count(*) INTO v_n
    FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) m
   WHERE lower(coalesce(m ->> 'tipo', '')) = 'monto'
     AND coalesce(m ->> 'valor', '') ~ '[0-9]'
     AND NOT (
       (SELECT count(*) FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) mm
         WHERE lower(coalesce(mm ->> 'tipo', '')) = 'monto'
           AND ( (nullif(m ->> 'evento_id', '') IS NOT NULL
                  AND nullif(mm ->> 'evento_id', '')::bigint = nullif(m ->> 'evento_id', '')::bigint)
                 OR (nullif(m ->> 'wamid', '') IS NOT NULL
                     AND mm ->> 'wamid' = m ->> 'wamid') )) >
       (SELECT count(*) FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) z
         WHERE lower(coalesce(z ->> 'tipo', '')) = 'zelle_cuenta'
           AND ( (nullif(m ->> 'evento_id', '') IS NOT NULL
                  AND nullif(z ->> 'evento_id', '')::bigint = nullif(m ->> 'evento_id', '')::bigint)
                 OR (nullif(m ->> 'wamid', '') IS NOT NULL
                     AND z ->> 'wamid' = m ->> 'wamid') ))
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) z2
                    WHERE lower(coalesce(z2 ->> 'tipo', '')) = 'zelle_cuenta'
                      AND ( (nullif(m ->> 'evento_id', '') IS NOT NULL
                             AND nullif(z2 ->> 'evento_id', '')::bigint = nullif(m ->> 'evento_id', '')::bigint)
                            OR (nullif(m ->> 'wamid', '') IS NOT NULL
                                AND z2 ->> 'wamid' = m ->> 'wamid') ))
     );
  IF v_n > 0 THEN
    SELECT d.valor INTO v_intent_serv
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
       AND d.parte_id IS NULL AND d.reemplazado_en IS NULL
     ORDER BY d.id DESC LIMIT 1;
    IF v_intent_serv IS NOT NULL THEN
      v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_intent_serv);
      UPDATE public.cerebro_borrador_dato d
         SET reemplazado_en = now()
       WHERE d.borrador_id = v_draft AND d.campo = 'intencion_servicio'
         AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_intent_serv;
      UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
    END IF;
  END IF;
  -- (451) Pair the burst by proximity: each datum claims the amount written
  -- closest to it (ties go to the amount after the datum). This is the rule
  -- "the amount written next to that datum wins", and it stops an earlier
  -- unpaired amount from claiming a part before the adjacent amount.
  v_n_datos := jsonb_array_length(v_datos_burst);
  FOR v_drec IN SELECT x FROM jsonb_array_elements(v_datos_burst) x ORDER BY (x ->> 'pos')::int LOOP
    SELECT (m ->> 'seq')::int INTO v_pairseq
      FROM jsonb_array_elements(v_montos) m
     WHERE NOT (v_pair ? (m ->> 'seq'))
     ORDER BY abs((m ->> 'pos')::int - (v_drec ->> 'pos')::int),
              CASE WHEN (m ->> 'pos')::int > (v_drec ->> 'pos')::int THEN 0 ELSE 1 END,
              (m ->> 'pos')::int
     LIMIT 1;
    IF v_pairseq IS NOT NULL THEN
      v_pair := jsonb_set(v_pair, ARRAY[v_pairseq::text], to_jsonb((v_drec ->> 'parte')::uuid));
    END IF;
  END LOOP;
  FOR v_mrec IN SELECT x FROM jsonb_array_elements(v_montos) x ORDER BY (x ->> 'seq')::int LOOP
    v_item := v_mrec -> 'item';
    v_pos := (v_mrec ->> 'pos')::int;
    v_mseq := (v_mrec ->> 'seq')::int;
    v_origen := lower(coalesce(nullif(v_item ->> 'origen', ''), 'text'));
    v_ev := nullif(v_item ->> 'evento_id', '')::bigint;
    v_orden := coalesce(nullif(v_item ->> 'orden', '')::int, 0);
    v_val := v_item ->> 'valor';
    v_moneda := nullif(v_item ->> 'moneda', '');
    v_ts := coalesce(nullif(v_item ->> 'ts', '')::timestamptz, now());
    v_wamid := nullif(v_item ->> 'wamid', '');

    -- (457) Amounts that share a message with a Zelle account and belong to a
    -- group of two or more are the account's template figures, not customer
    -- amounts: they never bind or displace a part.
    IF (
      SELECT count(*) FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) m
       WHERE lower(coalesce(m ->> 'tipo', '')) = 'monto'
         AND ( (v_ev IS NOT NULL AND nullif(m ->> 'evento_id', '')::bigint = v_ev)
               OR (v_wamid IS NOT NULL AND m ->> 'wamid' = v_wamid) )
    ) > (
      SELECT count(*) FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) z
       WHERE lower(coalesce(z ->> 'tipo', '')) = 'zelle_cuenta'
         AND ( (v_ev IS NOT NULL AND nullif(z ->> 'evento_id', '')::bigint = v_ev)
               OR (v_wamid IS NOT NULL AND z ->> 'wamid' = v_wamid) )
    ) AND EXISTS (
      SELECT 1 FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) z
       WHERE lower(coalesce(z ->> 'tipo', '')) = 'zelle_cuenta'
         AND ( (v_ev IS NOT NULL AND nullif(z ->> 'evento_id', '')::bigint = v_ev)
               OR (v_wamid IS NOT NULL AND z ->> 'wamid' = v_wamid) )
    ) THEN
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'template_amount'));
      CONTINUE;
    END IF;

    IF coalesce(v_val, '') !~ '[0-9]' THEN
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'invalid_amount'));
      CONTINUE;
    END IF;
    v_amt := (regexp_replace(coalesce(v_val, ''), '[^0-9.]', '', 'g'))::numeric;
    -- (465) A cross-burst amount resolves the single empty top-up part: it is
    -- re-serviced to the amount's unique top-up reading BEFORE the reading is
    -- enumerated, so the amount lands on the service the figure names. Only
    -- for an amount no datum of this burst already claims.
    IF NOT (v_pair ? (v_mseq::text))
       AND NOT EXISTS (SELECT 1 FROM jsonb_each_text(v_mapa) e
                        WHERE e.key::int < v_pos)
       AND (SELECT count(*) FROM public.cerebro_borrador_parte p
             WHERE p.borrador_id = v_draft AND p.estado = 'active'
               AND p.servicio IN ('recarga', 'saldo') AND p.monto_gyd IS NULL) = 1 THEN
      SELECT CASE WHEN count(DISTINCT r) = 1 THEN min(r) END INTO v_top
        FROM (VALUES
                (CASE WHEN v_price IS NOT NULL AND v_price > 0
                           AND mod(v_amt, v_price) = 0 THEN 'recarga' END),
                (CASE WHEN v_saldo_p IS NOT NULL AND v_saldo_p > 0
                           AND mod(v_amt, v_saldo_p) = 0 THEN 'saldo' END)
             ) rr(r)
       WHERE r IS NOT NULL;
      IF v_top IS NOT NULL THEN
        UPDATE public.cerebro_borrador_parte
           SET servicio = v_top, actualizada_at = now()
         WHERE borrador_id = v_draft AND estado = 'active'
           AND servicio IN ('recarga', 'saldo') AND monto_gyd IS NULL;
      END IF;
    END IF;
    SELECT array_agg(DISTINCT servicio) INTO v_services
      FROM public.cerebro_borrador_parte
     WHERE borrador_id = v_draft AND estado = 'active' AND servicio IS NOT NULL;
    v_reads := public._cerebro_borrador_lecturas_monto(
                 v_amt, v_moneda,
                 CASE WHEN coalesce(cardinality(v_services), 0) > 0 THEN v_services ELSE NULL END,
                 public._cerebro_borrador_disponible(v_draft));
    SELECT coalesce(jsonb_agg(x), '[]'::jsonb) INTO v_valids
      FROM jsonb_array_elements(coalesce(v_reads -> 'validas', '[]'::jsonb)) x
     WHERE coalesce((x ->> 'computable')::boolean, false);
    v_n := jsonb_array_length(v_valids);
    IF v_n = 0 THEN
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'below_service_minimum'));
      CONTINUE;
    END IF;

    -- (451) The part this amount belongs to: the greedy burst pairing; an
    -- unpaired amount falls back to the nearest datum before it (a datum with
    -- no part blocks the scan instead of skipping it).
    v_target := NULL; v_pareo := 'same_message';
    IF v_pair ? (v_mseq::text) THEN
      v_target := (v_pair ->> v_mseq::text)::uuid;
    ELSE
      v_target_tx := NULL;
      SELECT e.value INTO v_target_tx
        FROM jsonb_each_text(v_mapa) e
       WHERE e.key::int < v_pos
       ORDER BY e.key::int DESC
       LIMIT 1;
      IF v_target_tx IS NOT NULL AND v_target_tx <> '' THEN
        v_target := v_target_tx::uuid;
      END IF;
    END IF;

    IF v_target IS NOT NULL THEN
      SELECT p.servicio, p.monto_gyd INTO v_serv_t, v_parte_monto
        FROM public.cerebro_borrador_parte p
       WHERE p.id = v_target AND p.estado = 'active';
      IF NOT FOUND THEN
        v_target := NULL;
      ELSIF v_parte_monto IS NOT NULL THEN
        -- (456) The paired part already carries an amount. Claim the nearest
        -- datum part that is still free before rejecting; only reject when no
        -- free datum remains. The amount written next to the free datum wins.
        SELECT p.id, p.servicio INTO v_target, v_serv_t
          FROM jsonb_array_elements(v_datos_burst) c
          JOIN public.cerebro_borrador_parte p ON p.id = (c ->> 'parte')::uuid
         WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
           AND p.id <> v_target
         ORDER BY abs((c ->> 'pos')::int - v_pos),
                  CASE WHEN (c ->> 'pos')::int > v_pos THEN 0 ELSE 1 END,
                  (c ->> 'pos')::int
         LIMIT 1;
        IF v_target IS NULL THEN
          v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'amount_already_set'));
          CONTINUE;
        END IF;
        v_parte_monto := NULL;
      END IF;
    END IF;

    -- (450) No adjacent datum: bind only when the owner is unambiguous.
    IF v_target IS NULL THEN
      SELECT count(*) INTO v_cands_all
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
         AND (p.servicio IS NULL
              OR p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x));
      SELECT count(*) INTO v_cands_free
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
         AND (p.servicio IS NULL
              OR p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x))
         AND p.id NOT IN (SELECT value::uuid FROM jsonb_each_text(v_pair)
                           WHERE value IS NOT NULL AND value <> '');
      SELECT count(*) INTO v_activas
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active';
      v_restantes := v_monto_tot - v_mseq + 1;
      IF v_cands_all > 0 AND v_cands_free = 0 THEN
        -- Every candidate belongs to another amount of this burst.
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'amount_not_bound'));
        CONTINUE;
      END IF;
      v_cands_n := v_cands_free;
      IF v_cands_n > 0
         AND ((v_monto_tot > 1 AND v_cands_n = v_restantes) OR (v_activas = 1)) THEN
        SELECT p.id INTO v_target
          FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
           AND (p.servicio IS NULL
                OR p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x))
           AND p.id NOT IN (SELECT value::uuid FROM jsonb_each_text(v_pair)
                             WHERE value IS NOT NULL AND value <> '')
         ORDER BY p.posicion
         LIMIT 1;
        v_pareo := 'later_single';
      END IF;
    END IF;

    IF v_target IS NULL THEN
      -- (448) A doubtful amount is never the draft total. Only an amount no
      -- active service part can take in a single currency is the draft total.
      IF v_cands_n = 0
         AND (SELECT count(DISTINCT x ->> 'moneda') FROM jsonb_array_elements(v_valids) x) = 1 THEN
        UPDATE public.cerebro_borrador
           SET total_gyd = (v_valids -> 0 ->> 'monto_gyd')::numeric,
               total_original = v_amt,
               total_moneda = coalesce(v_valids -> 0 ->> 'moneda', 'GYD'),
               total_tasa = (v_valids -> 0 ->> 'tasa')::numeric,
               total_evento_id = v_ev,
               actividad_at = now()
         WHERE id = v_draft;
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'monto', 'total', (v_valids -> 0 ->> 'monto_gyd')::numeric));
      ELSE
        IF v_cands_n = 0 THEN
          SELECT jsonb_agg(jsonb_build_object('lectura', x)) INTO v_cands
            FROM jsonb_array_elements(v_valids) x;
        ELSE
          SELECT coalesce(jsonb_agg(jsonb_build_object('parte_id', p.id)), '[]'::jsonb) INTO v_cands
            FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
             AND (p.servicio IS NULL
                  OR p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x));
        END IF;
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'monto', v_val, 'doubtful',
                   v_origen, NULL, v_cands, 'amount_readings', v_ev, v_ts, v_orden, v_wamid);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'monto', 'doubtful', 'amount_readings'));
      END IF;
      CONTINUE;
    END IF;

    -- A bound amount must be valid for THAT part's service. The first valid
    -- reading for the service is the customer's figure; a second-currency
    -- reading (the x1000 GYD one next to a USD Zelle part) does not make an
    -- adjacent amount doubtful.
    -- (451) The reading follows the part's service: an explicit currency wins;
    -- cards prefer CUP, Zelle/efectivo/mexico prefer USD, the rest GYD.
    SELECT coalesce(jsonb_agg(x), '[]'::jsonb) INTO v_valids_serv
      FROM jsonb_array_elements(v_valids) x
     WHERE v_serv_t IS NULL OR (x ->> 'servicio') = v_serv_t;
    v_lectura := public._cerebro_borrador_lectura_parte(v_valids_serv, v_serv_t, v_moneda);
    IF v_lectura IS NULL THEN
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'below_service_minimum'));
      CONTINUE;
    END IF;
    -- (451) A bare number written next to a card only binds the card's
    -- destination currency (CUP). A GYD fallback would contradict the service;
    -- keep the pre-450 doubt instead (the 0d806ebf ASKS shape).
    IF v_pareo = 'same_message' AND v_moneda IS NULL
       AND v_serv_t IN ('cuban_card', 'clasica', 'tropical')
       AND coalesce(v_lectura ->> 'moneda', '') <> 'CUP' THEN
      v_cands := jsonb_build_array(jsonb_build_object('parte_id', v_target));
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'monto', v_val, 'doubtful',
                 v_origen, NULL, v_cands, 'amount_readings', v_ev, v_ts, v_orden, v_wamid);
      v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'monto', 'doubtful', 'amount_readings'));
      CONTINUE;
    END IF;
    v_monto := (v_lectura ->> 'monto_gyd')::numeric;

    UPDATE public.cerebro_borrador_parte
       SET monto_gyd = v_monto, monto_original = v_amt,
           moneda_original = coalesce(v_lectura ->> 'moneda', v_moneda, 'GYD'),
           monto_origen = 'customer', monto_evento_id = v_ev, actualizada_at = now()
     WHERE id = v_target;
    v_sum := public._cerebro_borrador_verificar_suma(v_draft);
    IF coalesce((v_sum ->> 'excede')::boolean, false) THEN
      UPDATE public.cerebro_borrador_parte
         SET monto_gyd = NULL, monto_original = NULL, moneda_original = NULL,
             monto_origen = NULL, monto_evento_id = NULL
       WHERE id = v_target;
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'sum_exceeds_deposit'));
      CONTINUE;
    END IF;

    -- Rule 5: the amount-to-part mapping is auditable (pareo same_message for
    -- the adjacent datum, later_single for the single/ordered candidate).
    UPDATE public.cerebro_borrador_dato
       SET reemplazado_en = now()
     WHERE parte_id = v_target AND campo = 'monto' AND reemplazado_en IS NULL;
    INSERT INTO public.cerebro_borrador_dato
      (borrador_id, parte_id, campo, valor, estado, origen, pareo,
       evento_id, wamid, mensaje_ts, orden)
    VALUES (v_draft, v_target, 'monto', v_amt::text, 'given', v_origen, v_pareo,
            v_ev, v_wamid, v_ts, v_orden);
    v_applied := v_applied || jsonb_build_array(jsonb_build_object(
      'op', 'monto', 'parte', v_target, 'monto_gyd', v_monto, 'pareo', v_pareo));
    -- (458) An amount that became a part's amount is no longer the draft total.
    PERFORM public._cerebro_borrador_limpiar_total(v_draft, v_monto);
  END LOOP;

  -- ── (457) A pending unbound amount travels to the single free part ────────
  SELECT count(*) INTO v_cands_n
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = v_draft AND p.estado = 'active'
     AND p.monto_gyd IS NULL AND p.servicio IS NOT NULL;
  IF v_cands_n = 1 THEN
    SELECT d.id, d.valor, d.evento_id
      INTO v_pending_id, v_numval, v_numev
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = v_draft AND d.campo = 'monto'
       AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
       AND NOT EXISTS (
         SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
          WHERE c ? 'parte_id')
     ORDER BY d.id LIMIT 1;
    IF v_pending_id IS NOT NULL THEN
      SELECT p.id, p.servicio INTO v_target, v_serv_t
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = v_draft AND p.estado = 'active'
         AND p.monto_gyd IS NULL AND p.servicio IS NOT NULL
       ORDER BY p.posicion LIMIT 1;
      SELECT coalesce(jsonb_agg(c -> 'lectura'), '[]'::jsonb) INTO v_valids
        FROM public.cerebro_borrador_dato d,
             jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
       WHERE d.id = v_pending_id AND c ? 'lectura';
      v_lectura := public._cerebro_borrador_lectura_parte(v_valids, v_serv_t, NULL);
      IF v_lectura IS NOT NULL THEN
        v_monto := (v_lectura ->> 'monto_gyd')::numeric;
        v_disp := public._cerebro_borrador_disponible(v_draft);
        IF v_disp IS NULL OR v_monto <= v_disp THEN
          UPDATE public.cerebro_borrador_parte
             SET monto_gyd = v_monto, monto_original = v_numval::numeric,
                 moneda_original = v_lectura ->> 'moneda', monto_origen = 'customer',
                 monto_evento_id = v_numev, actualizada_at = now()
           WHERE id = v_target AND estado = 'active' AND monto_gyd IS NULL;
          v_sum := public._cerebro_borrador_verificar_suma(v_draft);
          IF coalesce((v_sum ->> 'excede')::boolean, false) THEN
            UPDATE public.cerebro_borrador_parte
               SET monto_gyd = NULL, monto_original = NULL, moneda_original = NULL,
                   monto_origen = NULL, monto_evento_id = NULL
             WHERE id = v_target;
          ELSE
            UPDATE public.cerebro_borrador_dato
               SET estado = 'confirmed', pareo = 'later_single', reemplazado_en = now()
             WHERE id = v_pending_id;
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'monto', 'parte', v_target, 'monto_gyd', v_monto, 'diferido', true));
            -- (458) The deferred amount is now a part amount, not the total.
            PERFORM public._cerebro_borrador_limpiar_total(v_draft, v_monto);
          END IF;
        END IF;
      END IF;
    END IF;
  END IF;

  PERFORM public._cerebro_borrador_reevaluar_pendientes(v_draft);
  -- (472) A bare card figure that consumes exactly the money left for its
  -- service is money sent, not the CUP received (owner rule 2026-12-04, real
  -- case f9bc35aa). Runs on every ingest, before the deposit assigner.
  PERFORM public._cerebro_borrador_resolver_monto_servicio(v_draft);
  -- (446) The remaining verified deposit fills the single service part with no amount.
  PERFORM public._cerebro_borrador_asignar_total(v_draft);
  -- (480) A service with several parts and one deposit-backed total is split
  -- across the parts: the customer gives the money, the parts are destinations.
  PERFORM public._cerebro_borrador_repartir_servicio(v_draft);

  -- Materialization wiring (D-3): only once the materializer exists, in activo
  -- with a verified deposit. 441c owns the writer; this body is not restated.
  IF v_modo = 'activo'
     AND to_regprocedure('public._cerebro_borrador_partes_materializables(uuid)') IS NOT NULL
     AND coalesce((public._cerebro_borrador_tiene_deposito(p_conv) ->> 'verificado')::boolean, false) THEN
    v_mat := public.cerebro_registrar_envio(p_conv, NULL, 'automation:pedido_borrador', p_exec);
  END IF;

  IF jsonb_array_length(v_applied) > 0 THEN
    UPDATE public.cerebro_borrador SET version = version + 1, actividad_at = now() WHERE id = v_draft;
  ELSIF v_dup = 0 THEN
    UPDATE public.cerebro_borrador SET actividad_at = now() WHERE id = v_draft;
  END IF;

  v_res := public.cerebro_borrador_ver(p_conv, p_exec);
  v_res := jsonb_set(v_res, '{modo}', to_jsonb(v_modo));
  v_res := jsonb_set(v_res, '{aplicados}', coalesce(v_res -> 'aplicados', '[]'::jsonb) || v_applied);
  v_res := jsonb_set(v_res, '{rechazados}',
    coalesce(v_res -> 'rechazados', '[]'::jsonb) || v_rej
    || CASE WHEN v_dup > 0
            THEN jsonb_build_array(jsonb_build_object('op', 'ingesta', 'reason', 'duplicate_edit', 'n', v_dup))
            ELSE '[]'::jsonb END);
  v_res := v_res || jsonb_build_object('duplicados', v_dup,
                                       'cambio', jsonb_array_length(v_applied) > 0);
  IF v_mat IS NOT NULL THEN
    v_res := v_res || jsonb_build_object('materializacion', v_mat);
  END IF;
  RETURN v_res;
END $function$;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_aplicar_edicion(p_borrador uuid, p_edit jsonb, p_exec text, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op          text := lower(btrim(coalesce(p_edit ->> 'op', '')));
  v_conv        uuid;
  v_rr          jsonb;
  v_pe          jsonb;
  v_parte       uuid;
  v_m           jsonb;
  v_sum         jsonb;
  v_serv        text;
  v_services    text[];
  v_prov        jsonb;
  v_amt         numeric;
  v_reads       jsonb;
  v_validas     jsonb;
  v_first       jsonb;
  v_n           int;
  v_same        int;
  v_prev_monto  numeric;
  v_prev_orig   numeric;
  v_prev_mon    text;
  v_prev_tasa   numeric;
  v_prev_tasaat timestamptz;
  v_prev_origen text;
  v_prev_ev     bigint;
  v_op_id       uuid;
  v_holder      uuid;
  v_amt_txt     text;
BEGIN
  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
  END IF;

  -- 481: "valor" is the alias every other op uses for its value.
  v_amt_txt := coalesce(p_edit ->> 'monto', p_edit ->> 'valor');

  IF v_op = 'agregar_parte' THEN
    v_serv := nullif(lower(btrim(coalesce(p_edit ->> 'servicio', ''))), '');
    IF v_serv IS NOT NULL AND v_serv NOT IN
       ('cuban_card','clasica','tropical','zelle','efectivo_usd','recarga','saldo','combo','visa','mexico') THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
    END IF;
    v_parte := public._cerebro_borrador_nueva_parte(p_borrador, v_serv);
    -- (483) The agent's part satisfies any pending intent of this service.
    IF v_serv IS NOT NULL THEN
      UPDATE public.cerebro_borrador_dato d
         SET reemplazado_en = now()
       WHERE d.borrador_id = p_borrador AND d.campo = 'intencion_servicio'
         AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_serv;
    END IF;
    IF p_edit ? 'personas' THEN
      UPDATE public.cerebro_borrador_parte
         SET personas = greatest(1, coalesce(nullif(regexp_replace(p_edit ->> 'personas', '\D', '', 'g'), '')::int, 1))
       WHERE id = v_parte;
    END IF;
    IF v_amt_txt IS NOT NULL THEN
      v_m := public._cerebro_borrador_aplicar_monto(p_borrador, v_serv, v_amt_txt, p_edit ->> 'moneda');
      IF NOT coalesce((v_m ->> 'ok')::boolean, false) THEN
        IF (v_m ->> 'reason') = 'amount_readings' THEN
          PERFORM public._cerebro_borrador_registrar_dato(
            p_borrador, NULL, 'monto', v_amt_txt, 'doubtful', 'agent',
            NULL, v_m -> 'validas', 'amount_readings', NULL, NULL, 0, NULL);
          RETURN jsonb_build_object('ok', true, 'op', 'agregar_parte', 'parte', v_parte,
                                    'dudoso', 'amount_readings');
        END IF;
        DELETE FROM public.cerebro_borrador_parte WHERE id = v_parte;
        RETURN v_m;
      END IF;
      UPDATE public.cerebro_borrador_parte
         SET monto_gyd = (v_m ->> 'monto_gyd')::numeric,
             monto_original = (v_m ->> 'monto_original')::numeric,
             moneda_original = v_m ->> 'moneda',
             tasa = (v_m ->> 'tasa')::numeric,
             tasa_at = (v_m ->> 'tasa_at')::timestamptz,
             monto_origen = 'customer',
             monto_evento_id = (v_m ->> 'evento_id')::bigint,
             actualizada_at = now()
       WHERE id = v_parte;
      v_sum := public._cerebro_borrador_verificar_suma(p_borrador);
      IF coalesce((v_sum ->> 'excede')::boolean, false) THEN
        DELETE FROM public.cerebro_borrador_parte WHERE id = v_parte;
        RETURN jsonb_build_object('ok', false, 'reason', 'sum_exceeds_deposit',
                                  'suma_gyd', v_sum -> 'suma_gyd', 'deposito_gyd', v_sum -> 'deposito_gyd');
      END IF;
    END IF;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'agregar_parte', 'parte', v_parte, 'servicio', v_serv);

  ELSIF v_op = 'fijar_monto' THEN
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    IF v_amt_txt IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit', 'missing', 'monto'); END IF;

    SELECT p.servicio, p.monto_gyd, p.monto_original, p.moneda_original,
           p.tasa, p.tasa_at, p.monto_origen, p.monto_evento_id
      INTO v_serv, v_prev_monto, v_prev_orig, v_prev_mon,
           v_prev_tasa, v_prev_tasaat, v_prev_origen, v_prev_ev
      FROM public.cerebro_borrador_parte p WHERE p.id = v_parte;

    v_m := public._cerebro_borrador_aplicar_monto(p_borrador, v_serv, v_amt_txt, p_edit ->> 'moneda');
    IF NOT coalesce((v_m ->> 'ok')::boolean, false) THEN
      IF (v_m ->> 'reason') = 'amount_readings' THEN
        PERFORM public._cerebro_borrador_registrar_dato(
          p_borrador, NULL, 'monto', v_amt_txt, 'doubtful', 'agent',
          NULL, jsonb_build_array(jsonb_build_object('parte_id', v_parte)), 'amount_readings',
          NULL, NULL, 0, NULL);
        RETURN jsonb_build_object('ok', true, 'op', 'fijar_monto', 'parte', v_parte,
                                  'dudoso', 'amount_readings');
      END IF;
      RETURN v_m;
    END IF;

    UPDATE public.cerebro_borrador_parte
       SET monto_gyd = (v_m ->> 'monto_gyd')::numeric,
           monto_original = (v_m ->> 'monto_original')::numeric,
           moneda_original = v_m ->> 'moneda',
           tasa = (v_m ->> 'tasa')::numeric,
           tasa_at = (v_m ->> 'tasa_at')::timestamptz,
           monto_origen = 'customer',
           monto_evento_id = (v_m ->> 'evento_id')::bigint,
           actualizada_at = now()
     WHERE id = v_parte;
    v_sum := public._cerebro_borrador_verificar_suma(p_borrador);
    IF coalesce((v_sum ->> 'excede')::boolean, false) THEN
      UPDATE public.cerebro_borrador_parte
         SET monto_gyd = v_prev_monto, monto_original = v_prev_orig,
             moneda_original = v_prev_mon, tasa = v_prev_tasa, tasa_at = v_prev_tasaat,
             monto_origen = v_prev_origen, monto_evento_id = v_prev_ev,
             actualizada_at = now()
       WHERE id = v_parte;
      RETURN jsonb_build_object('ok', false, 'reason', 'sum_exceeds_deposit',
                                'suma_gyd', v_sum -> 'suma_gyd', 'deposito_gyd', v_sum -> 'deposito_gyd');
    END IF;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'fijar_monto', 'parte', v_parte,
                              'monto_gyd', v_m -> 'monto_gyd');

  ELSIF v_op = 'fijar_total' THEN
    IF v_amt_txt IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit', 'missing', 'monto'); END IF;
    v_prov := public._cerebro_borrador_dato_del_cliente(v_conv, 'monto', v_amt_txt, NULL);
    IF NOT coalesce((v_prov ->> 'ok')::boolean, false) THEN
      IF (v_prov ->> 'reason') = 'not_customer_written' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'amount_not_stated');
      END IF;
      RETURN v_prov;
    END IF;
    v_amt := (v_prov ->> 'valor')::numeric;
    SELECT array_agg(DISTINCT p.servicio) FILTER (WHERE p.servicio IS NOT NULL)
      INTO v_services
      FROM public.cerebro_borrador_parte p
     WHERE p.borrador_id = p_borrador AND p.estado = 'active';
    v_reads := public._cerebro_borrador_lecturas_monto(v_amt, p_edit ->> 'moneda', v_services);
    SELECT coalesce(jsonb_agg(x), '[]'::jsonb) INTO v_validas
      FROM jsonb_array_elements(coalesce(v_reads -> 'validas', '[]'::jsonb)) x
     WHERE coalesce((x ->> 'computable')::boolean, false);
    v_n := jsonb_array_length(v_validas);
    IF v_n = 0 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'below_service_minimum',
                                'descartadas', coalesce(v_reads -> 'descartadas', '[]'::jsonb));
    END IF;
    v_first := v_validas -> 0;
    IF v_n > 1 THEN
      SELECT count(DISTINCT (x ->> 'monto_gyd')::numeric) INTO v_same
        FROM jsonb_array_elements(v_validas) x;
      IF v_same <> 1 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part', 'validas', v_validas);
      END IF;
    END IF;
    UPDATE public.cerebro_borrador
       SET total_gyd = (v_first ->> 'monto_gyd')::numeric,
           total_original = v_amt,
           total_moneda = coalesce(v_first ->> 'moneda', 'GYD'),
           total_tasa = (v_first ->> 'tasa')::numeric,
           total_evento_id = nullif(v_prov ->> 'evento_id', '')::bigint,
           actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'fijar_total', 'total_gyd', v_first ->> 'monto_gyd');

  ELSIF v_op = 'cambiar_servicio' THEN
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    v_serv := lower(btrim(coalesce(p_edit ->> 'servicio', '')));
    IF v_serv NOT IN
       ('cuban_card','clasica','tropical','zelle','efectivo_usd','recarga','saldo','combo','visa','mexico') THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
    END IF;
    SELECT p.monto_gyd INTO v_prev_monto
      FROM public.cerebro_borrador_parte p WHERE p.id = v_parte;
    IF v_prev_monto IS NOT NULL
       AND v_prev_monto < coalesce(public._cerebro_minimo_servicio(v_serv), 0) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'below_service_minimum',
                                'minimo_gyd', public._cerebro_minimo_servicio(v_serv));
    END IF;
    UPDATE public.cerebro_borrador_parte
       SET servicio = v_serv, actualizada_at = now() WHERE id = v_parte;
    -- (483) The re-serviced part satisfies any pending intent of the service.
    UPDATE public.cerebro_borrador_dato d
       SET reemplazado_en = now()
     WHERE d.borrador_id = p_borrador AND d.campo = 'intencion_servicio'
       AND d.parte_id IS NULL AND d.reemplazado_en IS NULL AND d.valor = v_serv;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'cambiar_servicio', 'parte', v_parte, 'servicio', v_serv);

  ELSIF v_op = 'quitar_parte' THEN
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    SELECT p.operacion_id INTO v_op_id
      FROM public.cerebro_borrador_parte p WHERE p.id = v_parte;
    IF v_op_id IS NOT NULL THEN
      v_holder := nullif(public._cerebro_borrador_tiene_deposito(v_conv) ->> 'holder_op', '')::uuid;
      IF v_holder IS NOT NULL AND v_holder = v_op_id THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'part_holds_deposit');
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'use_modificar_operacion');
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

  ELSIF v_op IN ('fijar_dato','mover_dato','confirmar_dato',
                 'confirmar_celular_duplicado','cancelar_pedido') THEN
    RETURN public._cerebro_borrador_editar_dato(p_borrador, p_edit, p_exec, p_actor);
  END IF;

  RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
END $function$;

