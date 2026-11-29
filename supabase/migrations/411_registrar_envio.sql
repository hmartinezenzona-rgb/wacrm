-- =====================================================================
-- 411 registrar_envio: ONE write of the plan the agent confirmed
--
-- The repeated failure (production replays 2026-11-29): the agent confirms the
-- send in the chat (services, amounts, recipients) but the data reaches the
-- database through four or five different writers, and they disagree. This
-- function takes the WHOLE plan in one call, validates it, and writes it in one
-- transaction; nothing is written when the plan is incomplete.
--
--   cerebro_registrar_envio(conv, plan jsonb, actor, exec) -> jsonb
--     plan = {"partes":[{servicio, monto_gyd, tarjeta, celular, nombre,
--                        numeros_recarga:[...]}], "total_gyd": n}
--     Validation: known service, positive amount, recarga without a card and
--     with its number, 16-digit card, a card phone never used as a recarga
--     number, and the parts summing to the total when one is given.
--     Incomplete -> ok=false, `faltantes` lists what is missing, ZERO writes.
--     Complete   -> declares the first part, adds the rest, registers numbers
--     and recipients, all inside the caller's transaction.
--
-- Guarded by supabase/staging/assertions/registrar-envio.sql.
-- Rollback: ROLLBACK-411-registrar-envio.sql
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
  v_nums     text[];
  v_cel_tarjetas text[] := ARRAY[]::text[];
  v_faltantes text[] := ARRAY[]::text[];
  v_suma     numeric := 0;
  v_primera  boolean := true;
  v_escrito  jsonb := '[]'::jsonb;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  IF jsonb_typeof(v_partes) IS DISTINCT FROM 'array' OR jsonb_array_length(v_partes) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', jsonb_build_array('el plan no tiene partes'));
  END IF;

  -- 1. validate every part; collect what is missing instead of guessing
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    IF v_serv NOT IN ('remesa', 'cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd',
                      'recarga', 'saldo', 'combo', 'visa', 'mexico') THEN
      v_faltantes := v_faltantes || ('servicio invalido: ' || coalesce(v_serv, '?'));
      CONTINUE;
    END IF;
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    IF v_monto IS NULL OR v_monto <= 0 THEN
      v_faltantes := v_faltantes || (v_serv || ': falta el monto en GYD');
    ELSE
      v_suma := v_suma + v_monto;
    END IF;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    IF v_serv = 'recarga' THEN
      IF v_tarjeta IS NOT NULL THEN
        v_faltantes := v_faltantes || 'recarga: una recarga no lleva tarjeta'::text;
      END IF;
      IF jsonb_array_length(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) = 0 THEN
        v_faltantes := v_faltantes || 'recarga: falta el numero de Cuba'::text;
      END IF;
    ELSE
      IF v_tarjeta IS NOT NULL AND length(v_tarjeta) <> 16 THEN
        v_faltantes := v_faltantes || (v_serv || ': la tarjeta no tiene 16 digitos');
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
    v_faltantes := v_faltantes || format('las partes suman %s GYD y el total es %s GYD', v_suma, v_total);
  END IF;

  IF cardinality(v_faltantes) > 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', to_jsonb(v_faltantes));
  END IF;

  -- 3. write the whole plan
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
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
    ELSIF v_tarjeta IS NOT NULL THEN
      PERFORM public.cerebro_guardar_beneficiario(p_conv, coalesce(v_p ->> 'nombre', ''),
                                                  v_tarjeta, coalesce(v_cel, ''), p_exec);
    END IF;
    v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
  END LOOP;

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb);
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  TO service_role;
