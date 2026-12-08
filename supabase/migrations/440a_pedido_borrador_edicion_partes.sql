-- 440a -- order draft edits: the single validated entry point and the
-- part/amount operations.
--
-- cerebro_borrador_editar(conv, ediciones, exec, actor) is the ONE entry point
-- for draft changes. It takes the per-conversation advisory lock, opens (or
-- expires) the draft, records the batch by key ed:<exec>:<md5(ediciones)> (a
-- replay is duplicate_edit and changes nothing), applies each edit in order
-- inside its own subtransaction, bumps the draft version ONCE per call and
-- renders the draft. This slice owns the reference resolver and the part /
-- amount operations:
--   * ref forms: ultimos4 / posicion / ultima / celular / servicio. A ref that
--     matches no active part in the OPEN draft is rejected (ultimos4 ->
--     no_card_with_last4, the rest -> ambiguous_part). A ref that could only
--     match an operation is never resolved to it: only draft parts are read.
--   * agregar_parte, fijar_monto (readings restricted to the part's service;
--     below_service_minimum; sum_exceeds_deposit; amount_not_stated),
--     fijar_total ("voy a mandar 15"), cambiar_servicio (re-checks the new
--     service minimum), quitar_parte F1 (unmaterialized -> removed + surplus;
--     materialized holding the deposit -> part_holds_deposit; materialized not
--     holding it -> use_modificar_operacion; paid statuses ->
--     operation_completed).
--   * The datum operations, the duplicate phone confirmation, cancel and the
--     text wrapper live in 440b and are reached through
--     _cerebro_borrador_editar_dato (resolved at run time, like 439d's writer
--     wiring). Until 440b is applied those ops error; nothing calls the entry
--     point before WU11 wires the tool.
--   * Materialization is not wired here (D-3): the writer is called only once
--     the materializer exists (441a) in activo with a verified deposit.
--
-- SECURITY DEFINER, fixed search_path, EXECUTE only for service_role. A
-- technical failure escapes (no catch): the transaction rolls back.
--
-- Rollback: ROLLBACK-440a-pedido-borrador-edicion-partes.sql

