-- 438 -- order draft amounts: service minimums, conversions, readings and the
-- sum-vs-deposit check.
--
-- Amounts are signals, never stored money. This slice adds the helpers the
-- ingestion and the edit entry point use to interpret a customer amount and to
-- compare the draft against a verified deposit:
--   * _cerebro_minimo_servicio(servicio, personas): the per-service minimum,
--     read from the SAME cerebro_config keys and fallbacks as cerebro_minimo_gyd
--     (307 shape). cerebro_minimo_gyd is NOT redefined.
--   * _cerebro_borrador_monto_gyd(valor, moneda, servicio): one reading converted
--     to GYD with the live rates, inverses of the forward conversions (224 / 277 /
--     188 / 215).
--   * _cerebro_borrador_lecturas_monto(valor, moneda, servicios): every valid
--     reading with the impossible ones discarded (below the service minimum,
--     recarga not a promo multiple, saldo not a package multiple).
--   * _cerebro_borrador_verificar_suma(borrador): sum of active parts against the
--     verified deposit, with the surplus and the "exceeds" flag.
--
-- All functions are SECURITY DEFINER with a fixed search_path and EXECUTE only
-- for service_role. Read-only; no advisory lock is taken here.
--
-- Rollback: ROLLBACK-438-pedido-borrador-montos.sql

-- ── Service minimums ─────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_minimo_servicio(p_servicio text, p_personas integer DEFAULT 1)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hoy date := (now() AT TIME ZONE 'America/Guyana')::date;
  v_pv  numeric;
  v_pp  numeric;
