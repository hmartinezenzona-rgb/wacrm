-- =====================================================================
-- 420 The minimums are information, never the amount of a part
--
-- Owner (2026-11-30): the minimums were published so the bot does not create
-- operations with senseless amounts (1,000 CUP, 10 USD clasica...). They are a
-- reference for the bot, NOT a value to store. The resolved state
-- (cerebro_servicio_resuelto.partes) kept the resolver's minimum as the part's
-- amount (clasica 5,200) while the operations said 15,600.
--
--   _cerebro_partes_con_monto_real(conv, partes)  each part takes the amount recorded
--                                  on the open operation of its rail (the quote the
--                                  conversation agreed); the minimum stays only as the
--                                  fallback when no operation carries an amount yet.
--   cerebro_resolver_servicio_fijar  uses that helper on the parts it persists.
--   cerebro_registrar_envio          after the plan and the ops are written, updates the
--                                  state's parts with the real amounts (version +1 only
--                                  when they change).
-- Guarded by supabase/staging/assertions/registrar-envio-unico.sql (case E).
-- Rollback: ROLLBACK-420-minimos-no-son-montos.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public._cerebro_partes_con_monto_real(p_conv uuid, p_partes jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- (420) The minimums are INFORMATION for the bot, never an amount. In a list of parts
-- (the resolved state or a plan), each part takes the amount recorded on the open
-- operation of its rail (the quote the conversation agreed). The resolver's minimum is
-- only the fallback when no operation carries an amount yet.
  SELECT coalesce(jsonb_agg(
           CASE WHEN x.monto IS NOT NULL THEN
             jsonb_set(e, CASE WHEN e ? 'monto' THEN ARRAY['monto'] ELSE ARRAY['monto_gyd'] END, to_jsonb(x.monto))
           ELSE e END ORDER BY t.ord), '[]'::jsonb)
    FROM jsonb_array_elements(coalesce(p_partes, '[]'::jsonb)) WITH ORDINALITY t(e, ord)
    LEFT JOIN LATERAL (
      SELECT o.quoted_source_amount AS monto
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv
         AND o.status NOT IN ('completed', 'cancelled', 'transferring')
         AND cerebro_riel_op(o.id) = lower(btrim(t.e ->> 'servicio'))
         AND coalesce(o.quoted_source_amount, 0) > 0
       ORDER BY o.created_at, o.id LIMIT 1
    ) x ON true;
$function$;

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

  -- (420) each part's amount is the one recorded on its operation, not the minimum
  v_partes := _cerebro_partes_con_monto_real(p_conv, v_partes);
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

CREATE OR REPLACE FUNCTION public.cerebro_registrar_envio(p_conv uuid, p_plan jsonb, p_actor text DEFAULT 'agent:registrar_envio'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_partes   jsonb := coalesce(p_plan -> 'partes', '[]'::jsonb);
  v_total    numeric := nullif(p_plan ->> 'total_gyd', '')::numeric;
  v_actor    text := coalesce(nullif(btrim(p_actor), ''), 'agent:registrar_envio');
  v_p        jsonb;
  v_serv     text;
  v_monto    numeric;
  v_tarjeta  text;
  v_cel      text;
  v_nombre   text;
  v_zelle    text;
  v_clabe    text;
  v_banco    text;
  v_direccion text;
  v_tipo_mex text;
  v_nums     text[];
  v_cel_tarjetas text[] := ARRAY[]::text[];
  v_faltantes text[] := ARRAY[]::text[];
  v_suma     numeric := 0;
  v_primera  boolean := true;
  v_escrito  jsonb := '[]'::jsonb;
  v_plan     jsonb;
  v_aplicado boolean := false;
  c_servicios constant text[] := ARRAY['remesa','cuban_card','clasica','tropical','zelle',
                                       'efectivo_usd','recarga','saldo','combo','visa','mexico'];
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  -- (419) This call owns the split: the declaration path must not split on its own.
  PERFORM set_config('wacrm.registrar_envio', '1', true);

  -- (419) LAW: the amount of each part comes from the quote the bot already gave, never
  -- from the plan the model sends. Same evidence as _cerebro_sembrar_montos_cotizados:
  -- the tool_execution_log rows 231 leaves. Quotes before the last closed send do not count.
  DECLARE
    v_corte    timestamptz;
    v_q        numeric;
    v_parte    jsonb;
    v_res      jsonb := '[]'::jsonb;
  BEGIN
    SELECT max(coalesce(o.completed_at, o.status_changed_at, o.updated_at)) INTO v_corte
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled');
    FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
      SELECT (l.arguments ->> 0)::numeric INTO v_q
        FROM tool_execution_log l
       WHERE l.conversation_id = p_conv
         AND l.outcome = lower(btrim(coalesce(v_parte ->> 'servicio', '')))
         AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio', 'calcular_inverso')
         AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
         AND (v_corte IS NULL OR l.created_at > v_corte)
       ORDER BY l.created_at DESC, l.id DESC LIMIT 1;
      IF coalesce(v_q, 0) > 0 THEN
        v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_q));
      END IF;
      v_res := v_res || v_parte;
    END LOOP;
    v_partes := v_res;
    v_total := NULL;   -- the plan's total is the sum of the resolved amounts
  END;

  IF jsonb_typeof(v_partes) IS DISTINCT FROM 'array' OR jsonb_array_length(v_partes) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', jsonb_build_array('el plan no tiene partes'));
  END IF;

  -- 1. validate every part per service
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    IF NOT (v_serv = ANY (c_servicios)) THEN
      v_faltantes := v_faltantes || ('servicio invalido: ' || coalesce(v_serv, '?'))::text;
      CONTINUE;
    END IF;
    -- (416) Services this function does not write yet are refused loudly instead of
    -- passing with ok=true and no recipient (production 2026-11-29).
    IF v_serv IN ('combo', 'visa', 'saldo') THEN
      v_faltantes := v_faltantes || (v_serv || ': registrar_envio todavia no lo escribe; lo registra una persona')::text;
      CONTINUE;
    END IF;
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    IF v_monto IS NULL OR v_monto <= 0 THEN
      v_faltantes := v_faltantes || (v_serv || ': falta el monto en GYD')::text;
    ELSE
      v_suma := v_suma + v_monto;
    END IF;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := nullif(btrim(coalesce(v_p ->> 'nombre', '')), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := nullif(btrim(coalesce(v_p ->> 'banco', '')), '');
    v_direccion := nullif(btrim(coalesce(v_p ->> 'direccion', '')), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));

    IF v_serv = 'recarga' THEN
      IF v_tarjeta IS NOT NULL THEN
        v_faltantes := v_faltantes || 'recarga: una recarga no lleva tarjeta'::text;
      END IF;
      IF jsonb_array_length(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) = 0 THEN
        v_faltantes := v_faltantes || 'recarga: falta el numero de Cuba'::text;
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF v_zelle IS NULL THEN
        v_faltantes := v_faltantes || 'zelle: falta el correo o la cuenta'::text;
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF coalesce(v_cel, '') = '' THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta el celular de quien recibe'::text;
      END IF;
      IF v_direccion IS NULL THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta la direccion en Cuba'::text;
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF v_tipo_mex NOT IN ('cuenta', 'retiro') THEN
        v_faltantes := v_faltantes || 'mexico: tipo debe ser cuenta o retiro'::text;
      END IF;
      IF v_tipo_mex = 'cuenta' AND v_clabe IS NULL THEN
        v_faltantes := v_faltantes || 'mexico: falta la CLABE'::text;
      END IF;
    ELSE
      IF v_tarjeta IS NOT NULL AND length(v_tarjeta) <> 16 THEN
        v_faltantes := v_faltantes || (v_serv || ': la tarjeta no tiene 16 digitos')::text;
      END IF;
      IF v_cel IS NOT NULL THEN
        v_cel_tarjetas := v_cel_tarjetas || v_cel;
      END IF;
    END IF;
  END LOOP;

  -- 2. a phone of a card recipient is never a recarga number
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    IF lower(btrim(coalesce(v_p ->> 'servicio', ''))) = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF v_nums && v_cel_tarjetas THEN
        v_faltantes := v_faltantes || 'la recarga trae un celular que es de una tarjeta'::text;
      END IF;
    END IF;
  END LOOP;

  IF v_total IS NOT NULL AND abs(v_suma - v_total) > 0.01 THEN
    v_faltantes := v_faltantes || format('las partes suman %s GYD y el total es %s GYD', v_suma, v_total)::text;
  END IF;

  IF cardinality(v_faltantes) > 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', to_jsonb(v_faltantes));
  END IF;

  -- 3. write the whole plan, dispatching per service
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := coalesce(nullif(btrim(coalesce(v_p ->> 'nombre', '')), ''), '');
    v_zelle := coalesce(nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), ''), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := coalesce(nullif(btrim(coalesce(v_p ->> 'banco', '')), ''), '');
    v_direccion := coalesce(nullif(btrim(coalesce(v_p ->> 'direccion', '')), ''), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));

    IF v_primera THEN
      PERFORM public.cerebro_declarar_servicio(p_conv, v_serv, v_actor, v_monto);
      v_primera := false;
    ELSE
      PERFORM public.cerebro_aplicar_servicio(p_conv, v_serv, 'agregar', v_actor, p_exec, v_monto);
    END IF;

    IF v_serv = 'recarga' THEN
      DECLARE
        v_nums_txt text;
      BEGIN
        SELECT coalesce(string_agg(x, ' '), '') INTO v_nums_txt
          FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
        PERFORM public.crm_registrar_numeros_recarga(p_conv, v_nums_txt, true, v_actor);
      END;
    ELSIF v_serv = 'zelle' THEN
      PERFORM public.cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec);
    ELSIF v_serv = 'efectivo_usd' THEN
      PERFORM public.crm_registrar_datos_entrega_efectivo(p_conv, v_cel, v_direccion, NULL, v_nombre);
    ELSIF v_serv = 'mexico' THEN
      -- (415) The part's amount is already on the operation (the apply above set it).
      -- Passing it again to the Mexico writer with p_agregar=false made it refuse and the
      -- recipient was never written (production 2026-11-29: registrar_envio_no_escribio).
      PERFORM public.cerebro_guardar_beneficiario_mexico(
        p_conv,
        CASE WHEN v_tipo_mex = 'retiro' THEN 'mexico_retiro' ELSE 'mexico_cuenta' END,
        CASE WHEN v_tipo_mex = 'retiro' THEN NULL ELSE v_clabe END,
        v_banco, v_nombre, v_cel, p_exec, NULL, false, NULL);
    ELSIF v_tarjeta IS NOT NULL THEN
      PERFORM public.cerebro_guardar_beneficiario(p_conv, v_nombre, v_tarjeta, coalesce(v_cel, ''), p_exec);
    END IF;

    v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
  END LOOP;

  -- (413) Every writer is checked: PERFORM discarded the answer and Mexico could fail
  -- silently while the tool said ok=true (production 2026-11-29). If a recipient the plan
  -- asked for is not there, the whole statement is rolled back and the tool reports it.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    IF v_serv = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'recarga' AND b.phone = ANY (v_nums)) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: recarga' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.zelle_account = v_zelle) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: zelle' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'efectivo_usd' AND b.phone = v_cel) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: efectivo_usd' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND o.service_type = 'mexico') THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: mexico' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_tarjeta IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.card_number = v_tarjeta) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: %', v_serv USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  -- (419) ONE writer: with two or more parts this call also leaves the planned split, so
  -- the deposit applies it by itself. If the deposit was already verified before the plan,
  -- it is applied here; the agent never calls repartir_envio.
  DECLARE
    v_npartes     int;
    v_plan_partes jsonb := '[]'::jsonb;
    v_pp          jsonb;
    v_holder      uuid;
  BEGIN
    SELECT count(*) INTO v_npartes FROM jsonb_array_elements(v_partes);
    IF v_npartes >= 2 THEN
      FOR v_pp IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
        v_plan_partes := v_plan_partes || jsonb_build_object(
          'servicio', lower(btrim(coalesce(v_pp ->> 'servicio', ''))),
          'monto_gyd', (v_pp ->> 'monto_gyd')::numeric);
      END LOOP;
      v_plan := _cerebro_reparto_planear(p_conv, v_plan_partes, true, v_actor);
      IF NOT coalesce((v_plan ->> 'ok')::boolean, false) THEN
        RAISE EXCEPTION 'registrar_envio_sin_plan: %', coalesce(v_plan ->> 'texto', v_plan ->> 'motivo') USING ERRCODE = 'P0001';
      END IF;
      SELECT o.id INTO v_holder
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
         AND o.mixed_group_id IS NULL
         AND (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
              OR EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = o.id))
       ORDER BY o.created_at DESC, o.id LIMIT 1;
      IF v_holder IS NOT NULL THEN
        v_aplicado := _cerebro_aplicar_plan_reparto(p_conv, v_holder);
      END IF;
    END IF;
  END;

  -- (420) The resolved state keeps each part's real amount (the operations are written now);
  -- the resolver's minimum is never stored as if it were the agreed amount.
  UPDATE cerebro_servicio_resuelto r
     SET partes = _cerebro_partes_con_monto_real(p_conv, r.partes),
         version = r.version + 1
   WHERE r.conversation_id = p_conv
     AND r.partes IS DISTINCT FROM _cerebro_partes_con_monto_real(p_conv, r.partes);

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb,
                            'plan', v_plan,
                            'plan_aplicado', v_aplicado);
END $function$;
REVOKE ALL ON FUNCTION public._cerebro_partes_con_monto_real(uuid, jsonb)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  FROM PUBLIC, anon, authenticated;
