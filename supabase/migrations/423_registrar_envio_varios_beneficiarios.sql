-- =====================================================================
-- 423 varios beneficiarios del mismo servicio en registrar_envio
--
-- Owner (2026-11-30): "las herramientas deben ser capaces de poder agregar varios
-- beneficiarios, por ejemplo si es zelle poder añadir más beneficiarios".
--
--   cerebro_registrar_envio
--     * The parts are grouped by service (amounts summed): the operation is declared
--       once per distinct service, never once per part.
--     * Every part writes its own recipient. Zelle is written with agregar=true so a
--       second account is a new recipient instead of the 285 ambiguity refusal, and
--       with its own USD amount (_cerebro_usd_parte).
--     * The split plan (which the deposit applies) is left only when the plan has two
--       or more DISTINCT services, because _cerebro_reparto_planear refuses a repeated
--       service and one service's recipients live on one operation.
--
-- Evidence: production 2026-11-30, conversation ebb1edc1, operation 55e3be43,
-- execution 900704 kept answering 'registrar_envio_no_escribio: zelle' to a two-Zelle
-- plan and rolled the whole plan back.
--
-- Guarded by supabase/staging/assertions/registrar-envio-varios.sql (cases G and H).
-- Rollback: ROLLBACK-423-registrar-envio-varios-beneficiarios.sql
-- =====================================================================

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
  v_servs    jsonb := '[]'::jsonb;   -- (423) one entry per service, amounts summed
  v_s        jsonb;
  v_i        int;
  v_idx      int;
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

  -- (423) A service may appear in several parts (two Zelle recipients of ONE deposit).
  -- The split of the deposit is per service, so the parts are grouped by service: each
  -- service is declared once with the sum of its parts, and every part then writes its
  -- own recipient.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_idx := NULL;
    FOR v_i IN 0 .. jsonb_array_length(v_servs) - 1 LOOP
      IF v_servs -> v_i ->> 'servicio' = v_serv THEN v_idx := v_i; EXIT; END IF;
    END LOOP;
    IF v_idx IS NULL THEN
      v_servs := v_servs || jsonb_build_array(
        jsonb_build_object('servicio', v_serv, 'monto_gyd', coalesce(v_monto, 0)));
    ELSE
      v_servs := jsonb_set(v_servs, ARRAY[v_idx::text, 'monto_gyd'],
                           to_jsonb((v_servs -> v_idx ->> 'monto_gyd')::numeric + coalesce(v_monto, 0)));
    END IF;
  END LOOP;

  -- 3a. the service is declared once per distinct service, with the sum of its parts
  FOR v_s IN SELECT * FROM jsonb_array_elements(v_servs) LOOP
    IF v_primera THEN
      PERFORM public.cerebro_declarar_servicio(p_conv, v_s ->> 'servicio', v_actor,
                                               (v_s ->> 'monto_gyd')::numeric);
      v_primera := false;
    ELSE
      PERFORM public.cerebro_aplicar_servicio(p_conv, v_s ->> 'servicio', 'agregar', v_actor, p_exec,
                                              (v_s ->> 'monto_gyd')::numeric);
    END IF;
  END LOOP;

  -- 3b. every part writes its own recipient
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

    IF v_serv = 'recarga' THEN
      DECLARE
        v_nums_txt text;
      BEGIN
        SELECT coalesce(string_agg(x, ' '), '') INTO v_nums_txt
          FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
        PERFORM public.crm_registrar_numeros_recarga(p_conv, v_nums_txt, true, v_actor);
      END;
    ELSIF v_serv = 'zelle' THEN
      -- (423) agregar=true: a new account is a NEW recipient, never the 285 ambiguity
      -- refusal. p_monto is USD, so the part's GYD is converted by the service's rate.
      PERFORM public.cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec,
                                           NULL, 'registrar_beneficiario_zelle', NULL, true,
                                           public._cerebro_usd_parte('zelle', v_monto));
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
      -- (421) clasica / tropical take only the card and the phone: never a name.
      IF v_serv IN ('clasica', 'tropical') THEN v_nombre := ''; END IF;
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
    v_servs_n     int;
    v_plan_partes jsonb := '[]'::jsonb;
    v_holder      uuid;
  BEGIN
    SELECT count(*) INTO v_servs_n FROM jsonb_array_elements(v_servs);
    IF v_servs_n >= 2 THEN
      v_plan_partes := v_servs;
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
REVOKE ALL ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  FROM PUBLIC, anon, authenticated;