BEGIN
  IF p_servicio IS NULL THEN
    RETURN NULL;
  END IF;
  CASE lower(btrim(p_servicio))
    WHEN 'cuban_card' THEN
      RETURN COALESCE(NULLIF(cerebro_config_get('minimo_gyd_cup'), '')::numeric, 5000);
    WHEN 'clasica' THEN
      RETURN COALESCE(COALESCE(NULLIF(cerebro_config_get('minimo_usd_clasica'), '')::numeric, 20)
                        * crm_tasa_vigente('usd'),
                      NULLIF(cerebro_config_get('minimo_gyd_clasica'), '')::numeric,
                      NULLIF(cerebro_config_get('minimo_gyd_usd'), '')::numeric, 13000);
    WHEN 'tropical' THEN
      RETURN COALESCE(COALESCE(NULLIF(cerebro_config_get('minimo_usd_tropical'), '')::numeric, 20)
                        * crm_tasa_vigente('usd'),
                      NULLIF(cerebro_config_get('minimo_gyd_tropical'), '')::numeric,
                      NULLIF(cerebro_config_get('minimo_gyd_usd'), '')::numeric, 13000);
    WHEN 'zelle' THEN
      RETURN COALESCE(COALESCE(NULLIF(cerebro_config_get('minimo_usd_zelle'), '')::numeric, 50)
                        * crm_tasa_vigente('usd'),
                      NULLIF(cerebro_config_get('minimo_gyd_usd'), '')::numeric,
                      NULLIF(cerebro_config_get('zelle_minimo_gyd'), '')::numeric, 13000);
    WHEN 'efectivo_usd' THEN
      RETURN cerebro_minimo_efectivo_gyd();
    WHEN 'mexico' THEN
      RETURN COALESCE(NULLIF(cerebro_config_get('minimo_gyd_mexico'), '')::numeric, 13000);
    WHEN 'recarga' THEN
      -- The resolver rule: a recarga needs a live or announced promo; the config
      -- value is only the last fallback (307 resolver shape).
      SELECT v.precio_gyd INTO v_pv FROM public.cerebro_promo_vigente(v_hoy) v;
      SELECT p.precio_gyd INTO v_pp FROM public.cerebro_promo_proxima(v_hoy) p;
      RETURN COALESCE(v_pv, v_pp, NULLIF(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);
    WHEN 'saldo' THEN
      RETURN cerebro_saldo_precio();
    WHEN 'combo' THEN
      RETURN 25000 * greatest(1, COALESCE(p_personas, 1));
    WHEN 'visa' THEN
      RETURN 5000 * greatest(1, COALESCE(p_personas, 1));
    ELSE
      RETURN NULL;
  END CASE;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_minimo_servicio(text, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_minimo_servicio(text, integer) TO service_role;

-- ── One reading converted to GYD ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_monto_gyd(p_valor numeric, p_moneda text, p_servicio text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_moneda text := upper(btrim(coalesce(p_moneda, 'GYD')));
  v_rate   numeric;
BEGIN
  IF p_valor IS NULL OR p_valor <= 0 THEN
    RETURN jsonb_build_object('monto_gyd', NULL, 'reason', 'invalid_amount');
  END IF;
  CASE v_moneda
    WHEN 'GYD' THEN
      RETURN jsonb_build_object('monto_gyd', p_valor, 'tasa', NULL, 'tasa_at', NULL);
    WHEN 'CUP' THEN
      -- Inverse of the forward CUP conversion (224): round(gyd * rate), so the
      -- GYD figure is at least the CUP the customer wrote.
      v_rate := crm_tasa_vigente('gyd');
      IF v_rate IS NULL OR v_rate <= 0 THEN
        RETURN jsonb_build_object('monto_gyd', NULL, 'reason', 'rate_unavailable');
      END IF;
      RETURN jsonb_build_object('monto_gyd', ceil(p_valor / v_rate), 'tasa', v_rate, 'tasa_at', now());
    WHEN 'USD' THEN
      -- Inverse of the forward USD conversions: floor(gyd / rate) (224 / 277,
      -- cash 188) and the Zelle tiers (215).
      IF lower(coalesce(p_servicio, '')) = 'zelle' THEN
        v_rate := cerebro_tasa_zelle(p_valor);
      ELSIF lower(coalesce(p_servicio, '')) = 'efectivo_usd' THEN
        v_rate := crm_tasa_vigente('efectivo');
      ELSE
        v_rate := crm_tasa_vigente('usd');
      END IF;
      IF v_rate IS NULL OR v_rate <= 0 THEN
        RETURN jsonb_build_object('monto_gyd', NULL, 'reason', 'rate_unavailable');
      END IF;
      RETURN jsonb_build_object('monto_gyd', p_valor * v_rate, 'tasa', v_rate, 'tasa_at', now());
    ELSE
      RETURN jsonb_build_object('monto_gyd', NULL, 'reason', 'invalid_currency');
  END CASE;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_monto_gyd(numeric, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_monto_gyd(numeric, text, text) TO service_role;

-- ── Every valid reading, impossible ones discarded ───────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_lecturas_monto(p_valor numeric, p_moneda text, p_servicios text[])
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hoy       date := (now() AT TIME ZONE 'America/Guyana')::date;
  v_pv        numeric;
  v_pp        numeric;
  v_currencies text[];
  v_services  text[];
  v_cur       text;
  v_serv      text;
  v_res       jsonb;
  v_gyd       numeric;
  v_min       numeric;
  v_price     numeric;
  v_validas   jsonb := '[]'::jsonb;
  v_desc      jsonb := '[]'::jsonb;
BEGIN
  IF p_valor IS NULL OR p_valor <= 0 THEN
    RETURN jsonb_build_object('validas', '[]'::jsonb,
                              'descartadas', jsonb_build_array(jsonb_build_object('valor', p_valor, 'reason', 'invalid_amount')));
  END IF;

  v_currencies := CASE WHEN p_moneda IS NOT NULL AND btrim(p_moneda) <> ''
                       THEN ARRAY[upper(btrim(p_moneda))]
                       ELSE ARRAY['GYD', 'CUP', 'USD'] END;
  v_services := CASE WHEN p_servicios IS NOT NULL AND cardinality(p_servicios) > 0
                     THEN p_servicios
                     ELSE ARRAY['cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd',
                                'recarga', 'saldo', 'combo', 'visa', 'mexico'] END;

  SELECT v.precio_gyd INTO v_pv FROM public.cerebro_promo_vigente(v_hoy) v;
  SELECT p.precio_gyd INTO v_pp FROM public.cerebro_promo_proxima(v_hoy) p;
  v_price := COALESCE(v_pv, v_pp, NULLIF(cerebro_config_get('minimo_gyd_recarga'), '')::numeric, 5200);

  FOREACH v_cur IN ARRAY v_currencies LOOP
    FOREACH v_serv IN ARRAY v_services LOOP
      -- Invalid pairs are skipped, not discarded: CUP only prices a Cuban card;
      -- USD only prices the USD services; the others are GYD-only services.
      CONTINUE WHEN v_cur = 'CUP' AND lower(v_serv) <> 'cuban_card';
      CONTINUE WHEN v_cur = 'USD' AND lower(v_serv) NOT IN ('clasica', 'tropical', 'zelle', 'efectivo_usd', 'mexico');

      v_res := public._cerebro_borrador_monto_gyd(p_valor, v_cur, v_serv);
      IF (v_res ->> 'monto_gyd') IS NULL THEN
        -- A missing rate is not an impossible reading: keep it in its original
        -- unit, non-computable, so the part asks for "monto en GYD" and never
        -- guesses (decision "Amount interpretation", step 2).
        v_validas := v_validas || jsonb_build_array(jsonb_build_object(
          'moneda', v_cur, 'servicio', v_serv, 'monto_gyd', NULL,
          'reason', COALESCE(v_res ->> 'reason', 'rate_unavailable'), 'computable', false));
        CONTINUE;
      END IF;

      v_gyd := (v_res ->> 'monto_gyd')::numeric;
      v_min := public._cerebro_minimo_servicio(v_serv);
      IF v_min IS NOT NULL AND v_gyd < v_min THEN
        v_desc := v_desc || jsonb_build_array(jsonb_build_object(
          'moneda', v_cur, 'servicio', v_serv, 'monto_gyd', v_gyd, 'reason', 'below_service_minimum'));
        CONTINUE;
      END IF;
      IF lower(v_serv) = 'recarga'
         AND (v_price IS NULL OR v_price <= 0 OR mod(v_gyd, v_price) <> 0) THEN
        v_desc := v_desc || jsonb_build_array(jsonb_build_object(
          'moneda', v_cur, 'servicio', v_serv, 'monto_gyd', v_gyd, 'reason', 'not_promo_multiple'));
        CONTINUE;
      END IF;
      IF lower(v_serv) = 'saldo' AND cerebro_saldo_paquetes(v_gyd) IS NULL THEN
        v_desc := v_desc || jsonb_build_array(jsonb_build_object(
          'moneda', v_cur, 'servicio', v_serv, 'monto_gyd', v_gyd, 'reason', 'not_saldo_multiple'));
        CONTINUE;
      END IF;

      v_validas := v_validas || jsonb_build_array(jsonb_build_object(
        'moneda', v_cur, 'servicio', v_serv, 'monto_gyd', v_gyd,
        'tasa', v_res -> 'tasa', 'tasa_at', v_res -> 'tasa_at', 'computable', true));
    END LOOP;
  END LOOP;

  -- The x1000 reading, only when no unit was stated and the figure is below
  -- 1000 ("15" = 15,000 GYD).
  IF (p_moneda IS NULL OR btrim(p_moneda) = '') AND p_valor < 1000 THEN
    FOREACH v_serv IN ARRAY v_services LOOP
      v_gyd := p_valor * 1000;
      v_min := public._cerebro_minimo_servicio(v_serv);
      CONTINUE WHEN v_min IS NOT NULL AND v_gyd < v_min;
      CONTINUE WHEN lower(v_serv) = 'recarga'
                  AND (v_price IS NULL OR v_price <= 0 OR mod(v_gyd, v_price) <> 0);
      CONTINUE WHEN lower(v_serv) = 'saldo' AND cerebro_saldo_paquetes(v_gyd) IS NULL;
      v_validas := v_validas || jsonb_build_array(jsonb_build_object(
        'moneda', 'GYD', 'servicio', v_serv, 'monto_gyd', v_gyd,
        'tasa', NULL, 'tasa_at', NULL, 'computable', true, 'multiplicador', 1000));
    END LOOP;
  END IF;

  RETURN jsonb_build_object('validas', v_validas, 'descartadas', v_desc);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_lecturas_monto(numeric, text, text[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_lecturas_monto(numeric, text, text[]) TO service_role;

-- ── Sum of parts against the verified deposit ────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_verificar_suma(p_borrador uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv      uuid;
  v_suma      numeric := 0;
  v_dep       jsonb;
  v_dep_gyd   numeric;
  v_sobrante  numeric := 0;
BEGIN
  SELECT b.conversation_id INTO v_conv FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('suma_gyd', 0, 'deposito_gyd', NULL, 'sobrante_gyd', 0, 'excede', false);
  END IF;

  SELECT COALESCE(sum(p.monto_gyd), 0) INTO v_suma
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active';

  v_dep := public._cerebro_borrador_tiene_deposito(v_conv);
  IF COALESCE((v_dep ->> 'verificado')::boolean, false) THEN
    v_dep_gyd := (v_dep ->> 'monto_gyd')::numeric;
  END IF;

  IF v_dep_gyd IS NOT NULL AND v_suma < v_dep_gyd THEN
    v_sobrante := v_dep_gyd - v_suma;
  END IF;

  RETURN jsonb_build_object(
    'suma_gyd', v_suma,
    'deposito_gyd', v_dep_gyd,
    'sobrante_gyd', v_sobrante,
    'excede', (v_dep_gyd IS NOT NULL AND v_suma > v_dep_gyd));
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_verificar_suma(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_verificar_suma(uuid) TO service_role;
