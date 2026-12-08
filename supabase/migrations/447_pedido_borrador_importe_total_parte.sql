-- 447 -- order draft: an amount with no service is the draft total, and the
-- surplus line only prints for a real surplus (design Revision 5).
--
-- Owner amendment, second half. An amount message that arrives before any
-- service datum ("mando 15000", then "mi zelle es ...") is the DRAFT TOTAL, not
-- a part with servicio NULL. The remaining-deposit helper then pools the
-- verified deposit when one exists, else the draft total, so the later service
-- part takes the whole amount and nothing is asked. When the draft total and
-- the verified deposit disagree, the deposit wins for the assignment; bound
-- parts keep today's surplus / sum_exceeds_deposit rules unchanged.
--
-- The render stops printing "sobrante ...: destino pendiente" when the gap is
-- explained by a service part still waiting for its amount: it prints that
-- part's pending amount instead, naming the service minimum when the available
-- amount does not reach it. A real surplus (the client stated the figures and
-- the parts are complete) still prints the surplus line.
--
-- Restated with the smallest possible change:
--   * cerebro_borrador_ingerir: only the amount branch that used to create a
--     servicio-NULL part now writes total_gyd/total_original/total_moneda/
--     total_tasa/total_evento_id. An amount that binds to a part is untouched.
--   * _cerebro_borrador_asignar_total: the pool, deposit first then draft total.
--   * cerebro_borrador_ver: the surplus / pending-amount discrimination.
--
-- Append-only slice of F1; production stays untouched. Retirement moves from
-- 447+ to 448+.
--
-- Rollback: ROLLBACK-447-pedido-borrador-importe-total-parte.sql

-- ── (447) Assigner: pool = verified deposit, else the draft total ────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_asignar_total(p_borrador uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv     uuid;
  v_parte    uuid;
  v_serv     text;
  v_personas int;
  v_dep      jsonb;
  v_dep_gyd  numeric;
  v_otros    numeric := 0;
  v_restante numeric;
  v_min      numeric;
  v_n        int;
BEGIN
  IF p_borrador IS NULL THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'sin_borrador');
  END IF;

  -- Only an OPEN draft can receive a derived amount.
  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b
   WHERE b.id = p_borrador AND b.estado = 'open';
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'sin_borrador');
  END IF;

  -- The single active part with a known service and no amount. A split with two
  -- or more such parts is genuinely ambiguous: never guess which one takes it.
  SELECT count(*) INTO v_n
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active'
     AND p.monto_gyd IS NULL AND p.servicio IS NOT NULL;
  IF v_n = 0 THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'nada_pendiente');
  ELSIF v_n > 1 THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'varias_partes_sin_monto');
  END IF;

  SELECT p.id, p.servicio, p.personas INTO v_parte, v_serv, v_personas
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active'
     AND p.monto_gyd IS NULL AND p.servicio IS NOT NULL
   ORDER BY p.posicion
   LIMIT 1;

  -- (447) Pool: the verified deposit when there is one; otherwise the draft total
  -- the customer stated. When both exist the deposit wins.
  v_dep := public._cerebro_borrador_tiene_deposito(v_conv);
  IF coalesce((v_dep ->> 'verificado')::boolean, false)
     AND (v_dep ->> 'monto_gyd') IS NOT NULL THEN
    v_dep_gyd := (v_dep ->> 'monto_gyd')::numeric;
  ELSE
    SELECT b.total_gyd INTO v_dep_gyd
      FROM public.cerebro_borrador b
     WHERE b.id = p_borrador;
  END IF;
  IF v_dep_gyd IS NULL THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'sin_deposito');
  END IF;

  -- What is left of the pool after every other active part.
  SELECT coalesce(sum(p.monto_gyd), 0) INTO v_otros
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active'
     AND p.id <> v_parte;
  v_restante := v_dep_gyd - v_otros;

  v_min := public._cerebro_minimo_servicio(v_serv, v_personas);
  IF v_restante <= 0 OR (v_min IS NOT NULL AND v_restante < v_min) THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'below_service_minimum');
  END IF;

  UPDATE public.cerebro_borrador_parte
     SET monto_gyd = v_restante,
         monto_origen = 'total',
         monto_original = v_restante,
         moneda_original = 'GYD',
         tasa = 1,
         monto_evento_id = NULL,
         actualizada_at = now()
   WHERE id = v_parte AND estado = 'active' AND monto_gyd IS NULL;

  RETURN jsonb_build_object('asignado', true, 'monto_gyd', v_restante, 'parte_id', v_parte);
