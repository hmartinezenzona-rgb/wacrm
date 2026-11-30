-- =====================================================================
-- 418 LAW: the agreed amount of every part comes from the quote, in SQL
--
-- Production 2026-11-30 (conversation 1db1e725): the customer asked 50 USD by
-- Zelle + 60 USD by clasica. The bot quoted 13,000 and 15,600, registered both
-- recipients and called repartir_envio with "zelle 23400, clasica 5200" -- the
-- clasica minimum. The split was accepted and the clasica part kept 20 USD.
-- The amount of a part lived only in a sentence the model could ignore.
--
--   _cerebro_sembrar_montos_cotizados(conv)
--                                  Writes onto each open, money-less operation
--                                  of the current send the GYD amount of the
--                                  latest quote for its rail (the
--                                  tool_execution_log rows 231 leaves), with
--                                  _cerebro_fijar_monto_acordado (an agreed
--                                  amount, never money). Quotes older than the
--                                  last closed send do not count. Idempotent.
--   cerebro_repartir_envio         live body plus two rules: a part takes the
--                                  amount recorded on its operation (never the
--                                  caller's number); and, when no plan exists
--                                  and the caller gives the deposit holder MORE
--                                  than the remainder of the recorded parts,
--                                  the holder takes the remainder. An
--                                  under-assigned holder is left alone (a
--                                  deliberate partial split). This also covers
--                                  the split done from
--                                  _cerebro_aplicar_servicio_base, which calls
--                                  this function.
--   cerebro_registrar_deposito     live body plus the seeding before the
--                                  resolver, so a deposit-triggered split and
--                                  the plan application read the same amounts.
--   cerebro_verificar_coherencia_servicio
--                                  live body plus the seeding after the lock, so
--                                  the panel sees the amounts after every turn.
--
-- General by construction: any tool that opens an operation without an amount
-- (recipient writers, declarations, deposit) gets the quoted amount; no future
-- split can use a minimum where the conversation agreed a number.
-- Guarded by supabase/staging/assertions/montos-cotizados.sql.
-- Related assertion changed by design: partial-deposit-split case 4 (the cup
-- part's recorded 15,000 replaces the caller's 3,000, so the refusal is the
-- sum-over-deposit one). RED on the base, PASS with the migration.
-- Rollback: ROLLBACK-418-montos-cotizados.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public._cerebro_sembrar_montos_cotizados(p_conv uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- (418) LAW: every operation of the current send carries the amount the conversation
-- already agreed. This reads the quotes the bot itself gave (cerebro_registrar_via_cotizada
-- leaves one tool_execution_log row per quote with its via) and writes the GYD amount onto
-- the open, money-less operation of that rail, once. No model numbers and no sentence are
-- involved; the split and the panel read the operation. Quotes older than the last closed
-- send do not count.
DECLARE
  r        record;
  v_monto  numeric;
  v_corte  timestamptz;
  v_hecho  jsonb := '[]'::jsonb;
BEGIN
  IF p_conv IS NULL THEN RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion'); END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  SELECT max(coalesce(o.completed_at, o.status_changed_at, o.updated_at)) INTO v_corte
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled');
  FOR r IN
    SELECT o.id, cerebro_riel_op(o.id) AS riel
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status IN ('collecting_information', 'awaiting_deposit')
       AND o.mixed_group_id IS NULL
       AND coalesce(o.quoted_source_amount, 0) = 0
       AND NOT _cerebro_op_tiene_dinero(o.id)
  LOOP
    CONTINUE WHEN r.riel IS NULL OR r.riel NOT IN ('zelle', 'clasica', 'tropical', 'cuban_card', 'efectivo_usd', 'recarga', 'saldo', 'combo', 'visa', 'mexico');
    v_monto := NULL;
    SELECT (l.arguments ->> 0)::numeric INTO v_monto
      FROM tool_execution_log l
     WHERE l.conversation_id = p_conv
       AND l.outcome = r.riel
       AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio', 'calcular_inverso')
       AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
       AND (v_corte IS NULL OR l.created_at > v_corte)
     ORDER BY l.created_at DESC, l.id DESC LIMIT 1;
    IF coalesce(v_monto, 0) > 0 THEN
      PERFORM _cerebro_fijar_monto_acordado(r.id, v_monto, 'automation:via_cotizada', true);
      v_hecho := v_hecho || jsonb_build_object('operacion', r.id, 'riel', r.riel, 'monto_gyd', v_monto);
    END IF;
  END LOOP;
  RETURN jsonb_build_object('ok', true, 'sembrados', v_hecho);
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object('ok', false, 'motivo', SQLSTATE, 'detalle', left(SQLERRM, 200), 'sembrados', v_hecho);
END $function$;

CREATE OR REPLACE FUNCTION public.cerebro_repartir_envio(p_conv uuid, p_partes text, p_execution text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_actor       constant text := 'automation:cerebro_repartir_envio';
  v_parse       jsonb;
  v_op          uuid;
  v_res         jsonb;
  v_text        text;
  v_outcome     text;
  v_prev_origin text;
  v_prev_actor  text;
  v_p           jsonb;
  v_o           remittance_operations%ROWTYPE;
  v_lista       text[] := ARRAY[]::text[];
  v_dep         numeric;
  v_saldo       numeric;
  v_motivo      text;
  v_a           text;
  v_b           text;
  v_plan        jsonb;
  v_dverif      numeric;
  v_totop       numeric;
  v_sum         numeric;
  v_parcial     boolean := false;
  v_npartes     int;
  v_pl          cerebro_reparto_planeado%ROWTYPE;
  v_pend        jsonb := '[]'::jsonb;
  v_pend_txt    text;
  v_pend_tot    numeric := 0;
  v_e           jsonb;
  v_target      uuid;
  v_mv          jsonb;
  v_core_op     uuid;
  v_gasto       timestamptz;
BEGIN
  v_parse := _cerebro_partes_envio_parse(p_partes);

  -- (418) LAW: the distribution of a mixed send comes from the amounts the
  -- conversation already agreed, recorded on each operation, never from the
  -- numbers the caller sends. The quotes the bot gave seed those amounts.
  IF (v_parse ->> 'ok')::boolean THEN
    PERFORM _cerebro_sembrar_montos_cotizados(p_conv);
    SELECT jsonb_set(v_parse, '{partes}', coalesce(jsonb_agg(
             CASE WHEN x.monto IS NOT NULL THEN jsonb_set(t.e, '{monto_gyd}', to_jsonb(x.monto)) ELSE t.e END
             ORDER BY t.ord), '[]'::jsonb))
      INTO v_parse
      FROM jsonb_array_elements(v_parse -> 'partes') WITH ORDINALITY t(e, ord)
      LEFT JOIN LATERAL (
        SELECT o.quoted_source_amount AS monto
          FROM remittance_operations o
         WHERE o.conversation_id = p_conv
           AND o.status NOT IN ('completed', 'cancelled', 'transferring')
           AND o.mixed_group_id IS NULL
           AND cerebro_riel_op(o.id) = lower(btrim(t.e ->> 'servicio'))
           AND _cerebro_op_monto_acordado(o.id)
         ORDER BY o.created_at, o.id LIMIT 1
      ) x ON true;
  END IF;

  IF NOT (v_parse ->> 'ok')::boolean THEN
    v_outcome := 'no_entendido';
    v_text := CASE WHEN v_parse ->> 'segmento' = '' THEN 'No entendi el reparto: no vi ninguna parte.'
                   ELSE 'No entendi esta parte: "' || (v_parse ->> 'segmento') || '".' END
              || ' Indica cada parte con servicio y monto en GYD, por ejemplo: "clasica 18200, recarga 6200".';
  ELSE
    -- One splitter at a time per conversation.
    PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_repartir_envio:' || p_conv::text, 0));

    -- The operation holding the deposit: grouped first, then deposit/receipt holder, newest first; else the newest with an amount.
    SELECT o.id INTO v_op
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status NOT IN ('completed', 'cancelled')
       AND (o.mixed_group_id IS NOT NULL
            OR EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
            OR EXISTS (SELECT 1 FROM remittance_operation_receipts rr WHERE rr.operation_id = o.id)
            OR (coalesce(o.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(o.id)))
     ORDER BY -- (280) with a plan waiting, the operation whose amount is the plan's total holds the deposit being split
              coalesce((SELECT o.quoted_source_amount = pl.total_gyd FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = o.conversation_id), false) DESC,
              -- (280) a group already fully covered (a partial application) is not the holder of the next deposit
              (o.mixed_group_id IS NOT NULL
               AND coalesce((SELECT s.depositado > 0 AND s.saldo <= 0 FROM cerebro_saldo_operacion(o.id) s), false)) ASC,
              (o.mixed_group_id IS NOT NULL) DESC,
              (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
               OR EXISTS (SELECT 1 FROM remittance_operation_receipts rr WHERE rr.operation_id = o.id)) DESC,
              o.created_at DESC
     LIMIT 1;

    -- (367) The deposit of a send completed within the window was already applied to it: planning would open empty operations for money
    -- that is spent. Nothing is planned or opened; the case goes to a person and the bot is told not to say the deposit is missing.
    v_gasto := NULL;
    IF v_op IS NULL AND _cerebro_completada_reciente(p_conv) IS NOT NULL THEN
      SELECT sum((e ->> 'monto_gyd')::numeric) INTO v_sum FROM jsonb_array_elements(v_parse -> 'partes') e;
      SELECT x.fin INTO v_gasto
        FROM (SELECT coalesce(o.completed_at, o.status_changed_at, o.updated_at) AS fin,
                     (SELECT coalesce(sum(d.monto), 0) FROM depositos_mmg d
                       WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL AND d.moneda = 'GYD') AS usado
                FROM remittance_operations o
               WHERE o.conversation_id = p_conv AND o.status = 'completed'
                 AND coalesce(o.completed_at, o.status_changed_at, o.updated_at)
                     > now() - make_interval(hours => COALESCE(NULLIF(cerebro_config_get('envio_completado_ventana_horas'), '')::int, 6))) x
       WHERE x.usado > 0 AND x.usado >= coalesce(v_sum, 0)
       ORDER BY x.fin DESC LIMIT 1;
    END IF;

    IF v_gasto IS NOT NULL THEN
      PERFORM cerebro_registrar_derivacion(p_conv,
        'El deposito ya se aplico al envio completado a las ' || to_char(v_gasto AT TIME ZONE 'America/Guyana', 'HH24:MI')
          || '; el cliente pidio repartirlo otra vez (' || _cerebro_texto_partes(v_parse -> 'partes') || '). No se creo ninguna operacion.',
        'deposito_ya_aplicado', true);
      v_outcome := 'derivado';
      v_text := 'NO SE CREO NADA: el deposito de este cliente ya se aplico al envio que se completo a las '
                || to_char(v_gasto AT TIME ZONE 'America/Guyana', 'HH24:MI') || ' (hace '
                || greatest(0, round(extract(epoch FROM now() - v_gasto) / 3600)::int) || ' h). No se abrio ninguna operacion ni se guardo ningun reparto. '
                || 'No digas que falta el deposito ni que no aparece. Dile al cliente que un companero esta revisando su caso enseguida y no prometas ninguna entrega.';
    ELSIF v_op IS NULL THEN
      -- (277) No deposit yet: the split is PLANNED (parts persisted, one empty operation per part) and applied when a deposit of
      -- exactly the planned total arrives (cerebro_registrar_deposito).
      v_plan := _cerebro_reparto_planear(p_conv, v_parse -> 'partes', true, 'agent:repartir_envio');
      v_outcome := CASE WHEN (v_plan ->> 'ok')::boolean THEN 'planeado' ELSE 'rechazado' END;
      v_text := v_plan ->> 'texto';
    ELSE
      -- (280) Partial deposit: when the parts do not add up to the operation's total but fit inside the verified deposit, the bot is
      -- applying only what is covered now. The rest of the plan stays pending (own empty operation, own data) for the next deposit.
      SELECT s.depositado INTO v_dverif FROM cerebro_saldo_operacion(v_op) s;
      SELECT sum((e ->> 'monto_gyd')::numeric), count(*) INTO v_sum, v_npartes FROM jsonb_array_elements(v_parse -> 'partes') e;
      SELECT CASE WHEN o.mixed_group_id IS NOT NULL
                  THEN (SELECT sum(x.quoted_source_amount) FROM remittance_operations x WHERE x.mixed_group_id = o.mixed_group_id AND x.status <> 'cancelled')
                  ELSE o.quoted_source_amount END
        INTO v_totop FROM remittance_operations o WHERE o.id = v_op;
      -- (418) The holder's share is the remainder of the recorded parts, never the number
      -- the caller sent: total verified (or the holder's total) minus the other parts.
      DECLARE
        v_riel_holder text := cerebro_riel_op(v_op);
        v_otros       numeric;
        v_decl        numeric;
        v_total_split numeric := coalesce(nullif(v_dverif, 0), v_totop);
      BEGIN
        SELECT sum((e ->> 'monto_gyd')::numeric) INTO v_otros
          FROM jsonb_array_elements(v_parse -> 'partes') e
         WHERE lower(btrim(e ->> 'servicio')) <> coalesce(v_riel_holder, '');
        SELECT (e ->> 'monto_gyd')::numeric INTO v_decl
          FROM jsonb_array_elements(v_parse -> 'partes') e
         WHERE lower(btrim(e ->> 'servicio')) = coalesce(v_riel_holder, '') LIMIT 1;
        IF v_riel_holder IS NOT NULL AND coalesce(v_total_split, 0) > 0
           AND coalesce(v_otros, 0) > 0 AND v_total_split > v_otros
           AND coalesce(v_decl, 0) > v_total_split - v_otros
           AND NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = p_conv)
           AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_parse -> 'partes') e
                        WHERE lower(btrim(e ->> 'servicio')) = v_riel_holder) THEN
          SELECT jsonb_set(v_parse, '{partes}', jsonb_agg(
                   CASE WHEN lower(btrim(e ->> 'servicio')) = v_riel_holder
                        THEN jsonb_set(e, '{monto_gyd}', to_jsonb(v_total_split - v_otros))
                        ELSE e END))
            INTO v_parse
            FROM jsonb_array_elements(v_parse -> 'partes') e;
          SELECT sum((e ->> 'monto_gyd')::numeric), count(*) INTO v_sum, v_npartes
            FROM jsonb_array_elements(v_parse -> 'partes') e;
        END IF;
      END;
      v_parcial := coalesce(v_dverif, 0) > 0 AND (v_sum IS DISTINCT FROM v_totop OR v_npartes = 1) AND v_sum <= v_dverif;
      IF v_parcial AND v_npartes = 1 THEN
        -- a single part only makes sense when the plan still has other parts waiting
        SELECT * INTO v_pl FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
        IF NOT FOUND OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pl.partes) e
                                     WHERE e ->> 'servicio' <> (v_parse -> 'partes' -> 0 ->> 'servicio')) THEN
          v_parcial := false;
        END IF;
      END IF;

      -- (291) The holder of the deposit need not be one of the parts (the customer's parts name the services he wants; the operation the money
      -- landed on may be another one of the same conversation, e.g. a recarga the customer then drops). When the holder is not grouped and its
      -- service is not a part, the verified deposit moves WHOLE to the first part that has an open, ungrouped operation without money
      -- (cerebro_modificar_operacion 'mover_deposito' validates the move: locks left by a person, states, minimum of the target) and the holder
      -- keeps 0 (no money: the bot may cancel it). The move runs inside the block below: a refused split rolls it back.
      v_target := NULL;
      IF NOT EXISTS (SELECT 1 FROM remittance_operations h WHERE h.id = v_op AND h.mixed_group_id IS NOT NULL)
         AND NOT (coalesce(cerebro_riel_op(v_op), '') = ANY (ARRAY(SELECT lower(btrim(e ->> 'servicio')) FROM jsonb_array_elements(v_parse -> 'partes') e))) THEN
        SELECT o.id INTO v_target
          FROM jsonb_array_elements(v_parse -> 'partes') WITH ORDINALITY t(e, ord)
          JOIN remittance_operations o ON o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled', 'transferring')
                                      AND o.mixed_group_id IS NULL AND o.id <> v_op AND cerebro_riel_op(o.id) = lower(btrim(t.e ->> 'servicio'))
                                      AND NOT _cerebro_op_tiene_dinero(o.id)
         ORDER BY t.ord, o.created_at, o.id LIMIT 1;
      END IF;

      v_core_op := v_op;
      v_prev_origin := coalesce(current_setting('wacrm.origin', true), '');
      v_prev_actor  := coalesce(current_setting('wacrm.actor', true), '');
      BEGIN
        IF v_target IS NOT NULL THEN
          v_mv := cerebro_modificar_operacion(p_conv, v_op, 'mover_deposito', jsonb_build_object('a', v_target), 'agent:repartir_envio');
          IF coalesce((v_mv ->> 'ok')::boolean, false) THEN
            -- the holder keeps no money: its request amount goes with the money (293: it gets back the amount agreed for it, if any)
            PERFORM set_config('wacrm.origin', 'admin', true);
            PERFORM set_config('wacrm.actor', c_actor, true);
            UPDATE remittance_operations SET quoted_source_amount = coalesce(_cerebro_monto_acordado_previo(v_op), 0), updated_at = now() WHERE id = v_op AND NOT _cerebro_op_tiene_dinero(v_op);
            v_core_op := v_target;
          END IF;
        END IF;
        PERFORM set_config('wacrm.origin', 'admin', true);
        PERFORM set_config('wacrm.actor', c_actor, true);
        v_res := _repartir_envio_core(v_core_op, v_parse -> 'partes', 'automation_mixed_split', c_actor,
                                      'n8n execution ' || coalesce(nullif(btrim(p_execution), ''), 'unknown'), v_parcial);
        PERFORM set_config('wacrm.origin', v_prev_origin, true);
        PERFORM set_config('wacrm.actor', v_prev_actor, true);
      EXCEPTION
        WHEN SQLSTATE '22023' THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          v_outcome := 'rechazado';
          IF SQLERRM LIKE 'part % is below its minimum of %' THEN
            v_a := substring(SQLERRM from '^part ([a-z_]+) ');
            v_text := 'REPARTO NO APLICADO: la parte ' || CASE v_a WHEN 'cuban_card' THEN 'tarjeta CUP' WHEN 'efectivo_usd' THEN 'efectivo USD' ELSE v_a END
                      || ' (' || _cerebro_fmt_monto(substring(SQLERRM from '\(([0-9.]+)\)')::numeric) || ' GYD) esta por debajo de su minimo ('
                      || _cerebro_fmt_monto(substring(SQLERRM from 'minimum of ([0-9.]+)$')::numeric) || ' GYD). No se cambio nada. '
                      || 'Preguntale al cliente si sube esa parte o la deja fuera del reparto.';
          ELSIF SQLERRM LIKE 'the parts add up to % but the total to split is %' THEN
            v_a := substring(SQLERRM from 'add up to ([0-9.]+) but');
            v_b := substring(SQLERRM from 'total to split is ([0-9.]+)$');
            -- (277) Facts instead of a bare refusal: the plan is kept and the answer carries what the Decisor needs.
            -- (280) an existing plan is never overwritten by a refused attempt (the bot may have sent only some of its parts)
            IF NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado WHERE conversation_id = p_conv) THEN
              v_plan := _cerebro_reparto_planear(p_conv, v_parse -> 'partes', false, 'agent:repartir_envio');
            END IF;
            v_text := 'REPARTO NO APLICADO: las partes suman ' || _cerebro_fmt_monto(v_a::numeric) || ' GYD y el deposito a repartir es '
                      || _cerebro_fmt_monto(v_b::numeric) || ' GYD ('
                      || CASE WHEN v_a::numeric > v_b::numeric THEN 'faltan ' || _cerebro_fmt_monto(v_a::numeric - v_b::numeric) || ' GYD para cubrir las partes'
                              ELSE 'sobran ' || _cerebro_fmt_monto(v_b::numeric - v_a::numeric) || ' GYD del deposito' END
                      || '). Partes planeadas: ' || _cerebro_texto_partes(v_parse -> 'partes') || '. No se cambio nada. '
                      || 'Preguntale al cliente que parte cambia (o si deposita el resto) y vuelve a llamar con montos que sumen exactamente '
                      || _cerebro_fmt_monto(v_b::numeric) || ' GYD, o con solo las partes que el deposito verificado cubre (el resto queda pendiente). No prometas ninguna entrega hasta entonces.';
          ELSE
            v_motivo := CASE
              WHEN SQLERRM LIKE 'at least two parts%' THEN 'hacen falta al menos dos servicios'
              WHEN SQLERRM LIKE 'service % appears more than once' THEN 'hay un servicio repetido'
              WHEN SQLERRM LIKE 'the operation''s own service%' THEN 'el servicio de la operacion actual debe ser una de las partes'
              WHEN SQLERRM = 'operation is closed' THEN 'la operacion ya esta cerrada'
              WHEN SQLERRM LIKE 'there is no money to split%' THEN 'la operacion no tiene un monto registrado'
              WHEN SQLERRM LIKE 'group member % is completed%' THEN 'un servicio del grupo ya esta completado'
              ELSE 'el reparto no es valido' END;
            v_text := 'No se pudo repartir: ' || v_motivo || ' (detalle: ' || SQLERRM || '). No cambie nada.';
          END IF;
        WHEN SQLSTATE 'P0001' THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          IF SQLERRM LIKE 'servicio_gate:%' THEN
            v_outcome := 'rechazado';
            v_text := 'No se puede repartir: las partes no coinciden con el servicio resuelto.';
          ELSE
            RAISE;
          END IF;
        WHEN OTHERS THEN
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
          RAISE;
      END;

      IF v_res IS NOT NULL THEN
        v_outcome := CASE WHEN v_parcial THEN 'parcial' ELSE 'repartido' END;
        IF v_parcial THEN
          -- (280) The plan keeps only the parts not applied; their operations stay open (and keep their data).
          SELECT * INTO v_pl FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
          IF FOUND THEN
            SELECT coalesce(jsonb_agg(e ORDER BY ord), '[]'::jsonb), coalesce(sum((e ->> 'monto_gyd')::numeric), 0)
              INTO v_pend, v_pend_tot
              FROM jsonb_array_elements(v_pl.partes) WITH ORDINALITY t(e, ord)
             WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_parse -> 'partes') x WHERE x ->> 'servicio' = e ->> 'servicio');
            IF jsonb_array_length(v_pend) = 0 THEN
              DELETE FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
            ELSE
              UPDATE cerebro_reparto_planeado SET partes = v_pend, total_gyd = v_pend_tot, creado_at = now() WHERE conversation_id = p_conv;
              FOR v_e IN SELECT e FROM jsonb_array_elements(v_pend) e LOOP
                PERFORM _cerebro_op_parte(p_conv, v_e ->> 'servicio', 'agent:repartir_envio', 'pending part after partial deposit');
              END LOOP;
              v_pend_txt := _cerebro_texto_partes(v_pend);
            END IF;
          END IF;
        ELSE
          DELETE FROM cerebro_reparto_planeado WHERE conversation_id = p_conv;
        END IF;
        FOR v_p IN SELECT * FROM jsonb_array_elements(v_res -> 'partes') LOOP
          SELECT * INTO v_o FROM remittance_operations WHERE id = (v_p ->> 'operation_id')::uuid;
          v_lista := v_lista || (
            CASE v_p ->> 'servicio' WHEN 'cuban_card' THEN 'tarjeta CUP' WHEN 'efectivo_usd' THEN 'efectivo USD' ELSE v_p ->> 'servicio' END
            || ' ' || _cerebro_fmt_monto((v_p ->> 'monto_gyd')::numeric) || ' GYD'
            || CASE WHEN v_o.quoted_destination_amount IS NOT NULL AND v_o.destination_currency IS NOT NULL
                    THEN ' (' || trim_scale(v_o.quoted_destination_amount)::text || ' ' || v_o.destination_currency || ')' ELSE '' END);
        END LOOP;
        v_dep   := (v_res ->> 'depositado')::numeric;
        v_saldo := (v_res ->> 'saldo')::numeric;
        IF v_parcial THEN
          v_text := 'Reparto parcial hecho: ' || array_to_string(v_lista, ', ') || '. Deposito verificado ' || _cerebro_fmt_monto(v_dep)
            || ' GYD; asignado ' || _cerebro_fmt_monto((v_res ->> 'asignado')::numeric) || ' GYD'
            || CASE WHEN (v_res ->> 'sobrante')::numeric > 0
                    THEN ' (sobran ' || _cerebro_fmt_monto((v_res ->> 'sobrante')::numeric) || ' GYD del deposito sin asignar)' ELSE '' END
            || '. ' || CASE WHEN v_pend_txt IS NOT NULL
                            THEN 'Pendiente, con su operacion y sus datos esperando deposito: ' || v_pend_txt || ' (total ' || _cerebro_fmt_monto(v_pend_tot) || ' GYD). '
                                 || 'Cuando el cliente deposite se unira a su operacion.'
                            ELSE 'No quedan partes pendientes.' END;
        ELSE
        v_text := 'Reparto hecho: ' || array_to_string(v_lista, ', ') || '. ' ||
          CASE
            WHEN v_dep > 0 AND v_saldo = 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, todo listo para transferir.'
            WHEN v_dep > 0 AND v_saldo > 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, faltan ' ||
                                                _cerebro_fmt_monto(v_saldo) || ' GYD por depositar para completar.'
            WHEN v_dep > 0 THEN 'Deposito ' || _cerebro_fmt_monto(v_dep) || ' GYD verificado, sobran ' ||
                                _cerebro_fmt_monto(-v_saldo) || ' GYD frente al reparto; un operador debe revisarlo.'
            ELSE 'Todavia no hay deposito verificado: queda pendiente el comprobante de ' || _cerebro_fmt_monto(v_dep + v_saldo) || ' GYD.'
          END;
        END IF;
      END IF;
    END IF;
  END IF;

  INSERT INTO tool_execution_log (idempotency_key, tool_name, execution_id, conversation_id, operation_id, arguments, outcome)
  VALUES (coalesce(nullif(btrim(p_execution), ''), gen_random_uuid()::text) || ':repartir_envio:' || md5(coalesce(p_partes, '')),
          'repartir_envio', p_execution, p_conv, v_op, jsonb_build_array(to_jsonb(p_partes)), v_outcome)
  ON CONFLICT (idempotency_key) DO NOTHING;

  RETURN v_text;
