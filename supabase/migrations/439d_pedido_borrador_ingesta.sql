-- 439d -- order draft ingestion: cerebro_borrador_ingerir.
--
-- One entry point for the batch the Snapshot emits. It takes the per-conversation
-- advisory lock, opens (or expires) the draft, then walks the items in message
-- order (ts, evento_id, orden):
--   * each item is idempotent by key ing:<wamid|evento>:<orden>:<tipo>:<valor>;
--     a replay is recorded as duplicate_edit and changes nothing.
--   * tarjeta  -> a card part with its provenance-checked card datum.
--   * celular  -> role resolver (439b), then a recarga/saldo target becomes a
--                 numero_recarga on its part; a card_contact phone is D1-paired
--                 (439c); a correction hint keeps it pending.
--   * monto    -> amount readings (438); one reading applies, several make the
--                 amount doubtful, none is rejected below_service_minimum; an
--                 application that would exceed a verified deposit is undone.
--   * palabra  -> a signal only (role vocabulary).
--   * correccion -> the correction hint event the render exposes.
--   * zelle_cuenta / zelle_nombre / nombre -> attached to their part.
--   * anything else -> unknown_item, ignored.
-- Loose and provisional phones are re-evaluated after the batch, so one burst
-- and the same messages split across bursts reach the same draft.
-- Materialization is NOT wired here (D-3): when a verified deposit exists and
-- the mode is activo, the writer is called only once the materializer exists
-- (441a creates _cerebro_borrador_partes_materializables), so 441c owns that
-- wiring without restating this body.
--
-- SECURITY DEFINER, fixed search_path, EXECUTE only for service_role. A
-- technical failure escapes (no catch): the transaction rolls back and the n8n
-- error branch routes it.
--
-- Rollback: ROLLBACK-439d-pedido-borrador-ingesta.sql

CREATE OR REPLACE FUNCTION public._cerebro_borrador_nueva_parte(p_borrador uuid, p_servicio text DEFAULT NULL)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_pos int;
  v_id  uuid;
BEGIN
  SELECT coalesce(max(posicion), 0) + 1 INTO v_pos
    FROM public.cerebro_borrador_parte WHERE borrador_id = p_borrador;
  INSERT INTO public.cerebro_borrador_parte (borrador_id, posicion, servicio)
  VALUES (p_borrador, v_pos, p_servicio)
  RETURNING id INTO v_id;
  UPDATE public.cerebro_borrador SET ultima_parte_id = v_id, actividad_at = now() WHERE id = p_borrador;
  RETURN v_id;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_nueva_parte(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_nueva_parte(uuid, text) TO service_role;

CREATE OR REPLACE FUNCTION public.cerebro_borrador_ingerir(
  p_conv uuid, p_items jsonb, p_exec text)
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
          -- Same currency: the amount is decided, the service stays for the customer.
          SELECT p.id INTO v_parte FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.monto_gyd IS NULL
             AND p.servicio IS NULL
           ORDER BY p.posicion DESC LIMIT 1;
          IF v_parte IS NULL THEN v_parte := public._cerebro_borrador_nueva_parte(v_draft, NULL); END IF;
          UPDATE public.cerebro_borrador_parte
             SET monto_gyd = (v_valids -> 0 ->> 'monto_gyd')::numeric, monto_original = v_amt,
                 moneda_original = coalesce(v_moneda, 'GYD'), monto_origen = 'customer',
                 monto_evento_id = v_ev, actualizada_at = now()
           WHERE id = v_parte;
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'monto', 'parte', v_parte, 'servicio_pendiente', true));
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

REVOKE ALL ON FUNCTION public.cerebro_borrador_ingerir(uuid, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_ingerir(uuid, jsonb, text) TO service_role;
