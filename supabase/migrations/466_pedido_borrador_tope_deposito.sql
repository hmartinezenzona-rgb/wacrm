-- 466 -- order draft: the available money caps every part amount during a
-- normal ingest, not only after the deposit is verified.
--
-- Rule: a part amount must never exceed the available money
-- (_cerebro_borrador_disponible = the verified deposit, else the draft total).
-- _cerebro_borrador_revalidar_montos (457) already discards such amounts (never
-- clamps) and supersedes their current monto datum. Until now only the
-- post-verification path called it, so a bad reading survived a normal ingest:
-- real case f3355ff8 binds 360000 GYD (the customer's "360" x1000) against a
-- verified deposit of 1000 and the part keeps it.
--
-- Fix: _cerebro_borrador_asignar_total (runs at the end of every ingest) calls
-- the re-validation at the start of its body, before it counts the parts that
-- wait for an amount. Everything else in the assigner is unchanged, including
-- the 465 re-service from the verified-deposit remainder.
--
-- Append-only slice; production untouched; retirement moves to 467+.
--
-- Rollback: ROLLBACK-466-pedido-borrador-tope-deposito.sql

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

  -- (466) The available money caps every part amount before any remainder is
  -- assigned: the 457 rule also applies during a normal ingest (a part above
  -- the available money is discarded, never clamped).
  PERFORM public._cerebro_borrador_revalidar_montos(p_borrador);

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
