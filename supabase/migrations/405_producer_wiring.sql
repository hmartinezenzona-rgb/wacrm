-- =====================================================================
-- 405 producer wiring: the declaration persists the resolved state
--
-- Until 404 the persisted state (cerebro_servicio_resuelto) had no producer
-- on the callers' path, so every gate was inert. This migration wires the
-- producer where the decision is made and keeps the vision branch alive when
-- a gate refuses a deposit.
--
--   cerebro_resolver_servicio_fijar
--                                  live body with a narrower doubt set: only
--                                  the motives that mean "cannot tell which
--                                  operation/service the money belongs to"
--                                  persist a blocking doubt (grupo_mixto,
--                                  depositos_separados, varias_operaciones).
--                                  A business state (below minimum, no promo,
--                                  a moving operation, a locked field) is
--                                  reported in the resolver answer and is
--                                  enforced by the writers that own it; it
--                                  must not freeze every writer, because a
--                                  partial deposit could then never be
--                                  completed.
--   cerebro_declarar_servicio
--                                  live body plus the producer call right
--                                  after the declaration is stored: the
--                                  declared service is the state the writers
--                                  consume, so a declared change reaches
--                                  _cambiar_servicio_core already agreeing
--                                  with the persisted state. A producer
--                                  failure never breaks the declaration.
--   cerebro_registrar_deposito_auto
--                                  new wrapper for the n8n vision branch:
--                                  maps servicio_gate:<motivo> to one refused
--                                  row (accion 'servicio_rechazado', NULL
--                                  deal_id, motivo) instead of aborting the
--                                  execution; every other error is re-raised.
--
-- Guarded by supabase/staging/assertions/producer-wiring.sql.
-- Rollback: ROLLBACK-405-producer-wiring.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public.cerebro_resolver_servicio_fijar(
  p_conv uuid,
  p_declarado text DEFAULT NULL,
  p_intencion text DEFAULT NULL,
  p_monto numeric DEFAULT NULL,
  p_exec text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_r        jsonb;
  v_latest   bigint;
  v_ver      bigint;
  v_servicio text;
  v_intencion text;
  v_partes   jsonb;
  v_duda     jsonb;
  v_origen   text;
  v_motivo   text;
  v_bloqueado boolean;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('version', 0, 'guardado', false, 'motivo', 'sin_conversacion');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  SELECT coalesce(max(r.version), 0) INTO v_latest
    FROM public.cerebro_servicio_resuelto r
   WHERE r.conversation_id = p_conv;

  v_r := public.cerebro_resolver_servicio(p_conv, p_declarado, p_intencion, p_monto, now());
  v_motivo := coalesce(v_r ->> 'motivo', '');

  IF v_motivo = 'error' THEN
    RETURN v_r || jsonb_build_object(
      'resolucion', v_r,
      'resolver_version', coalesce((v_r ->> 'version')::int, 2),
      'version', v_latest,
      'guardado', false);
  END IF;

  -- (405) In a mixed send the persisted `servicio` is the HOLDER's rail (en_curso),
  -- never the declared target: `partes` keeps only the additional services and
  -- the gate's expected set is the union of both. Persisting the target as the
  -- holder lost the anchor service and every real split was rejected.
  -- With no applicable action the resolver reports the CURRENT rail, but the
  -- state must hold what the customer declared: a declared recarga waiting for
  -- its money is still a recarga, and that is what the deposit converts into.
  v_servicio := CASE WHEN v_r ->> 'accion' IN ('mixto', 'aparte')
                     THEN coalesce(nullif(v_r ->> 'en_curso', ''), nullif(v_r ->> 'servicio', ''))
                     WHEN v_r ->> 'accion' = 'ninguna'
                     THEN coalesce(nullif(v_r #>> '{evidencia,declarado}', ''), nullif(v_r ->> 'servicio', ''))
                     ELSE nullif(v_r ->> 'servicio', '') END;
  v_intencion := CASE WHEN lower(coalesce(p_intencion, '')) = 'agregar'
                      THEN 'agregar' ELSE 'cambiar' END;

  v_partes := CASE
    WHEN v_r ->> 'accion' = 'mixto' THEN coalesce(v_r -> 'adicionales', '[]'::jsonb)
    WHEN v_r ->> 'accion' = 'aparte' THEN CASE
      WHEN jsonb_typeof(v_r -> 'adicionales') = 'array'
       AND jsonb_array_length(v_r -> 'adicionales') > 0 THEN v_r -> 'adicionales'
      ELSE jsonb_build_array(jsonb_build_object(
        'servicio', coalesce(nullif(v_r ->> 'convertir_a', ''), nullif(v_r ->> 'servicio', '')),
        'monto_gyd', v_r -> 'minimo_gyd',
        'aparte', true)) END
    ELSE '[]'::jsonb
  END;
  IF v_partes IS NULL OR jsonb_typeof(v_partes) <> 'array' THEN
    v_partes := '[]'::jsonb;
  END IF;
  -- (405) A declaration that cannot be applied yet does not erase the rest of the
  -- send: the other open operations stay writable, so they are kept as parts.
  IF v_r ->> 'accion' = 'ninguna' AND v_servicio IS NOT NULL THEN
    v_partes := coalesce((
      SELECT jsonb_agg(jsonb_build_object('servicio', e ->> 'servicio') ORDER BY e ->> 'servicio')
        FROM jsonb_array_elements(coalesce(v_r -> 'operaciones', '[]'::jsonb)) e
       WHERE nullif(btrim(e ->> 'servicio'), '') IS NOT NULL
         AND lower(btrim(e ->> 'servicio')) <> lower(v_servicio)
         AND coalesce(e ->> 'status', '') NOT IN ('completed', 'cancelled')), '[]'::jsonb);
  END IF;

  -- (405) A doubt is money ambiguity, never a business state and never "several
  -- empty operations": with no money there is nothing to misattribute, each
  -- service keeps its own operation, and freezing the conversation would stop
  -- a customer from building a three-service send before paying.
  v_bloqueado := NOT coalesce((v_r ->> 'permitido')::boolean, false)
    AND v_motivo IN ('grupo_mixto', 'depositos_separados');
  v_duda := CASE WHEN v_bloqueado THEN jsonb_build_object(
      'motivo', v_motivo,
      'mensaje', v_r ->> 'mensaje',
      'minimo_gyd', v_r -> 'minimo_gyd',
      'faltante_gyd', v_r -> 'faltante_gyd')
    ELSE NULL END;

  v_origen := coalesce(nullif(btrim(public.wacrm_current_actor()), ''),
                       'automation:resolver');

  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, ejecucion, version)
  VALUES (p_conv, v_servicio, v_intencion, v_partes, v_duda, v_origen, p_exec, 1)
  ON CONFLICT (conversation_id) DO UPDATE
    SET servicio     = EXCLUDED.servicio,
        intencion    = EXCLUDED.intencion,
        partes       = EXCLUDED.partes,
        duda         = EXCLUDED.duda,
        origen       = EXCLUDED.origen,
        ejecucion    = EXCLUDED.ejecucion,
        version      = public.cerebro_servicio_resuelto.version + 1,
        resuelto_at  = now(),
        consumido_en = NULL
  RETURNING version INTO v_ver;

  RETURN v_r || jsonb_build_object(
    'resolucion', v_r,
    'resolver_version', coalesce((v_r ->> 'version')::int, 2),
    'version', v_ver,
    'intencion', v_intencion,
    'partes', v_partes,
    'duda', v_duda,
    'origen', v_origen,
    'ejecucion', p_exec,
    'guardado', true);
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'version', coalesce(v_latest, 0),
    'guardado', false,
    'motivo', 'error',
    'sqlstate', SQLSTATE,
    'detalle', SQLERRM);
END
$function$;

-- ---------------------------------------------------------------------
-- cerebro_declarar_servicio: live body plus the producer call.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_declarar_servicio(p_conv uuid, p_servicio text, p_actor text DEFAULT NULL::text, p_monto_gyd numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_servicio text := _cerebro_servicio_clave(p_servicio);
  v_q        numeric;
  v_obj      numeric;
  v_op       uuid;
  v_m        jsonb;
BEGIN
  IF v_servicio NOT IN ('remesa', 'cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd', 'recarga', 'saldo', 'combo', 'visa', 'mexico') THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'servicio_invalido');
  END IF;
  INSERT INTO public.cerebro_servicio_declarado (conversation_id, servicio, declarado_at, actor)
  VALUES (p_conv, v_servicio, now(), p_actor)
  ON CONFLICT (conversation_id) DO UPDATE
    SET servicio = EXCLUDED.servicio, declarado_at = EXCLUDED.declarado_at, actor = EXCLUDED.actor;
  -- (405) The declaration is the intent the writers consume: persist the resolved state here, before
  -- anything gated by it runs (the amount block below opens the declared operation). A producer
  -- failure never breaks the declaration; it only leaves the previous state in place.
  BEGIN
    PERFORM public.cerebro_resolver_servicio_fijar(p_conv, v_servicio, NULL, p_monto_gyd, NULL);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING '[wacrm] cerebro_declarar_servicio could not persist the resolved state for %: %', p_conv, SQLERRM;
  END;
  -- (278) The agent usually quotes BEFORE it declares: declaring is the commitment, so the standing quote (this conversation, inside the
  -- quote window, newer than the last closed operation) becomes the send objective when there is none. Never breaks the declaration.
  BEGIN
    IF NOT EXISTS (SELECT 1 FROM cerebro_objetivo_envio o WHERE o.conversation_id = p_conv AND o.cerrado_en IS NULL) THEN
      SELECT q.origen_gyd INTO v_q
        FROM cerebro_ultima_cotizacion q
       WHERE q.conversation_id = p_conv
         AND q.cotizado_en > now() - make_interval(hours => COALESCE(NULLIF(cerebro_config_get('cotizacion_ventana_horas'), '')::int, 6))
         AND q.cotizado_en > COALESCE((SELECT max(COALESCE(o.completed_at, o.cancelled_at)) FROM remittance_operations o
                                        WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled')), '-infinity'::timestamptz)
       ORDER BY q.cotizado_en DESC LIMIT 1;
      IF v_q IS NOT NULL AND v_q > 0 THEN
        SELECT f.objetivo_gyd INTO v_obj FROM cerebro_fijar_objetivo(p_conv, v_q, 'GYD') f;
      END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING '[wacrm] cerebro_declarar_servicio could not promote the quote for %: %', p_conv, SQLERRM;
  END;
  -- (293) the amount the customer stated for this service is kept on its operation (opened here when there is none) while it holds no money
  IF p_monto_gyd IS NOT NULL AND p_monto_gyd > 0 THEN
    BEGIN
      v_op := _cerebro_operacion_declarada(p_conv, v_servicio, coalesce(nullif(btrim(p_actor), ''), 'agent:declarar_servicio'));
      v_m := _cerebro_fijar_monto_acordado(v_op, p_monto_gyd, coalesce(nullif(btrim(p_actor), ''), 'agent:declarar_servicio'));
    EXCEPTION WHEN OTHERS THEN
      v_m := jsonb_build_object('ok', false, 'motivo', 'error');
    END;
  END IF;
  RETURN jsonb_build_object('ok', true, 'servicio', v_servicio) || CASE WHEN v_m IS NOT NULL THEN jsonb_build_object('monto_acordado', v_m) ELSE '{}'::jsonb END || CASE WHEN v_obj IS NOT NULL THEN jsonb_build_object('objetivo_gyd', v_obj) ELSE '{}'::jsonb END;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_registrar_deposito_auto: the vision branch's deposit, gate-safe.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_registrar_deposito_auto(p_conv uuid, p_monto numeric, p_moneda text, p_stage uuid, p_nota text, p_comp_id text)
 RETURNS TABLE(deal_id uuid, accion text, es_revendedor boolean, sumado boolean, motivo text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  RETURN QUERY
    SELECT d.deal_id, d.accion, d.es_revendedor, d.sumado, NULL::text
      FROM public.cerebro_registrar_deposito_si_cliente(p_conv, p_monto, p_moneda, p_stage, p_nota, p_comp_id) d;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'servicio_gate:%' THEN
    RETURN QUERY SELECT NULL::uuid, 'servicio_rechazado'::text, false, false,
                        substr(SQLERRM, length('servicio_gate:') + 1);
    RETURN;
  END IF;
  RAISE;
END $function$;


-- ---------------------------------------------------------------------
-- _cerebro_servicio_verificar: live body (403) with the accepted set = holder
-- plus persisted parts for a single-service caller too.
-- ---------------------------------------------------------------------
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
BEGIN
  v_e := public.cerebro_servicio_estado(p_conv);
  v_v := coalesce((v_e ->> 'version')::bigint, 0);
  v_serv := nullif(v_e ->> 'servicio', '');
  v_duda := v_e -> 'duda';
  v_partes := coalesce(v_e -> 'partes', '[]'::jsonb);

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
         AND NOT (lower(btrim(p_servicio)) = ANY (v_esperados)) THEN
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
      (v_serv IS NOT NULL AND lower(btrim(p_servicio)) = lower(btrim(v_serv)))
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

-- ---------------------------------------------------------------------
-- _cerebro_aplicar_servicio_base: live body (402) plus the producer call
-- with the intent of this application.
-- ---------------------------------------------------------------------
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

REVOKE ALL ON FUNCTION public._cerebro_aplicar_servicio_base(uuid, text, text, text, text)
  FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  TO service_role;

REVOKE ALL ON FUNCTION public.cerebro_registrar_deposito_auto(uuid, numeric, text, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_registrar_deposito_auto(uuid, numeric, text, uuid, text, text)
  TO service_role;
