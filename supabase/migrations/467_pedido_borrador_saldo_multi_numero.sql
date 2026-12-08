-- 467 -- order draft: a saldo part may carry several Cuban mobiles
-- (owner decision 2026-12-04).
--
-- Owner rule 2026-12-04: "por que amarrarse a un numero si el cliente quiere
-- enviar mil recargas de mil a mil numeros, se debe poder". Real evidence:
-- production op d871481f (11-nov, saldo 3000) ended with THREE vigente phone
-- beneficiaries (51646546, 51646545, 59559528); production
-- cerebro_saldo_precio() = 1000, so 3000 = 3 packages. Staging saldo price is
-- also 1000, so the same arithmetic holds there.
--
-- Four behaviours:
--   1. cerebro_registrar_numero_saldo: no ya_tiene_numero refusal. A second and
--      later valid mobile is added to the same open saldo operation; each one
--      gets its own audit row. The open-operation lookup, the admin lock,
--      normalization, the ^[56][0-9]{7}$ validation, the existing-phone no-op
--      (added 0) and the position/block calculation are unchanged.
--   2. _cerebro_escribir_envio: the saldo branch loops over EVERY element of
--      numeros_recarga and calls cerebro_registrar_numero_saldo once per
--      number (was LIMIT 1). Validation needs at least one number and every
--      number must be a valid Cuban mobile. The rest of the branch is
--      unchanged.
--   3. _cerebro_borrador_parte_completa: a saldo part needs AT LEAST ONE
--      number (was exactly one). Recarga keeps cerebro_recarga_unidades, and
--      the doubtful blocking stays.
--   4. _cerebro_borrador_rol_numero: rule (a) for saldo no longer requires a
--      part "without its number"; a loose phone next to saldo signals attaches
--      to the OLDEST active saldo part, which now always accepts more numbers.
--      Recarga's units rule and the rest of the resolver are unchanged; a true
--      two-way conflict still asks.
--
-- Append-only slice; production untouched; retirement moves to 468+.
--
-- Rollback: ROLLBACK-467-pedido-borrador-saldo-multi-numero.sql


-- ── (467) Number registration: every valid mobile joins the saldo op ───

CREATE OR REPLACE FUNCTION public.cerebro_registrar_numero_saldo(p_conv uuid, p_numero text, p_actor text DEFAULT 'agent:registrar_envio'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op     record;
  v_num    text;
  v_source text;
  v_pos    int;
  v_block  int;
BEGIN
  SELECT o.id, o.account_id, o.admin_locked_fields INTO v_op
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.service_type = 'saldo'
     AND o.status NOT IN ('completed', 'cancelled')
   ORDER BY o.created_at DESC LIMIT 1
   FOR UPDATE;
  IF v_op.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_operacion_saldo');
  END IF;
  IF coalesce(v_op.admin_locked_fields, '{}'::jsonb) ? 'beneficiaries' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'beneficiarios_bloqueados');
  END IF;
  v_num := regexp_replace(coalesce(p_numero, ''), '\D', '', 'g');
  IF length(v_num) = 10 AND left(v_num, 2) = '53' THEN v_num := substr(v_num, 3); END IF;
  IF v_num !~ '^[56][0-9]{7}$' THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'numero_invalido');
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
              WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.phone = v_num) THEN
    RETURN jsonb_build_object('ok', true, 'added', 0, 'telefono', v_num);
  END IF;
  v_source := CASE WHEN coalesce(p_actor, '') LIKE 'automation:%' THEN 'reparto_auto' ELSE 'agente' END;
  SELECT coalesce(max(position), 0) + 1, coalesce(max(block_index), 0) + 1 INTO v_pos, v_block
    FROM remittance_beneficiaries WHERE operation_id = v_op.id;
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, phone, position, block_index, source, status)
  VALUES (v_op.id, 'recarga', v_num, v_pos, v_block, v_source, 'vigente');
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
  VALUES (v_op.account_id, 'remittance_operations', v_op.id, 'saldo_number',
          'automation_recharge_numbers_registered', coalesce(nullif(p_actor, ''), 'agent:registrar_envio'),
          NULL, jsonb_build_object('phone', v_num));
  RETURN jsonb_build_object('ok', true, 'added', 1, 'telefono', v_num);
END $function$;


