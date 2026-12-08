-- 448 -- order draft: a doubtful amount is never the draft total, and the
-- remaining-deposit assigner waits while the draft has pending doubts.
--
-- Fixes the regression introduced by 447. 447 turned every same-currency
-- multi-reading amount into the draft total, even when two or more amount-less
-- service parts could take it (two cards and one amount: "the 5000 could belong
-- to either card"). The assigner then filled one of those cards with the
-- deposit remainder (monto_origen 'total'). The owner's rule is the opposite:
-- a doubtful amount is never money by itself; it is asked, naming the candidate
-- parts by their last four digits.
--
-- Restated with the smallest possible change:
--   * cerebro_borrador_ingerir: only the 447 same-currency draft-total branch
--     changes. It now writes the draft total only when NO active service part
--     can take any of the valid readings. When one or more candidate parts
--     exist, or the readings still span more than one currency, the amount is
--     stored doubtful (the pre-447 doubtful shape) and no draft total is set.
--   * _cerebro_borrador_asignar_total: a first check returns
--     {asignado:false, motivo:'dudas_pendientes'} and writes nothing while any
--     current doubtful datum exists in the draft. The simple case (one unbound
--     amount, one service part, no doubts, verified deposit) keeps assigning.
--
-- The 447 render behaviour for the surplus line is kept unchanged; the render
-- function is not restated here.
--
-- Append-only slice of F1; production stays untouched. Retirement moves from
-- 448+ to 449+.
--
-- Rollback: ROLLBACK-448-pedido-borrador-duda-no-es-total.sql

-- ── (448) Assigner: pending doubts block every derived amount ────────────────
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

  -- (448) A pending doubt blocks any derived amount: a doubtful amount is never
  -- money by itself, so the customer resolves it first.
  IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
              WHERE d.borrador_id = p_borrador
                AND d.reemplazado_en IS NULL AND d.estado = 'doubtful') THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'dudas_pendientes');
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

-- ── (448) Ingest: a doubtful amount stays doubtful, never the draft total ────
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
        -- (448) Candidate service parts able to take one of the readings. While
        -- one exists (or more than one currency is still possible) the amount is
        -- doubtful: no part amount and no draft total. Only an amount no active
        -- service part can take, in a single currency, becomes the draft total.
        SELECT coalesce(jsonb_agg(jsonb_build_object('parte_id', p.id)), '[]'::jsonb) INTO v_cands
          FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
           AND p.servicio IN (SELECT x ->> 'servicio' FROM jsonb_array_elements(v_valids) x);
        IF jsonb_array_length(v_cands) = 0
           AND (SELECT count(DISTINCT x ->> 'moneda') FROM jsonb_array_elements(v_valids) x) = 1 THEN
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
