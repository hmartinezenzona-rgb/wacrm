-- 445a -- order-draft F3, part 1: mixed services as one send.
--
-- A draft may hold parts of different services. In F3 the single writer:
--   * materializes combo and visa parts (their recipients go through
--     crm_registrar_destinatario_combo / crm_abrir_visa);
--   * keeps a draft part's own (newer) amount over a stale quote, while the
--     legacy plan (off/sombra) keeps the 419 quote law untouched;
--   * accepts a draft part service in _cerebro_servicio_verificar even if the
--     resolver has not caught up (design open question 2);
--   * writes one mixed_group_id on every operation of a multi-service draft and
--     projects the draft services into cerebro_servicio_resuelto.partes.
--
-- Rebase 2026-12-04: this file was authored from the 437c/441b bodies, but
-- 467 (saldo multi-number) redefined _cerebro_borrador_parte_completa and
-- _cerebro_escribir_envio after it. The two bodies here are the live 467 ones
-- with this file's changes merged (three-way patch), so applying it never
-- regresses the saldo rules (467) or the data-before-deposit rule (473 keeps
-- its own helper). The other two functions are unchanged from the original.
--
-- Rollback: ROLLBACK-445a-pedido_borrador_mixto.sql restores the F1 bodies of
-- _cerebro_borrador_parte_completa (437c), _cerebro_borrador_partes_materializables
-- (441a), _cerebro_escribir_envio (441b) and _cerebro_servicio_verificar (405).

-- (445a) F3: combo requires the recipient name and phone, so an incomplete combo
-- never blocks a complete card/recarga part of the same draft (writer validation).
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
               WHEN 'combo' THEN ARRAY['nombre','celular']   -- (445a) a combo needs its recipient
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