REVOKE ALL ON FUNCTION public.cerebro_registrar_numero_saldo(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_registrar_numero_saldo(uuid, text, text) TO service_role;


-- ── (467) Writer: the saldo branch writes every number ─────────────

CREATE OR REPLACE FUNCTION public._cerebro_escribir_envio(p_conv uuid, p_partes jsonb, p_actor text DEFAULT 'agent:registrar_envio'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_partes   jsonb := coalesce(p_partes, '[]'::jsonb);
  v_total    numeric;   -- (441b) the plan's total is not part of the extracted writer
  v_actor    text := coalesce(nullif(btrim(p_actor), ''), 'agent:registrar_envio');
  v_p        jsonb;
  v_serv     text;
  v_monto    numeric;
  v_tarjeta  text;
  v_cel      text;
  v_nombre   text;
  v_zelle    text;
  v_clabe    text;
  v_banco    text;
  v_direccion text;
  v_tipo_mex text;
  v_nums     text[];
  v_cel_tarjetas text[] := ARRAY[]::text[];
  v_faltantes text[] := ARRAY[]::text[];
  v_suma     numeric := 0;
  v_primera  boolean := true;
  v_escrito  jsonb := '[]'::jsonb;
  v_plan     jsonb;
  v_aplicado boolean := false;
  v_servs    jsonb := '[]'::jsonb;   -- (423) one entry per service, amounts summed
  v_s        jsonb;
  v_i        int;
  v_idx      int;
  v_ord      bigint;                 -- (424) position of the part in the plan
  v_ops      numeric;                -- (426) agreed amount of the open operation
  v_nops     int;
  v_rep      int;
  v_res2     jsonb := '[]'::jsonb;   -- (426) parts after the partial-amount pass
  v_srv2     text;
  v_m2       numeric;
  v_parte    jsonb;                  -- (426) part under the partial-amount pass
  v_slot     int;                    -- (424) position of the part within its service
  c_servicios constant text[] := ARRAY['remesa','cuban_card','clasica','tropical','zelle',
                                       'efectivo_usd','recarga','saldo','combo','visa','mexico'];
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  -- (419) This call owns the split: the declaration path must not split on its own.
  PERFORM set_config('wacrm.registrar_envio', '1', true);

  -- (419) LAW: the amount of each part comes from the quote the bot already gave, never
  -- from the plan the model sends. Same evidence as _cerebro_sembrar_montos_cotizados:
  -- the tool_execution_log rows 231 leaves. Quotes before the last closed send do not count.
  DECLARE
    v_corte    timestamptz;
    v_q        numeric;
    v_parte    jsonb;
    v_res      jsonb := '[]'::jsonb;
    v_quotes   jsonb := '{}'::jsonb;   -- (425) last quote per service, in GYD
    v_nparts   int;
    v_sum_serv numeric;
    v_srv      text;
  BEGIN
    SELECT max(coalesce(o.completed_at, o.status_changed_at, o.updated_at)) INTO v_corte
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled');
    -- (425) the quote is the amount of the SERVICE, read once per service
    FOR v_srv IN SELECT DISTINCT lower(btrim(coalesce(e ->> 'servicio', '')))
                   FROM jsonb_array_elements(v_partes) e LOOP
      SELECT (l.arguments ->> 0)::numeric INTO v_q
        FROM tool_execution_log l
       WHERE l.conversation_id = p_conv
         AND l.outcome = v_srv
         AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio', 'calcular_inverso')
         AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
         AND (v_corte IS NULL OR l.created_at > v_corte)
       ORDER BY l.created_at DESC, l.id DESC LIMIT 1;
      IF coalesce(v_q, 0) > 0 THEN
        v_quotes := jsonb_set(v_quotes, ARRAY[v_srv], to_jsonb(v_q));
      END IF;
    END LOOP;
    -- A service quoted once with ONE part takes the quote. With SEVERAL parts the quote
    -- belongs to their sum: each part keeps the amount the customer agreed, or the plan
    -- is refused below. It never replaces one person's part with the whole.
    FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
      v_srv := lower(btrim(coalesce(v_parte ->> 'servicio', '')));
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      IF v_nparts = 1 THEN
        v_q := (v_quotes ->> v_srv)::numeric;
        IF coalesce(v_q, 0) > 0 THEN
          v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_q));
        END IF;
      END IF;
      v_res := v_res || v_parte;
    END LOOP;
    v_partes := v_res;
    -- Several parts of one service must add up to the quote of that service.
    FOR v_srv IN SELECT k FROM jsonb_object_keys(v_quotes) k LOOP
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      CONTINUE WHEN v_nparts < 2;
      -- (426) a slot without amount is completed later; the sum is only checked when
      -- every part of the service has one.
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv
         AND nullif(e ->> 'monto_gyd', '')::numeric IS NULL;
      CONTINUE WHEN v_nparts > 0;
      SELECT sum(nullif(e ->> 'monto_gyd', '')::numeric) INTO v_sum_serv
        FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      v_q := (v_quotes ->> v_srv)::numeric;
      IF abs(coalesce(v_sum_serv, 0) - v_q) > 0.01 THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
          'faltantes', jsonb_build_array(
            format('%s: las partes suman %s GYD y la cotizacion es %s GYD; reparte el monto cotizado entre las partes',
                   v_srv, trim_scale(coalesce(v_sum_serv, 0)), trim_scale(v_q))));
      END IF;
    END LOOP;
    v_total := NULL;   -- the plan's total is the sum of the resolved amounts
  END;

  -- (426) Partial data. A part may arrive without an amount when the money is already
  -- known (the open operation's agreed amount) or when it is one slot of a card reparto
  -- that the writer completes later. The quote law above still wins.
  FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_srv2 := lower(btrim(coalesce(v_parte ->> 'servicio', '')));
    v_m2 := nullif(v_parte ->> 'monto_gyd', '')::numeric;
    IF coalesce(v_m2, 0) <= 0 THEN
      SELECT count(*) INTO v_rep FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv2;
      SELECT sum(o.quoted_source_amount), count(*) INTO v_ops, v_nops
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv
         AND o.status NOT IN ('completed', 'cancelled')
         AND coalesce(o.quoted_source_amount, 0) > 0
         AND (public.cerebro_riel_op(o.id) = v_srv2
              OR (v_srv2 IN ('clasica', 'tropical', 'cuban_card')
                  AND public.cerebro_riel_op(o.id) = 'multiple_distribution'));
      IF v_rep = 1 AND coalesce(v_ops, 0) > 0 AND coalesce(v_nops, 0) = 1 THEN
        v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_ops));
      END IF;
    END IF;
    v_res2 := v_res2 || v_parte;
  END LOOP;
  v_partes := v_res2;

  IF jsonb_typeof(v_partes) IS DISTINCT FROM 'array' OR jsonb_array_length(v_partes) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', jsonb_build_array('el plan no tiene partes'));
  END IF;

  -- 1. validate every part per service
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    IF NOT (v_serv = ANY (c_servicios)) THEN
      v_faltantes := v_faltantes || ('servicio invalido: ' || coalesce(v_serv, '?'))::text;
      CONTINUE;
    END IF;
    -- (416) Services this function does not write yet are refused loudly instead of
    -- passing with ok=true and no recipient (production 2026-11-29).
    IF v_serv IN ('combo', 'visa') THEN
      v_faltantes := v_faltantes || (v_serv || ': registrar_envio todavia no lo escribe; lo registra una persona')::text;
      CONTINUE;
    END IF;
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    IF v_monto IS NULL OR v_monto <= 0 THEN
      -- (426) a card reparto slot may arrive without an amount: the writer keeps the slot
      -- and the answer says what is still missing. Any other part needs a monto.
      IF NOT (v_serv IN ('clasica', 'tropical', 'cuban_card')
              AND (SELECT count(*) FROM jsonb_array_elements(v_partes) e
                    WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_serv) >= 2) THEN
        v_faltantes := v_faltantes || (v_serv || ': falta el monto en GYD')::text;
      END IF;
    ELSE
      v_suma := v_suma + v_monto;
    END IF;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := nullif(btrim(coalesce(v_p ->> 'nombre', '')), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := nullif(btrim(coalesce(v_p ->> 'banco', '')), '');
    v_direccion := nullif(btrim(coalesce(v_p ->> 'direccion', '')), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));

    IF v_serv = 'recarga' THEN
      IF v_tarjeta IS NOT NULL THEN
        v_faltantes := v_faltantes || 'recarga: una recarga no lleva tarjeta'::text;
      END IF;
      IF jsonb_array_length(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) = 0 THEN
        v_faltantes := v_faltantes || 'recarga: falta el numero de Cuba'::text;
      END IF;
    ELSIF v_serv = 'saldo' THEN
      -- (435/467) SALDO MOVIL: one or more Cuban mobiles share the packages;
      -- no card; the amount is a whole number of packages (cerebro_saldo_precio).
      IF v_tarjeta IS NOT NULL THEN
        v_faltantes := v_faltantes || 'saldo: un saldo movil no lleva tarjeta'::text;
      END IF;
      -- (467) A saldo part may carry several mobiles: at least one number and
      -- every number must be a valid Cuban mobile. The writer writes them all.
      IF jsonb_array_length(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) = 0 THEN
        v_faltantes := v_faltantes || 'saldo: hace falta al menos un numero de Cuba'::text;
      ELSIF EXISTS (
        SELECT 1 FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x
         WHERE regexp_replace(x, '\D', '', 'g') !~ '^(53)?[56][0-9]{7}$') THEN
        v_faltantes := v_faltantes || 'saldo: algun numero no es un celular cubano valido'::text;
      END IF;
      IF v_monto IS NOT NULL AND v_monto > 0 AND public.cerebro_saldo_paquetes(v_monto) IS NULL THEN
        v_faltantes := v_faltantes || 'saldo: el monto debe ser un multiplo entero del precio del paquete (1000 GYD)'::text;
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF v_zelle IS NULL THEN
        v_faltantes := v_faltantes || 'zelle: falta el correo o la cuenta'::text;
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF coalesce(v_cel, '') = '' THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta el celular de quien recibe'::text;
      END IF;
      IF v_direccion IS NULL THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta la direccion en Cuba'::text;
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF v_tipo_mex NOT IN ('cuenta', 'retiro') THEN
        v_faltantes := v_faltantes || 'mexico: tipo debe ser cuenta o retiro'::text;
      END IF;
      IF v_tipo_mex = 'cuenta' AND v_clabe IS NULL THEN
        v_faltantes := v_faltantes || 'mexico: falta la CLABE'::text;
      END IF;
    ELSE
      IF v_tarjeta IS NOT NULL AND length(v_tarjeta) <> 16 THEN
        v_faltantes := v_faltantes || (v_serv || ': la tarjeta no tiene 16 digitos')::text;
      END IF;
      IF v_cel IS NOT NULL THEN
        v_cel_tarjetas := v_cel_tarjetas || v_cel;
      END IF;
    END IF;
  END LOOP;

  -- 2. a phone of a card recipient is never a recarga number
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    IF lower(btrim(coalesce(v_p ->> 'servicio', ''))) = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF v_nums && v_cel_tarjetas THEN
        v_faltantes := v_faltantes || 'la recarga trae un celular que es de una tarjeta'::text;
      END IF;
    END IF;
  END LOOP;

  IF v_total IS NOT NULL AND abs(v_suma - v_total) > 0.01 THEN
    v_faltantes := v_faltantes || format('las partes suman %s GYD y el total es %s GYD', v_suma, v_total)::text;
  END IF;

  IF cardinality(v_faltantes) > 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', to_jsonb(v_faltantes));
  END IF;

  -- (423) A service may appear in several parts (two Zelle recipients of ONE deposit).
  -- The split of the deposit is per service, so the parts are grouped by service: each
  -- service is declared once with the sum of its parts, and every part then writes its
  -- own recipient.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_idx := NULL;
    FOR v_i IN 0 .. jsonb_array_length(v_servs) - 1 LOOP
      IF v_servs -> v_i ->> 'servicio' = v_serv THEN v_idx := v_i; EXIT; END IF;
    END LOOP;
    IF v_idx IS NULL THEN
      v_servs := v_servs || jsonb_build_array(
        jsonb_build_object('servicio', v_serv, 'monto_gyd', coalesce(v_monto, 0)));
    ELSE
      v_servs := jsonb_set(v_servs, ARRAY[v_idx::text, 'monto_gyd'],
                           to_jsonb((v_servs -> v_idx ->> 'monto_gyd')::numeric + coalesce(v_monto, 0)));
    END IF;
  END LOOP;

  -- 3a. the service is declared once per distinct service, with the sum of its parts
  FOR v_s IN SELECT * FROM jsonb_array_elements(v_servs) LOOP
    DECLARE
      v_monto_serv numeric;
      v_sin int;
    BEGIN
      -- (426) the declared amount is the sum of the parts; when a slot has no amount
      -- yet, the open operation's agreed amount rules instead of a partial sum.
      SELECT sum(nullif(e ->> 'monto_gyd', '')::numeric),
             count(*) FILTER (WHERE nullif(e ->> 'monto_gyd', '') IS NULL)
        INTO v_monto_serv, v_sin
        FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio';
      IF coalesce(v_sin, 0) > 0 THEN
        SELECT sum(o.quoted_source_amount) INTO v_monto_serv
          FROM remittance_operations o
         WHERE o.conversation_id = p_conv
           AND o.status NOT IN ('completed', 'cancelled')
           AND coalesce(o.quoted_source_amount, 0) > 0
           AND (public.cerebro_riel_op(o.id) = v_s ->> 'servicio'
                OR (v_s ->> 'servicio' IN ('clasica', 'tropical', 'cuban_card')
                    AND public.cerebro_riel_op(o.id) = 'multiple_distribution'));
      END IF;
      v_monto_serv := coalesce(v_monto_serv, (v_s ->> 'monto_gyd')::numeric);
      IF v_primera THEN
        PERFORM public.cerebro_declarar_servicio(p_conv, v_s ->> 'servicio', v_actor, v_monto_serv);
        v_primera := false;
      ELSE
        PERFORM public.cerebro_aplicar_servicio(p_conv, v_s ->> 'servicio', 'agregar', v_actor, p_exec,
                                                v_monto_serv);
      END IF;
    END;
  END LOOP;

  -- 3b0. (424) A card service with two or more parts is a reparto: ONE call with
  -- every card and its own share, so each person gets a slot and an amount (the
  -- blocks retired with registrar_reparto_multiple cannot do it any more).
  -- (441b) On the draft path (parts carry parte_id) the N-ary writer supports any
  -- count and the draft is stamped later; the legacy 3-slot path is unchanged.
  DECLARE
    v_slots_t text[] := ARRAY[NULL, NULL, NULL];
    v_slots_c text[] := ARRAY[NULL, NULL, NULL];
    v_slots_m text[] := ARRAY[NULL, NULL, NULL];
    v_slot    int;
    v_cards   int;
    v_draft_path boolean;
    v_filas   jsonb;
    v_pos     int;
  BEGIN
    v_draft_path := EXISTS (SELECT 1 FROM jsonb_array_elements(v_partes) e WHERE e ? 'parte_id');
    FOR v_s IN SELECT * FROM jsonb_array_elements(v_servs) LOOP
      CONTINUE WHEN (v_s ->> 'servicio') NOT IN ('clasica', 'tropical', 'cuban_card');
      SELECT count(*) INTO v_cards FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio';
      CONTINUE WHEN v_cards < 2;
      IF v_draft_path THEN
        v_filas := '[]'::jsonb;
        v_pos := 0;
        FOR v_p IN SELECT e FROM jsonb_array_elements(v_partes) e
                    WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio' LOOP
          v_pos := v_pos + 1;
          v_filas := v_filas || jsonb_build_array(jsonb_build_object(
            'posicion', v_pos,
            'tipo', CASE WHEN (v_s ->> 'servicio') = 'cuban_card'
                         THEN 'multiple_distribution' ELSE (v_s ->> 'servicio') END,
            'nombre', nullif(btrim(coalesce(v_p ->> 'nombre', '')), ''),
            'tarjeta', nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), ''),
            'celular', nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), ''),
            'zelle_cuenta', NULL,
            'monto', CASE WHEN (v_s ->> 'servicio') = 'cuban_card'
                          THEN nullif(v_p ->> 'monto_gyd', '')::numeric
                          ELSE public._cerebro_usd_parte(v_s ->> 'servicio',
                                                         nullif(v_p ->> 'monto_gyd', '')::numeric) END,
            'moneda', CASE WHEN (v_s ->> 'servicio') = 'cuban_card' THEN 'CUP' ELSE 'USD' END));
        END LOOP;
        PERFORM public._cerebro_escribir_destinatarios(p_conv, NULL, v_filas, v_actor);
        CONTINUE;
      END IF;
      IF v_cards > 3 THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                                  'faltantes', jsonb_build_array(
                                    (v_s ->> 'servicio') || ': un envio admite hasta 3 tarjetas'));
      END IF;
      v_slot := 0;
      v_slots_t := ARRAY[NULL, NULL, NULL];
      v_slots_c := ARRAY[NULL, NULL, NULL];
      v_slots_m := ARRAY[NULL, NULL, NULL];
      FOR v_p IN SELECT e FROM jsonb_array_elements(v_partes) e
                  WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio' LOOP
        v_slot := v_slot + 1;
        v_slots_t[v_slot] := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
        v_slots_c[v_slot] := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
        v_slots_m[v_slot] := CASE WHEN (v_s ->> 'servicio') = 'cuban_card'
                                  THEN trim_scale(nullif(v_p ->> 'monto_gyd', '')::numeric)::text || ' CUP'
                                  ELSE trim_scale(public._cerebro_usd_parte(v_s ->> 'servicio',
                                                                            nullif(v_p ->> 'monto_gyd', '')::numeric))::text
                                       || ' USD ' || initcap(v_s ->> 'servicio') END;
      END LOOP;
      PERFORM public.cerebro_guardar_reparto(p_conv,
        v_slots_t[1], v_slots_c[1], v_slots_m[1],
        v_slots_t[2], v_slots_c[2], v_slots_m[2],
        v_slots_t[3], v_slots_c[3], v_slots_m[3], p_exec);
    END LOOP;
  END;

  -- 3b. every part writes its own recipient
  FOR v_p, v_ord IN SELECT e.value, e.ord
                       FROM jsonb_array_elements(v_partes) WITH ORDINALITY e(value, ord) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := coalesce(nullif(btrim(coalesce(v_p ->> 'nombre', '')), ''), '');
    v_zelle := coalesce(nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), ''), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := coalesce(nullif(btrim(coalesce(v_p ->> 'banco', '')), ''), '');
    v_direccion := coalesce(nullif(btrim(coalesce(v_p ->> 'direccion', '')), ''), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));
    -- (424) the slot this part occupies within its service: 1, 2, 3...
    SELECT count(*) INTO v_slot
      FROM jsonb_array_elements(v_partes) WITH ORDINALITY x(e, ord)
     WHERE x.ord <= v_ord
       AND lower(btrim(coalesce(x.e ->> 'servicio', ''))) = v_serv;

    -- (424) a card service with several parts is written above, all at once
    IF v_serv IN ('clasica', 'tropical', 'cuban_card') AND v_tarjeta IS NOT NULL
       AND (SELECT count(*) FROM jsonb_array_elements(v_partes) x
             WHERE lower(btrim(coalesce(x ->> 'servicio', ''))) = v_serv) >= 2 THEN
      v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
      CONTINUE;
    END IF;

    IF v_serv = 'recarga' THEN
      DECLARE
        v_nums_txt text;
      BEGIN
        SELECT coalesce(string_agg(x, ' '), '') INTO v_nums_txt
          FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
        PERFORM public.crm_registrar_numeros_recarga(p_conv, v_nums_txt, true, v_actor);
      END;
    ELSIF v_serv = 'saldo' THEN
      DECLARE
        v_num_saldo text;
      BEGIN
        -- (467) every number of the part is registered on the same operation.
        FOR v_num_saldo IN
          SELECT x
            FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x
        LOOP
          PERFORM public.cerebro_registrar_numero_saldo(p_conv, v_num_saldo, v_actor);
        END LOOP;
      END;
    ELSIF v_serv = 'zelle' THEN
      -- (423) agregar=true: a new account is a NEW recipient, never the 285 ambiguity
      -- refusal. p_monto is USD, so the part's GYD is converted by the service's rate.
      PERFORM public.cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec,
                                           NULL, 'registrar_beneficiario_zelle', NULL, true,
                                           public._cerebro_usd_parte('zelle', v_monto));
    ELSIF v_serv = 'efectivo_usd' THEN
      -- (424) one cash recipient per position, each with its own amount (342)
      PERFORM public.crm_registrar_datos_entrega_efectivo(p_conv, v_cel, v_direccion, NULL, v_nombre,
                                                          v_slot,
                                                          public._cerebro_usd_parte('efectivo_usd', v_monto));
    ELSIF v_serv = 'mexico' THEN
      -- (415) The part's amount is already on the operation (the apply above set it).
      -- Passing it again to the Mexico writer with p_agregar=false made it refuse and the
      -- recipient was never written (production 2026-11-29: registrar_envio_no_escribio).
      PERFORM public.cerebro_guardar_beneficiario_mexico(
        p_conv,
        CASE WHEN v_tipo_mex = 'retiro' THEN 'mexico_retiro' ELSE 'mexico_cuenta' END,
        CASE WHEN v_tipo_mex = 'retiro' THEN NULL ELSE v_clabe END,
        v_banco, v_nombre, v_cel, p_exec, NULL,
        -- (424) the second and later recipients of the plan are appended, each with its amount
        v_slot > 1,
        CASE WHEN v_slot > 1 THEN public._cerebro_usd_parte('mexico', v_monto) END);
    ELSIF v_tarjeta IS NOT NULL THEN
      -- (421) clasica / tropical take only the card and the phone: never a name.
      IF v_serv IN ('clasica', 'tropical') THEN v_nombre := ''; END IF;
      PERFORM public.cerebro_guardar_beneficiario(p_conv, v_nombre, v_tarjeta, coalesce(v_cel, ''), p_exec);
    END IF;

    v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
  END LOOP;

  -- (413) Every writer is checked: PERFORM discarded the answer and Mexico could fail
  -- silently while the tool said ok=true (production 2026-11-29). If a recipient the plan
  -- asked for is not there, the whole statement is rolled back and the tool reports it.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    IF v_serv = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'recarga' AND b.phone = ANY (v_nums)) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: recarga' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'saldo' THEN
      SELECT coalesce(array_agg(right(regexp_replace(x, '\D', '', 'g'), 8)), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'recarga' AND right(b.phone, 8) = ANY (v_nums)) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: saldo' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.zelle_account = v_zelle) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: zelle' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'efectivo_usd' AND b.phone = v_cel) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: efectivo_usd' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND o.service_type = 'mexico') THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: mexico' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_tarjeta IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.card_number = v_tarjeta) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: %', v_serv USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  -- (419) ONE writer: with two or more parts this call also leaves the planned split, so
  -- the deposit applies it by itself. If the deposit was already verified before the plan,
  -- it is applied here; the agent never calls repartir_envio.
  DECLARE
    v_servs_n     int;
    v_plan_partes jsonb := '[]'::jsonb;
    v_holder      uuid;
  BEGIN
    SELECT count(*) INTO v_servs_n FROM jsonb_array_elements(v_servs);
    IF v_servs_n >= 2 THEN
      v_plan_partes := v_servs;
      v_plan := _cerebro_reparto_planear(p_conv, v_plan_partes, true, v_actor);
      IF NOT coalesce((v_plan ->> 'ok')::boolean, false) THEN
        RAISE EXCEPTION 'registrar_envio_sin_plan: %', coalesce(v_plan ->> 'texto', v_plan ->> 'motivo') USING ERRCODE = 'P0001';
      END IF;
      SELECT o.id INTO v_holder
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
         AND o.mixed_group_id IS NULL
         AND (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
              OR EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = o.id))
       ORDER BY o.created_at DESC, o.id LIMIT 1;
      IF v_holder IS NOT NULL THEN
        v_aplicado := _cerebro_aplicar_plan_reparto(p_conv, v_holder);
      END IF;
    ELSE
      -- (436) another service (combo, visa...) may already be open with its own agreed
      -- amount; it joins the plan so the deposit splits.
      PERFORM public.cerebro_replanear_reparto(p_conv, v_actor);
    END IF;
  END;

  -- (420) The resolved state keeps each part's real amount (the operations are written now);
  -- the resolver's minimum is never stored as if it were the agreed amount.
  UPDATE cerebro_servicio_resuelto r
     SET partes = _cerebro_partes_con_monto_real(p_conv, r.partes),
         version = r.version + 1
   WHERE r.conversation_id = p_conv
     AND r.partes IS DISTINCT FROM _cerebro_partes_con_monto_real(p_conv, r.partes);

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb,
                            'plan', v_plan,
                            'plan_aplicado', v_aplicado);
