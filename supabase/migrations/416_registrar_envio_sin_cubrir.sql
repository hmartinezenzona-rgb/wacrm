-- =====================================================================
-- 416 registrar_envio refuses the services it does not write yet
--
-- combo, visa and saldo have no branch in the write and no check in the post-write
-- verification: a plan with them returned ok=true without writing their recipient.
-- They are refused with `faltantes` until they are covered.
--
-- Guarded by supabase/staging/assertions/registrar-envio-servicios.sql.
-- Rollback: ROLLBACK-416-registrar-envio-sin-cubrir.sql (restores the 415 body).
-- =====================================================================

CREATE OR REPLACE FUNCTION public.cerebro_registrar_envio(
  p_conv uuid,
  p_plan jsonb,
  p_actor text DEFAULT 'agent:registrar_envio'::text,
  p_exec text DEFAULT NULL::text)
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
  c_servicios constant text[] := ARRAY['remesa','cuban_card','clasica','tropical','zelle',
                                       'efectivo_usd','recarga','saldo','combo','visa','mexico'];
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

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

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb);
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  TO service_role;