-- (445a) F3: combo/visa are materializable, and the part carries its personas count.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_partes_materializables(p_conv uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_borrador uuid;
  v_out      jsonb := '[]'::jsonb;
  v_part     jsonb;
  v_p        record;
  v_comp     jsonb;
  v_min      numeric;
  v_locked   boolean;
  v_tarjeta  text; v_celular text; v_nombre text;
  v_zelle    text; v_zelle_nom text;
  v_clabe    text; v_banco text; v_direccion text; v_tipo text;
  v_nums     jsonb;
BEGIN
  SELECT id INTO v_borrador
    FROM public.cerebro_borrador
   WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC
   LIMIT 1;
  IF v_borrador IS NULL THEN
    RETURN v_out;
  END IF;

  FOR v_p IN
    SELECT * FROM public.cerebro_borrador_parte
     WHERE borrador_id = v_borrador AND estado = 'active'
     ORDER BY posicion
  LOOP
    CONTINUE WHEN v_p.servicio IS NULL;
    CONTINUE WHEN v_p.monto_gyd IS NULL OR v_p.monto_gyd <= 0;
    -- (445a) F3: combo and visa parts join the single writer (their recipients are
    -- written by crm_registrar_destinatario_combo / crm_abrir_visa); the completeness
    -- check above already required combo's name and phone.

    v_min := public._cerebro_minimo_servicio(v_p.servicio, v_p.personas);
    CONTINUE WHEN v_min IS NOT NULL AND v_p.monto_gyd < v_min;

    v_comp := public._cerebro_borrador_parte_completa(v_p.id);
    CONTINUE WHEN NOT coalesce((v_comp ->> 'completa')::boolean, false);

    IF v_p.operacion_id IS NOT NULL THEN
      SELECT coalesce(admin_locked_fields ? 'beneficiaries', false)
        INTO v_locked
        FROM public.remittance_operations
       WHERE id = v_p.operacion_id;
      CONTINUE WHEN coalesce(v_locked, false);
    END IF;

    -- current non-doubtful data of the part
    SELECT d.valor INTO v_tarjeta FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'tarjeta'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_celular FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'celular'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_nombre FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'nombre'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_zelle FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'zelle_cuenta'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_zelle_nom FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'zelle_nombre'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_clabe FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'clabe'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_banco FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'banco'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_direccion FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'direccion'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT d.valor INTO v_tipo FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'tipo_mexico'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    SELECT coalesce(jsonb_agg(d.valor ORDER BY d.id), '[]'::jsonb) INTO v_nums
      FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = v_p.id AND d.campo = 'numero_recarga'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';

    -- a card service is never materialized without its card datum
    CONTINUE WHEN v_p.servicio IN ('cuban_card', 'clasica', 'tropical')
                AND nullif(btrim(coalesce(v_tarjeta, '')), '') IS NULL;

    v_part := jsonb_build_object(
      'parte_id',       v_p.id,
      'servicio',       v_p.servicio,
      'monto_gyd',      v_p.monto_gyd,
      'tarjeta',        v_tarjeta,
      'celular',        v_celular,
      'nombre',         v_nombre,
      'zelle_cuenta',   v_zelle,
      'zelle_nombre',   v_zelle_nom,
      'clabe',          v_clabe,
      'banco',          v_banco,
      'direccion',      v_direccion,
      'tipo_mexico',    v_tipo,
      'personas',       v_p.personas,
      'numeros_recarga', v_nums
    );
    v_part := jsonb_set(v_part, '{huella}', to_jsonb(public._cerebro_borrador_huella(v_part)));
    v_out := v_out || jsonb_build_array(v_part);
  END LOOP;

  RETURN v_out;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_partes_materializables(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_partes_materializables(uuid) TO service_role;

-- (445a) F3: the accepted set also includes the open draft's active part services.
CREATE OR REPLACE FUNCTION public._cerebro_servicio_verificar(p_conv uuid, p_servicio text, p_partes text[] DEFAULT NULL::text[], p_version bigint DEFAULT NULL::bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_e         jsonb;
  v_v         bigint;
  v_serv      text;
  v_duda      jsonb;
  v_partes    jsonb;
  v_abiertas  int;
  v_esperados text[];
  v_draft_ok  boolean;   -- (445a) the open draft already carries the service
BEGIN
  v_e := public.cerebro_servicio_estado(p_conv);
  v_v := coalesce((v_e ->> 'version')::bigint, 0);
  v_serv := nullif(v_e ->> 'servicio', '');
  v_duda := v_e -> 'duda';
  v_partes := coalesce(v_e -> 'partes', '[]'::jsonb);
  -- (445a) F3: a part service the open draft already holds is accepted even if the
  -- resolver has not caught up with it yet (a mixed send never refused by the gate).
  IF p_servicio IS NOT NULL THEN
    SELECT EXISTS (
      SELECT 1 FROM public.cerebro_borrador b
        JOIN public.cerebro_borrador_parte bp ON bp.borrador_id = b.id
       WHERE b.conversation_id = p_conv AND b.estado = 'open' AND bp.estado = 'active'
         AND lower(btrim(bp.servicio)) = lower(btrim(p_servicio))) INTO v_draft_ok;
  ELSE
    v_draft_ok := false;
  END IF;

  SELECT count(*) INTO v_abiertas
    FROM public.remittance_operations o
   WHERE o.conversation_id = p_conv
     AND o.status NOT IN ('completed', 'cancelled');

  IF v_v = 0 AND v_abiertas = 0 THEN
    RETURN jsonb_build_object('ok', true, 'bootstrap', true, 'motivo', NULL, 'version', v_v);
  END IF;

  IF v_duda IS NOT NULL AND v_duda <> 'null'::jsonb THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'declaracion_pendiente', 'version', v_v);
  END IF;

  IF p_version IS NOT NULL AND p_version <> v_v THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'version_obsoleta', 'version', v_v);
  END IF;

  IF p_partes IS NOT NULL THEN
    SELECT coalesce(array_agg(DISTINCT s), ARRAY[]::text[]) INTO v_esperados
      FROM (
        SELECT lower(btrim(v_serv)) AS s WHERE v_serv IS NOT NULL
        UNION
        SELECT lower(btrim(e ->> 'servicio')) AS s
          FROM jsonb_array_elements(v_partes) e
         WHERE nullif(btrim(e ->> 'servicio'), '') IS NOT NULL
      ) q;
    IF cardinality(v_esperados) > 0 THEN
      IF p_servicio IS NOT NULL
         AND NOT (v_draft_ok OR lower(btrim(p_servicio)) = ANY (v_esperados)) THEN
        RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                                  'motivo', 'servicio_distinto', 'version', v_v);
      END IF;
      RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
    END IF;
  END IF;

  -- (405) The accepted set is always the holder plus the persisted parts: a
  -- service that was resolved as an added part is written by its own writer
  -- (a recarga opened by agregar_servicio, then its numbers), and that writer
  -- passes no list. Without this the added part could never be filled.
  IF p_servicio IS NOT NULL THEN
    IF v_serv IS NULL AND jsonb_array_length(v_partes) = 0 THEN
      RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
    END IF;
    IF NOT (
      v_draft_ok
      OR (v_serv IS NOT NULL AND lower(btrim(p_servicio)) = lower(btrim(v_serv)))
      OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_partes) e
                  WHERE lower(btrim(e ->> 'servicio')) = lower(btrim(p_servicio)))
    ) THEN
      RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                                'motivo', 'servicio_distinto', 'version', v_v);
    END IF;
  END IF;

  RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
