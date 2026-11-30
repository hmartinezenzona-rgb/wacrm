-- =====================================================================
-- 419 ONE writer: registrar_envio leaves the plan and owns the split
--
-- The owner's rule: the confirmed plan is written by ONE writer, and the
-- numbers never come from the model. Since 411 registrar_envio writes the
-- parts and recipients; the split plan was still written by a second tool
-- (repartir_envio) that the agent called with numbers it computed itself, and
-- the declaration path could split on its own with the resolver's minimums.
-- Production 2026-11-30: the agent sent "zelle 23400, clasica 5200" (the
-- clasica minimum) and the persisted state kept 5,200 while the operations
-- were corrected to 13,000/15,600.
--
--   cerebro_registrar_envio
--     * Each part's amount is replaced by the latest quote for its rail (the
--       tool_execution_log rows 231 leaves), so the plan the model sends can
--       carry any number and the quote wins. Quotes older than the last closed
--       send do not count. The incoming total is ignored: the total is the sum
--       of the resolved amounts.
--     * With two or more parts it calls _cerebro_reparto_planear, so the plan
--       is left by the same writer. If a deposit was already verified before
--       the plan, it applies it in the same transaction.
--     * It sets wacrm.registrar_envio=1 for its transaction.
--   _cerebro_aplicar_servicio_base
--     * In the mixto branch, when that flag is set, it records the part and
--       its state but does NOT split: the single writer owns the split.
--   The agent stops calling repartir_envio; that function stays for the panel
--   and for a person.
-- Guarded by supabase/staging/assertions/registrar-envio-unico.sql.
-- Rollback: ROLLBACK-419-registrar-envio-unico.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public.cerebro_registrar_envio(p_conv uuid, p_plan jsonb, p_actor text DEFAULT 'agent:registrar_envio'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_partes   jsonb := coalesce(p_plan -> 'partes', '[]'::jsonb);
  v_total    numeric := nullif(p_plan ->> 'total_gyd', '')::numeric;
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
  BEGIN
    SELECT max(coalesce(o.completed_at, o.status_changed_at, o.updated_at)) INTO v_corte
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled');
    FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
      SELECT (l.arguments ->> 0)::numeric INTO v_q
        FROM tool_execution_log l
       WHERE l.conversation_id = p_conv
         AND l.outcome = lower(btrim(coalesce(v_parte ->> 'servicio', '')))
         AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio', 'calcular_inverso')
         AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
         AND (v_corte IS NULL OR l.created_at > v_corte)
       ORDER BY l.created_at DESC, l.id DESC LIMIT 1;
      IF coalesce(v_q, 0) > 0 THEN
        v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_q));
      END IF;
      v_res := v_res || v_parte;
    END LOOP;
    v_partes := v_res;
    v_total := NULL;   -- the plan's total is the sum of the resolved amounts
  END;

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
    IF v_serv IN ('combo', 'visa', 'saldo') THEN
      v_faltantes := v_faltantes || (v_serv || ': registrar_envio todavia no lo escribe; lo registra una persona')::text;
      CONTINUE;
    END IF;
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    IF v_monto IS NULL OR v_monto <= 0 THEN
      v_faltantes := v_faltantes || (v_serv || ': falta el monto en GYD')::text;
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

  -- 3. write the whole plan, dispatching per service
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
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

    IF v_primera THEN
      PERFORM public.cerebro_declarar_servicio(p_conv, v_serv, v_actor, v_monto);
      v_primera := false;
    ELSE
      PERFORM public.cerebro_aplicar_servicio(p_conv, v_serv, 'agregar', v_actor, p_exec, v_monto);
    END IF;

    IF v_serv = 'recarga' THEN
      DECLARE
        v_nums_txt text;
      BEGIN
        SELECT coalesce(string_agg(x, ' '), '') INTO v_nums_txt
          FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
        PERFORM public.crm_registrar_numeros_recarga(p_conv, v_nums_txt, true, v_actor);
      END;
    ELSIF v_serv = 'zelle' THEN
      PERFORM public.cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec);
    ELSIF v_serv = 'efectivo_usd' THEN
      PERFORM public.crm_registrar_datos_entrega_efectivo(p_conv, v_cel, v_direccion, NULL, v_nombre);
    ELSIF v_serv = 'mexico' THEN
      -- (415) The part's amount is already on the operation (the apply above set it).
      -- Passing it again to the Mexico writer with p_agregar=false made it refuse and the
      -- recipient was never written (production 2026-11-29: registrar_envio_no_escribio).
      PERFORM public.cerebro_guardar_beneficiario_mexico(
        p_conv,
        CASE WHEN v_tipo_mex = 'retiro' THEN 'mexico_retiro' ELSE 'mexico_cuenta' END,
        CASE WHEN v_tipo_mex = 'retiro' THEN NULL ELSE v_clabe END,
        v_banco, v_nombre, v_cel, p_exec, NULL, false, NULL);
    ELSIF v_tarjeta IS NOT NULL THEN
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
    v_npartes     int;
    v_plan_partes jsonb := '[]'::jsonb;
    v_pp          jsonb;
    v_holder      uuid;
  BEGIN
    SELECT count(*) INTO v_npartes FROM jsonb_array_elements(v_partes);
    IF v_npartes >= 2 THEN
      FOR v_pp IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
        v_plan_partes := v_plan_partes || jsonb_build_object(
          'servicio', lower(btrim(coalesce(v_pp ->> 'servicio', ''))),
          'monto_gyd', (v_pp ->> 'monto_gyd')::numeric);
      END LOOP;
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
    END IF;
  END;

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb,
                            'plan', v_plan,
                            'plan_aplicado', v_aplicado);