END $function$;

CREATE OR REPLACE FUNCTION public.cerebro_registrar_deposito(p_conv uuid, p_monto numeric, p_moneda text, p_stage uuid, p_nota text, p_comp_id text)
 RETURNS TABLE(deal_id uuid, accion text, es_revendedor boolean, sumado boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
#variable_conflict use_column
DECLARE
  v_rev     boolean;
  v_recarga boolean := false;
  v_combo   boolean := false;
  v_visa    boolean := false;
  v_mexico  boolean := false;
  v_open_m  boolean := false;
  v_open_r  boolean := false;
  v_open_c  boolean := false;
  v_open_v  boolean := false;
  v_ya      uuid;
  v_ex      uuid;
  v_suma    uuid;
  v_id      uuid;
  v_phone   text;
  v_ref     text;
  v_nota    text;
  v_motivo  text;
  v_contact uuid;
  v_total   numeric;
  v_ventana integer := COALESCE(NULLIF(cerebro_config_get('completar_ventana_horas'), '')::int, 6);
  v_min_cup numeric := COALESCE(NULLIF(cerebro_config_get('minimo_gyd_cup'), '')::numeric, 5000);
  v_res     jsonb;
  v_dest    uuid;
  v_accion  text;
  v_anchor  uuid;
BEGIN
  -- (267) One writer at a time per conversation: the same lock cerebro_aplicar_servicio (266) takes (re-entrant).
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  -- (418) The quotes seed the agreed amount of every part before the deposit decides or splits.
  PERFORM _cerebro_sembrar_montos_cotizados(p_conv);
  v_rev := cerebro_es_revendedor(p_conv);
  -- (202, 209, 213, 267) Which kind of operation this deposit belongs to (at most one flag is true; none = a remesa).
  -- (267) The service comes from facts, never from the customer's words: cerebro_resolver_servicio (265) gives the service
  -- of the operation this deposit joins or creates (the open operation that holds the money, else the declared intent,
  -- else Q1, else remesa). A reseller's deposit is always a remesa. A resolver error keeps the remesa fallback.
  IF NOT v_rev THEN
    v_res    := cerebro_resolver_servicio(p_conv, NULL::text, NULL::text, p_monto);
    v_dest   := nullif(v_res ->> 'destino_operacion', '')::uuid;
    v_accion := v_res ->> 'accion';
    IF COALESCE(v_res ->> 'motivo', '') = 'error' THEN
      NULL;  -- fail open: remesa, all three flags stay false
    ELSIF v_res ->> 'servicio' IS NOT NULL THEN
      v_recarga := (v_res ->> 'servicio') = 'recarga';
      v_combo   := (v_res ->> 'servicio') = 'combo';
      v_visa    := (v_res ->> 'servicio') = 'visa';
      v_mexico  := (v_res ->> 'servicio') = 'mexico';
    ELSE
      -- No service decided (several open operations and no deposit): the open operation keeps winning, in the live order
      -- recarga > combo > visa. No words are read; with nothing open the deposit is a remesa.
      v_open_r := EXISTS (SELECT 1 FROM remittance_operations o WHERE o.conversation_id = p_conv
                            AND o.service_type = 'recarga' AND o.status NOT IN ('completed', 'cancelled'));
      v_open_c := EXISTS (SELECT 1 FROM remittance_operations o WHERE o.conversation_id = p_conv
                            AND o.service_type = 'combo' AND o.status NOT IN ('completed', 'cancelled'));
      v_open_v := EXISTS (SELECT 1 FROM remittance_operations o WHERE o.conversation_id = p_conv
                            AND o.service_type = 'visa' AND o.status NOT IN ('completed', 'cancelled'));
      v_open_m := EXISTS (SELECT 1 FROM remittance_operations o WHERE o.conversation_id = p_conv
                            AND o.service_type = 'mexico' AND o.status NOT IN ('completed', 'cancelled'));
      v_recarga := v_open_r;
      v_combo   := v_open_c AND NOT v_open_r;
      v_visa    := v_open_v AND NOT v_open_r AND NOT v_open_c;
      v_mexico  := v_open_m AND NOT v_open_r AND NOT v_open_c AND NOT v_open_v;
    END IF;
  END IF;

  -- (291) Several open operations of the same send, created before any money (and no split plan waiting): the deposit belongs to the send's
  -- ANCHOR, which never depends on the latest implicit declaration. An implicit declaration (actor implicit:%, or the one the recarga numbers leave)
  -- never decides which operation holds money. Order: the operation of the service the bot declared deliberately (declarar_servicio, cambiar_servicio...);
  -- else the oldest open operation the deposit reaches the minimum of; else the oldest open operation. The rest of this function is unchanged:
  -- the anchor is only put first among the operations the movido branch may take.
  IF NOT v_rev
     AND NOT EXISTS (SELECT 1 FROM cerebro_reparto_planeado pl WHERE pl.conversation_id = p_conv)
     AND (SELECT count(*) FROM remittance_operations o WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')) >= 2
     AND NOT EXISTS (SELECT 1 FROM remittance_operations o
                      WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
                        AND (o.mixed_group_id IS NOT NULL OR o.status IN ('transferring', 'incident', 'ready_to_transfer', 'deposit_verification')
                             OR _cerebro_op_tiene_dinero(o.id) OR (coalesce(o.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(o.id))
                             OR coalesce(o.admin_locked_fields, '{}'::jsonb) ? 'quoted_source_amount')) THEN
    SELECT x.id INTO v_anchor
      FROM remittance_operations x
     WHERE x.conversation_id = p_conv AND x.status NOT IN ('completed', 'cancelled')
     ORDER BY (cerebro_riel_op(x.id) = (SELECT d.servicio FROM cerebro_servicio_declarado d
                                         WHERE d.conversation_id = p_conv AND coalesce(d.actor, '') NOT LIKE 'implicit:%'
                                           AND coalesce(d.actor, '') NOT LIKE '%registrar_numeros_recarga%')) DESC NULLS LAST,
              (coalesce(cerebro_minimo_gyd(x.id), 0) <= p_monto) DESC,
              x.created_at, x.id
     LIMIT 1;
  END IF;

  v_nota := COALESCE(p_nota,'');
  IF NULLIF(p_comp_id,'') IS NOT NULL AND v_nota NOT LIKE '%'||p_comp_id||'%' THEN
    v_nota := v_nota || chr(10) || p_comp_id;
  END IF;

  IF NOT cerebro_transid_plausible(NULLIF(substring(v_nota from 'Ref: ([0-9]+)'), '')) THEN
    p_stage := 'da7b3e24-9222-4150-8be8-d7f7378e16aa'::uuid;
    v_motivo := 'REFERENCIA IMPOSIBLE: ese numero no puede ser un TransID de MMG. El contador '
      || 'solo crece y este queda por debajo de todos los recibidos, asi que casi seguro '
      || 'lo leyo la vision de una CAPTURA o de una foto de otra pantalla, no de un '
      || 'comprobante directo. NO se ha registrado como deposito normal: mire la imagen y '
      || 'pidale al cliente el comprobante original antes de dar nada por recibido.';
    -- v_nota keeps the caller's note plus the appended reason, byte for byte:
    -- cerebro_parsear_comprobantes still consumes it. The reason column is a
    -- separate variable (never v_nota) so the receipt code never leaks into it.
    v_nota := v_nota || chr(10) || v_motivo;
  END IF;

  -- (160) Idempotency: check remittance_operation_receipts.comp_id instead
  -- of deals.notes LIKE %comp_id%. The substring form is load-bearing:
  -- 156 matched `deals.notes LIKE '%'||p_comp_id||'%'`, and the note
  -- carries the receipt code as 'COMP-'||comp, while the caller passes
  -- the bare comp. An equality test alone therefore never matches on the
  -- real flow and silently returns 'creado', creating a second
  -- operation for a deposit that was already registered.
  IF NULLIF(p_comp_id,'') IS NOT NULL THEN
    SELECT ro.id INTO v_ya
      FROM remittance_operations ro
      JOIN remittance_operation_receipts r ON r.operation_id = ro.id
     WHERE ro.conversation_id = p_conv
       AND (r.comp_id = p_comp_id OR r.comp_id LIKE '%'||p_comp_id||'%')
     LIMIT 1;
    IF v_ya IS NOT NULL THEN
      RETURN QUERY SELECT v_ya, 'ya registrado (idempotente)'::text, v_rev, false; RETURN;
    END IF;
  END IF;

  -- (182 <- 178) The same receipt sent again (another image, another COMP id): its Ref is already
  -- a receipt of an open operation of this chat. It is that deposit, not a new one: never summed,
  -- never a second operation.
  v_ref := NULLIF(substring(v_nota from 'Ref: ([0-9]+)'), '');
  IF v_ref IS NOT NULL THEN
    SELECT ro.id INTO v_ya
      FROM remittance_operations ro
      JOIN remittance_operation_receipts r ON r.operation_id = ro.id
     WHERE ro.conversation_id = p_conv
       AND ro.status NOT IN ('completed', 'cancelled')
       AND r.reference ~ ('(^|[^0-9])' || v_ref || '([^0-9]|$)')
     ORDER BY ro.created_at DESC LIMIT 1;
    IF v_ya IS NOT NULL THEN
      RETURN QUERY SELECT v_ya, 'ya registrado (misma referencia)'::text, v_rev, false; RETURN;
    END IF;
  END IF;

  -- (160, 232) movido branch: find the latest open remesa operation for this conversation that has no receipt yet,
  -- and is NOT (has a vigente recipient AND still owes saldo AND already holds money).
  -- 156's guard was `NOT (d.value > 0 AND notes LIKE '%BENEFICIARIO%')`: value is money ALREADY deposited, so a deal with
  -- money and a recipient was a complete remittance and a new deposit was a different one. 160 translated "money
  -- already there" into `saldo > 0` (money still OWED), which for a recipient-first operation (nothing deposited, the
  -- whole quote owed) excluded exactly the operation the deposit belongs to (Edel, 2026-10-08).
  -- (232) The guard now needs the operation to hold money. It holds money when quoted_source_amount > 0, or any receipt
  -- row hangs from it, or something was consumed against it (the `depositado` of cerebro_saldo_operacion). An operation
  -- in incident or with a locked quoted_source_amount keeps the 160 behaviour: the deposit amount would be overwritten
  -- over a decision someone made, or suppressed by the lock.
  IF NOT v_rev THEN
    SELECT ro.id INTO v_ex
      FROM remittance_operations ro
     WHERE ro.conversation_id = p_conv
       AND ro.status NOT IN ('completed','cancelled')
       -- (202) or the recharge the customer's numbers opened
       -- (209) or the combo the customer is ordering
       AND (ro.id = v_anchor OR ro.service_type = 'remesa' OR (v_recarga AND ro.service_type = 'recarga')
            OR (v_combo AND ro.service_type = 'combo')
            -- (213) or the visa the customer is paying for
            OR (v_visa AND ro.service_type = 'visa')
            -- (273) or the Mexico send the customer is paying for
            OR (v_mexico AND ro.service_type = 'mexico'))
       AND NOT EXISTS (
         SELECT 1 FROM remittance_operation_receipts r
          WHERE r.operation_id = ro.id AND r.comp_id IS NOT NULL)
       -- (391) An operation that holds no money is a deposit target only while it is fresh (younger than v_ventana, the
       -- completar_ventana_horas window). Production 2026-11-24: a 12,400 GYD deposit joined an unfunded Zelle operation opened
       -- ~19 h earlier. Excluded, the deposit falls to the resolver's destination / a new operation. An operation that holds
       -- money (same definition as the guard below, 232) is not affected. No rail-minimum test: a first partial deposit below
       -- the rail minimum (3,000 then 10,000 on Zelle, split-deposit-minimums case 1) must keep reaching its recipient-first op.
       AND ((COALESCE(ro.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(ro.id))
            OR EXISTS (SELECT 1 FROM remittance_operation_receipts r3 WHERE r3.operation_id = ro.id)
            OR COALESCE((SELECT s.depositado FROM cerebro_saldo_operacion(ro.id) s), 0) > 0
            OR ro.status = 'incident'
            OR COALESCE(ro.admin_locked_fields, '{}'::jsonb) ? 'quoted_source_amount'
            OR ro.created_at > now() - make_interval(hours => v_ventana)
            -- (417) Past the window an operation is still this deposit's target
            -- when it was neither quoted nor given a recipient of its own: an
            -- AGREED amount is an explicit commitment of this conversation, and
            -- a completely empty operation has no signal of another send. Both
            -- only count for the rail the resolver named for this deposit.
            OR (cerebro_riel_op(ro.id) = nullif(v_res ->> 'servicio', '')
                AND (_cerebro_op_monto_acordado(ro.id)
                     OR (coalesce(ro.quoted_source_amount, 0) = 0
                         AND NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                                          WHERE b.operation_id = ro.id AND b.status = 'vigente')))))
       AND NOT (
         (EXISTS (
           SELECT 1 FROM remittance_beneficiaries b
            WHERE b.operation_id = ro.id AND b.status = 'vigente'))
         -- COALESCE is load-bearing: cerebro_saldo_operacion returns NULL
         -- when the operation has no open objetivo, and `TRUE AND NULL`
         -- evaluates to NULL, which excludes the row and pushes a
         -- beneficiary-first operation into 'creado' (a phantom second
         -- remesa). 156's equivalent could never be NULL (deals.value is
         -- NOT NULL, notes is COALESCEd), so the guard must stay
         -- two-valued here too.
         AND (COALESCE((SELECT s.saldo FROM cerebro_saldo_operacion(ro.id) s), 0) > 0)
         -- (232) ... and only when the operation already holds money (or is not safe to overwrite).
         AND ((COALESCE(ro.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(ro.id))
              OR EXISTS (SELECT 1 FROM remittance_operation_receipts r2 WHERE r2.operation_id = ro.id)
              OR COALESCE((SELECT s.depositado FROM cerebro_saldo_operacion(ro.id) s), 0) > 0
              OR ro.status = 'incident'
              OR COALESCE(ro.admin_locked_fields, '{}'::jsonb) ? 'quoted_source_amount'))
     -- (267) the operation the resolver names (destino_operacion) first, when it is still open and eligible above
     -- (280) an operation outside a group comes before a group member (after a partial application the next deposit belongs to the pending
     -- part, never to a member of a group that is already covered and locked); with a plan waiting, the part the customer listed first
     -- takes the deposit; ties are broken by id so the choice is deterministic.
     -- (291) the send's anchor comes first (see above)
     ORDER BY (ro.id = v_anchor) DESC NULLS LAST, (ro.id = v_dest) DESC NULLS LAST, (ro.mixed_group_id IS NULL) DESC,
              coalesce((SELECT pl.partes -> 0 ->> 'servicio' = cerebro_riel_op(ro.id) FROM cerebro_reparto_planeado pl
                         WHERE pl.conversation_id = ro.conversation_id), false) DESC,
              ro.created_at DESC, ro.id LIMIT 1;
  END IF;

  -- (182 <- 170) The open WAITING remesa this deposit completes: a remesa of this chat still
  -- being verified or in incident, opened in the window, with a receipt already, that is below
  -- its service minimum, still owes saldo, or this deposit alone is below the smallest minimum.
  -- A remesa that is ready to transfer is never touched. (160's version only took
  -- deposit_verification with saldo > 0 and then OVERWROTE the amount with this deposit.)
  IF NOT v_rev AND v_ex IS NULL THEN
    SELECT ro.id INTO v_suma
      FROM remittance_operations ro
     WHERE ro.conversation_id = p_conv
       AND ro.service_type = 'remesa'
       AND ro.status IN ('deposit_verification', 'incident')
       AND ro.created_at > now() - make_interval(hours => v_ventana)
       AND EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = ro.id)  -- it has a deposit (170: notes LIKE '%DEPOSITO%')
       AND COALESCE(ro.incident_reason, '') NOT LIKE 'REFERENCIA IMPOSIBLE%'
       AND (COALESCE((SELECT s.saldo FROM cerebro_saldo_operacion(ro.id) s), 0) > 0
            OR ro.quoted_source_amount < cerebro_minimo_gyd(ro.id)
            OR p_monto < v_min_cup)
     ORDER BY ro.created_at DESC LIMIT 1;
  END IF;

  -- (160) Recarga 24 h window: now decided up front by the resolver (267).

  SELECT c.phone, v.contact_id INTO v_phone, v_contact
    FROM conversations v JOIN contacts c ON c.id = v.contact_id WHERE v.id = p_conv;

  -- (160) movido branch: update the found op directly.
  IF v_ex IS NOT NULL THEN
    -- (404) The deposit may only join an operation of the persisted service. Skipped when the
    -- resolver already decided to convert this holder: 402 owns that change and gates it.
    IF v_accion IS DISTINCT FROM 'convertir' THEN
      DECLARE
        v_gate jsonb := public._cerebro_servicio_verificar(p_conv, cerebro_riel_op(v_ex));
      BEGIN
        IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
          RAISE EXCEPTION 'servicio_gate:%', v_gate ->> 'motivo' USING ERRCODE = 'P0001';
        END IF;
      END;
    END IF;
    UPDATE remittance_operations ro
       SET status = cerebro_estado_desde_etapa(p_stage),
           incident_reason = CASE WHEN cerebro_estado_desde_etapa(p_stage) = 'incident'
                                  THEN v_motivo ELSE NULL END,
           quoted_source_amount = p_monto,
           contact_id = coalesce(v_contact, ro.contact_id)
     WHERE ro.id = v_ex;
    -- (156) dual-write: insert parsed receipts for this operation (before the conversion: the resolver reads them).
    INSERT INTO public.remittance_operation_receipts (
      operation_id, conversation_id, comp_id, amount, currency, receipt_status,
      recipient, via, reference, receipt_date, correct_destination, source)
    SELECT o.id, o.conversation_id, p.comp_id, p.amount, p.currency, p.receipt_status,
           p.recipient, p.via, p.reference, p.receipt_date, p.correct_destination, 'bot'
      FROM remittance_operations o
     CROSS JOIN LATERAL cerebro_parsear_comprobantes(v_nota) p
     WHERE o.id = v_ex
    ON CONFLICT (operation_id, comp_id) WHERE comp_id IS NOT NULL DO NOTHING;
    -- (267) the resolver said convert: the deposit is attached, so the service is decided again and converted here
    IF v_accion = 'convertir' THEN
      PERFORM cerebro_aplicar_servicio(p_conv, NULL, NULL, 'automation:registrar_deposito', NULL);
    END IF;
    PERFORM cerebro_objetivo_atar_op(p_conv, v_ex);
    -- (182 <- 170) Below the minimum of its service: wait for the rest.
    PERFORM cerebro_objetivo_minimo(p_conv, v_ex);
    -- (202) a recharge takes any number typed since (no repeats).
    -- (410) NOT in a mixed send: with two or more open rails the text's mobile may belong to another
    -- part (production 2026-11-29: the clasica recipient's phone became a second recarga number).
    IF (SELECT service_type FROM remittance_operations WHERE id = v_ex) = 'recarga'
       AND (SELECT count(DISTINCT coalesce(cerebro_riel_op(o.id), o.service_type))
                   FROM remittance_operations o
                  WHERE o.conversation_id = p_conv
                    AND o.status NOT IN ('completed', 'cancelled')) < 2 THEN
      PERFORM crm_registrar_numeros_recarga(p_conv, cerebro_textos_cliente_recientes(p_conv));
    END IF;
    -- (277) a split planned before the deposit is applied when this deposit is exactly its total
    PERFORM _cerebro_aplicar_plan_reparto(p_conv, v_ex);
    RETURN QUERY SELECT v_ex, 'movido'::text, false, false; RETURN;
  END IF;

  -- (160) sumado branch: update the found op directly.
  IF v_suma IS NOT NULL THEN
    -- (404) An extra deposit only joins the open remesa when that is still the persisted service.
    -- The gate uses the operation's own rail (cerebro_riel_op), never a literal 'remesa': a Zelle
    -- sum must be accepted while the persisted service is 'zelle'.
    DECLARE
      v_gate jsonb := public._cerebro_servicio_verificar(p_conv, cerebro_riel_op(v_suma));
    BEGIN
      IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
        RAISE EXCEPTION 'servicio_gate:%', v_gate ->> 'motivo' USING ERRCODE = 'P0001';
      END IF;
    END;
    UPDATE remittance_operations ro
       SET status = cerebro_estado_desde_etapa(p_stage),
           incident_reason = CASE WHEN cerebro_estado_desde_etapa(p_stage) = 'incident'
                                  THEN v_motivo ELSE NULL END,
           quoted_source_amount = ro.quoted_source_amount + p_monto,
           contact_id = coalesce(v_contact, ro.contact_id)
     WHERE ro.id = v_suma;
    -- (156) dual-write (before the conversion: the resolver reads the receipts).
    INSERT INTO public.remittance_operation_receipts (
      operation_id, conversation_id, comp_id, amount, currency, receipt_status,
      recipient, via, reference, receipt_date, correct_destination, source)
    SELECT o.id, o.conversation_id, p.comp_id, p.amount, p.currency, p.receipt_status,
           p.recipient, p.via, p.reference, p.receipt_date, p.correct_destination, 'bot'
      FROM remittance_operations o
     CROSS JOIN LATERAL cerebro_parsear_comprobantes(v_nota) p
     WHERE o.id = v_suma
    ON CONFLICT (operation_id, comp_id) WHERE comp_id IS NOT NULL DO NOTHING;
    -- (267) the resolver said convert: the deposit is attached, so the service is decided again and converted here
    IF v_accion = 'convertir' THEN
      PERFORM cerebro_aplicar_servicio(p_conv, NULL, NULL, 'automation:registrar_deposito', NULL);
    END IF;
    PERFORM cerebro_objetivo_atar_op(p_conv, v_suma);
    -- (182 <- 170) The objetivo covers the whole remesa.
    PERFORM cerebro_objetivo_minimo(p_conv, v_suma, true);
    -- (182 <- 170) The earlier receipts of the remesa that were never crossed are crossed now;
    -- this one is crossed by the Cerebro's own node right after this call.
    PERFORM cerebro_cruzar_pendientes(v_suma, v_ref);
    PERFORM _cerebro_aplicar_plan_reparto(p_conv, v_suma);
    RETURN QUERY SELECT v_suma, 'sumado al envio abierto'::text, false, true; RETURN;
  END IF;

  -- (160) creado branch: INSERT remittance_operations directly, no deal.
  -- (404) A new operation is only opened for the service the resolver named (the rail the send will
  -- carry once the card / Zelle / cash tools set it). The flag CASE is only the fallback when the
  -- resolver has no service (reseller or resolver error); never a bare default 'remesa'.
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conv,
      coalesce(nullif(v_res ->> 'servicio', ''),
               CASE WHEN v_rev THEN 'remesa' WHEN v_combo THEN 'combo' WHEN v_visa THEN 'visa' WHEN v_mexico THEN 'mexico' WHEN v_recarga THEN 'recarga' ELSE 'remesa' END));
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      RAISE EXCEPTION 'servicio_gate:%', v_gate ->> 'motivo' USING ERRCODE = 'P0001';
    END IF;
  END;
  INSERT INTO remittance_operations (
    account_id, conversation_id, contact_id, deal_id, status,
    service_type, quoted_source_amount, source_currency, destination_currency, created_at,
    completed_at, cancelled_at, incident_reason
  )
  VALUES (
    (SELECT account_id FROM conversations WHERE id = p_conv),
    p_conv, v_contact, NULL,   -- deal_id = NULL (the whole point)
    cerebro_estado_desde_etapa(p_stage),
    CASE WHEN v_rev THEN 'remesa' WHEN v_combo THEN 'combo' WHEN v_visa THEN 'visa' WHEN v_mexico THEN 'mexico' WHEN v_recarga THEN 'recarga' ELSE 'remesa' END,
    p_monto, coalesce(p_moneda, 'GYD'), CASE WHEN v_mexico AND NOT v_rev THEN 'MXN' END, now(),
    CASE WHEN cerebro_estado_desde_etapa(p_stage) = 'completed' THEN now() END,
    CASE WHEN cerebro_estado_desde_etapa(p_stage) = 'cancelled' THEN now() END,
    CASE WHEN cerebro_estado_desde_etapa(p_stage) = 'incident' THEN v_motivo ELSE NULL END
  )
  RETURNING id INTO v_id;

  -- (267) the resolver said convert: the deposit is attached to v_id, so the service is decided again and converted here
  IF v_accion = 'convertir' AND NOT v_rev THEN
    PERFORM cerebro_aplicar_servicio(p_conv, NULL, NULL, 'automation:registrar_deposito', NULL);
  END IF;

  IF NOT v_rev THEN PERFORM cerebro_objetivo_atar_op(p_conv, v_id); END IF;

  -- (201) A new recharge takes the Cuban numbers the customer TYPED since asking for it (same window as v_recarga).
  -- (410) NOT in a mixed send (same reason as the movido branch above).
  IF v_recarga AND NOT v_rev
     AND (SELECT count(DISTINCT coalesce(cerebro_riel_op(o.id), o.service_type))
                   FROM remittance_operations o
                  WHERE o.conversation_id = p_conv
                    AND o.status NOT IN ('completed', 'cancelled')) < 2 THEN
    PERFORM crm_registrar_numeros_recarga(p_conv, cerebro_textos_cliente_recientes(p_conv));
  END IF;

  -- (156) dual-write: parse and insert receipts linked to this new op.
  INSERT INTO public.remittance_operation_receipts (
    operation_id, conversation_id, comp_id, amount, currency, receipt_status,
    recipient, via, reference, receipt_date, correct_destination, source)
  SELECT v_id, p_conv, p.comp_id, p.amount, p.currency, p.receipt_status,
         p.recipient, p.via, p.reference, p.receipt_date, p.correct_destination, 'bot'
    FROM cerebro_parsear_comprobantes(v_nota) p
  ON CONFLICT (operation_id, comp_id) WHERE comp_id IS NOT NULL DO NOTHING;

  -- (182 <- 170) Below the minimum of its service: wait for the rest.
  IF NOT v_rev THEN PERFORM cerebro_objetivo_minimo(p_conv, v_id); END IF;

  -- (160) OUT column keeps its name 'deal_id' but now carries the
  -- operation id. Callers (n8n node) pass it back to
  -- cerebro_cruzar_deposito which now calls cerebro_resolve_op_id.
  IF NOT v_rev THEN PERFORM _cerebro_aplicar_plan_reparto(p_conv, v_id); END IF;
  RETURN QUERY SELECT v_id, 'creado'::text, v_rev, false;
END;
$function$;

CREATE OR REPLACE FUNCTION public.cerebro_verificar_coherencia_servicio(p_conversation_id uuid, p_execution_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  c_rieles  constant text[] := ARRAY['zelle', 'clasica', 'tropical', 'cuban_card', 'efectivo_usd'];
  v_exec    text := nullif(btrim(coalesce(p_execution_id, '')), '');
  v_ids     uuid[];
  v_op      uuid;
  v_o       remittance_operations%ROWTYPE;
  v_riel    text;
  v_cot     text;
  v_n       integer := 0;
  v_alert   uuid;
  v_nids    uuid[];
  v_new     boolean := false;
  v_nombre  jsonb := jsonb_build_object('zelle', 'Zelle', 'clasica', 'tarjeta Clásica', 'tropical', 'tarjeta Tropical',
                                        'cuban_card', 'CUP (tarjeta en pesos)', 'efectivo_usd', 'Efectivo en USD');
BEGIN
  IF p_conversation_id IS NULL THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'sin_conversacion', 'resueltas', 0);
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_coherencia:' || p_conversation_id::text, 0));

  -- (418) Seed the agreed amount of every part from the quotes given, before any split or panel read.
  PERFORM _cerebro_sembrar_montos_cotizados(p_conversation_id);

  -- (371) Two services declared in one turn become a planned split (see _cerebro_declaracion_doble). Never breaks the coherence check or the turn.
  BEGIN
    PERFORM _cerebro_declaracion_doble(p_conversation_id, p_execution_id);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING '[wacrm] _cerebro_declaracion_doble failed for % (%): %', p_conversation_id, SQLSTATE, SQLERRM;
  END;

  SELECT coalesce(array_agg(o.id ORDER BY o.created_at), ARRAY[]::uuid[]) INTO v_ids
    FROM remittance_operations o
   WHERE o.conversation_id = p_conversation_id
     AND o.status IN ('collecting_information', 'awaiting_deposit', 'deposit_received', 'deposit_verification', 'ready_to_transfer', 'incident');

  -- No open operation: an alert left from before has nothing to talk about any more.
  IF coalesce(array_length(v_ids, 1), 0) = 0 THEN
    v_n := cerebro_coherencia_resolver(p_conversation_id, NULL, NULL);
    RETURN jsonb_build_object('coherente', true, 'motivo', 'sin_operacion', 'resueltas', v_n);
  END IF;
  IF array_length(v_ids, 1) > 1 THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'operacion_ambigua', 'resueltas', 0);
  END IF;
  v_op := v_ids[1];
  SELECT * INTO v_o FROM remittance_operations WHERE id = v_op;
  IF v_o.service_type <> 'remesa' THEN
    v_n := cerebro_coherencia_resolver(p_conversation_id, NULL, NULL);
    RETURN jsonb_build_object('coherente', true, 'motivo', 'no_remesa', 'resueltas', v_n);
  END IF;

  v_riel := cerebro_riel_op(v_op);
  -- An open alert whose pair no longer holds (the rails match, or the operation moved to a third rail) is closed.
  v_n := cerebro_coherencia_resolver(p_conversation_id, v_op, v_riel);

  IF v_exec IS NULL THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'sin_ejecucion', 'resueltas', v_n);
  END IF;
  IF v_riel IS NULL OR NOT (v_riel = ANY (c_rieles)) THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'sin_riel', 'resueltas', v_n);
  END IF;

  -- The LAST quote the bot gave in this execution (its via was recorded by cerebro_registrar_via_cotizada).
  SELECT t.outcome INTO v_cot
    FROM tool_execution_log t
   WHERE t.execution_id = v_exec AND t.conversation_id = p_conversation_id
     AND t.tool_name IN ('calcular_usd_desde_gyd', 'calcular_usd', 'calcular_envio', 'calcular_inverso')
   ORDER BY t.created_at DESC, t.id DESC
   LIMIT 1;
  IF v_cot IS NULL OR NOT (v_cot = ANY (c_rieles)) THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'sin_cotizacion', 'resueltas', v_n);
  END IF;
  IF v_cot = v_riel THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'misma_via', 'resueltas', v_n);
  END IF;

  -- The bot acted on what it quoted: a successful change / mark to that service in this execution ...
  IF EXISTS (SELECT 1 FROM tool_execution_log t
              WHERE t.execution_id = v_exec AND t.conversation_id = p_conversation_id
                AND ((t.tool_name = 'cambiar_servicio' AND t.outcome IN ('changed', 'unchanged'))
                  OR (t.tool_name = 'marcar_destino_usd' AND t.outcome IN ('marcado', 'sin_cambios')))
                AND cerebro_servicio_normalizar(t.arguments ->> 0) = v_cot) THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'via_confirmada', 'resueltas', v_n);
  END IF;
  -- ... or declared it for the operation that does not exist yet.
  IF EXISTS (SELECT 1 FROM cerebro_destino_pendiente p
              WHERE p.conversation_id = p_conversation_id AND p.origen = 'agente' AND p.tipo = v_cot
                AND p.actualizado > now() - interval '24 hours') THEN
    RETURN jsonb_build_object('coherente', true, 'motivo', 'via_declarada', 'resueltas', v_n);
  END IF;

  -- Quoted one service, the operation is on another, nothing was done about it: one alert per operation and pair.
  SELECT a.id INTO v_alert FROM cerebro_alertas_coherencia a
   WHERE a.operation_id = v_op AND a.cotizado = v_cot AND a.riel_operacion = v_riel AND a.resuelta_en IS NULL;
  IF v_alert IS NULL THEN
    WITH n AS (
      INSERT INTO notifications (account_id, user_id, type, conversation_id, contact_id, title, body)
      SELECT v_o.account_id, p.user_id, 'coherencia_servicio', p_conversation_id, v_o.contact_id,
             'Revisar servicio: el bot cotizó ' || (v_nombre ->> v_cot) || ' y la operación está en ' || (v_nombre ->> v_riel),
             'En esta conversación el bot cotizó ' || (v_nombre ->> v_cot) || ', pero la operación sigue en ' || (v_nombre ->> v_riel) ||
             '. Puede haber sido solo una consulta de precio. Revise si el cliente cambió de servicio y, si es así, cámbielo en el panel. ' ||
             'El bot no cambió nada y no escribió al cliente por este aviso.'
        FROM profiles p
       WHERE p.account_id = v_o.account_id
         AND EXISTS (SELECT 1 FROM auth.users au WHERE au.id = p.user_id)
      RETURNING id)
    SELECT coalesce(array_agg(id), ARRAY[]::uuid[]) INTO v_nids FROM n;
    INSERT INTO cerebro_alertas_coherencia (account_id, conversation_id, operation_id, cotizado, riel_operacion, ejecucion, notification_ids)
    VALUES (v_o.account_id, p_conversation_id, v_op, v_cot, v_riel, v_exec, v_nids)
    RETURNING id INTO v_alert;
    v_new := true;
  END IF;

  RETURN jsonb_build_object('coherente', false, 'cotizado', v_cot, 'operacion', v_riel, 'alert_id', v_alert,
                            'operation_id', v_op, 'nueva', v_new, 'resueltas', v_n);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_sembrar_montos_cotizados(uuid)
  FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.cerebro_repartir_envio(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cerebro_registrar_deposito(uuid, numeric, text, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cerebro_verificar_coherencia_servicio(uuid, text)
  FROM PUBLIC, anon, authenticated;
