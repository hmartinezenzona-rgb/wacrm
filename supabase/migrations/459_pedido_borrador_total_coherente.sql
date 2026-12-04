-- 459 -- order draft: a completed, fully-consumed draft must not keep a
-- contradictory total (design Revision 17).
--
-- Gate 13: 0f204ada has four Zelle parts summing 65000 against a 65000
-- deposit, yet total_gyd stays 26000 (two 13000 customer parts). 458 only
-- cleared the total when it equaled the amount just bound; here the total
-- accumulated from parts and contradicts the completed set.
--
-- Rule: when every active part is complete (amount plus required data) and
-- their sum equals the available money (verified deposit, else the draft
-- total), total_gyd must be null or equal to that money. Anything else is
-- cleared with its original/tasa/event fields through the 458 helper. If the
-- parts are incomplete or their sum differs, nothing is touched: the surplus
-- is a real pendiente. The deposit is never set as a total.
--
-- The check runs at the top and after the fill of the remaining-deposit
-- assigner, which the ingestion and the edit path call; it therefore runs on
-- the final state even when no part is waiting for an amount.
--
-- Append-only slice of F1; production stays untouched. Retirement moves from
-- 459+ to 460+.
--
-- Rollback: ROLLBACK-459-pedido-borrador-total-coherente.sql

-- ── (459) Clear a total that contradicts a completed, fully-consumed set ────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_limpiar_total_coherente(p_borrador uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_disp numeric;
  v_n    int;
  v_inc  int;
  v_suma numeric;
  v_tot  numeric;
BEGIN
  IF p_borrador IS NULL THEN
    RETURN 0;
  END IF;
  v_disp := public._cerebro_borrador_disponible(p_borrador);
  IF v_disp IS NULL THEN
    RETURN 0;
  END IF;

  -- Every active part must be complete (amount plus its required data) and the
  -- active parts must sum exactly the available money.
  SELECT count(*)::int,
         count(*) FILTER (
           WHERE NOT coalesce(public._cerebro_borrador_parte_completa(p.id) ->> 'completa', 'false')::boolean
         )::int,
         coalesce(sum(p.monto_gyd), 0)
    INTO v_n, v_inc, v_suma
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active';
  IF v_n = 0 OR v_inc > 0 OR v_suma <> v_disp THEN
    RETURN 0;
  END IF;

  -- The total must be null or the summed money; anything else is stale.
  SELECT b.total_gyd INTO v_tot FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_tot IS NULL OR v_tot = v_disp THEN
    RETURN 0;
  END IF;
  RETURN public._cerebro_borrador_limpiar_total(p_borrador, v_tot);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_limpiar_total_coherente(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_limpiar_total_coherente(uuid) TO service_role;

-- ── (459) Assigner: check the completed set for a contradictory total ──────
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
     SET monto_gyd = v_restante,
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