END $function$;

CREATE OR REPLACE FUNCTION public._cerebro_aplicar_servicio_base(p_conv uuid, p_declarado text DEFAULT NULL::text, p_intencion text DEFAULT NULL::text, p_actor text DEFAULT 'automation:resolver'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_actor       text := coalesce(nullif(btrim(p_actor), ''), 'automation:resolver');
  v_action      text;
  v_lock_actor  text;
  v_prev_origin text := coalesce(current_setting('wacrm.origin', true), '');
  v_prev_actor  text := coalesce(current_setting('wacrm.actor', true), '');
  v_safe        jsonb := jsonb_build_object(
    'version', 2, 'servicio', NULL, 'en_curso', NULL, 'accion', 'ninguna', 'permitido', false, 'motivo', 'error',
    'mensaje', 'No se pudo comprobar el servicio en este momento: no se cambió nada.', 'minimo_gyd', NULL, 'faltante_gyd', NULL, 'destino_operacion', NULL, 'convertir_a', NULL,
    'cancelar', '[]'::jsonb, 'grupo_mixto', NULL, 'adicionales', '[]'::jsonb, 'operaciones', '[]'::jsonb,
    'evidencia', '{}'::jsonb, 'aplicado', false, 'cambios', '{}'::jsonb);
  v_r           jsonb;
  v_account     uuid;
  v_contact     uuid;
  v_accion      text;
  v_servicio    text;
  v_dest        uuid;
  v_to          text;
  v_reason      text;
  v_core        jsonb;
  v_fit         text[];
  v_cancel_ids  uuid[];
  v_cancelled   jsonb := '[]'::jsonb;
  v_moved       jsonb := '[]'::jsonb;
  v_dups        jsonb := '[]'::jsonb;
  v_skipped     jsonb := '[]'::jsonb;
  v_parcial     jsonb;
  v_holder_lock boolean;
  v_changed     boolean := false;
  v_skip        text;
  v_detalle     text;
  v_cambios     jsonb := '{}'::jsonb;
  v_nueva       uuid;
  v_vacia       uuid;
  v_deposito    numeric;
  v_monto       numeric;
  v_x_srv       text;
  v_lbl_x       text;
  v_lbl_y       text;
  v_partes      text;
  v_grupo       uuid;
  v_reparto     text;
  d_id          uuid;
  d_op          remittance_operations%ROWTYPE;
  d_moved       jsonb;
  d_dups        jsonb;
  b             remittance_beneficiaries%ROWTYPE;
  v_twin        uuid;
  v_block       integer;
  v_pos         integer;
BEGIN
  -- (283) the agent may pass the customer's words (cup, pesos, efectivo...): the database knows the keys.
  p_declarado := nullif(_cerebro_servicio_clave(p_declarado), '');
  IF p_conv IS NULL THEN
    RETURN v_safe || jsonb_build_object('motivo', 'sin_conversacion', 'mensaje', 'No hay una conversación a la que aplicar el cambio de servicio.');
  END IF;

  SELECT c.account_id, c.contact_id INTO v_account, v_contact FROM conversations c WHERE c.id = p_conv;
  IF auth.uid() IS NOT NULL AND (v_account IS NULL OR NOT is_account_member(v_account, 'agent'::account_role_enum)) THEN
    RETURN v_safe || jsonb_build_object('motivo', 'no_autorizado', 'mensaje', 'No tienes permiso para cambiar el servicio de esta conversación.');
  END IF;

  v_action := CASE WHEN v_actor LIKE 'agent:%' THEN 'agent_service_change'
                   WHEN v_actor LIKE 'automation:%' THEN 'automation_service_change'
                   ELSE 'human_correction' END;
  -- The lock the core leaves names this actor; only 'automation:%' locks are ignored as "not a human" by the resolver and the bot tools.
  v_lock_actor := CASE WHEN v_actor LIKE 'agent:%' THEN 'automation:agent_' || substr(v_actor, 7) ELSE v_actor END;

  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  -- The agent's declaration is stored first, so the resolver reads it (the latest declaration wins).
  -- 'remesa' is the default rail, never a target: it is not stored as an intent (the resolver refuses it, R0).
  IF v_actor LIKE 'agent:%' AND nullif(btrim(coalesce(p_declarado, '')), '') IS NOT NULL
     AND lower(btrim(p_declarado)) <> 'remesa' THEN
    PERFORM cerebro_declarar_servicio(p_conv, p_declarado, v_actor);
    -- (405) The declaration above is stored with no intent: persist the state again with the
    -- intent of THIS call, so a mixed send persists the holder and the added part (the
    -- declaration-only producer would have resolved it as a plain change).
    PERFORM public.cerebro_resolver_servicio_fijar(p_conv, p_declarado, p_intencion, NULL, p_exec);
  END IF;

  v_r := cerebro_resolver_servicio(p_conv, p_declarado, p_intencion);
  v_accion := v_r ->> 'accion';
  v_servicio := v_r ->> 'servicio';
  v_dest := nullif(v_r ->> 'destino_operacion', '')::uuid;
  v_to := nullif(v_r ->> 'convertir_a', '');

  IF v_accion NOT IN ('convertir', 'mixto', 'aparte')
     OR (v_accion <> 'aparte' AND v_dest IS NULL)
     OR (v_accion = 'convertir' AND v_to IS NULL) THEN
    RETURN v_r || jsonb_build_object('aplicado', false, 'cambios', '{}'::jsonb);
  END IF;

  v_reason := 'service resolver: ' || coalesce(v_r ->> 'motivo', '?')
              || CASE WHEN nullif(btrim(coalesce(p_exec, '')), '') IS NOT NULL THEN '; n8n execution ' || btrim(p_exec) ELSE '' END;

  -- One sub-transaction: a failure anywhere undoes the whole call (conversion, cancellations, moves, new operation, split).
  BEGIN
    PERFORM set_config('wacrm.origin', 'admin', true);
    PERFORM set_config('wacrm.actor', v_lock_actor, true);

    IF v_accion = 'convertir' THEN
      -- The holder changes service (Q1, Q7, Q8); the core keeps every phone-only recipient of a recarga / saldo.
      v_core := _cambiar_servicio_core(v_dest, v_to, v_action, v_actor, v_reason);
      v_changed := (v_core ->> 'changed')::boolean;
      -- (283) a split plan waiting for its deposit follows the converted operation's new service
      IF v_changed AND v_to IS DISTINCT FROM (v_r ->> 'en_curso') THEN
        UPDATE cerebro_reparto_planeado pl
           SET partes = (SELECT jsonb_agg(CASE WHEN e ->> 'servicio' = (v_r ->> 'en_curso') THEN jsonb_set(e, '{servicio}', to_jsonb(v_to)) ELSE e END ORDER BY ord)
                           FROM jsonb_array_elements(pl.partes) WITH ORDINALITY t(e, ord))
         WHERE pl.conversation_id = p_conv
           AND EXISTS (SELECT 1 FROM jsonb_array_elements(pl.partes) e WHERE e ->> 'servicio' = (v_r ->> 'en_curso'))
           AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(pl.partes) e WHERE e ->> 'servicio' = v_to);
      END IF;

      IF v_changed THEN
        v_fit := CASE WHEN v_to IN ('cuban_card', 'clasica', 'tropical') THEN ARRAY['cuban_card', 'clasica', 'tropical']
                      WHEN v_to = 'zelle' THEN ARRAY['zelle']
                      WHEN v_to = 'efectivo_usd' THEN ARRAY['efectivo_usd']
                      WHEN v_to = 'combo' THEN ARRAY['combo']
                      WHEN v_to = 'mexico' THEN ARRAY['mexico_cuenta', 'mexico_retiro']
                      WHEN v_to IN ('recarga', 'saldo') THEN ARRAY['recarga']
                      ELSE ARRAY[]::text[] END;
        SELECT coalesce(array_agg(x::uuid), ARRAY[]::uuid[]) INTO v_cancel_ids
          FROM jsonb_array_elements_text(coalesce(v_r -> 'cancelar', '[]'::jsonb)) AS x;

        -- Q3: the empty duplicates the resolver listed are cancelled after their numbers move to the holder (deduped).
        IF cardinality(v_cancel_ids) > 0 THEN
          SELECT to_jsonb(p) INTO v_parcial FROM cerebro_beneficiario_parcial p WHERE p.conversation_id = p_conv;
          SELECT EXISTS (SELECT 1 FROM remittance_operations h
                          WHERE h.id = v_dest AND coalesce(h.admin_locked_fields, '{}'::jsonb) ? 'beneficiaries'
                            AND coalesce(h.admin_locked_fields -> 'beneficiaries' ->> 'by', '') NOT LIKE 'automation:%')
            INTO v_holder_lock;

          FOREACH d_id IN ARRAY v_cancel_ids LOOP
            SELECT * INTO d_op FROM remittance_operations WHERE id = d_id AND conversation_id = p_conv FOR UPDATE;
            IF NOT FOUND OR d_op.id = v_dest THEN CONTINUE; END IF;
            IF d_op.status NOT IN ('collecting_information', 'awaiting_deposit') OR (coalesce(d_op.quoted_source_amount, 0) <> 0 AND NOT _cerebro_op_monto_acordado(d_id))
               OR d_op.mixed_group_id IS NOT NULL
               OR EXISTS (SELECT 1 FROM remittance_operation_receipts x WHERE x.operation_id = d_id)
               OR EXISTS (SELECT 1 FROM depositos_mmg x WHERE x.operation_id = d_id AND x.anulado_en IS NULL AND x.descartado_en IS NULL) THEN
              v_skipped := v_skipped || jsonb_build_object('id', d_id, 'motivo', 'ya_no_esta_vacia');
              CONTINUE;
            END IF;
            IF v_holder_lock AND EXISTS (SELECT 1 FROM remittance_beneficiaries x
                                          WHERE x.operation_id = d_id AND x.status = 'vigente' AND x.beneficiary_type = ANY (v_fit)) THEN
              v_skipped := v_skipped || jsonb_build_object('id', d_id, 'motivo', 'beneficiarios_bloqueados');
              CONTINUE;
            END IF;

            d_moved := '[]'::jsonb; d_dups := '[]'::jsonb;
            FOR b IN SELECT * FROM remittance_beneficiaries x
                      WHERE x.operation_id = d_id AND x.status = 'vigente' AND x.beneficiary_type = ANY (v_fit)
                      ORDER BY x.position, x.id LOOP
              SELECT t.id INTO v_twin FROM remittance_beneficiaries t
               WHERE t.operation_id = v_dest AND t.status = 'vigente' AND t.beneficiary_type = ANY (v_fit)
                 AND ((nullif(btrim(coalesce(b.phone, '')), '') IS NOT NULL AND t.phone = b.phone)
                   OR (nullif(btrim(coalesce(b.card_number, '')), '') IS NOT NULL AND t.card_number = b.card_number)
                   OR (nullif(btrim(coalesce(b.zelle_account, '')), '') IS NOT NULL AND t.zelle_account = b.zelle_account))
               LIMIT 1;
              IF v_twin IS NOT NULL THEN
                UPDATE remittance_beneficiaries SET status = 'reemplazado', replaced_at = now() WHERE id = b.id;
                INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
                VALUES (d_op.account_id, 'remittance_beneficiaries', b.id, 'status', v_action, v_actor, v_reason,
                        jsonb_build_object('status', 'vigente', 'operation_id', d_id),
                        jsonb_build_object('status', 'reemplazado', 'duplicate_of', v_twin, 'holder', v_dest));
                d_dups := d_dups || to_jsonb(b.id);
              ELSE
                SELECT coalesce(max(x.block_index), 0) + 1 INTO v_block FROM remittance_beneficiaries x WHERE x.operation_id = v_dest;
                SELECT coalesce(max(x.position), 0) + 1 INTO v_pos
                  FROM remittance_beneficiaries x WHERE x.operation_id = v_dest AND x.status = 'vigente';
                UPDATE remittance_beneficiaries SET operation_id = v_dest, block_index = v_block, position = v_pos WHERE id = b.id;
                INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
                VALUES (d_op.account_id, 'remittance_beneficiaries', b.id, 'operation_id', v_action, v_actor, v_reason,
                        jsonb_build_object('operation_id', d_id, 'block_index', b.block_index, 'position', b.position),
                        jsonb_build_object('operation_id', v_dest, 'block_index', v_block, 'position', v_pos));
                d_moved := d_moved || to_jsonb(b.id);
              END IF;
            END LOOP;

            UPDATE remittance_operations SET status = 'cancelled', cancelled_at = now() WHERE id = d_id;
            INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
            VALUES (d_op.account_id, 'remittance_operations', d_id, 'status', v_action, v_actor,
                    'empty duplicate of ' || v_dest || ' cancelled; ' || v_reason,
                    jsonb_build_object('status', d_op.status, 'service_type', d_op.service_type),
                    jsonb_build_object('status', 'cancelled', 'holder', v_dest, 'moved_recipients', d_moved, 'retired_duplicates', d_dups));
            v_cancelled := v_cancelled || to_jsonb(d_id);
            v_moved := v_moved || d_moved;
            v_dups := v_dups || d_dups;
          END LOOP;

          -- Closing an operation wipes the conversation's partial recipient (trg_reset_beneficiario_parcial_al_cerrar): the
          -- conversation is still going, put it back.
          IF v_parcial IS NOT NULL AND NOT EXISTS (SELECT 1 FROM cerebro_beneficiario_parcial p WHERE p.conversation_id = p_conv) THEN
            INSERT INTO cerebro_beneficiario_parcial SELECT * FROM jsonb_populate_record(NULL::cerebro_beneficiario_parcial, v_parcial);
          END IF;
        END IF;

        v_cambios := jsonb_build_object(
          'operacion', v_dest, 'servicio', v_to, 'accion_auditoria', v_action, 'actor', v_actor,
          'retirados', coalesce(v_core -> 'retired', '[]'::jsonb), 'reetiquetados', coalesce(v_core -> 'retyped', '[]'::jsonb),
          'canceladas', v_cancelled, 'numeros_movidos', v_moved, 'duplicados_retirados', v_dups, 'omitidas', v_skipped);
      END IF;

    ELSIF v_accion = 'aparte' THEN
      -- A second operation of the same service is never opened while an empty one is already waiting (Q3).
      SELECT o.id INTO v_vacia FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status IN ('collecting_information', 'awaiting_deposit')
         AND (coalesce(o.quoted_source_amount, 0) = 0 OR _cerebro_op_monto_acordado(o.id)) AND o.mixed_group_id IS NULL
         AND NOT EXISTS (SELECT 1 FROM remittance_operation_receipts x WHERE x.operation_id = o.id)
         AND NOT EXISTS (SELECT 1 FROM depositos_mmg x WHERE x.operation_id = o.id AND x.anulado_en IS NULL AND x.descartado_en IS NULL)
         AND (CASE WHEN o.service_type = 'remesa' THEN o.delivery_method ELSE o.service_type END) = v_servicio
       ORDER BY o.created_at, o.id LIMIT 1;

      IF v_vacia IS NOT NULL THEN
        v_skip := 'ya_existe_vacia';
        v_cambios := jsonb_build_object('operacion', v_vacia);
      ELSE
        -- The new operation copies the customer's deposit data from the newest open operation; it owns no money yet.
        INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                           deposit_method, source_country, source_currency, quoted_source_amount, destination_currency)
        SELECT v_account, p_conv, coalesce(h.contact_id, v_contact), 'collecting_information',
               CASE WHEN v_servicio IN ('recarga', 'combo', 'visa', 'saldo', 'mexico') THEN v_servicio ELSE 'remesa' END,
               CASE WHEN v_servicio IN ('recarga', 'combo', 'visa', 'saldo', 'mexico') THEN NULL ELSE v_servicio END,
               h.deposit_method, h.source_country, coalesce(h.source_currency, 'GYD'), 0,
               CASE WHEN v_servicio = 'mexico' THEN 'MXN' END
          FROM (SELECT x.* FROM remittance_operations x
                 WHERE x.conversation_id = p_conv AND x.status NOT IN ('completed', 'cancelled')
                 ORDER BY x.created_at DESC, x.id LIMIT 1) h
        RETURNING id INTO v_nueva;

        IF v_nueva IS NULL THEN
          v_skip := 'sin_operacion';
        ELSE
          INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
          VALUES (v_account, 'remittance_operations', v_nueva, 'service_type', v_action, v_actor, v_reason,
                  '{}'::jsonb, jsonb_build_object('service', v_servicio, 'status', 'collecting_information', 'quoted_source_amount', 0));
          v_changed := true;
          v_cambios := jsonb_build_object('operacion', v_nueva, 'servicio', v_servicio, 'accion_auditoria', v_action, 'actor', v_actor);
        END IF;
      END IF;

    ELSE
      -- (419) The single writer (registrar_envio) owns the split: this declaration path only
      -- records the part and its state; the plan is applied once by the writer.
      IF coalesce(current_setting('wacrm.registrar_envio', true), '') = '1' THEN
        v_changed := true;
        v_cambios := jsonb_build_object('operacion', v_dest, 'servicio', v_to, 'accion_auditoria', v_action,
                                        'actor', v_actor, 'omitidas', jsonb_build_array('reparto del escritor unico'));
      ELSE
      -- mixto: the deposit covers the holder's service and the new one. The 255 bot split does the work (not reimplemented here):
      -- the holder keeps deposit - minimum of the new service, the new service gets its minimum, one group.
      v_to := v_r -> 'adicionales' -> 0 ->> 'servicio';
      v_monto := (v_r -> 'adicionales' -> 0 ->> 'monto')::numeric;
      v_deposito := (v_r -> 'evidencia' ->> 'deposito')::numeric;
      v_x_srv := (SELECT e ->> 'servicio' FROM jsonb_array_elements(v_r -> 'operaciones') e WHERE e ->> 'id' = v_dest::text LIMIT 1);
      v_lbl_x := (SELECT t.l FROM (VALUES ('cuban_card', 'tarjeta cup'), ('clasica', 'clasica'), ('tropical', 'tropical'),
                                          ('zelle', 'zelle'), ('efectivo_usd', 'efectivo usd'), ('recarga', 'recarga'),
                                          ('saldo', 'saldo'), ('combo', 'combo'), ('visa', 'visa'), ('mexico', 'mexico')) AS t(k, l)
                   WHERE t.k = v_x_srv);
      v_lbl_y := (SELECT t.l FROM (VALUES ('cuban_card', 'tarjeta cup'), ('clasica', 'clasica'), ('tropical', 'tropical'),
                                          ('zelle', 'zelle'), ('efectivo_usd', 'efectivo usd'), ('recarga', 'recarga'),
                                          ('saldo', 'saldo'), ('combo', 'combo'), ('visa', 'visa'), ('mexico', 'mexico')) AS t(k, l)
                   WHERE t.k = v_to);

      IF v_lbl_x IS NULL OR v_lbl_y IS NULL OR v_deposito IS NULL OR v_deposito <= v_monto THEN
        v_skip := 'reparto_rechazado';
        v_detalle := 'no hay partes validas para repartir';
      ELSE
        v_partes := v_lbl_x || ' ' || (v_deposito - v_monto)::bigint || ', ' || v_lbl_y || ' ' || v_monto::bigint;
        v_reparto := cerebro_repartir_envio(p_conv, v_partes, p_exec);
        SELECT o.mixed_group_id INTO v_grupo FROM remittance_operations o WHERE o.id = v_dest;
        IF v_grupo IS NULL THEN
          -- The split refused (its own reply says why): nothing was written.
          v_skip := 'reparto_rechazado';
          v_detalle := v_reparto;
        ELSE
          v_changed := true;
          v_cambios := jsonb_build_object('operacion', v_dest, 'grupo', v_grupo, 'servicio', v_to, 'partes', v_partes,
                                          'reparto', v_reparto, 'accion_auditoria', 'automation_mixed_split',
                                          'actor', 'automation:cerebro_repartir_envio');
        END IF;
      END IF;
      END IF;   -- (419) flag del escritor unico
    END IF;

    PERFORM set_config('wacrm.origin', v_prev_origin, true);
    PERFORM set_config('wacrm.actor', v_prev_actor, true);
  EXCEPTION WHEN OTHERS THEN
    -- The sub-transaction (and its set_config calls) is already rolled back; fail open with the resolver's answer.
    -- (402) A gate rejection is a normal answer, not an internal error: expose its motivo for the caller to map.
    RETURN coalesce(v_r, v_safe) || jsonb_build_object('aplicado', false, 'cambios', '{}'::jsonb,
                                                       'sqlstate', SQLSTATE, 'detalle', left(SQLERRM, 200),
                                                       'mensaje', 'No se pudo aplicar el cambio de servicio por un error interno: no se cambió nada.')
           || CASE WHEN SQLERRM LIKE 'servicio_gate:%'
                   THEN jsonb_build_object(
                          'motivo', substr(SQLERRM, length('servicio_gate:') + 1),
                          'mensaje', CASE substr(SQLERRM, length('servicio_gate:') + 1)
                                       WHEN 'servicio_distinto' THEN 'No se cambió nada: el servicio pedido no coincide con el servicio ya resuelto de esta conversación.'
                                       WHEN 'declaracion_pendiente' THEN 'No se cambió nada: hay una duda del cliente pendiente de resolver.'
                                       WHEN 'version_obsoleta' THEN 'No se cambió nada: la información del servicio cambió mientras se aplicaba el cambio.'
                                       ELSE 'No se cambió nada: el cambio de servicio no coincide con el estado resuelto.'
                                     END)
                   ELSE '{}'::jsonb END;
  END;

  IF NOT v_changed THEN
    RETURN v_r || jsonb_build_object('aplicado', false, 'motivo', coalesce(v_skip, v_r ->> 'motivo'), 'cambios', v_cambios)
           || CASE WHEN v_detalle IS NOT NULL THEN jsonb_build_object('detalle', left(v_detalle, 200)) ELSE '{}'::jsonb END
           -- (279) what the skip means, in plain Spanish (the resolver's sentence described a change that did not happen)
           || CASE v_skip
                WHEN 'ya_existe_vacia' THEN jsonb_build_object('mensaje', 'Ya hay una operación vacía de ese servicio esperando su depósito: no se abre otra.')
                WHEN 'reparto_rechazado' THEN jsonb_build_object('mensaje', 'No se pudo repartir el depósito entre los dos servicios: ' || coalesce(left(v_detalle, 200), 'el reparto no es válido') || ' No se cambió nada.')
                WHEN 'sin_operacion' THEN jsonb_build_object('mensaje', 'No hay ninguna operación abierta de la que abrir la adicional: no se cambió nada.')
                ELSE '{}'::jsonb END;
  END IF;
  RETURN v_r || jsonb_build_object('aplicado', true, 'cambios', v_cambios)
         -- (286) to cash: say what the cash delivery still needs, from what is saved
         || CASE WHEN v_accion = 'convertir' AND v_to = 'efectivo_usd' AND v_dest IS NOT NULL THEN jsonb_build_object('mensaje',
              coalesce(v_r ->> 'mensaje', '') || (
                SELECT CASE WHEN cb.id IS NULL
                            THEN ' La tarjeta o cuenta guardada no sirve para efectivo y no tengo datos de quien recibe: falta el nombre, el celular y la dirección en Cuba.'
                            ELSE ' Ya tengo' || concat_ws(' y', CASE WHEN cb.name IS NOT NULL THEN ' el nombre ' || cb.name END,
                                                              CASE WHEN cb.phone IS NOT NULL THEN ' el celular ' || cb.phone END)
                                 || '; falta' || concat_ws(' y', CASE WHEN cb.phone IS NULL THEN ' el celular' END,
                                                               CASE WHEN nullif(btrim(coalesce(cb.address, '')), '') IS NULL THEN ' la dirección en Cuba' END) || '.' END
                  FROM (SELECT 1) one LEFT JOIN LATERAL (SELECT x.* FROM remittance_beneficiaries x
                         WHERE x.operation_id = v_dest AND x.status = 'vigente' AND x.beneficiary_type = 'efectivo_usd' ORDER BY x.position LIMIT 1) cb ON true)) ELSE '{}'::jsonb END;
EXCEPTION WHEN OTHERS THEN
  -- Never raise into the bot (the lock or the resolver call itself failed).
  RETURN coalesce(v_r, v_safe) || jsonb_build_object('aplicado', false, 'cambios', '{}'::jsonb,
                                                     'sqlstate', SQLSTATE, 'detalle', left(SQLERRM, 200),
                                                       'mensaje', 'No se pudo aplicar el cambio de servicio por un error interno: no se cambió nada.');
END $function$;
REVOKE ALL ON FUNCTION public.cerebro_registrar_envio(uuid, jsonb, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._cerebro_aplicar_servicio_base(uuid, text, text, text, text)
  FROM PUBLIC, anon, authenticated;