END
$function$;


-- (445a) F3: the 441b writer plus combo/visa recipients, draft amount precedence,
-- draft-part service acceptance and the mixed_group_id for a multi-service draft.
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
  v_personas int;               -- (445a) combo/visa minimum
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
        -- (445a) F3 amount precedence: a draft part (carries parte_id) keeps the amount
        -- from its own, newer provenance; the quote only fills a gap. The legacy plan
        -- (off/sombra, no parte_id) keeps the 419 quote law byte-identical.
        IF coalesce(v_q, 0) > 0
           AND NOT (v_parte ? 'parte_id'
                    AND coalesce(nullif(v_parte ->> 'monto_gyd', '')::numeric, 0) > 0) THEN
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
    -- (445a) F3: combo and visa are written by the single writer; no refusal.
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
    ELSIF v_serv = 'combo' THEN
      -- (445a) a combo wants its recipient's name and phone (address optional).
      IF v_nombre IS NULL THEN
        v_faltantes := v_faltantes || 'combo: falta el nombre de quien recibe'::text;
      END IF;
      IF coalesce(v_cel, '') = '' THEN
        v_faltantes := v_faltantes || 'combo: falta el celular de quien recibe'::text;
      END IF;
    ELSIF v_serv = 'visa' THEN
      -- (445a) visa has no recipient data here: the extension opens by people count.
      NULL;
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
    v_personas := greatest(1, coalesce(nullif(v_p ->> 'personas', '')::int, 1));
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
    ELSIF v_serv = 'combo' THEN
      -- (445a) the combo recipient joins the single writer (reuses its open combo op).
      PERFORM public.crm_registrar_destinatario_combo(p_conv, v_nombre, v_cel, v_direccion,
                                                      NULL, NULL, v_monto, v_slot);
    ELSIF v_serv = 'visa' THEN
      -- (445a) the visa extension opens by people count.
      PERFORM public.crm_abrir_visa(p_conv, v_personas);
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
    ELSIF v_serv = 'combo' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'combo' AND b.phone = v_cel) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: combo' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'visa' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_operations o
                      WHERE o.conversation_id = p_conv AND o.service_type = 'visa'
                        AND o.status NOT IN ('completed', 'cancelled')) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: visa' USING ERRCODE = 'P0001';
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

  -- (445a) F3: a mixed draft send is ONE mixed send. The operations written above
  -- share a single mixed_group_id (the deposit holder, else the oldest open op), and the
  -- resolved state carries the draft's services. Single-service drafts are untouched.
  DECLARE
    v_anchor uuid;
  BEGIN
    IF jsonb_array_length(v_servs) >= 2
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_partes) e WHERE e ? 'parte_id') THEN
      SELECT o.id INTO v_anchor
        FROM public.remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
         AND o.mixed_group_id IS NULL
         AND (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id
                       AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
              OR EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = o.id))
       ORDER BY o.created_at DESC, o.id DESC LIMIT 1;
      IF v_anchor IS NULL THEN
        SELECT o.id INTO v_anchor
          FROM public.remittance_operations o
         WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
           AND o.mixed_group_id IS NULL
         ORDER BY o.created_at, o.id LIMIT 1;
      END IF;
      IF v_anchor IS NOT NULL THEN
        UPDATE public.remittance_operations
           SET mixed_group_id = v_anchor
         WHERE conversation_id = p_conv AND status NOT IN ('completed', 'cancelled')
           AND id <> v_anchor AND mixed_group_id IS NULL;
      END IF;
      UPDATE public.cerebro_servicio_resuelto r
         SET partes = (
               SELECT coalesce(jsonb_agg(DISTINCT jsonb_build_object(
                        'servicio', lower(btrim(e ->> 'servicio')),
                        'monto_gyd', (e ->> 'monto_gyd')::numeric)), '[]'::jsonb)
                 FROM jsonb_array_elements(v_servs) e
                WHERE lower(btrim(e ->> 'servicio')) <> lower(btrim(coalesce(r.servicio, '')))),
             version = r.version + 1
       WHERE r.conversation_id = p_conv
         AND r.partes IS DISTINCT FROM (
               SELECT coalesce(jsonb_agg(DISTINCT jsonb_build_object(
                        'servicio', lower(btrim(e ->> 'servicio')),
                        'monto_gyd', (e ->> 'monto_gyd')::numeric)), '[]'::jsonb)
                 FROM jsonb_array_elements(v_servs) e
                WHERE lower(btrim(e ->> 'servicio')) <> lower(btrim(coalesce(r.servicio, ''))));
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
