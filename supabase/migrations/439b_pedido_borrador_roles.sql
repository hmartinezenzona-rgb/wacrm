-- 439b -- order draft number roles.
--
-- A loose Cuban mobile has no owner until a role is assigned. This slice adds
-- the deterministic role resolver the ingestion uses BEFORE D1 pairing:
--   * _cerebro_borrador_palabras_rol(): the role vocabulary (jsonb) from
--     cerebro_config, not from code.
--   * _cerebro_borrador_recarga_pendiente / _saldo_pendiente: the OLDEST part of
--     that service still waiting for its number, or NULL.
--   * _cerebro_borrador_card_candidato: the OLDEST card part lacking a phone
--     (card services only), or NULL.
--   * _cerebro_borrador_rol_numero(borrador, item, items): evaluates, in order,
--     (a) an open recarga/saldo part waiting, (b) role words in the same or
--     adjacent customer message, (c) amounts in that window, and combines them;
--     two signals that disagree make the number `doubtful` and log a
--     `signal_conflict` event. Only when (a)-(c) decide nothing does it fall to
--     (d) D1 card pairing. A decided role is applied only when a part of that
--     service lacks its number (e): otherwise a card candidate makes it
--     doubtful, and with no candidate the number is held pending with its role.
--
-- Functions are SECURITY DEFINER with a fixed search_path and EXECUTE only for
-- service_role. The resolver never creates a part or an operation.
--
-- Rollback: ROLLBACK-439b-pedido-borrador-roles.sql

CREATE OR REPLACE FUNCTION public._cerebro_borrador_palabras_rol()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT coalesce(nullif(cerebro_config_get('pedido_borrador_palabras_rol'), '')::jsonb, '{}'::jsonb);
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_palabras_rol() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_palabras_rol() TO service_role;

-- The immediately previous, same and next customer message among the batch.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_eventos_adyacentes(p_items jsonb, p_evento_id bigint)
 RETURNS bigint[]
 LANGUAGE plpgsql
 STABLE
AS $function$
DECLARE
  v_evs bigint[];
  v_rn  int;
BEGIN
  IF p_evento_id IS NULL THEN
    RETURN ARRAY[]::bigint[];
  END IF;
  WITH m AS (
    SELECT e.ev, min(e.ts) AS ts
      FROM (SELECT nullif(x ->> 'evento_id', '')::bigint AS ev,
                   coalesce(nullif(x ->> 'ts', '')::timestamptz, now()) AS ts
              FROM jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) x) e
     WHERE e.ev IS NOT NULL
     GROUP BY e.ev
  ), ord AS (
    SELECT ev, row_number() OVER (ORDER BY ts, ev) AS rn FROM m
  )
  SELECT array_agg(o.ev ORDER BY o.rn) INTO v_evs
    FROM ord o
   WHERE o.rn BETWEEN (SELECT rn FROM ord WHERE ev = p_evento_id) - 1
                  AND (SELECT rn FROM ord WHERE ev = p_evento_id) + 1;
  RETURN coalesce(v_evs, ARRAY[]::bigint[]);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_eventos_adyacentes(jsonb, bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_eventos_adyacentes(jsonb, bigint) TO service_role;

-- The OLDEST active recarga part still missing numbers (amount unknown -> one).
CREATE OR REPLACE FUNCTION public._cerebro_borrador_recarga_pendiente(p_borrador uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p.id
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active' AND p.servicio = 'recarga'
     AND (SELECT count(*) FROM public.cerebro_borrador_dato d
           WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
             AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
         < CASE WHEN p.monto_gyd IS NULL THEN 1
                ELSE greatest(1, coalesce(public.cerebro_recarga_unidades(p.monto_gyd), 1)) END
   ORDER BY p.posicion, p.creada_at, p.id
   LIMIT 1;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_recarga_pendiente(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_recarga_pendiente(uuid) TO service_role;

-- The OLDEST active saldo part still missing its number.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_saldo_pendiente(p_borrador uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p.id
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active' AND p.servicio = 'saldo'
     AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                      WHERE d.parte_id = p.id AND d.campo = 'numero_recarga'
                        AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
   ORDER BY p.posicion, p.creada_at, p.id
   LIMIT 1;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_saldo_pendiente(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_saldo_pendiente(uuid) TO service_role;

-- The OLDEST card part lacking a phone (card services only), not admin-locked.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_card_candidato(p_borrador uuid)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p.id
    FROM public.cerebro_borrador_parte p
    LEFT JOIN public.remittance_operations o ON o.id = p.operacion_id
   WHERE p.borrador_id = p_borrador AND p.estado = 'active'
     AND p.servicio IN ('cuban_card', 'clasica', 'tropical')
     AND NOT coalesce(o.admin_locked_fields ? 'beneficiaries', false)
     AND NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                      WHERE d.parte_id = p.id AND d.campo = 'celular'
                        AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful')
   ORDER BY p.posicion, p.creada_at, p.id
   LIMIT 1;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_card_candidato(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_card_candidato(uuid) TO service_role;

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
  IF cardinality(v_words) = 1 THEN
    v_roles := v_roles || v_words[1]::text;
  END IF;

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