-- ── Reference resolution (edit contract `ref`) ─────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_resolver_ref(p_borrador uuid, p_ref jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_n     int;
  v_parte uuid;
  v_txt   text;
  v_norm  jsonb;
BEGIN
  IF p_ref IS NULL OR jsonb_typeof(p_ref) <> 'object' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
  END IF;

  IF p_ref ? 'ultimos4' THEN
    v_txt := right(regexp_replace(coalesce(p_ref ->> 'ultimos4', ''), '\D', '', 'g'), 4);
    IF length(v_txt) < 4 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT count(*) INTO v_n
      FROM public.cerebro_borrador_parte p
      JOIN public.cerebro_borrador_dato d
        ON d.parte_id = p.id AND d.campo = 'tarjeta'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND right(regexp_replace(d.valor, '\D', '', 'g'), 4) = v_txt;
    IF v_n = 0 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'no_card_with_last4');
    ELSIF v_n > 1 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT p.id INTO v_parte
      FROM public.cerebro_borrador_parte p
      JOIN public.cerebro_borrador_dato d
        ON d.parte_id = p.id AND d.campo = 'tarjeta'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND right(regexp_replace(d.valor, '\D', '', 'g'), 4) = v_txt
     ORDER BY p.posicion LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parte);

  ELSIF p_ref ? 'posicion' THEN
    SELECT p.id INTO v_parte
      FROM public.cerebro_borrador_parte p
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND p.posicion = nullif(regexp_replace(coalesce(p_ref ->> 'posicion', ''), '\D', '', 'g'), '')::int
     LIMIT 1;
    IF v_parte IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parte);

  ELSIF p_ref ? 'ultima' THEN
    SELECT p.id INTO v_parte
      FROM public.cerebro_borrador b
      JOIN public.cerebro_borrador_parte p
        ON p.id = b.ultima_parte_id AND p.estado = 'active'
     WHERE b.id = p_borrador;
    IF v_parte IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parte);

  ELSIF p_ref ? 'celular' THEN
    v_norm := public._cerebro_borrador_normalizar('celular', p_ref ->> 'celular');
    IF NOT coalesce((v_norm ->> 'ok')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT count(*) INTO v_n
      FROM public.cerebro_borrador_parte p
      JOIN public.cerebro_borrador_dato d
        ON d.parte_id = p.id AND d.campo = 'celular'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND d.valor = v_norm ->> 'valor';
    IF v_n <> 1 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT p.id INTO v_parte
      FROM public.cerebro_borrador_parte p
      JOIN public.cerebro_borrador_dato d
        ON d.parte_id = p.id AND d.campo = 'celular'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND d.valor = v_norm ->> 'valor'
     ORDER BY p.posicion LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parte);

  ELSIF p_ref ? 'servicio' THEN
    v_txt := lower(btrim(coalesce(p_ref ->> 'servicio', '')));
    IF v_txt = '' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT count(*) INTO v_n
      FROM public.cerebro_borrador_parte p
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND p.servicio = v_txt;
    IF v_n <> 1 THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
    END IF;
    SELECT p.id INTO v_parte
      FROM public.cerebro_borrador_parte p
     WHERE p.borrador_id = p_borrador AND p.estado = 'active'
       AND p.servicio = v_txt
     ORDER BY p.posicion LIMIT 1;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parte);
  END IF;

  RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_resolver_ref(uuid, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_resolver_ref(uuid, jsonb) TO service_role;

-- ── Editability of a part (paid statuses, cancelled ops, admin lock) ───────
-- An edit touching a part whose operation is transferring / completed /
-- incident is rejected with operation_completed. A cancelled operation unlinks
-- from the part so it becomes editable again. The result also reports whether
-- the operation's recipients are admin-locked (protected_recipient).
CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_editable(p_parte uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p    record;
  v_conv uuid;
BEGIN
  SELECT p.id, p.borrador_id, p.estado, p.operacion_id,
         o.status AS op_status, o.admin_locked_fields AS op_locked
    INTO v_p
    FROM public.cerebro_borrador_parte p
    LEFT JOIN public.remittance_operations o ON o.id = p.operacion_id
   WHERE p.id = p_parte;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
  END IF;
  IF v_p.estado <> 'active' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part');
  END IF;

  IF v_p.op_status = 'cancelled' THEN
    UPDATE public.cerebro_borrador_parte SET operacion_id = NULL WHERE id = p_parte;
    v_p.operacion_id := NULL;
    v_p.op_status := NULL;
  END IF;

  IF v_p.op_status IN ('transferring', 'completed', 'incident') THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'operation_completed',
                              'op_status', v_p.op_status);
  END IF;

  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b WHERE b.id = v_p.borrador_id;
  RETURN jsonb_build_object(
    'ok', true, 'parte_id', p_parte, 'borrador_id', v_p.borrador_id,
    'operacion_id', v_p.operacion_id,
    'admin_locked', coalesce(v_p.op_locked ? 'beneficiaries', false),
    'conv', v_conv);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_parte_editable(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_parte_editable(uuid) TO service_role;

-- ── One amount, interpreted against a part's service ───────────────────────
-- Provenance first (the amount must match a customer number within 24 h or a
-- quote; else amount_not_stated). Readings are restricted to the part's
-- service. No valid reading -> below_service_minimum; several readings with a
-- different GYD figure -> amount_readings (the caller stores a doubtful datum).
CREATE OR REPLACE FUNCTION public._cerebro_borrador_aplicar_monto(
  p_borrador uuid, p_servicio text, p_valor text, p_moneda text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv    uuid;
  v_prov    jsonb;
  v_amt     numeric;
  v_reads   jsonb;
  v_validas jsonb;
  v_n       int;
  v_first   jsonb;
  v_same    int;
BEGIN
  IF p_valor IS NULL OR btrim(p_valor) = '' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'amount_not_stated');
  END IF;
  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b WHERE b.id = p_borrador;

  v_prov := public._cerebro_borrador_dato_del_cliente(v_conv, 'monto', p_valor, NULL);
  IF NOT coalesce((v_prov ->> 'ok')::boolean, false) THEN
    IF (v_prov ->> 'reason') = 'not_customer_written' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'amount_not_stated');
    END IF;
    RETURN v_prov;
  END IF;

  v_amt := (v_prov ->> 'valor')::numeric;
  v_reads := public._cerebro_borrador_lecturas_monto(
               v_amt, p_moneda,
               CASE WHEN p_servicio IS NOT NULL THEN ARRAY[p_servicio] ELSE NULL END);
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
      RETURN jsonb_build_object('ok', false, 'reason', 'amount_readings', 'validas', v_validas);
    END IF;
  END IF;

  RETURN jsonb_build_object(
    'ok', true,
    'monto_gyd', (v_first ->> 'monto_gyd')::numeric,
    'moneda', coalesce(v_first ->> 'moneda', 'GYD'),
    'monto_original', v_amt,
    'tasa', (v_first ->> 'tasa')::numeric,
    'tasa_at', (v_first ->> 'tasa_at')::timestamptz,
    'evento_id', nullif(v_prov ->> 'evento_id', '')::bigint);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_aplicar_monto(uuid, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_aplicar_monto(uuid, text, text, text) TO service_role;

-- ── Apply one edit (part / amount ops) ─────────────────────────────────────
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
BEGIN
  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
  END IF;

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
    IF p_edit ? 'monto' THEN
      v_m := public._cerebro_borrador_aplicar_monto(p_borrador, v_serv, p_edit ->> 'monto', p_edit ->> 'moneda');
      IF NOT coalesce((v_m ->> 'ok')::boolean, false) THEN
        IF (v_m ->> 'reason') = 'amount_readings' THEN
          PERFORM public._cerebro_borrador_registrar_dato(
            p_borrador, NULL, 'monto', p_edit ->> 'monto', 'doubtful', 'agent',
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
    IF NOT (p_edit ? 'monto') THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;

    SELECT p.servicio, p.monto_gyd, p.monto_original, p.moneda_original,
           p.tasa, p.tasa_at, p.monto_origen, p.monto_evento_id
      INTO v_serv, v_prev_monto, v_prev_orig, v_prev_mon,
           v_prev_tasa, v_prev_tasaat, v_prev_origen, v_prev_ev
      FROM public.cerebro_borrador_parte p WHERE p.id = v_parte;

    v_m := public._cerebro_borrador_aplicar_monto(p_borrador, v_serv, p_edit ->> 'monto', p_edit ->> 'moneda');
    IF NOT coalesce((v_m ->> 'ok')::boolean, false) THEN
      IF (v_m ->> 'reason') = 'amount_readings' THEN
        PERFORM public._cerebro_borrador_registrar_dato(
          p_borrador, NULL, 'monto', p_edit ->> 'monto', 'doubtful', 'agent',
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
    IF NOT (p_edit ? 'monto') THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;
    v_prov := public._cerebro_borrador_dato_del_cliente(v_conv, 'monto', p_edit ->> 'monto', NULL);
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

-- ── The single validated edit entry point ──────────────────────────────────
CREATE OR REPLACE FUNCTION public.cerebro_borrador_editar(
  p_conv uuid, p_ediciones jsonb, p_exec text,
  p_actor text DEFAULT 'agent:editar_pedido'::text)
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
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_editar(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_editar(uuid, jsonb, text, text) TO service_role;
