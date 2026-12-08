-- =====================================================================
-- 481: the edit contract reads the amount from "valor" as well as "monto"
-- (canary 529de785, 2026-12-07: the agent sent
--  {"op":"fijar_monto","ref":{"posicion":N},"valor":13000} twice and the
--  editor answered a bare bad_edit, so the 50/50 Zelle split never landed).
--
-- Every other op in the same JSON DSL already names its value "valor", and
-- the ingest items the model reads also use "valor"; "monto" stays canonical
-- and documented, "valor" is accepted as an alias for the amount ops only.
-- A rejection for an absent amount now names what is missing.
-- =====================================================================
CREATE OR REPLACE FUNCTION public._cerebro_borrador_aplicar_edicion(
  p_borrador uuid, p_edit jsonb, p_exec text, p_actor text)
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

REVOKE ALL ON FUNCTION public._cerebro_borrador_aplicar_edicion(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_aplicar_edicion(uuid, jsonb, text, text) TO service_role;