END $function$;


REVOKE ALL ON FUNCTION public._cerebro_escribir_envio(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_escribir_envio(uuid, jsonb, text, text) TO service_role;


-- ── (467) Completeness: saldo needs at least one number ────────────

CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_completa(p_parte uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p public.cerebro_borrador_parte%ROWTYPE;
  v_borrador uuid; v_serv text; v_faltan text[] := ARRAY[]::text[];
  v_campo text; v_req text[]; v_n_num int; v_uni int; v_tipo text; v_dudo boolean;
  v_rec record;
BEGIN
  SELECT * INTO v_p FROM public.cerebro_borrador_parte WHERE id = p_parte;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('completa', false, 'faltan', jsonb_build_array('parte'));
  END IF;
  v_borrador := v_p.borrador_id;
  v_serv := v_p.servicio;
  IF v_serv IS NULL THEN v_faltan := v_faltan || 'servicio'::text; END IF;
  IF v_p.monto_gyd IS NULL OR v_p.monto_gyd <= 0 THEN v_faltan := v_faltan || 'monto'::text; END IF;

  IF v_serv IS NOT NULL THEN
    v_req := CASE v_serv
               WHEN 'cuban_card' THEN ARRAY['tarjeta','celular']
               WHEN 'clasica' THEN ARRAY['tarjeta','celular']
               WHEN 'tropical' THEN ARRAY['tarjeta','celular']
               WHEN 'zelle' THEN ARRAY['zelle_cuenta']
               WHEN 'efectivo_usd' THEN ARRAY['celular','direccion']
               WHEN 'mexico' THEN ARRAY['tipo_mexico']
               WHEN 'recarga' THEN ARRAY[]::text[]
               WHEN 'saldo' THEN ARRAY[]::text[]
               WHEN 'combo' THEN ARRAY[]::text[]
               WHEN 'visa' THEN ARRAY[]::text[]
               ELSE ARRAY[]::text[] END;
    FOREACH v_campo IN ARRAY v_req LOOP
      IF NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                      WHERE d.parte_id = p_parte AND d.campo = v_campo
                        AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_dudo := EXISTS (
          SELECT 1 FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_borrador AND d.campo = v_campo
             AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
             AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                          WHERE c ->> 'parte_id' = p_parte::text));
        v_faltan := v_faltan || (CASE WHEN v_dudo THEN v_campo || ' (en duda)' ELSE v_campo END)::text;
      END IF;
    END LOOP;

    -- mexico: a cuenta also needs its CLABE
    IF v_serv = 'mexico' THEN
      SELECT lower(btrim(d.valor)) INTO v_tipo
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'tipo_mexico'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       ORDER BY d.id DESC LIMIT 1;
      IF v_tipo = 'cuenta' AND NOT EXISTS (
            SELECT 1 FROM public.cerebro_borrador_dato d
             WHERE d.parte_id = p_parte AND d.campo = 'clabe'
               AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'clabe'::text;
      END IF;
    END IF;

    -- recarga / saldo: their numbers and no card
    IF v_serv IN ('recarga', 'saldo') THEN
      IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                  WHERE d.parte_id = p_parte AND d.campo = 'tarjeta'
                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'tarjeta (no aplica)'::text;
      END IF;
      SELECT count(*) INTO v_n_num FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'numero_recarga'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
      v_dudo := EXISTS (
        SELECT 1 FROM public.cerebro_borrador_dato d
         WHERE d.borrador_id = v_borrador AND d.campo = 'numero_recarga'
           AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
           AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                        WHERE c ->> 'parte_id' = p_parte::text));
      IF v_serv = 'saldo' THEN
        -- (467) a saldo part needs at least one mobile; it always accepts more.
        IF v_n_num < 1 THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      ELSE
        v_uni := greatest(1, coalesce(public.cerebro_recarga_unidades(v_p.monto_gyd), 1));
        IF v_n_num < v_uni THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      END IF;
    END IF;
  END IF;

  -- any current doubtful datum of the draft that names this part blocks it
  FOR v_rec IN
    SELECT DISTINCT d.campo
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = v_borrador AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                    WHERE c ->> 'parte_id' = p_parte::text)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM unnest(v_faltan) f WHERE f = v_rec.campo OR f LIKE v_rec.campo || ' %') THEN
      v_faltan := v_faltan || ('en duda: ' || v_rec.campo)::text;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('completa', cardinality(v_faltan) = 0, 'faltan', to_jsonb(v_faltan));
END $function$;


REVOKE ALL ON FUNCTION public._cerebro_borrador_parte_completa(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_parte_completa(uuid) TO service_role;


-- ── (467) Resolver: a saldo part always accepts another number ────────

CREATE OR REPLACE FUNCTION public._cerebro_borrador_rol_numero(p_borrador uuid, p_item jsonb, p_items jsonb)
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
  -- (467) A saldo part always accepts another mobile: the oldest active saldo
  -- part is a candidate even when it already carries numbers. Recarga keeps
  -- its units rule. Two real candidates still ask (true conflict).
  SELECT p.id INTO v_saldo
    FROM public.cerebro_borrador_parte p
   WHERE p.borrador_id = p_borrador AND p.estado = 'active' AND p.servicio = 'saldo'
   ORDER BY p.posicion, p.creada_at, p.id
   LIMIT 1;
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
    IF v_parte IS NULL THEN
      SELECT p.id INTO v_parte
        FROM public.cerebro_borrador_parte p
       WHERE p.borrador_id = p_borrador AND p.estado = 'active' AND p.servicio = 'saldo'
       ORDER BY p.posicion, p.creada_at, p.id
       LIMIT 1;
    END IF;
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