END $function$
;

REVOKE ALL ON FUNCTION public._cerebro_borrador_asignar_total(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_asignar_total(uuid) TO service_role;

-- ── (447) Ingest: the unbound amount writes the draft total ──────────────────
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
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  v_modo := public._cerebro_borrador_modo(p_conv);
  v_draft := public._cerebro_borrador_abierto(p_conv, true);

  FOR v_item IN
    SELECT x FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
     ORDER BY coalesce(nullif(x ->> 'ts', '')::timestamptz, now()),
              nullif(x ->> 'evento_id', '')::bigint NULLS LAST,
              coalesce(nullif(x ->> 'orden', '')::int, 0)
  LOOP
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
      v_parte := public._cerebro_borrador_nueva_parte(v_draft, 'cuban_card');
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'tarjeta', v_val, 'given',
                 v_origen, NULL, NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
      IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'tarjeta', 'parte', v_parte, 'ult4', right(v_reg ->> 'valor', 4)));
      ELSE
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'tarjeta', 'reason', v_reg ->> 'reason'));
      END IF;

    ELSIF v_tipo = 'celular' THEN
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
        v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'celular', 'pendiente', 'correction_hint'));
        CONTINUE;
      END IF;

      v_role := public._cerebro_borrador_rol_numero(v_draft, v_item, p_items);
      IF coalesce((v_role ->> 'doubtful')::boolean, false) THEN
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'doubtful',
                   v_origen, NULL, v_role -> 'candidatos', v_role ->> 'motivo', v_ev, v_ts, v_orden, v_wamid);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'celular', 'doubtful', v_role ->> 'motivo'));
      ELSIF (v_role ? 'pendiente') THEN
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                   v_origen, v_role ->> 'rol', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'celular', 'pendiente', v_role ->> 'rol'));
      ELSIF (v_role ->> 'rol') IN ('recarga_target', 'saldo_target') THEN
        v_parte := (v_role ->> 'parte_id')::uuid;
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'numero_recarga', v_val, 'given',
                   v_origen, v_role ->> 'rol', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
        IF v_parte IS NOT NULL THEN
          UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
        END IF;
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'celular', 'rol', v_role ->> 'rol', 'parte', v_parte));
      ELSE
        -- card_contact: store loose, then D1 pairing decides.
        v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                   v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
        IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
          v_role := public._cerebro_borrador_pareo_d1(v_draft, (v_reg ->> 'id')::bigint);
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'celular', 'pareo', coalesce(v_role ->> 'pareo', v_role ->> 'pendiente', 'ok')));
        ELSE
          v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
        END IF;
      END IF;

    ELSIF v_tipo = 'monto' THEN
      IF coalesce(v_val, '') !~ '[0-9]' THEN
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'invalid_amount'));
        CONTINUE;
      END IF;
      v_amt := (regexp_replace(coalesce(v_val, ''), '[^0-9.]', '', 'g'))::numeric;
      SELECT array_agg(DISTINCT servicio) INTO v_services
        FROM public.cerebro_borrador_parte
       WHERE borrador_id = v_draft AND estado = 'active' AND servicio IS NOT NULL;
      v_reads := public._cerebro_borrador_lecturas_monto(
                   v_amt, v_moneda,
                   CASE WHEN coalesce(cardinality(v_services), 0) > 0 THEN v_services ELSE NULL END);
      SELECT coalesce(jsonb_agg(x), '[]'::jsonb) INTO v_valids
        FROM jsonb_array_elements(coalesce(v_reads -> 'validas', '[]'::jsonb)) x
       WHERE coalesce((x ->> 'computable')::boolean, false);
      v_n := jsonb_array_length(v_valids);
      IF v_n = 0 THEN
        v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'below_service_minimum'));
      ELSIF v_n = 1 THEN
        v_serv := v_valids -> 0 ->> 'servicio';
        v_monto := (v_valids -> 0 ->> 'monto_gyd')::numeric;
        SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
           AND (p.servicio = v_serv OR p.servicio IS NULL)
         ORDER BY p.posicion DESC LIMIT 1;
        IF v_parte IS NULL THEN v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv); END IF;
        UPDATE public.cerebro_borrador_parte
           SET monto_gyd = v_monto, monto_original = v_amt,
               moneda_original = coalesce(v_moneda, 'GYD'), monto_origen = 'customer',
               monto_evento_id = v_ev, actualizada_at = now()
         WHERE id = v_parte;
        v_sum := public._cerebro_borrador_verificar_suma(v_draft);
        IF coalesce((v_sum ->> 'excede')::boolean, false) THEN
          UPDATE public.cerebro_borrador_parte
             SET monto_gyd = NULL, monto_original = NULL, moneda_original = NULL,
                 monto_origen = NULL, monto_evento_id = NULL
           WHERE id = v_parte;
          v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'monto', 'reason', 'sum_exceeds_deposit'));
        ELSE
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'monto', 'parte', v_parte, 'monto_gyd', v_monto));
        END IF;
      ELSE
        IF (SELECT count(DISTINCT x ->> 'moneda') FROM jsonb_array_elements(v_valids) x) = 1 THEN
          -- (447) An amount that binds to no service is the draft total, not a part.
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
          SELECT coalesce(jsonb_agg(jsonb_build_object('parte_id', p.id)), '[]'::jsonb) INTO v_cands
            FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
             AND p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x);
          IF jsonb_array_length(v_cands) = 0 THEN
            SELECT jsonb_agg(jsonb_build_object('lectura', x)) INTO v_cands
              FROM jsonb_array_elements(v_valids) x;
          END IF;
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'monto', v_val, 'doubtful',
                     v_origen, NULL, v_cands, 'amount_readings', v_ev, v_ts, v_orden, v_wamid);
          v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'monto', 'doubtful', 'amount_readings'));
        END IF;
      END IF;

    ELSIF v_tipo = 'palabra' THEN
      -- A role signal only; the resolver reads it from the batch.
      NULL;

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
      v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', 'zelle_cuenta', 'parte', v_parte));

    ELSIF v_tipo IN ('zelle_nombre', 'nombre') THEN
      SELECT p.id INTO v_parte
        FROM public.cerebro_borrador_parte p
        LEFT JOIN public.cerebro_borrador_dato d
          ON d.parte_id = p.id AND d.campo = 'nombre' AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       WHERE p.borrador_id = v_draft AND p.estado = 'active' AND d.id IS NULL
         AND (CASE WHEN v_tipo = 'zelle_nombre' THEN p.servicio = 'zelle' ELSE true END)
       ORDER BY p.posicion DESC LIMIT 1;
      IF v_parte IS NULL AND v_tipo = 'nombre' THEN
        SELECT ultima_parte_id INTO v_parte FROM public.cerebro_borrador WHERE id = v_draft;
      END IF;
      v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'nombre', v_val, 'given',
                 v_origen, NULL, NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
      v_applied := v_applied || jsonb_build_array(jsonb_build_object('op', v_tipo, 'parte', v_parte));

    ELSE
      v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', coalesce(nullif(v_tipo, ''), '?'), 'reason', 'unknown_item'));
    END IF;
  END LOOP;

  PERFORM public._cerebro_borrador_reevaluar_pendientes(v_draft);
  -- (446) The remaining verified deposit fills the single service part with no amount.
  PERFORM public._cerebro_borrador_asignar_total(v_draft);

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
END $function$
;

REVOKE ALL ON FUNCTION public.cerebro_borrador_ingerir(uuid, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_ingerir(uuid, jsonb, text) TO service_role;

-- ── (447) Render: a pending service amount is not a surplus ──────────────────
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
                                'sobrante_gyd', CASE WHEN v_sobrante > 0 AND NOT v_espera_monto THEN v_sobrante ELSE NULL END),
    'ultima_parte', v_ultima,
    'partes', v_partes, 'sueltos', v_sueltos,
    'faltantes', to_jsonb(v_faltantes), 'dudas', to_jsonb(v_dudas),
    'mensajes_cliente', v_msgs, 'pistas_correccion', v_pistas,
    'aplicados', '[]'::jsonb, 'rechazados', '[]'::jsonb,
    'materializacion', jsonb_build_object('resultado', 'unchanged', 'detalle', '{}'::jsonb),
    'tabla', v_tabla, 'resumen_cliente', v_resumen);
END $function$
;

REVOKE ALL ON FUNCTION public.cerebro_borrador_ver(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_ver(uuid, text) TO service_role;
