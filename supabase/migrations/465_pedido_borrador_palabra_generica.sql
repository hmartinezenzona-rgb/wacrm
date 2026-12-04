-- 465 -- order draft: generic top-up words take their service from the amount
-- (design Revision 24; owner rule 2026-12-04).
--
-- Rule: "recarga", "recargas", "recargar" and "para recargar" express a top-up
-- intent, not a service. The service is decided by the amount signal: a whole
-- multiple of the live promo price (cerebro_promo_vigente / _proxima; staging
-- 5200) is recarga; a whole multiple of cerebro_saldo_precio() (staging 1000,
-- equivalently cerebro_saldo_paquetes(monto) IS NOT NULL) is saldo. When no
-- customer-stated amount exists, the verified deposit decides the same way.
-- Amounts that read as any other service are untouched.
--
-- Evidence: staging (minimo_gyd_recarga 5200, cerebro_saldo_precio 1000) and
-- the real gate cases 6eda4396 ("recargas" + 3 mil + three phones -> saldo) and
-- f3355ff8 ("recarga"/"saldo movil", deposit 1000 -> saldo 1000).
--
-- Four behaviours:
--   1. _cerebro_borrador_rol_numero: a unique top-up amount vote wins over a
--      top-up word vote; the word never makes the phone doubtful.
--   2. cerebro_borrador_ingerir: the 453 word hook creates the waiting part
--      with the service the call's own amounts name, when they have exactly
--      one top-up reading (ambiguous or absent -> the word's mapped role).
--   3. cerebro_borrador_ingerir: a cross-burst amount re-services the single
--      empty recarga/saldo part to its unique reading before binding.
--   4. _cerebro_borrador_asignar_total: the remaining deposit re-services the
--      single empty recarga/saldo part before the minimum check and writes
--      service + amount in the same UPDATE.
--
-- Unchanged: pedido_borrador_palabras_rol (454 stays as applied), the
-- extractor, and every service other than recarga/saldo.
--
-- Append-only slice of F1; production untouched (staging only). Retirement
-- moves to 466+. 464 was reverted after gate 19 and is not re-applied here.
--
-- Rollback: ROLLBACK-465-pedido-borrador-palabra-generica.sql

-- ── (465) Number roles: the amount decides recarga vs saldo ─────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_rol_numero(
  p_borrador uuid, p_item jsonb, p_items jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv       uuid;
  v_ev         bigint;
  v_orden      int := coalesce(nullif(p_item ->> 'orden', '')::int, 0);
  v_ady        bigint[];
  v_recarga    uuid;
  v_saldo      uuid;
  v_parte      uuid;
  v_roles      text[] := ARRAY[]::text[];
  v_palabras   jsonb;
  v_roleword   text;
  v_words      text[] := ARRAY[]::text[];
  v_amounts    text[] := ARRAY[]::text[];
  v_distinct   text[];
  v_rol        text;
  v_amt        numeric;
  v_price      numeric;
  v_saldo_p    numeric;
  v_min_cup    numeric;
  v_hoy        date := (now() AT TIME ZONE 'America/Guyana')::date;
  v_pv         numeric;
  v_pp         numeric;
  v_card       uuid;
  v_clave      text;
BEGIN
  SELECT b.conversation_id INTO v_conv FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'sin_borrador');
  END IF;
  v_ev := nullif(p_item ->> 'evento_id', '')::bigint;
  v_ady := public._cerebro_borrador_eventos_adyacentes(p_items, v_ev);
  v_clave := 'signal_conflict:' || p_borrador::text || ':' || coalesce(v_ev::text, '-') || ':' || v_orden::text;

  -- (a) an open recarga / saldo part waiting for a number
  v_recarga := public._cerebro_borrador_recarga_pendiente(p_borrador);
  v_saldo := public._cerebro_borrador_saldo_pendiente(p_borrador);
  IF v_recarga IS NOT NULL AND v_saldo IS NOT NULL THEN
    INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, p_borrador, v_clave, 'signal', 'system',
            jsonb_build_object('motivo', 'signal_conflict', 'detalle', 'recarga_and_saldo_waiting'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'role_conflict',
      'candidatos', jsonb_build_array(jsonb_build_object('parte_id', v_recarga),
                                      jsonb_build_object('parte_id', v_saldo)));
  END IF;
  IF v_recarga IS NOT NULL THEN
    v_roles := v_roles || 'recarga_target'::text;
    v_parte := v_recarga;
  ELSIF v_saldo IS NOT NULL THEN
    v_roles := v_roles || 'saldo_target'::text;
    v_parte := v_saldo;
  END IF;

  -- (b) role words in the same or adjacent customer message
  v_palabras := public._cerebro_borrador_palabras_rol();
  FOR v_roleword IN
    SELECT lower(btrim(x ->> 'valor'))
      FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
     WHERE (nullif(x ->> 'evento_id', '')::bigint = ANY (v_ady))
       AND lower(coalesce(x ->> 'tipo', '')) = 'palabra'
  LOOP
    IF (v_palabras ->> v_roleword) IS NOT NULL THEN
      v_words := v_words || (v_palabras ->> v_roleword)::text;
    END IF;
  END LOOP;
  v_words := ARRAY(SELECT DISTINCT x FROM unnest(v_words) x);
  IF cardinality(v_words) > 1 THEN
    INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, p_borrador, v_clave, 'signal', 'system',
            jsonb_build_object('motivo', 'signal_conflict', 'detalle', 'role_words'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'role_words',
      'candidatos', (SELECT jsonb_agg(jsonb_build_object('rol', r)) FROM unnest(v_words) r));
  END IF;
  -- (465) A single word vote is applied after the amount vote is known: a
  -- unique top-up amount reading decides recarga vs saldo and the generic
  -- word never makes the number doubtful (behaviour 1). Non-top-up word
  -- votes still conflict exactly as before.

  -- (c) amounts in the same or adjacent customer message
  SELECT v.precio_gyd INTO v_pv FROM public.cerebro_promo_vigente(v_hoy) v;
  SELECT p.precio_gyd INTO v_pp FROM public.cerebro_promo_proxima(v_hoy) p;
  v_price := coalesce(v_pv, v_pp, nullif(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);
  v_saldo_p := public.cerebro_saldo_precio();
  v_min_cup := public._cerebro_minimo_servicio('cuban_card');

  FOR v_amt IN
    SELECT (regexp_replace(x ->> 'valor', '[^0-9.]', '', 'g'))::numeric
      FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
     WHERE (nullif(x ->> 'evento_id', '')::bigint = ANY (v_ady))
       AND lower(coalesce(x ->> 'tipo', '')) = 'monto'
       AND coalesce(x ->> 'valor', '') ~ '[0-9]'
  LOOP
    CONTINUE WHEN v_amt IS NULL OR v_amt <= 0;
    IF v_price IS NOT NULL AND v_price > 0 AND mod(v_amt, v_price) = 0 THEN
      v_amounts := v_amounts || 'recarga_target'::text;
    END IF;
    IF v_saldo_p IS NOT NULL AND v_saldo_p > 0 AND mod(v_amt, v_saldo_p) = 0
       AND (v_min_cup IS NULL OR v_amt < v_min_cup) THEN
      v_amounts := v_amounts || 'saldo_target'::text;
    END IF;
  END LOOP;
  v_amounts := ARRAY(SELECT DISTINCT x FROM unnest(v_amounts) x);
  IF cardinality(v_amounts) > 1 THEN
    INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, p_borrador, v_clave, 'signal', 'system',
            jsonb_build_object('motivo', 'signal_conflict', 'detalle', 'amount_conflict'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'amount_conflict',
      'candidatos', (SELECT jsonb_agg(jsonb_build_object('rol', r)) FROM unnest(v_amounts) r));
  END IF;
  IF cardinality(v_amounts) = 1 THEN
    v_roles := v_roles || v_amounts[1]::text;
  END IF;

  -- (465) The top-up word vote yields to a unique top-up amount vote (owner
  -- rule 2026-12-04). A word vote for any other role (card_contact, ...) is
  -- untouched, so a real contradiction there still asks.
  IF cardinality(v_words) = 1
     AND NOT (cardinality(v_amounts) = 1
              AND v_words[1] IN ('recarga_target', 'saldo_target')) THEN
    v_roles := v_roles || v_words[1]::text;
  END IF;

  -- Combine: two different roles means the signals contradict.
  v_distinct := ARRAY(SELECT DISTINCT x FROM unnest(v_roles) x);
  IF cardinality(v_distinct) > 1 THEN
    INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, p_borrador, v_clave, 'signal', 'system',
            jsonb_build_object('motivo', 'signal_conflict', 'detalle', 'role_conflict',
                               'roles', to_jsonb(v_distinct)))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'role_conflict',
      'candidatos', (SELECT jsonb_agg(jsonb_build_object('rol', r)) FROM unnest(v_distinct) r));
  END IF;

  IF cardinality(v_distinct) = 0 THEN
    -- (d) D1 card pairing.
    RETURN jsonb_build_object('rol', 'card_contact', 'via', 'd');
  END IF;

  v_rol := v_distinct[1];

  -- (e) apply only when a part of that service lacks its number.
  IF v_rol = 'recarga_target' THEN
    IF v_parte IS NULL THEN v_parte := public._cerebro_borrador_recarga_pendiente(p_borrador); END IF;
    IF v_parte IS NOT NULL THEN
      RETURN jsonb_build_object('rol', v_rol, 'parte_id', v_parte, 'via', 'role');
    END IF;
  ELSIF v_rol = 'saldo_target' THEN
    IF v_parte IS NULL THEN v_parte := public._cerebro_borrador_saldo_pendiente(p_borrador); END IF;
    IF v_parte IS NOT NULL THEN
      RETURN jsonb_build_object('rol', v_rol, 'parte_id', v_parte, 'via', 'role');
    END IF;
  ELSE
    IF public._cerebro_borrador_card_candidato(p_borrador) IS NOT NULL THEN
      RETURN jsonb_build_object('rol', v_rol, 'via', 'role');
    END IF;
  END IF;

  -- No part needs it. A card candidate makes the signals ambiguous; else pending.
  v_card := public._cerebro_borrador_card_candidato(p_borrador);
  IF v_card IS NOT NULL THEN
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'role_conflict',
      'candidatos', jsonb_build_array(jsonb_build_object('rol', v_rol),
                                      jsonb_build_object('parte_id', v_card)));
  END IF;
  RETURN jsonb_build_object('pendiente', true, 'rol', v_rol);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_rol_numero(uuid, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_rol_numero(uuid, jsonb, jsonb) TO service_role;

-- ── (465) Assigner: the remaining deposit decides recarga vs saldo ────────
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
  v_tot_gyd  numeric;
  v_tot_orig numeric;
  v_tot_mon  text;
  v_tot_tasa numeric;
  v_tot_ev   bigint;
  v_pv       numeric;
  v_pp       numeric;
  v_price    numeric;
  v_saldo_p  numeric;
  v_serv_amt text;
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

  -- (459) A completed draft whose parts consume the available money must not
  -- keep a contradictory total, even when no part is waiting for an amount.
  PERFORM public._cerebro_borrador_limpiar_total_coherente(p_borrador);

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

  -- (465) A recarga/saldo part with no amount takes the service the remaining
  -- money names when that figure has exactly one top-up reading (owner rule
  -- 2026-12-04). Ambiguous or absent keeps the part's service. The service is
  -- decided BEFORE the minimum check, so the check uses the decided service.
  IF v_serv IN ('recarga', 'saldo') THEN
    SELECT v.precio_gyd INTO v_pv
      FROM public.cerebro_promo_vigente((now() AT TIME ZONE 'America/Guyana')::date) v;
    SELECT p.precio_gyd INTO v_pp
      FROM public.cerebro_promo_proxima((now() AT TIME ZONE 'America/Guyana')::date) p;
    v_price := coalesce(v_pv, v_pp, nullif(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);
    v_saldo_p := public.cerebro_saldo_precio();
    SELECT CASE WHEN count(DISTINCT r) = 1 THEN min(r) END INTO v_serv_amt
      FROM (VALUES
              (CASE WHEN v_price IS NOT NULL AND v_price > 0
                         AND mod(v_restante, v_price) = 0 THEN 'recarga' END),
              (CASE WHEN v_saldo_p IS NOT NULL AND v_saldo_p > 0
                         AND mod(v_restante, v_saldo_p) = 0 THEN 'saldo' END)
           ) rr(r)
     WHERE r IS NOT NULL;
    IF v_serv_amt IS NOT NULL THEN
      v_serv := v_serv_amt;
    END IF;
  END IF;

  v_min := public._cerebro_minimo_servicio(v_serv, v_personas);
  IF v_restante <= 0 OR (v_min IS NOT NULL AND v_restante < v_min) THEN
    RETURN jsonb_build_object('asignado', false, 'motivo', 'below_service_minimum');
  END IF;

  -- (457) When the assigned remainder is the draft total, keep the total's
  -- original figure and currency (the customer stated it), not just GYD.
  SELECT b.total_gyd, b.total_original, b.total_moneda, b.total_tasa, b.total_evento_id
    INTO v_tot_gyd, v_tot_orig, v_tot_mon, v_tot_tasa, v_tot_ev
    FROM public.cerebro_borrador b WHERE b.id = p_borrador;

  UPDATE public.cerebro_borrador_parte
     SET servicio = v_serv,
         monto_gyd = v_restante,
         monto_origen = 'total',
         monto_original = CASE WHEN v_tot_gyd IS NOT NULL AND v_restante = v_tot_gyd THEN v_tot_orig ELSE v_restante END,
         moneda_original = CASE WHEN v_tot_gyd IS NOT NULL AND v_restante = v_tot_gyd THEN v_tot_mon ELSE 'GYD' END,
         tasa = CASE WHEN v_tot_gyd IS NOT NULL AND v_restante = v_tot_gyd THEN v_tot_tasa ELSE 1 END,
         monto_evento_id = CASE WHEN v_tot_gyd IS NOT NULL AND v_restante = v_tot_gyd THEN v_tot_ev ELSE NULL END,
         actualizada_at = now()
   WHERE id = v_parte AND estado = 'active' AND monto_gyd IS NULL;

  -- (458) If the assigned remainder was the draft total, the total is consumed.
  PERFORM public._cerebro_borrador_limpiar_total(p_borrador, v_restante);
  -- (459) Re-check the completed set against the available money after the fill.
  PERFORM public._cerebro_borrador_limpiar_total_coherente(p_borrador);

  RETURN jsonb_build_object('asignado', true, 'monto_gyd', v_restante, 'parte_id', v_parte);
END $function$

;

REVOKE ALL ON FUNCTION public._cerebro_borrador_asignar_total(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_asignar_total(uuid) TO service_role;

-- ── (465) Ingestion: the amount re-services the top-up part ───────────────
-- ── (463) Ingestion: the same-phone intent is the merge target ──────────────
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
          v_serv_card := coalesce(v_serv_card, 'cuban_card');
          v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv_card);
        END IF;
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
        -- (452) A role word plus a loose number creates the recarga/saldo part
        -- and attaches the number. A number alone never creates a part.
        v_word_ok := false;
        IF (v_role ->> 'rol') IN ('recarga_target', 'saldo_target') THEN
          v_palabras := public._cerebro_borrador_palabras_rol();
          SELECT true INTO v_word_ok
            FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
           WHERE lower(coalesce(x ->> 'tipo', '')) = 'palabra'
             AND (v_palabras ->> lower(btrim(x ->> 'valor'))) = (v_role ->> 'rol')
           LIMIT 1;
        END IF;
        IF coalesce(v_word_ok, false) THEN
          v_serv := CASE v_role ->> 'rol' WHEN 'recarga_target' THEN 'recarga' ELSE 'saldo' END;
          v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'numero_recarga', v_val, 'given',
                     v_origen, v_role ->> 'rol', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
          v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
          v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'celular', 'rol', v_role ->> 'rol', 'parte', v_parte, 'creada', true));
        ELSE
          v_parte := NULL;
          IF (v_role ->> 'rol') = 'efectivo_usd_target' THEN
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
              UPDATE public.cerebro_borrador_parte p
                 SET estado = 'removed', actualizada_at = now()
               WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.id <> v_parte
                 AND p.servicio = 'efectivo_usd'
                 AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                                  WHERE d.parte_id = p.id AND d.campo = 'celular'
                                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful');
            END IF;
          END IF;
          IF v_parte IS NOT NULL THEN
            v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'celular', v_val, 'given',
                       v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
            IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
              UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
              v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
              v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
              v_applied := v_applied || jsonb_build_array(jsonb_build_object(
                'op', 'celular', 'rol', 'card_contact', 'parte', v_parte, 'efectivo_intent', true));
            ELSE
              v_rej := v_rej || jsonb_build_array(jsonb_build_object('op', 'celular', 'reason', v_reg ->> 'reason'));
            END IF;
          ELSE
            v_reg := public._cerebro_borrador_registrar_dato(v_draft, NULL, 'celular', v_val, 'given',
                       v_origen,
                       CASE WHEN (v_role ->> 'rol') IN ('clasica_target', 'tropical_target') THEN 'card_contact'
                            ELSE v_role ->> 'rol' END,
                       NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
            v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], 'null'::jsonb);
            v_applied := v_applied || jsonb_build_array(jsonb_build_object(
              'op', 'celular', 'pendiente', v_role ->> 'rol'));
          END IF;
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
        IF v_parte IS NOT NULL THEN
          v_reg := public._cerebro_borrador_registrar_dato(v_draft, v_parte, 'celular', v_val, 'given',
                     v_origen, 'card_contact', NULL, NULL, v_ev, v_ts, v_orden, v_wamid);
          IF coalesce((v_reg ->> 'ok')::boolean, false) THEN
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
      -- (453) A recarga/saldo word creates (or corrects) the waiting part even
      -- when the number arrives in another burst. The part is the persisted
      -- intent, so the later phone finds it through the role helper. A later
      -- explicit word wins over the generic card_contact role: a loose number
      -- moves to this part as numero_recarga.
      v_rol_word := (public._cerebro_borrador_palabras_rol() ->> lower(btrim(coalesce(v_val, ''))));
      IF v_rol_word IN ('recarga_target', 'saldo_target') THEN
        v_serv := CASE v_rol_word WHEN 'recarga_target' THEN 'recarga' ELSE 'saldo' END;
        -- (465) A generic top-up word carries intent, not a service: when the
        -- call's own amount items have exactly one top-up reading, that reading
        -- decides recarga vs saldo. Ambiguous (both) or absent -> the word's
        -- mapped role stands, exactly as before.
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
        -- One empty waiting recarga/saldo part: a later word changes its service.
        SELECT p.id INTO v_parte
          FROM public.cerebro_borrador_parte p
         WHERE p.borrador_id = v_draft AND p.estado = 'active'
           AND p.servicio IN ('recarga', 'saldo') AND p.monto_gyd IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                            WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
                              AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
         ORDER BY p.posicion, p.creada_at, p.id
         LIMIT 1;
        IF v_parte IS NOT NULL THEN
          UPDATE public.cerebro_borrador_parte
             SET servicio = v_serv, actualizada_at = now()
           WHERE id = v_parte;
          -- Any other empty waiting recarga/saldo part is superseded: one
          -- request, one service, and the later word wins.
          UPDATE public.cerebro_borrador_parte p
             SET estado = 'removed', actualizada_at = now()
           WHERE p.borrador_id = v_draft AND p.estado = 'active' AND p.id <> v_parte
             AND p.servicio IN ('recarga', 'saldo') AND p.monto_gyd IS NULL
             AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                              WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
                                AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful');
        ELSE
          v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
        END IF;
        -- A loose number from an earlier burst (generic card_contact or the
        -- same role) moves to the part: the explicit service word wins.
        SELECT d.id INTO v_pending_id
          FROM public.cerebro_borrador_dato d
         WHERE d.borrador_id = v_draft AND d.campo = 'celular' AND d.parte_id IS NULL
           AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
           AND (d.rol IS NULL OR d.rol IN ('card_contact', v_rol_word))
         ORDER BY d.id LIMIT 1;
        IF v_pending_id IS NOT NULL THEN
          UPDATE public.cerebro_borrador_dato
             SET campo = 'numero_recarga', parte_id = v_parte, rol = v_rol_word,
                 pareo = 'later_single', duda_motivo = NULL
           WHERE id = v_pending_id;
        END IF;
        UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
        v_mapa := jsonb_set(v_mapa, ARRAY[v_pos::text], to_jsonb(v_parte));
        v_datos_burst := v_datos_burst || jsonb_build_array(jsonb_build_object('pos', v_pos, 'parte', v_parte));
        v_applied := v_applied || jsonb_build_array(jsonb_build_object(
          'op', 'palabra', 'rol', v_rol_word, 'parte', v_parte));

      ELSIF v_rol_word IN ('clasica_target', 'tropical_target', 'efectivo_usd_target') THEN
        -- (461) A card-variant word persists as a waiting intent until the
        -- datum the service requires arrives: the card for clasica/tropical,
        -- the phone for efectivo_usd. A later variant word re-services the
        -- waiting part (last explicit word wins). The 460 same-burst naming
        -- (word after the datum) already consumed this word, so it does not
        -- also create a second intent.
        v_serv := CASE v_rol_word WHEN 'clasica_target' THEN 'clasica'
                                  WHEN 'tropical_target' THEN 'tropical'
                                  ELSE 'efectivo_usd' END;
        IF NOT EXISTS (
          SELECT 1
            FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x
            JOIN public.cerebro_borrador_parte p
              ON p.borrador_id = v_draft AND p.estado = 'active'
             AND p.servicio IN ('clasica', 'tropical', 'efectivo_usd')
            JOIN public.cerebro_borrador_dato d
              ON d.parte_id = p.id AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
             AND d.campo = CASE WHEN p.servicio = 'efectivo_usd' THEN 'celular' ELSE 'tarjeta' END
           WHERE lower(coalesce(x ->> 'tipo', '')) = d.campo
             AND d.evento_id IS NOT DISTINCT FROM nullif(x ->> 'evento_id', '')::bigint
             AND d.orden = coalesce(nullif(x ->> 'orden', '')::int, 0)
             AND d.wamid IS NOT DISTINCT FROM nullif(x ->> 'wamid', '')
        ) THEN
          v_parte := NULL;
          SELECT p.id INTO v_parte
            FROM public.cerebro_borrador_parte p
           WHERE p.borrador_id = v_draft AND p.estado = 'active'
             AND p.servicio IN ('clasica', 'tropical', 'efectivo_usd')
             AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                              WHERE d.parte_id = p.id AND d.reemplazado_en IS NULL
                                AND d.campo IN ('tarjeta', 'celular'))
           ORDER BY p.posicion, p.creada_at, p.id LIMIT 1;
          IF v_parte IS NOT NULL THEN
            UPDATE public.cerebro_borrador_parte
               SET servicio = v_serv, actualizada_at = now()
             WHERE id = v_parte;
          ELSE
            v_parte := public._cerebro_borrador_nueva_parte(v_draft, v_serv);
          END IF;
          UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte WHERE id = v_draft;
          IF v_serv = 'efectivo_usd' THEN
            -- (453 pattern) A loose phone from an earlier burst belongs to the
            -- pending efectivo intent.
            v_pending_id := NULL;
            SELECT d.id INTO v_pending_id
              FROM public.cerebro_borrador_dato d
             WHERE d.borrador_id = v_draft AND d.campo = 'celular' AND d.parte_id IS NULL
               AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
               AND (d.rol IS NULL OR d.rol IN ('card_contact', 'efectivo_usd_target'))
             ORDER BY d.id LIMIT 1;
            IF v_pending_id IS NOT NULL THEN
              UPDATE public.cerebro_borrador_dato
                 SET parte_id = v_parte, rol = 'card_contact', pareo = 'later_single', duda_motivo = NULL
               WHERE id = v_pending_id;
            END IF;
          END IF;
          v_applied := v_applied || jsonb_build_array(jsonb_build_object(
            'op', 'palabra', 'rol', v_rol_word, 'parte', v_parte, 'intento', true));
        END IF;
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

    IF v_target IS NULL THEN
      -- (450) No adjacent datum: bind only when the owner is unambiguous.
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
