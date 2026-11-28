-- =====================================================================
-- 404 -- gate the remaining bot writers with the persisted resolved state
--
-- odd/tasks/service-resolution.md. 401 persists the resolved service and
-- exposes _cerebro_servicio_verificar; 402 gates the service change and 403
-- the mixed split. This migration closes the remaining bot write surfaces, so
-- no writer can attach money, numbers or recipients to a service the
-- conversation already resolved as a different one:
--
--   cerebro_registrar_deposito        movido: the joined operation's rail
--                                      (cerebro_riel_op), skipped when the
--                                      resolver decided 'convertir': 402 handles
--                                      that holder. sumado: the summed
--                                      operation's rail. creado: the service the
--                                      resolver names (the rail the send will
--                                      carry), the flag CASE only as fallback.
--                                      Raises servicio_gate:<motivo> (P0001);
--                                      the n8n caller maps it. Keeps its lock.
--   crm_registrar_numeros_recarga     the gate runs before the p_abrir
--                                      declaration and before the operation
--                                      INSERT (after the paused check), so a
--                                      rejection saves nothing and the plain-text
--                                      answer is exact. Returns text instead of
--                                      raising (its callers PERFORM it inside a
--                                      deposit).
--   _cerebro_operacion_declarada      gate before the INSERT. Its handler
--                                      re-raises servicio_gate:* and keeps the
--                                      warning/NULL for every other error.
--   _cerebro_op_parte                 gate before the INSERT with the single
--                                      requested part; raises
--                                      servicio_gate:partes_distintas (P0001).
--   cerebro_marcar_destino_usd        first persists the new rail through
--                                      cerebro_resolver_servicio_fijar (the
--                                      agent's own declaration of that rail) and
--                                      then gates the FRESH state, so a legitimate
--                                      CUP card change is not rejected against a
--                                      stale one (decision 2a). On rejection it
--                                      logs outcome 'rechazado' and returns the
--                                      error row; it does not raise.
--   cerebro_escribir_bloque_beneficiario
--                                      gate after the combo early return and
--                                      before the beneficiary writes; raises
--                                      servicio_gate:servicio_distinto (P0001).
--   cerebro_guardar_beneficiario      surfaces the cash writer's ok=false message
--                                      instead of a 'FALTA ...' report, and maps
--                                      a servicio_gate:* to its (deal_id, accion)
--                                      contract; it has written nothing at that
--                                      point.
--   cerebro_guardar_beneficiario_mexico
--                                      maps servicio_gate:* to its jsonb contract
--                                      {ok:false, beneficiary_id:null, mensaje}.
--   cerebro_guardar_reparto          maps servicio_gate:* to its
--   cerebro_guardar_zelle            (deal_id, accion) contract.
--   cerebro_guardar_beneficiario_auto  surfaces the same cash refusal, and maps a
--                                      servicio_gate:* to a 'una persona lo
--                                      revisa' answer (recarga and recipient
--                                      writer paths).
--   crm_registrar_datos_entrega_efectivo
--                                      gate immediately after the null check,
--                                      before the FOR UPDATE, the declarada call
--                                      and every write. Returns
--                                      {ok:false, motivo:'servicio_no_efectivo'
--                                      |'declaracion_pendiente', ...}.
--
-- Panel/human paths are not gated: crm_agregar_beneficiario,
-- crm_registrar_destinatario_combo, crm_calcular_monto_destino,
-- cerebro_crear_operacion, cerebro_modificar_operacion. 403's
-- _repartir_envio_core is not re-gated. The three writers that had no lock take
-- the same advisory key as the others.
--
-- Guarded by supabase/staging/assertions/writer-gates.sql.
-- Rollback: ROLLBACK-404-writer-gates.sql
-- =====================================================================

-- ---------------------------------------------------------------------
-- cerebro_registrar_deposito: live body plus three gate blocks and no other
-- change. Insertion points: before the movido UPDATE, before the sumado
-- UPDATE, and before the creado INSERT.
-- ---------------------------------------------------------------------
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
            OR ro.created_at > now() - make_interval(hours => v_ventana))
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
    -- (202) a recharge takes any number typed since (no repeats)
    IF (SELECT service_type FROM remittance_operations WHERE id = v_ex) = 'recarga' THEN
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
  IF v_recarga AND NOT v_rev THEN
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

-- ---------------------------------------------------------------------
-- crm_registrar_numeros_recarga: live body plus the gate before the
-- declaration and the operation INSERT.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_registrar_numeros_recarga(p_conv uuid, p_texto text, p_abrir boolean DEFAULT false, p_actor text DEFAULT NULL::text, p_accion text DEFAULT 'agregar'::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- (201) The Cuban mobile numbers found in p_texto go to the conversation's open recharge, one row per number
-- (beneficiary_type 'recarga'), without repeats; the panel's beneficiary lock wins. Returns what was saved and how many
-- numbers the recharge still needs (cerebro_recarga_unidades of its deposit).
DECLARE
  v_op     record;
  v_m      text[];
  v_num    text;
  v_added  int := 0;
  v_have   int;
  v_need   int;
  v_pos    int;
  v_block  int;
  v_accion text := lower(btrim(coalesce(p_accion, 'agregar')));
  v_removed int := 0;
  v_price  numeric;
  v_res    jsonb;
  v_missing text[] := ARRAY[]::text[];
  v_nid    uuid;
  v_serv   text;
  v_monto  numeric;
  v_paq    numeric;
  v_sobra  numeric;
  -- (268) the real actor of the write (the agent's tool passes its own name); the default is the bot's automation
  v_actor  text := coalesce(nullif(btrim(p_actor), ''), 'automation:registrar_numeros_recarga');
  v_source text := CASE WHEN coalesce(nullif(btrim(p_actor), ''), 'automation:registrar_numeros_recarga') LIKE 'automation:%'
                        THEN 'reparto_auto' ELSE 'agente' END;
BEGIN
  IF v_accion NOT IN ('agregar', 'quitar') THEN
    RETURN 'ERROR: la accion debe ser agregar o quitar. No se cambio nada.';
  END IF;

  -- (341) The word decides nothing: the amount separates a recarga from a saldo movil.
  v_serv := cerebro_servicio_por_monto(p_conv, 'recarga');

  -- (282) 'quitar': the numbers named in p_texto leave the open recharge (they are retired, not deleted: status 'reemplazado').
  IF v_accion = 'quitar' THEN
    SELECT o.id, o.account_id, o.quoted_source_amount, o.admin_locked_fields, o.status INTO v_op
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled')
     ORDER BY o.created_at DESC LIMIT 1
     FOR UPDATE;
    IF v_op.id IS NULL THEN
      RETURN 'sin recarga en curso: no hay ningun numero de recarga que quitar';
    END IF;
    IF v_op.status = 'transferring' THEN
      RETURN 'la recarga ya esta en transferencia: no quito numeros, una persona lo revisa';
    END IF;
    IF coalesce(v_op.admin_locked_fields, '{}'::jsonb) ? 'beneficiaries' THEN
      RETURN 'los numeros de esta recarga los gestiona una persona desde el panel: no se cambian';
    END IF;
    FOR v_m IN SELECT regexp_matches(coalesce(p_texto, ''),
                                     '(?<![0-9])(?:\+?53[ -]?([56])[ .-]?([0-9]{3})|([56])([0-9]{3}))[ .-]?([0-9]{4})(?![0-9])', 'g') LOOP
      v_num := coalesce(v_m[1] || v_m[2], v_m[3] || v_m[4]) || v_m[5];
      v_nid := NULL;
      UPDATE remittance_beneficiaries SET status = 'reemplazado', replaced_at = now()
       WHERE operation_id = v_op.id AND status = 'vigente' AND beneficiary_type = 'recarga' AND phone = v_num
      RETURNING id INTO v_nid;
      IF v_nid IS NOT NULL THEN v_removed := v_removed + 1; ELSE v_missing := v_missing || v_num; END IF;
    END LOOP;
    IF v_removed > 0 THEN
      UPDATE remittance_beneficiaries b SET position = r.n
        FROM (SELECT id, row_number() OVER (ORDER BY position, id) AS n FROM remittance_beneficiaries
               WHERE operation_id = v_op.id AND status = 'vigente') r
       WHERE b.id = r.id AND b.position IS DISTINCT FROM r.n;
      INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
      VALUES (v_op.account_id, 'remittance_operations', v_op.id, 'recarga_numbers', 'agent_recharge_number_removed',
              v_actor, NULL, jsonb_build_object('removed', v_removed, 'texto', left(coalesce(p_texto, ''), 300)));
    END IF;
    SELECT count(*) INTO v_have FROM remittance_beneficiaries WHERE operation_id = v_op.id AND status = 'vigente' AND beneficiary_type = 'recarga';
    v_need := CASE WHEN v_serv = 'saldo' THEN coalesce(cerebro_saldo_paquetes(v_op.quoted_source_amount), 1) ELSE cerebro_recarga_unidades(v_op.quoted_source_amount) END;
    -- (292) the LAST number left an empty recarga: the recarga has nothing to do, so it is cancelled in this same call (no orphan open operation).
    -- With money (deposit / receipt), in a split group or with a lock a person left, it stays open: a person handles it.
    IF v_removed > 0 AND v_have = 0 THEN
      IF _cerebro_op_tiene_dinero(v_op.id)
         OR EXISTS (SELECT 1 FROM remittance_operations x WHERE x.id = v_op.id AND x.mixed_group_id IS NOT NULL) THEN
        RETURN 'quitados ' || v_removed || ' numero(s) de recarga; ya no queda ninguno, pero la recarga tiene un deposito o comprobante registrado: '
               || 'NO la cancelo, sigue abierta y una persona se encarga del dinero. Dile al cliente que un companero lo revisa.';
      END IF;
      IF coalesce(v_op.admin_locked_fields, '{}'::jsonb) <> '{}'::jsonb THEN
        RETURN 'quitados ' || v_removed || ' numero(s) de recarga; ya no queda ninguno, pero una persona toco esta recarga desde el panel: '
               || 'NO la cancelo, sigue abierta y una persona se encarga. Dile al cliente que un companero lo revisa.';
      END IF;
      v_res := cerebro_modificar_operacion(p_conv, v_op.id, 'cancelar', NULL, v_actor);
      IF coalesce(v_res ->> 'ok', 'false') = 'true' THEN
        RETURN 'quitados ' || v_removed || ' numero(s) de recarga; era el ultimo, asi que la recarga quedo CANCELADA (no tenia dinero). '
               || 'Avisale al cliente que la recarga se cancelo.'
               || CASE WHEN coalesce((v_res ->> 'operaciones_abiertas')::int, 0) = 0 THEN ' No queda ninguna operacion abierta.'
                       ELSE ' Quedan ' || (v_res ->> 'operaciones_abiertas') || ' operacion(es) abierta(s).' END;
      END IF;
      RETURN 'quitados ' || v_removed || ' numero(s) de recarga; ya no queda ninguno y no pude cancelar la recarga: sigue abierta y una persona la revisa. '
             || coalesce(v_res ->> 'mensaje', '');
    END IF;
    RETURN CASE WHEN v_removed = 0 AND cardinality(v_missing) = 0 THEN 'no vi ningun numero cubano en el texto: no se quito nada; la recarga tiene ' || v_have || '.'
                ELSE 'quitados ' || v_removed || ' numero(s) de recarga; la recarga tiene ' || v_have || '.' END
           || CASE WHEN cardinality(v_missing) > 0 THEN ' No estaban en la recarga: ' || array_to_string(v_missing, ', ') || '.' ELSE '' END
           || CASE WHEN coalesce(v_need, 0) = 0 THEN ''
                   WHEN v_have >= v_need THEN CASE WHEN v_serv = 'saldo' THEN ' Numeros: ' || v_have || ' para ' || v_need || ' paquetes de 360 CUP.' ELSE ' Numeros completos (' || v_have || ' de ' || v_need || ').' END
                   ELSE ' FALTA ' || (v_need - v_have) || CASE WHEN v_serv = 'saldo' THEN ' numero(s) para los ' || v_need || ' paquetes de 360 CUP (pueden ir a uno o varios numeros).' ELSE ' numero(s) de recarga (son ' || v_need || ' recargas, un numero por recarga).' END || ' Pideselo al cliente.' END;
  END IF;

  SELECT o.id, o.account_id, o.quoted_source_amount, o.admin_locked_fields INTO v_op
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled')
   ORDER BY o.created_at DESC LIMIT 1
   FOR UPDATE;
  IF v_op.id IS NULL THEN
    -- (202) The customer asked for a recharge: it opens now (collecting its numbers), so the panel shows it before
    -- the deposit; the deposit lands on it (cerebro_registrar_deposito).
    -- (204) p_abrir: the agent understood a recharge (e.g. asked for by AUDIO, which the typed-text rule cannot see).
    -- (268) or the agent declared a recharge (cerebro_servicio_declarado). Words never open it.
    IF NOT (p_abrir OR EXISTS (SELECT 1 FROM cerebro_servicio_declarado d
                                WHERE d.conversation_id = p_conv AND d.servicio = 'recarga')) THEN
      RETURN 'sin recarga en curso: no se guarda ningun numero de recarga';
    END IF;
    -- (207) A new recharge opens only with a promo running or a confirmed one ahead (booked for its start date): with
    -- neither, the bot was asking for a number for a recharge nobody could do. Nothing is saved then.
    -- (345) A saldo movil does not need the Etecsa promo: only a recarga does.
    IF v_serv = 'recarga'
       AND NOT EXISTS (SELECT 1 FROM cerebro_promo_vigente()) AND NOT EXISTS (SELECT 1 FROM cerebro_promo_proxima()) THEN
      -- (347) With no promo there is no recarga. Say what the money actually
      -- buys before handing over to an operator: saldo movil goes in whole
      -- packages. Nothing is stored and the service is not changed here.
      SELECT coalesce(
               (SELECT o.quoted_source_amount FROM remittance_operations o
                 WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
                   AND coalesce(o.quoted_source_amount, 0) > 0
                 ORDER BY o.created_at DESC LIMIT 1),
               (SELECT oj.monto FROM cerebro_objetivo_envio oj
                 WHERE oj.conversation_id = p_conv AND oj.cerrado_en IS NULL LIMIT 1)
             ) INTO v_monto;
      IF coalesce(v_monto, 0) > 0 AND coalesce(cerebro_saldo_precio(), 0) > 0 THEN
        v_paq   := floor(v_monto / cerebro_saldo_precio());
        v_sobra := v_monto - v_paq * cerebro_saldo_precio();
        IF v_paq >= 1 THEN
          RETURN 'NO HAY PROMOCION DE ETECSA, ni vigente ni anunciada: no se abre ninguna recarga y no se guarda ningun numero. '
                 || 'El saldo movil va en paquetes completos de ' || to_char(cerebro_saldo_precio(), 'FM999,999') || ' GYD ('
                 || to_char(cerebro_saldo_unidad(), 'FM999,999') || ' CUP cada uno): con '
                 || to_char(v_monto, 'FM999,999') || ' GYD le alcanza para ' || v_paq::int::text || ' paquete(s) y le sobran '
                 || to_char(v_sobra, 'FM999,999') || ' GYD. No guardes el numero ni cambies el servicio: dile al cliente '
                 || 'que, si quiere todo el saldo, complete hasta un multiplo exacto de '
                 || to_char(cerebro_saldo_precio(), 'FM999,999') || ' GYD; si no, un companero revisa el sobrante.';
        END IF;
        RETURN 'NO HAY PROMOCION DE ETECSA, ni vigente ni anunciada: no se abre ninguna recarga y no se guarda ningun numero. '
               || 'Un paquete de saldo movil cuesta ' || to_char(cerebro_saldo_precio(), 'FM999,999') || ' GYD ('
               || to_char(cerebro_saldo_unidad(), 'FM999,999') || ' CUP) y el deposito de '
               || to_char(v_monto, 'FM999,999') || ' GYD no alcanza ni para uno. Dile al cliente cuanto le falta.';
      END IF;
      RETURN 'NO HAY PROMOCION DE ETECSA, ni vigente ni anunciada: no se abre ninguna recarga y no se guarda ningun numero. '
             || 'PROHIBIDO pedir el numero de Cuba. Ofrece pasar con un operador.';
    END IF;
    -- (268) The resolver decides the service under the conversation lock (the one cerebro_aplicar_servicio takes). A
    -- remesa holder that the deposit covers becomes the recharge; the operation is then read again (no second one).
    PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
    -- (283) only when money is registered: a service change is allowed without money since 283, but opening a recharge must not turn an empty
    -- operation of another service into it (a mixed send before the deposit keeps its parts separate, 276).
    IF EXISTS (SELECT 1 FROM remittance_operations x
                WHERE x.conversation_id = p_conv AND x.status NOT IN ('completed', 'cancelled')
                  AND (EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = x.id)
                       OR EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = x.id AND d.anulado_en IS NULL AND d.descartado_en IS NULL))
                  -- (339) A funded operation that already carries a recipient of
                  -- another service must not become the recharge: the change would
                  -- retire that recipient. The recarga opens as its own part.
                  AND NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                                   WHERE b.operation_id = x.id AND b.status = 'vigente'
                                     AND b.beneficiary_type <> 'recarga')) THEN
      PERFORM cerebro_aplicar_servicio(p_conv, v_serv, 'cambiar', v_actor, NULL);
    END IF;
    SELECT o.id, o.account_id, o.quoted_source_amount, o.admin_locked_fields INTO v_op
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled')
     ORDER BY o.created_at DESC LIMIT 1
     FOR UPDATE;
    IF v_op.id IS NULL THEN
      -- (268) Another open operation exists and the resolver did not convert it: no second operation is created.
      -- (276) ... unless every open operation is still EMPTY (collecting, no deposit, no receipt, no money, not in a mixed group): the
      -- recharge is then one more part of a send planned before the deposit and opens as its own empty operation (the split reuses it).
      IF EXISTS (SELECT 1 FROM remittance_operations o
                  WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
                    AND (o.mixed_group_id IS NOT NULL OR (coalesce(o.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(o.id))
                         OR o.status NOT IN ('collecting_information', 'awaiting_deposit')
                         OR EXISTS (SELECT 1 FROM remittance_operation_receipts x WHERE x.operation_id = o.id)
                         OR EXISTS (SELECT 1 FROM depositos_mmg x WHERE x.operation_id = o.id AND x.anulado_en IS NULL AND x.descartado_en IS NULL))) THEN
        RETURN coalesce(cerebro_resolver_servicio(p_conv, 'recarga', 'cambiar') ->> 'mensaje',
                        'no se abre otra recarga: la conversacion ya tiene una operacion abierta.');
      END IF;
      -- (393) Paused conversation (a person attends it, capture mode): the bot never opens an operation here. Nothing is saved.
      IF _cerebro_conversacion_pausada(p_conv) THEN RETURN _cerebro_texto_pausada(); END IF;
      -- (404) The gate runs before the declaration and the INSERT: a rejected recarga saves nothing
      -- (neither an operation nor a declaration), so the answer can truthfully say nothing was saved.
      DECLARE
        v_gate jsonb := public._cerebro_servicio_verificar(p_conv, v_serv);
      BEGIN
        IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
          RETURN 'no se abrio la recarga: el servicio ya resuelto de esta conversacion es otro. No se guardo nada.';
        END IF;
      END;
      -- (289) opening / adding recharge numbers on the agent's word IS the declaration of the recharge (latest declaration wins; cleared when the operation closes)
      IF p_abrir THEN
        PERFORM cerebro_declarar_servicio(p_conv, v_serv, v_actor);
      END IF;
      INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, source_currency, quoted_source_amount)
      SELECT v.account_id, v.id, v.contact_id, 'collecting_information', v_serv, 'GYD', 0
        FROM conversations v WHERE v.id = p_conv
      RETURNING id, account_id, quoted_source_amount, admin_locked_fields INTO v_op;
    END IF;
  END IF;
  IF coalesce(v_op.admin_locked_fields, '{}'::jsonb) ? 'beneficiaries' THEN
    RETURN 'los numeros de esta recarga los gestiona una persona desde el panel: no se cambian';
  END IF;

  -- (268) Cuban mobiles: 8 digits written 55599180, 5559 9180, 5559-9180, or after the prefix 53 with the separators
  -- of the WhatsApp format (+53 5 5599180, +53 5 559 9180). m[1..2] = after the prefix, m[3..4] = without prefix,
  -- m[5] = the last four digits. The separator after the leading 5/6 exists only after the prefix.
  FOR v_m IN SELECT regexp_matches(coalesce(p_texto, ''),
                                   '(?<![0-9])(?:\+?53[ -]?([56])[ .-]?([0-9]{3})|([56])([0-9]{3}))[ .-]?([0-9]{4})(?![0-9])', 'g') LOOP
    v_num := coalesce(v_m[1] || v_m[2], v_m[3] || v_m[4]) || v_m[5];
    CONTINUE WHEN EXISTS (SELECT 1 FROM remittance_beneficiaries b
                           WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.phone = v_num);
    SELECT coalesce(max(position), 0) + 1 INTO v_pos FROM remittance_beneficiaries WHERE operation_id = v_op.id AND status = 'vigente';
    SELECT coalesce(max(block_index), 0) + 1 INTO v_block FROM remittance_beneficiaries WHERE operation_id = v_op.id;
    INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, phone, position, block_index, source, status)
    VALUES (v_op.id, 'recarga', v_num, v_pos, v_block, v_source, 'vigente');
    v_added := v_added + 1;
  END LOOP;

  IF v_added > 0 THEN
    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
    VALUES (v_op.account_id, 'remittance_operations', v_op.id, 'recarga_numbers', 'automation_recharge_numbers_registered',
            v_actor, NULL, jsonb_build_object('added', v_added, 'texto', left(coalesce(p_texto, ''), 300)));
  END IF;

  SELECT count(*) INTO v_have FROM remittance_beneficiaries WHERE operation_id = v_op.id AND status = 'vigente' AND beneficiary_type = 'recarga';
  -- (293) a recarga with no agreed amount gets the live promo price (the booked one before it starts) per number it carries; never over an amount already there
  IF coalesce(v_op.quoted_source_amount, 0) = 0 THEN
    v_price := coalesce((SELECT v.precio_gyd FROM cerebro_promo_vigente() v), (SELECT p.precio_gyd FROM cerebro_promo_proxima() p));
    IF v_price > 0 THEN
      PERFORM _cerebro_fijar_monto_acordado(v_op.id, v_price * greatest(1, v_have), v_actor, true);
      SELECT o.id, o.account_id, o.quoted_source_amount, o.admin_locked_fields INTO v_op FROM remittance_operations o WHERE o.id = v_op.id;
    END IF;
  END IF;
  v_need := CASE WHEN v_serv = 'saldo' THEN coalesce(cerebro_saldo_paquetes(v_op.quoted_source_amount), 1) ELSE cerebro_recarga_unidades(v_op.quoted_source_amount) END;
  RETURN 'guardados ' || v_added || ' numero(s) de recarga nuevos; la recarga tiene ' || v_have || '.'
         || CASE WHEN coalesce(v_need, 0) = 0 THEN ''
                 WHEN v_have >= v_need THEN CASE WHEN v_serv = 'saldo' THEN ' Numeros: ' || v_have || ' para ' || v_need || ' paquetes de 360 CUP.' ELSE ' Numeros completos (' || v_have || ' de ' || v_need || ').' END
                 ELSE ' FALTA ' || (v_need - v_have) || CASE WHEN v_serv = 'saldo' THEN ' numero(s) para los ' || v_need || ' paquetes de 360 CUP (pueden ir a uno o varios numeros).' ELSE ' numero(s) de recarga (son ' || v_need || ' recargas, un numero por recarga).' END || ' Pideselo al cliente.' END
         -- (207) Booked ahead of a confirmed promo: what to tell the customer about when it is done and paid.
         || CASE WHEN EXISTS (SELECT 1 FROM cerebro_promo_vigente()) THEN ''
                 ELSE COALESCE((SELECT format(' LA PROMOCION AUN NO EMPIEZA: la recarga queda ANOTADA PARA EL %s y se hace ese dia. '
                                              || 'Si el cliente quiere pagar ya, puede; si no, paga ese dia: no le exijas el pago ahora. '
                                              || 'PROHIBIDO decir que se hace hoy o en minutos.', to_char(p.vigente_desde, 'DD/MM'))
                                  FROM cerebro_promo_proxima() p), '') END;
END $function$;

-- ---------------------------------------------------------------------
-- _cerebro_operacion_declarada: live body plus the gate and the re-raise.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._cerebro_operacion_declarada(p_conv uuid, p_servicio text, p_actor text DEFAULT 'agent:declarar_servicio'::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_srv     text := lower(btrim(coalesce(p_servicio, '')));
  v_actor   text := coalesce(nullif(btrim(p_actor), ''), 'agent:declarar_servicio');
  v_op      uuid;
  v_type    text;
  v_dm      text;
  v_account uuid;
  v_contact uuid;
BEGIN
  IF p_conv IS NULL OR v_srv NOT IN ('cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd', 'recarga', 'saldo', 'combo', 'visa', 'mexico') THEN
    RETURN NULL;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  v_type := CASE WHEN v_srv IN ('recarga', 'combo', 'visa', 'saldo', 'mexico') THEN v_srv ELSE 'remesa' END;
  v_dm   := CASE WHEN v_type = 'remesa' THEN v_srv END;

  SELECT o.id INTO v_op FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
     AND (CASE WHEN v_type = 'remesa' THEN o.service_type = 'remesa' AND cerebro_riel_op(o.id) = v_srv ELSE o.service_type = v_type END)
   ORDER BY o.created_at DESC, o.id LIMIT 1;
  IF v_op IS NOT NULL THEN RETURN v_op; END IF;

  IF NOT EXISTS (SELECT 1 FROM cerebro_servicio_declarado d WHERE d.conversation_id = p_conv AND d.servicio = v_srv) THEN
    RETURN NULL;
  END IF;
  SELECT c.account_id, c.contact_id INTO v_account, v_contact FROM conversations c WHERE c.id = p_conv;
  IF v_account IS NULL THEN RETURN NULL; END IF;

  -- (404) Only the persisted resolved service may be opened here.
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conv, v_srv);
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      RAISE EXCEPTION 'servicio_gate:%', v_gate ->> 'motivo' USING ERRCODE = 'P0001';
    END IF;
  END;

  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     deposit_method, source_country, source_currency, quoted_source_amount, destination_currency)
  SELECT v_account, p_conv, coalesce(h.contact_id, v_contact), 'collecting_information', v_type, v_dm,
         h.deposit_method, h.source_country, coalesce(h.source_currency, 'GYD'), 0,
         CASE WHEN v_type = 'mexico' THEN 'MXN' END
    FROM (SELECT 1) one
    LEFT JOIN LATERAL (SELECT x.* FROM remittance_operations x
                        WHERE x.conversation_id = p_conv AND x.status NOT IN ('completed', 'cancelled')
                        ORDER BY x.created_at DESC, x.id LIMIT 1) h ON true
  RETURNING id INTO v_op;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account, 'remittance_operations', v_op, 'service_type', 'agent_service_change', v_actor,
          'declared service opened before the deposit: ' || v_srv, '{}'::jsonb,
          jsonb_build_object('service', v_srv, 'status', 'collecting_information', 'quoted_source_amount', 0));
  RETURN v_op;
EXCEPTION WHEN OTHERS THEN
  -- (404) A gate rejection is a normal answer, never swallowed: the callers that map it (or the bot) must see it.
  IF SQLERRM LIKE 'servicio_gate:%' THEN
    RAISE;
  END IF;
  RAISE WARNING '[wacrm] _cerebro_operacion_declarada failed for % (%): %', p_conv, SQLSTATE, SQLERRM;
  RETURN NULL;
END $function$;

-- ---------------------------------------------------------------------
-- _cerebro_op_parte: live body plus the parts gate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public._cerebro_op_parte(p_conv uuid, p_servicio text, p_actor text DEFAULT 'agent:repartir_envio'::text, p_razon text DEFAULT 'planned split part'::text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_srv text := lower(btrim(coalesce(p_servicio, '')));
  v_type text; v_dm text; v_op uuid; v_account uuid; v_contact uuid;
BEGIN
  IF p_conv IS NULL OR v_srv NOT IN ('cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd', 'recarga', 'saldo', 'combo', 'visa', 'mexico') THEN
    RETURN NULL;
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  v_type := CASE WHEN v_srv IN ('recarga', 'combo', 'visa', 'saldo', 'mexico') THEN v_srv ELSE 'remesa' END;
  v_dm   := CASE WHEN v_type = 'remesa' THEN v_srv END;
  SELECT o.id INTO v_op FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
     AND (CASE WHEN v_type = 'remesa' THEN o.service_type = 'remesa' AND cerebro_riel_op(o.id) = v_srv ELSE o.service_type = v_type END)
   ORDER BY o.created_at DESC, o.id LIMIT 1;
  IF v_op IS NOT NULL THEN RETURN v_op; END IF;
  SELECT c.account_id, c.contact_id INTO v_account, v_contact FROM conversations c WHERE c.id = p_conv;
  IF v_account IS NULL THEN RETURN NULL; END IF;
  -- (404) A planned part may only open for one of the persisted parts.
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conv, v_srv, ARRAY[v_srv], NULL);
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      RAISE EXCEPTION 'servicio_gate:partes_distintas' USING ERRCODE = 'P0001';
    END IF;
  END;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     deposit_method, source_country, source_currency, quoted_source_amount, destination_currency)
  SELECT v_account, p_conv, coalesce(h.contact_id, v_contact), 'collecting_information', v_type, v_dm,
         h.deposit_method, h.source_country, coalesce(h.source_currency, 'GYD'), 0,
         CASE WHEN v_type = 'mexico' THEN 'MXN' END
    FROM (SELECT 1) one
    LEFT JOIN LATERAL (SELECT x.* FROM remittance_operations x
                        WHERE x.conversation_id = p_conv AND x.status NOT IN ('completed', 'cancelled')
                        ORDER BY x.created_at DESC, x.id LIMIT 1) h ON true
  RETURNING id INTO v_op;
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account, 'remittance_operations', v_op, 'service_type', 'agent_service_change', coalesce(nullif(btrim(p_actor), ''), 'agent:repartir_envio'),
          p_razon || ': ' || v_srv, '{}'::jsonb,
          jsonb_build_object('service', v_srv, 'status', 'collecting_information', 'quoted_source_amount', 0));
  RETURN v_op;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_marcar_destino_usd: live body plus the advisory lock, the fresh
-- resolution of the new rail and the gate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_marcar_destino_usd(p_conversation_id uuid, p_tipo text, p_execution_id text)
 RETURNS TABLE(id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- Procedural, not a single CTE chain, for one concrete reason: the
-- `ins` branch must set delivery_method on the operation it has JUST
-- created, and every statement in one WITH chain shares one snapshot, so
-- an UPDATE cannot see the row inserted by cerebro_crear_operacion() in
-- the same statement. Two statements are needed, so the branches are
-- sequenced explicitly. The branch order and the emitted rows are exactly
-- the node's union order: falta, upd, ins, sin_cambio, ambiguo — with the
-- one multi-row case the node has (an invalid tipo AND two open
-- operations emits falta + ambiguo) preserved.
DECLARE
  v_resultado text;
  v_op        uuid;
  v_k         text;
  v_reg       integer;
  v_t         text;
  v_marker    text;
  v_actual    text;
  v_ben       text;
  v_nuevo     uuid;
  v_pend      text;
  v_lock_by   text;
  v_dm_nuevo  text;
  v_dest_txt  text;
BEGIN
  -- (404) Same lock as the resolver and the other writers: the gate reads a stable persisted state.
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conversation_id::text, 0));
  -- (276) The operation this rail applies to is the one of its SERVICE: cash -> the cash (or rail-less) remesa; clasica / tropical /
  -- cup -> the remesa. Only REMESAS are candidates: a mexico or recarga operation is never re-typed (S5b case M3). The 231 rail
  -- guards below still judge a remesa of another rail. With no remesa open a new one is created below; several = the old hand-off.
  SELECT CASE WHEN count(*) = 0 THEN 'ninguna' WHEN count(*) = 1 THEN 'unica' ELSE 'ambigua' END,
         (array_agg(c.operation_id))[1]
    INTO v_resultado, v_op
    FROM _cerebro_ops_para_datos(p_conversation_id, 'remesa') c;
  IF v_resultado <> 'unica' THEN v_op := NULL; END IF;

  v_k := p_execution_id || ':marcar_destino_usd:' || md5(coalesce(p_tipo,''));
  INSERT INTO tool_execution_log (idempotency_key, tool_name, execution_id,
                                  conversation_id, operation_id, arguments)
  SELECT v_k, 'marcar_destino_usd', p_execution_id, p_conversation_id, v_op,
         jsonb_build_array(to_jsonb(p_tipo::text))
  ON CONFLICT (idempotency_key) DO NOTHING
  RETURNING 1 INTO v_reg;

  v_t := CASE WHEN lower(p_tipo) LIKE 'trop%' THEN 'Tropical'
              WHEN lower(p_tipo) LIKE 'cl%'   THEN 'Clasica'
              WHEN lower(p_tipo) LIKE 'efec%' THEN 'Efectivo'
              WHEN lower(btrim(p_tipo)) IN ('cup', 'cuban_card', 'pesos', 'tarjeta cup') THEN 'Cup' END;
  -- 151 line 77: the notes marker the trigger turns into delivery_method is
  -- lower(t) for Clasica/Tropical and the literal 'efectivo_usd' for
  -- Efectivo. Same expression the old trigger's UPDATE used.
  v_marker := CASE WHEN v_t = 'Efectivo'      THEN 'efectivo_usd'
                   WHEN v_t = 'Cup'           THEN 'cuban_card'
                   WHEN v_t IS NOT NULL       THEN lower(v_t) END;
  v_dest_txt := CASE WHEN v_t = 'Cup' THEN 'tarjeta en pesos (CUP)' ELSE 'entrega en USD por ' || v_t END;

  -- falta
  IF v_t IS NULL THEN
    UPDATE tool_execution_log SET outcome = 'tipo_invalido' WHERE idempotency_key = v_k;
    RETURN QUERY SELECT NULL::uuid AS id,
      'ERROR: el tipo debe ser clasica, tropical o efectivo. No se marco nada.'::text AS accion;
  END IF;

  -- (404) Marking a rail is the agent's own declaration of that rail: persist the new resolution first
  -- (cerebro_resolver_servicio_fijar) and gate the FRESH state, so a legitimate CUP card change
  -- (cuban_card -> clasica) is not rejected against a stale one. The producer is fail-open: when it
  -- cannot persist, the gate still reads the previous state and may reject.
  PERFORM public.cerebro_resolver_servicio_fijar(p_conversation_id, v_marker, 'cambiar', NULL, p_execution_id);
  -- (404) The rail may only be marked when the fresh persisted service allows it (before the stale guards).
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conversation_id, v_marker);
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      UPDATE tool_execution_log SET outcome = 'rechazado' WHERE idempotency_key = v_k;
      RETURN QUERY SELECT NULL::uuid AS id,
        'ERROR: el servicio ya resuelto de esta conversacion no permite esa via. No se cambio nada.'::text AS accion;
      RETURN;
    END IF;
  END;

  IF v_t IS NOT NULL THEN
    -- (231) Stale-write guard 1. The agent declared another service in the last 5 minutes (cerebro_cambiar_servicio with no operation
    -- yet): a model that marks a rail from chat memory is older than that decision. Write nothing, say which one stands.
    SELECT p.tipo INTO v_pend
      FROM cerebro_destino_pendiente p
     WHERE p.conversation_id = p_conversation_id
       AND p.origen = 'agente'
       AND p.actualizado > now() - interval '5 minutes';
    IF v_pend IS NOT NULL AND v_pend IS DISTINCT FROM v_marker THEN
      UPDATE tool_execution_log SET outcome = 'rechazado' WHERE idempotency_key = v_k;
      RETURN QUERY SELECT NULL::uuid AS id,
        ('ERROR: ya elegiste ' ||
         CASE v_pend WHEN 'zelle' THEN 'Zelle' WHEN 'cuban_card' THEN 'CUP (tarjeta en pesos)' WHEN 'clasica' THEN 'Clasica' WHEN 'efectivo_usd' THEN 'Efectivo' ELSE 'Tropical' END ||
         ' para este cliente con cambiar_servicio y ahora intentas marcar ' || v_t ||
         '. No se marco nada. La via vigente es la que elegiste; si el cliente pide otra, usa cambiar_servicio.')::text AS accion;
      RETURN;
    END IF;

    -- (231) Stale-write guard 2. The open operation's rail was set by cerebro_cambiar_servicio (the lock stamped automation:) and this is a
    -- different rail. The 096 lock would suppress the write anyway, but this tool used to answer "destino marcado" -- the opposite of the truth.
    IF v_op IS NOT NULL THEN
      SELECT o.admin_locked_fields #>> '{delivery_method,by}', coalesce(nullif(o.delivery_method, ''), cerebro_riel_op(o.id))
        INTO v_lock_by, v_actual
        FROM remittance_operations o WHERE o.id = v_op;
      IF coalesce(v_lock_by, '') LIKE 'automation:%' AND v_actual IS DISTINCT FROM v_marker THEN
        UPDATE tool_execution_log SET outcome = 'rechazado' WHERE idempotency_key = v_k;
        RETURN QUERY SELECT NULL::uuid AS id,
          ('ERROR: la via vigente de la operacion es ' ||
           CASE v_actual WHEN 'zelle' THEN 'Zelle' WHEN 'cuban_card' THEN 'CUP (tarjeta en pesos)' WHEN 'clasica' THEN 'Clasica' WHEN 'efectivo_usd' THEN 'Efectivo' WHEN 'tropical' THEN 'Tropical' ELSE coalesce(v_actual, 'otra') END ||
           ' (la cambiaste con cambiar_servicio) y ahora intentas marcar ' || v_t ||
           '. No se marco nada. Si el cliente pide otra via, usa cambiar_servicio.')::text AS accion;
        RETURN;
      END IF;
    END IF;
  END IF;

  -- abierto: upd / sin_cambio (both need an operation, and a rail)
  IF v_op IS NOT NULL THEN
    IF v_t IS NOT NULL THEN
      SELECT o.delivery_method,
             (SELECT b.beneficiary_type FROM remittance_beneficiaries b
               WHERE b.operation_id = o.id AND b.status = 'vigente'
               LIMIT 1)
        INTO v_actual, v_ben
        FROM remittance_operations o WHERE o.id = v_op;

      -- 'ENTREGA EN USD: <t>' in deals.notes becomes delivery_method = marker(t).
      IF coalesce(v_actual = v_marker, false) THEN
        -- (221) the rail is also the pending destination: re-types a card already registered (157's rules).
        IF v_t IN ('Clasica', 'Tropical', 'Cup') THEN
          PERFORM cerebro_registrar_destino(p_conversation_id, CASE WHEN v_t = 'Cup' THEN 'cup' ELSE lower(v_t) END);
        END IF;
        UPDATE tool_execution_log SET outcome = 'sin_cambios' WHERE idempotency_key = v_k;
        RETURN QUERY SELECT v_op AS id,
          'sin cambios: ese destino ya estaba marcado'::text AS accion;
      ELSE
        UPDATE remittance_operations o
           SET delivery_method = coalesce(v_marker, v_ben, o.delivery_method)
         WHERE o.id = v_op
           AND o.delivery_method IS DISTINCT FROM coalesce(v_marker, v_ben, o.delivery_method);
        -- (221) the rail is also the pending destination: re-types a card already registered (157's rules).
        IF v_t IN ('Clasica', 'Tropical', 'Cup') THEN
          PERFORM cerebro_registrar_destino(p_conversation_id, CASE WHEN v_t = 'Cup' THEN 'cup' ELSE lower(v_t) END);
        END IF;
        UPDATE tool_execution_log SET outcome = 'marcado' WHERE idempotency_key = v_k;
        RETURN QUERY SELECT v_op AS id,
          ('destino marcado: ' || v_dest_txt)::text AS accion;
      END IF;
    END IF;
    RETURN;
  END IF;

  -- no operation: ambiguo, or the node's `ins`
  IF v_resultado = 'ambigua' THEN
    UPDATE tool_execution_log SET outcome = 'operacion_ambigua' WHERE idempotency_key = v_k;
    RETURN QUERY
    SELECT NULL::uuid AS id,
           'NO SE REGISTRO NADA. Hay varios envios abiertos y la conversacion ya paso a una persona del equipo. Dile al cliente que un companero le atiende enseguida. No confirmes ningun dato.'::text AS accion
      FROM cerebro_registrar_derivacion(
             p_conversation_id,
             'Hay varias operaciones abiertas y el caso requiere revisión humana.',
             'operacion_ambigua',
             true) d;
  ELSIF v_t IS NOT NULL THEN
    v_nuevo := cerebro_crear_operacion(p_conversation_id);
    -- (231) The new operation may already have a rail: the agent's pending service is applied by the creation trigger. Do not write a
    -- different one over it, and do not claim it.
    SELECT o.delivery_method INTO v_dm_nuevo FROM remittance_operations o WHERE o.id = v_nuevo;
    IF v_dm_nuevo IS NOT NULL AND v_dm_nuevo IS DISTINCT FROM v_marker THEN
      UPDATE tool_execution_log SET outcome = 'rechazado' WHERE idempotency_key = v_k;
      RETURN QUERY SELECT v_nuevo AS id,
        ('ERROR: se creo el envio pero su via ya es ' ||
         CASE v_dm_nuevo WHEN 'zelle' THEN 'Zelle' WHEN 'cuban_card' THEN 'CUP (tarjeta en pesos)' WHEN 'clasica' THEN 'Clasica' WHEN 'efectivo_usd' THEN 'Efectivo' ELSE 'Tropical' END ||
         ' (la elegiste con cambiar_servicio) y no se marco ' || v_t || '. Si el cliente pide otra via, usa cambiar_servicio.')::text AS accion;
      RETURN;
    END IF;
    UPDATE remittance_operations o
       SET delivery_method = coalesce(v_marker, o.delivery_method)
     WHERE o.id = v_nuevo
       AND o.delivery_method IS DISTINCT FROM coalesce(v_marker, o.delivery_method);
    -- (221) the rail is also the pending destination: re-types a card already registered (157's rules).
    IF v_t IN ('Clasica', 'Tropical', 'Cup') THEN
      PERFORM cerebro_registrar_destino(p_conversation_id, CASE WHEN v_t = 'Cup' THEN 'cup' ELSE lower(v_t) END);
    END IF;
    UPDATE tool_execution_log SET outcome = 'marcado' WHERE idempotency_key = v_k;
    RETURN QUERY SELECT v_nuevo AS id,
      ('envio nuevo creado, ' || v_dest_txt)::text AS accion;
  END IF;
END;
$function$;

-- ---------------------------------------------------------------------
-- cerebro_escribir_bloque_beneficiario: live body plus the advisory lock
-- and the gate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_escribir_bloque_beneficiario(p_conv uuid, p_op uuid, p_bloque text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op      uuid := p_op;
  v_bi      integer;
  v_reparto boolean;
  v_zelle   integer;
  v_locked  boolean;
  v_account uuid;
BEGIN
  -- (404) Same lock as the resolver and the other writers: the gate and the writes see one state.
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  -- (399) Never write recipients on an operation that can no longer take a deposit (see the header). Cancelling it here
  -- keeps the chat with ONE open send: the write then lands on the operation the deposit will join.
  IF v_op IS NOT NULL
     AND EXISTS (SELECT 1 FROM remittance_operations o
                  WHERE o.id = v_op
                    AND o.service_type = 'remesa'
                    AND o.status IN ('collecting_information', 'deposit_verification', 'ready_to_transfer'))
     AND NOT _cerebro_op_puede_recibir_deposito(v_op) THEN
    IF _cerebro_conversacion_pausada(p_conv) THEN RAISE EXCEPTION '%', _cerebro_texto_pausada(); END IF;
    UPDATE remittance_operations SET status = 'cancelled' WHERE id = v_op;
    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
    SELECT o.account_id, 'remittance_operations', o.id, 'status', 'agent_operation_cancel',
           'automation:recipient_writer',
           'open operation too old to take a deposit: the recipient writer opens a new send',
           jsonb_build_object('status', o.status, 'service', o.service_type,
                              'quoted_source_amount', o.quoted_source_amount, 'created_at', o.created_at),
           jsonb_build_object('status', 'cancelled')
      FROM remittance_operations o WHERE o.id = v_op;
    v_op := NULL;
  END IF;

  -- (210) A combo's recipients are written only by crm_registrar_destinatario_combo: this remesa writer (typed numbers,
  -- the remesa tools) neither writes on a combo nor opens a remesa next to an open combo. Owner test 2026-10-04: typed
  -- phones became 'cuban_card' generations on the combo and its recipients turned 'reemplazado'.
  -- (223) Nor ON a mobile balance (its one phone recipient is written from the panel only): a typed card is a remesa.
  -- (213) Never ON a visa (it has no recipients at all) nor on a combo past collecting its recipients (its deposit
  -- arrived): the typed data is a new remesa, opened next to it. Only a combo still collecting keeps the numbers (210).
  IF v_op IS NOT NULL AND EXISTS (SELECT 1 FROM remittance_operations o WHERE o.id = v_op
                                   AND (o.service_type IN ('visa', 'saldo')
                                        OR (o.service_type = 'combo' AND o.status <> 'collecting_information'))) THEN
    IF _cerebro_conversacion_pausada(p_conv) THEN RAISE EXCEPTION '%', _cerebro_texto_pausada(); END IF;
    v_op := cerebro_crear_operacion(p_conv);
    PERFORM _cerebro_auditar_envio_abierto(v_op, 'next to a visa / mobile balance / combo past its recipients');
  ELSIF v_op IS NULL THEN
    SELECT o.id INTO v_op FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.service_type = 'combo' AND o.status = 'collecting_information'
     ORDER BY o.created_at DESC LIMIT 1;
    IF v_op IS NOT NULL THEN RETURN v_op; END IF;
    IF _cerebro_conversacion_pausada(p_conv) THEN RAISE EXCEPTION '%', _cerebro_texto_pausada(); END IF;
    v_op := cerebro_crear_operacion(p_conv);
    PERFORM _cerebro_auditar_envio_abierto(v_op, 'nothing open and nothing declared');
  END IF;
  IF (SELECT o.service_type FROM remittance_operations o WHERE o.id = v_op) = 'combo' THEN
    RETURN v_op;
  END IF;

  -- (404) Only recipients of the persisted service may be written on this operation.
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conv, cerebro_riel_op(v_op));
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      RAISE EXCEPTION 'servicio_gate:servicio_distinto' USING ERRCODE = 'P0001';
    END IF;
  END;

  SELECT admin_locked_fields ? 'beneficiaries', account_id INTO v_locked, v_account
    FROM remittance_operations WHERE id = v_op;
  IF v_locked THEN
    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason)
    VALUES (v_account, 'remittance_beneficiaries', v_op, 'beneficiaries', 'automation_write_suppressed',
            wacrm_current_actor(), 'beneficiaries locked by operator correction');
    RETURN v_op;
  END IF;

  SELECT coalesce(max(b.block_index), 0) + 1 INTO v_bi FROM remittance_beneficiaries b WHERE b.operation_id = v_op;

  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, card_number, phone,
                                        zelle_account, amount, currency, position, block_index, source, status)
  SELECT v_op, p.tipo, p.nombre, p.tarjeta, p.celular, p.cuenta_zelle, p.monto, p.moneda, p.posicion, v_bi,
         'notes_parse', 'vigente'
    FROM cerebro_parsear_beneficiarios(p_bloque) p;

  -- (175) The newest generation is a reparto between cards: the latest Zelle stays vigente next to it.
  v_reparto := EXISTS (SELECT 1 FROM remittance_beneficiaries
                        WHERE operation_id = v_op AND block_index = v_bi
                          AND beneficiary_type IN ('multiple_distribution', 'clasica', 'tropical'));
  IF v_reparto THEN
    SELECT max(block_index) INTO v_zelle FROM remittance_beneficiaries
     WHERE operation_id = v_op AND beneficiary_type = 'zelle' AND block_index < v_bi;
  END IF;

  UPDATE remittance_beneficiaries
     SET status = 'reemplazado', replaced_at = coalesce(replaced_at, now())
   WHERE operation_id = v_op AND block_index < v_bi AND status <> 'reemplazado'
     AND block_index IS DISTINCT FROM v_zelle;

  UPDATE remittance_beneficiaries
     SET status = 'vigente', replaced_at = NULL
   WHERE operation_id = v_op AND block_index = v_zelle AND beneficiary_type = 'zelle' AND status <> 'vigente';

  RETURN v_op;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_guardar_beneficiario: live body plus the cash-refusal passthrough
-- and the servicio_gate text mapping (it never writes when the cash writer
-- refused or the gate rejected).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_guardar_beneficiario(p_conv uuid, p_nombre text, p_tarjeta text, p_celular text, p_exec text, p_op uuid DEFAULT NULL::uuid, p_tool text DEFAULT 'gestionar_beneficiario'::text, p_posicion integer DEFAULT NULL::integer, p_tipo text DEFAULT NULL::text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t text := cerebro_norm_tarjeta(p_tarjeta);
  v_c text := cerebro_norm_celular_cu(p_celular);
  v_n text := NULLIF(btrim(coalesce(p_nombre, '')), '');
  v_r record; v_cur record; v_tiene boolean;
  v_card text; v_phone text; v_name text; v_deal uuid; v_falta text;
  v_slots int; v_k int; v_libre int; v_tarjetas text;
  v_tipo text := lower(btrim(coalesce(p_tipo, '')));
  v_fam text[]; v_ids uuid[]; v_pick remittance_beneficiaries%ROWTYPE; v_op_row remittance_operations%ROWTYPE;
  v_cash_op uuid; v_cash_acc uuid; v_cb remittance_beneficiaries%ROWTYPE; v_cash_r jsonb; v_cash_n text; v_cash_p text; v_cash_saved text[]; v_cash_falta text[];
  v_opx uuid; v_cands uuid[]; v_lista text; v_cambios text[] := ARRAY[]::text[]; v_n2 text; v_card2 text; v_phone2 text; v_tool_otro text; v_nn int;
  v_guardia text;
BEGIN
  BEGIN
  -- (353) A cash send never becomes a card send: no card in the call + an open cash operation = cash data.
  IF NULLIF(btrim(coalesce(p_tarjeta, '')), '') IS NULL
     AND (NULLIF(btrim(coalesce(p_nombre, '')), '') IS NOT NULL OR NULLIF(btrim(coalesce(p_celular, '')), '') IS NOT NULL)
     AND p_posicion IS NULL AND v_tipo = '' THEN
    SELECT o.id, o.account_id INTO v_cash_op, v_cash_acc
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.service_type = 'remesa' AND o.delivery_method = 'efectivo_usd'
       AND o.status NOT IN ('completed', 'cancelled')
     ORDER BY o.created_at DESC LIMIT 1;
    IF v_cash_op IS NOT NULL AND (p_op IS NULL OR p_op = v_cash_op) THEN
      SELECT * INTO v_cb FROM remittance_beneficiaries
       WHERE operation_id = v_cash_op AND beneficiary_type = 'efectivo_usd' AND status = 'vigente' AND position = 1 LIMIT 1;
      v_cash_n := CASE WHEN NULLIF(btrim(coalesce(v_cb.name, '')), '') IS NULL THEN v_n END;
      v_cash_p := CASE WHEN NULLIF(btrim(coalesce(v_cb.phone, '')), '') IS NULL THEN NULLIF(btrim(coalesce(p_celular, '')), '') END;
      v_cash_r := crm_registrar_datos_entrega_efectivo(p_conv, v_cash_p, NULL, NULL, v_cash_n, NULL, NULL);
      -- (404) The cash writer refuses before writing (foreign resolved service): surface its message,
      -- never a 'FALTA ...' report about data that was not saved.
      IF v_cash_r ? 'ok' AND coalesce((v_cash_r ->> 'ok')::boolean, true) IS FALSE THEN
        RETURN QUERY SELECT v_cash_op,
          coalesce(nullif(v_cash_r ->> 'mensaje', ''),
                   'No se guardaron datos de entrega en efectivo: el servicio resuelto de esta conversacion no es efectivo.')::text;
        RETURN;
      END IF;
      v_cash_saved := ARRAY[]::text[]; v_cash_falta := ARRAY[]::text[];
      IF v_cash_n IS NOT NULL THEN v_cash_saved := v_cash_saved || ('nombre ' || v_cash_n); END IF;
      IF v_cash_p IS NOT NULL THEN v_cash_saved := v_cash_saved || ('celular ' || v_cash_p); END IF;
      IF NULLIF(v_cash_r->>'name', '') IS NULL THEN v_cash_falta := v_cash_falta || 'nombre'::text; END IF;
      IF NULLIF(v_cash_r->>'phone', '') IS NULL THEN v_cash_falta := v_cash_falta || 'telefono'::text; END IF;
      IF NULLIF(v_cash_r->>'address', '') IS NULL THEN v_cash_falta := v_cash_falta || 'direccion'::text; END IF;
      IF NULLIF(v_cash_r->>'id_photo_wamid', '') IS NULL THEN v_cash_falta := v_cash_falta || 'foto del carnet'::text; END IF;
      RETURN QUERY SELECT v_cash_op, ('ES UN ENVIO EN EFECTIVO (entrega en USD), no por tarjeta. '
        || CASE WHEN cardinality(v_cash_saved) > 0 THEN 'Guardado: ' || array_to_string(v_cash_saved, ', ') || '. '
                ELSE 'No hubo nada nuevo que guardar: esos datos ya estaban. ' END
        || 'FALTA para el efectivo: ' || CASE WHEN cardinality(v_cash_falta) > 0 THEN array_to_string(v_cash_falta, ', ') ELSE 'nada, ya esta completo' END
        || '. NO pidas tarjeta: es entrega en efectivo.')::text;
      RETURN;
    END IF;
  END IF;
  IF v_t = '!' OR v_c = '!' THEN
    RETURN QUERY SELECT NULL::uuid, ('ERROR: no se guardo nada. ' ||
      CASE WHEN v_t = '!' THEN 'La tarjeta tiene que tener 16 digitos. ' ELSE '' END ||
      CASE WHEN v_c = '!' THEN 'El celular cubano son 8 digitos y empieza por 5 o por 63. ' ELSE '' END ||
      'Pidele al cliente ese dato otra vez, con naturalidad.')::text;
    RETURN;
  END IF;
  IF v_t IS NULL AND v_c IS NULL AND v_n IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, 'sin cambios: no llego ningun dato'::text; RETURN;
  END IF;
  -- (284) The bot may name the operation: it must be an open one of this conversation.
  IF p_op IS NOT NULL AND NOT EXISTS (SELECT 1 FROM remittance_operations o
                                       WHERE o.id = p_op AND o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')) THEN
    RETURN QUERY SELECT NULL::uuid, 'NO SE GUARDO NADA: esa operacion no es de esta conversacion o ya no esta abierta. Revisa cual es el envio y vuelve a llamar.'::text;
    RETURN;
  END IF;

  -- (284) CORRECTION of one recipient, by position and / or type: name, card or phone of THAT recipient; the others are untouched.
  IF p_posicion IS NOT NULL OR v_tipo <> '' THEN
    v_fam := CASE v_tipo
               WHEN '' THEN NULL
               WHEN 'tarjeta' THEN ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution']
               WHEN 'cup' THEN ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution']
               WHEN 'cuban_card' THEN ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution']
               WHEN 'clasica' THEN ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution']
               WHEN 'tropical' THEN ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution']
               WHEN 'zelle' THEN ARRAY['zelle']
               WHEN 'efectivo' THEN ARRAY['efectivo_usd']
               WHEN 'efectivo_usd' THEN ARRAY['efectivo_usd']
               WHEN 'recarga' THEN ARRAY['recarga']
               WHEN 'mexico' THEN ARRAY['mexico_cuenta', 'mexico_retiro']
               ELSE ARRAY[]::text[] END;
    IF v_fam IS NOT NULL AND cardinality(v_fam) = 0 THEN
      RETURN QUERY SELECT NULL::uuid, 'NO SE GUARDO NADA: el tipo debe ser tarjeta, zelle, efectivo, recarga o mexico.'::text; RETURN;
    END IF;
    -- the operation: the one named, else the single open one that has recipients of that kind (no hand-over to a person here: the bot is asked)
    IF p_op IS NOT NULL THEN
      v_opx := p_op;
    ELSE
      SELECT coalesce(array_agg(DISTINCT o.id), ARRAY[]::uuid[]) INTO v_cands
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
         AND EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = o.id AND b.status = 'vigente'
                        AND (v_fam IS NULL OR b.beneficiary_type = ANY (v_fam)));
      IF cardinality(v_cands) = 0 THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: no hay un destinatario' || CASE WHEN v_tipo <> '' THEN ' de tipo ' || v_tipo ELSE '' END
                                          || CASE WHEN p_posicion IS NOT NULL THEN ' en la posicion ' || p_posicion ELSE '' END || ' en un envio abierto que corregir.')::text; RETURN;
      ELSIF cardinality(v_cands) > 1 THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: hay ' || cardinality(v_cands) || ' envios abiertos con ese destinatario. Indica a cual (operacion) se refiere el cliente.')::text; RETURN;
      END IF;
      v_opx := v_cands[1];
    END IF;
    INSERT INTO tool_execution_log (idempotency_key, tool_name, execution_id, conversation_id, operation_id, arguments)
    VALUES (coalesce(p_exec, '') || ':' || p_tool || ':' || md5(jsonb_build_array(p_nombre, p_tarjeta, p_celular, p_posicion, p_tipo)::text), p_tool, p_exec, p_conv, v_opx,
            jsonb_build_array(p_nombre, p_tarjeta, p_celular, p_posicion, p_tipo))
    ON CONFLICT (idempotency_key) DO NOTHING;
    SELECT * INTO v_op_row FROM remittance_operations WHERE id = v_opx FOR UPDATE;
    IF coalesce(v_op_row.admin_locked_fields, '{}'::jsonb) ? 'beneficiaries' THEN
      RETURN QUERY SELECT NULL::uuid, 'NO SE GUARDO NADA: los destinatarios de este envio los fijo una persona desde el panel; un companero lo revisa.'::text; RETURN;
    END IF;
    SELECT coalesce(array_agg(b.id ORDER BY b.position, b.id), ARRAY[]::uuid[]),
           string_agg(b.position || ') ' || coalesce(b.name, '(sin nombre)')
                      || CASE WHEN b.card_number IS NOT NULL THEN ' / tarjeta ' || b.card_number ELSE '' END
                      || CASE WHEN b.zelle_account IS NOT NULL THEN ' / ' || b.zelle_account ELSE '' END
                      || CASE WHEN b.phone IS NOT NULL THEN ' / cel ' || b.phone ELSE '' END, '; ' ORDER BY b.position, b.id)
      INTO v_ids, v_lista
      FROM remittance_beneficiaries b
     WHERE b.operation_id = v_opx AND b.status = 'vigente' AND (v_fam IS NULL OR b.beneficiary_type = ANY (v_fam));
    v_nn := cardinality(v_ids);
    IF v_nn = 0 THEN
      RETURN QUERY SELECT NULL::uuid, 'NO SE GUARDO NADA: ese envio no tiene destinatarios' || CASE WHEN v_tipo <> '' THEN ' de tipo ' || v_tipo ELSE '' END || ' que corregir.'::text; RETURN;
    END IF;
    IF p_posicion IS NOT NULL THEN
      SELECT * INTO v_pick FROM remittance_beneficiaries b
       WHERE b.id = ANY (v_ids) AND b.position = p_posicion ORDER BY b.id LIMIT 1;
      IF NOT FOUND THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: no hay un destinatario en la posicion ' || p_posicion || '. Hay ' || v_nn || ': ' || v_lista || '. Preguntale al cliente cual es.')::text; RETURN;
      END IF;
    ELSIF v_nn = 1 THEN
      SELECT * INTO v_pick FROM remittance_beneficiaries b WHERE b.id = v_ids[1];
    ELSE
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: hay ' || v_nn || ' destinatarios ' || CASE WHEN v_tipo <> '' THEN 'de ese tipo ' ELSE '' END || '(' || v_lista || '). Indica la posicion del que se corrige, o preguntale al cliente cual es.')::text; RETURN;
    END IF;
    IF (v_t IS NOT NULL OR v_c IS NOT NULL) AND NOT (v_pick.beneficiary_type = ANY (ARRAY['cuban_card', 'clasica', 'tropical', 'multiple_distribution'])) THEN
      v_tool_otro := CASE v_pick.beneficiary_type WHEN 'zelle' THEN 'registrar_beneficiario_zelle' WHEN 'efectivo_usd' THEN 'registrar_datos_entrega_efectivo'
                                                   WHEN 'recarga' THEN 'registrar_numeros_recarga' ELSE 'registrar_destinatario_mexico' END;
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: ese destinatario es ' || v_pick.beneficiary_type || ' y no tiene tarjeta ni celular de tarjeta: su cuenta o numero se corrige con ' || v_tool_otro || '. Aqui solo se corrige el nombre.')::text; RETURN;
    END IF;
    v_n2 := coalesce(v_n, v_pick.name); v_card2 := coalesce(v_t, v_pick.card_number); v_phone2 := coalesce(v_c, v_pick.phone);
    IF v_n2 IS NOT DISTINCT FROM v_pick.name AND v_card2 IS NOT DISTINCT FROM v_pick.card_number AND v_phone2 IS NOT DISTINCT FROM v_pick.phone THEN
      RETURN QUERY SELECT v_opx, ('sin cambios: el destinatario ' || v_pick.position || ' ya tenia esos datos. Destinatarios: ' || v_lista)::text; RETURN;
    END IF;
    IF v_card2 IS DISTINCT FROM v_pick.card_number AND EXISTS (SELECT 1 FROM remittance_beneficiaries b
                                                            WHERE b.operation_id = v_opx AND b.status = 'vigente' AND b.id <> v_pick.id AND b.card_number = v_card2) THEN
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: esa tarjeta ya es de otro destinatario de este envio (' || v_lista || ').')::text; RETURN;
    END IF;
    IF v_n2 IS DISTINCT FROM v_pick.name THEN v_cambios := v_cambios || ('nombre ' || coalesce(v_n2, '(vacio)')); END IF;
    IF v_card2 IS DISTINCT FROM v_pick.card_number THEN v_cambios := v_cambios || ('tarjeta ' || coalesce(v_card2, '(vacia)')); END IF;
    IF v_phone2 IS DISTINCT FROM v_pick.phone THEN v_cambios := v_cambios || ('celular ' || coalesce(v_phone2, '(vacio)')); END IF;
    UPDATE remittance_beneficiaries SET name = v_n2, card_number = v_card2, phone = v_phone2 WHERE id = v_pick.id;
    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
    VALUES (v_op_row.account_id, 'remittance_beneficiaries', v_pick.id, 'recipient', 'agent_beneficiary_corrected',
            'agent:' || p_tool || ' n8n:' || coalesce(nullif(btrim(p_exec), ''), 'unknown'), 'the customer corrected a recipient',
            jsonb_build_object('name', v_pick.name, 'card_number', v_pick.card_number, 'phone', v_pick.phone, 'position', v_pick.position),
            jsonb_build_object('name', v_n2, 'card_number', v_card2, 'phone', v_phone2, 'position', v_pick.position));
    SELECT string_agg(b.position || ') ' || coalesce(b.name, '(sin nombre)')
                      || CASE WHEN b.card_number IS NOT NULL THEN ' / tarjeta ' || b.card_number ELSE '' END
                      || CASE WHEN b.zelle_account IS NOT NULL THEN ' / ' || b.zelle_account ELSE '' END
                      || CASE WHEN b.phone IS NOT NULL THEN ' / cel ' || b.phone ELSE '' END, '; ' ORDER BY b.position, b.id)
      INTO v_lista
      FROM remittance_beneficiaries b WHERE b.operation_id = v_opx AND b.status = 'vigente' AND (v_fam IS NULL OR b.beneficiary_type = ANY (v_fam));
    RETURN QUERY SELECT v_opx, ('corregido (destinatario ' || v_pick.position || ' de ' || v_nn || '): ' || array_to_string(v_cambios, ', ') || '. Destinatarios ahora: ' || v_lista)::text;
    RETURN;
  END IF;
  SELECT * INTO v_r FROM cerebro_resolver_para_guardar(p_conv, p_tool, p_exec,
                                                        jsonb_build_array(p_nombre, p_tarjeta, p_celular), p_op);
  IF v_r.o_ambigua THEN
    RETURN QUERY SELECT NULL::uuid, 'NO SE REGISTRO NADA. Hay varios envios abiertos y la conversacion ya paso a una persona del equipo. Dile al cliente que un companero le atiende enseguida. No confirmes ningun dato.'::text;
    RETURN;
  END IF;

  -- (360) Nothing open and nothing declared: a send completed within the window is not reopened by a recipient write.
  IF v_r.o_op IS NULL THEN
    v_guardia := cerebro_guardia_envio_nuevo(p_conv, ARRAY[v_t], ARRAY[v_c], ARRAY[]::text[]);
    IF v_guardia IS NOT NULL THEN
      RETURN QUERY SELECT NULL::uuid, v_guardia; RETURN;
    END IF;
  END IF;

  -- (184) A vigente reparto (2-3 card slots) is never replaced by a single beneficiary: the data
  -- completes the reparto slot it belongs to, or the bot is sent to the reparto tool.
  SELECT count(*), max(b.position) FILTER (WHERE b.card_number = v_t),
         min(b.position) FILTER (WHERE b.phone IS NULL),
         string_agg(coalesce(b.card_number, '(sin tarjeta)'), ', ' ORDER BY b.position)
    INTO v_slots, v_k, v_libre, v_tarjetas
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_r.o_op AND b.status = 'vigente'
     AND b.beneficiary_type IN ('multiple_distribution', 'clasica', 'tropical') AND b.position BETWEEN 1 AND 3;
  IF v_slots >= 2 THEN
    IF v_t IS NULL AND v_c IS NOT NULL THEN
      v_k := v_libre;   -- D1: a lone phone completes the first card still without one
    END IF;
    IF v_k IS NULL THEN
      -- a card not in the reparto, a phone when every slot has one, or a name alone (no name per slot)
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: este envio es un REPARTO entre ' || v_slots
        || ' tarjetas (' || v_tarjetas || ')'
        || CASE WHEN v_t IS NOT NULL THEN ' y la tarjeta ' || v_t || ' no esta en el reparto'
                WHEN v_c IS NOT NULL THEN ' y todas ya tienen celular' ELSE '' END
        || '. Usa registrar_reparto_multiple, por posicion. Si no esta claro a que tarjeta va el dato, o si el'
        || ' cliente cambio de idea, preguntaselo con naturalidad.')::text;
      RETURN;
    END IF;
    RETURN QUERY SELECT * FROM cerebro_guardar_reparto(p_conv,
      CASE WHEN v_k = 1 THEN coalesce(v_t, '') ELSE '' END, CASE WHEN v_k = 1 THEN coalesce(v_c, '') ELSE '' END, '',
      CASE WHEN v_k = 2 THEN coalesce(v_t, '') ELSE '' END, CASE WHEN v_k = 2 THEN coalesce(v_c, '') ELSE '' END, '',
      CASE WHEN v_k = 3 THEN coalesce(v_t, '') ELSE '' END, CASE WHEN v_k = 3 THEN coalesce(v_c, '') ELSE '' END, '',
      p_exec, v_r.o_op, p_tool);
    RETURN;
  END IF;

  SELECT b.card_number, b.phone, b.name INTO v_cur
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_r.o_op AND b.status = 'vigente' AND b.beneficiary_type = 'cuban_card'
   ORDER BY b.block_index DESC LIMIT 1;

  -- D1: a different card starts without a phone; otherwise the given fields patch the saved ones.
  IF v_t IS NOT NULL AND v_cur.card_number IS NOT NULL AND v_t <> v_cur.card_number THEN
    v_card := v_t; v_phone := v_c; v_name := v_n;
  ELSE
    v_card := coalesce(v_t, v_cur.card_number);
    v_phone := coalesce(v_c, v_cur.phone);
    v_name := coalesce(v_n, v_cur.name);
  END IF;
  v_falta := concat_ws(' y ', CASE WHEN v_card IS NULL THEN 'la tarjeta' END, CASE WHEN v_phone IS NULL THEN 'el celular' END);

  IF v_card IS NOT DISTINCT FROM v_cur.card_number AND v_phone IS NOT DISTINCT FROM v_cur.phone
     AND v_name IS NOT DISTINCT FROM v_cur.name THEN
    RETURN QUERY SELECT NULL::uuid, ('sin cambios: esos datos ya estaban guardados'
      || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta ELSE '' END)::text;
    RETURN;
  END IF;

  SELECT EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = v_r.o_op) INTO v_tiene;
  v_deal := cerebro_escribir_bloque_beneficiario(p_conv, v_r.o_op,
      CASE WHEN v_tiene THEN 'BENEFICIARIO ACTUALIZADO - reemplaza al anterior' ELSE 'BENEFICIARIO' END
      || CASE WHEN v_name IS NOT NULL THEN ' (' || v_name || ')' ELSE '' END
      || E'\nTarjeta: ' || coalesce(v_card, '-') || E'\nCelular: ' || coalesce(v_phone, '-'));
  RETURN QUERY SELECT v_deal, ('guardado: tarjeta ' || coalesce(v_card, '(falta)') || ', celular ' || coalesce(v_phone, '(falta)')
    || CASE WHEN v_name IS NOT NULL THEN ', nombre ' || v_name ELSE '' END
    || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta || '. Pideselo al cliente.' ELSE '. Completo.' END
    || CASE WHEN _cerebro_envio_abierto_ahora(v_deal) THEN ' SE ABRIO UN ENVIO NUEVO para estos datos, a la espera de su deposito (queda auditado).' ELSE '' END)::text;
  EXCEPTION WHEN OTHERS THEN
    -- (404) A gate rejection is a normal answer, never a DB error at the tool node.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN QUERY SELECT NULL::uuid,
        ('no se guardo el destinatario: el servicio ya resuelto de esta conversacion es otro (' ||
         substr(SQLERRM, length('servicio_gate:') + 1) || '). Una persona lo revisa.')::text;
      RETURN;
    END IF;
    RAISE;
  END;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_guardar_beneficiario_mexico: live body plus the servicio_gate
-- JSON mapping (ok=false / mensaje).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_guardar_beneficiario_mexico(p_conv uuid, p_tipo text, p_clabe text, p_banco text, p_nombre text, p_telefono text, p_exec text, p_posicion integer DEFAULT NULL::integer, p_agregar boolean DEFAULT false, p_monto numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tipo   text := lower(btrim(coalesce(p_tipo, '')));
  v_exec   text := nullif(btrim(coalesce(p_exec, '')), '');
  -- The tool passes its own name and the execution in p_exec: 'agent:<tool> n8n:<execution>'. No prefix = the default tool.
  v_actor  text;
  v_op     record;
  v_nombre text := nullif(btrim(coalesce(p_nombre, '')), '');
  v_banco  text := nullif(btrim(coalesce(p_banco, '')), '');
  v_clabe  text;
  v_tel    text := nullif(regexp_replace(coalesce(p_telefono, ''), '[^0-9]', '', 'g'), '');
  v_ex     remittance_beneficiaries%ROWTYPE;
  v_id     uuid;
  v_pos    int;
  v_block  int;
  v_lock   jsonb;
  v_cnt    int;
  v_k      int;
  v_slot   uuid[];
  v_monto  numeric;
  v_msg    text;
  v_lista  text;
  v_otro   int;
  v_usa_slot boolean := false;
BEGIN
  BEGIN
  v_actor := CASE WHEN v_exec LIKE 'agent:%' THEN split_part(v_exec, ' ', 1) ELSE 'agent:registrar_destinatario_mexico' END;

  IF v_tipo NOT IN ('mexico_cuenta', 'mexico_retiro') THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'El tipo de destinatario debe ser mexico_cuenta (cuenta bancaria) o mexico_retiro (retiro sin tarjeta en Bancoppel o BBVA).');
  END IF;
  IF p_monto IS NOT NULL AND p_monto <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'El monto de ese destinatario tiene que ser mayor que 0. No se guardo nada.');
  END IF;

  SELECT o.id, o.account_id, o.delivery_method, o.admin_locked_fields INTO v_op
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.service_type = 'mexico' AND o.status NOT IN ('completed', 'cancelled')
   ORDER BY o.created_at DESC LIMIT 1
   FOR UPDATE;
  IF v_op.id IS NULL THEN
    -- (275) The agent declared mexico and nothing is open yet: the declared operation opens now (0 GYD, awaiting its deposit).
    IF _cerebro_operacion_declarada(p_conv, 'mexico', v_actor) IS NOT NULL THEN
      SELECT o.id, o.account_id, o.delivery_method, o.admin_locked_fields INTO v_op
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.service_type = 'mexico' AND o.status NOT IN ('completed', 'cancelled')
       ORDER BY o.created_at DESC LIMIT 1
       FOR UPDATE;
    END IF;
  END IF;
  IF v_op.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'No hay un envio a Mexico abierto en esta conversacion: no se guardo el destinatario. Primero hay que declarar el servicio mexico o registrar el deposito.');
  END IF;

  -- (290) The recipients in force, in slot order, and which slot this call is about.
  SELECT coalesce(array_agg(b.id ORDER BY b.position, b.block_index, b.created_at), ARRAY[]::uuid[]) INTO v_slot
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type IN ('mexico_cuenta', 'mexico_retiro');
  v_cnt := coalesce(array_length(v_slot, 1), 0);

  IF v_tipo = 'mexico_cuenta' THEN
    v_clabe := nullif(regexp_replace(coalesce(p_clabe, ''), '[ -]', '', 'g'), '');
  END IF;

  -- Same CLABE (or the same withdrawal receiver and phone) already current: that slot.
  IF v_tipo = 'mexico_cuenta' AND v_clabe IS NOT NULL THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b
     WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.clabe = v_clabe LIMIT 1;
  ELSIF v_tipo = 'mexico_retiro' AND v_tel IS NOT NULL THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b
     WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type = 'mexico_retiro'
       AND b.phone = v_tel AND lower(b.bank_name) = lower(coalesce(v_banco, '')) LIMIT 1;
  END IF;

  IF p_posicion IS NOT NULL AND NOT coalesce(p_agregar, false) THEN
    IF p_posicion < 1 OR p_posicion > v_cnt + 1 THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'NO SE GUARDO NADA: la posicion ' || p_posicion || ' no existe. Hay ' || v_cnt || ' destinatario(s) de Mexico: usa una posicion de 1 a '
                   || (v_cnt + 1) || ' (' || (v_cnt + 1) || ' es para sumar uno nuevo).');
    END IF;
    v_k := p_posicion;
    IF v_ex.id IS NOT NULL AND v_k <= v_cnt AND v_ex.id <> v_slot[v_k] THEN
      SELECT i INTO v_otro FROM generate_subscripts(v_slot, 1) AS i WHERE v_slot[i] = v_ex.id;
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'NO SE GUARDO NADA: esa cuenta ya es la del destinatario ' || v_otro || ' y no puedes ponerla tambien en la posicion ' || v_k
                   || '. Si solo cambias su monto, llama con posicion=' || v_otro || '.');
    END IF;
  ELSIF v_ex.id IS NOT NULL THEN
    SELECT i INTO v_k FROM generate_subscripts(v_slot, 1) AS i WHERE v_slot[i] = v_ex.id;
  ELSE
    v_k := v_cnt + 1;
  END IF;

  -- The slot being corrected: what the call does not send is taken from it (same kind of recipient only).
  IF v_k <= v_cnt THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b WHERE b.id = v_slot[v_k];
    IF p_posicion IS NOT NULL AND v_ex.beneficiary_type = v_tipo THEN
      v_nombre := coalesce(v_nombre, v_ex.name);
      v_banco  := coalesce(v_banco, v_ex.bank_name);
      v_tel    := coalesce(v_tel, v_ex.phone);
      IF v_tipo = 'mexico_cuenta' THEN v_clabe := coalesce(v_clabe, v_ex.clabe); END IF;
    END IF;
  ELSE
    v_ex := NULL;
  END IF;

  IF v_nombre IS NULL AND v_tipo = 'mexico_cuenta' THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'Falta el nombre completo del titular de la cuenta.');
  END IF;
  IF v_tel IS NOT NULL AND v_tel !~ '^[0-9]{8,15}$' THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'El telefono no es valido: debe tener entre 8 y 15 digitos.');
  END IF;

  IF v_tipo = 'mexico_cuenta' THEN
    v_clabe := coalesce(v_clabe, '');
    IF v_clabe !~ '^[0-9]{18}$' THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'La CLABE debe tener exactamente 18 digitos (tiene ' || length(v_clabe) || '). Pidesela de nuevo al cliente, no la adivines.');
    END IF;
    IF v_banco IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'Falta el banco de la cuenta (por ejemplo Banco Azteca o Mercado Pago).');
    END IF;
  ELSE
    v_clabe := NULL;
    v_banco := CASE lower(coalesce(v_banco, '')) WHEN 'coppel' THEN 'Bancoppel' WHEN 'bancopel' THEN 'Bancoppel' WHEN 'bancoppel' THEN 'Bancoppel' WHEN 'bbva' THEN 'BBVA' END;
    IF v_banco IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'El retiro sin tarjeta solo se hace en Bancoppel o BBVA: pregunta cual prefiere el cliente.');
    END IF;
  END IF;

  -- (290) The amount belongs to the slot (what that person receives): kept when the call has none. The sum of all amounts fits the operation's USD.
  v_monto := coalesce(p_monto, CASE WHEN v_ex.id IS NOT NULL AND v_ex.currency = 'USD' THEN v_ex.amount END);
  IF p_monto IS NOT NULL THEN
    v_msg := _cerebro_mexico_tope_usd(v_op.id, v_ex.id, p_monto);
    IF v_msg IS NOT NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', v_msg);
    END IF;
  END IF;

  IF v_ex.id IS NOT NULL THEN
    UPDATE remittance_beneficiaries
       SET beneficiary_type = v_tipo, name = v_nombre, bank_name = v_banco, phone = v_tel, clabe = v_clabe,
           amount = v_monto, currency = CASE WHEN v_monto IS NULL THEN currency ELSE 'USD' END,
           amount_origin = CASE WHEN p_monto IS NOT NULL THEN 'manual' ELSE amount_origin END
     WHERE id = v_ex.id;
    v_id := v_ex.id;
  ELSE
    SELECT coalesce(max(position), 0) + 1 INTO v_pos FROM remittance_beneficiaries WHERE operation_id = v_op.id AND status = 'vigente';
    SELECT coalesce(max(block_index), 0) + 1 INTO v_block FROM remittance_beneficiaries WHERE operation_id = v_op.id;
    INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, phone, clabe, bank_name, amount, currency, amount_origin,
                                          position, block_index, source, status)
    VALUES (v_op.id, v_tipo, v_nombre, v_tel, v_clabe, v_banco, v_monto, CASE WHEN v_monto IS NOT NULL THEN 'USD' END,
            CASE WHEN v_monto IS NOT NULL THEN 'manual' END, v_pos, v_block, 'agente', 'vigente')
    RETURNING id INTO v_id;
    v_cnt := v_cnt + 1;
    v_k := v_cnt;
  END IF;

  -- The rail of the operation: where the money goes (a lock a person put on it stays). Automation (the notes parser)
  -- must not replace what the agent saved, so the recipients are locked like any recipient written on purpose.
  v_lock := coalesce(v_op.admin_locked_fields, '{}'::jsonb);
  IF NOT (v_lock ? 'delivery_method') OR coalesce(v_lock #>> '{delivery_method,by}', '') LIKE 'automation:%'
     OR coalesce(v_lock #>> '{delivery_method,by}', '') LIKE 'agent:%' THEN
    UPDATE remittance_operations
       SET admin_locked_fields = coalesce(admin_locked_fields, '{}'::jsonb) - 'delivery_method'
     WHERE id = v_op.id AND admin_locked_fields ? 'delivery_method';
    UPDATE remittance_operations SET delivery_method = v_tipo WHERE id = v_op.id AND delivery_method IS DISTINCT FROM v_tipo;
  END IF;
  UPDATE remittance_operations
     SET admin_locked_fields = coalesce(admin_locked_fields, '{}'::jsonb)
         || jsonb_build_object('beneficiaries', jsonb_build_object('by', v_actor, 'at', now()))
   WHERE id = v_op.id;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_op.account_id, 'remittance_beneficiaries', v_id, 'beneficiary_type,name,phone,clabe,bank_name,amount,currency',
          'agent_mexico_recipient_registered', v_actor,
          CASE WHEN v_exec IS NOT NULL THEN left(v_exec, 200) END, NULL,
          jsonb_build_object('tipo', v_tipo, 'banco', v_banco, 'deduplicado', v_ex.id IS NOT NULL, 'posicion', v_k, 'monto_usd', v_monto));

  -- The recipients now, with their amounts (shown when there are several or an amount).
  SELECT string_agg(r.n || ') ' || r.name || ' / ' || coalesce(r.bank_name, '') || CASE WHEN r.amount IS NOT NULL THEN ' / ' || trim_scale(r.amount)::text || ' USD' ELSE '' END,
                    '; ' ORDER BY r.n)
    INTO v_lista
    FROM (SELECT row_number() OVER (ORDER BY b.position, b.block_index, b.created_at) AS n, b.name, b.bank_name, b.amount
            FROM remittance_beneficiaries b
           WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type IN ('mexico_cuenta', 'mexico_retiro')) r;

  RETURN jsonb_build_object('ok', true, 'beneficiary_id', v_id,
    'mensaje', CASE WHEN v_ex.id IS NOT NULL THEN 'Ese destinatario ya estaba guardado; se actualizaron sus datos.' ELSE 'Destinatario guardado.' END
      || CASE WHEN v_monto IS NOT NULL THEN ' Monto de este destinatario: ' || trim_scale(v_monto)::text || ' USD.' ELSE '' END
      || CASE WHEN crm_beneficiarios_completos(v_op.id) THEN ' Los datos del destinatario estan completos.'
              ELSE ' Aun faltan datos de algun destinatario.' END
      || CASE WHEN v_cnt > 1 OR v_monto IS NOT NULL THEN ' Destinatarios de Mexico ahora: ' || v_lista || '.' ELSE '' END);
  EXCEPTION WHEN OTHERS THEN
    -- (404) A gate rejection is a normal answer, never a DB error at the tool node.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', ('No se guardo el destinatario: el servicio ya resuelto de esta conversacion es otro (' ||
                    substr(SQLERRM, length('servicio_gate:') + 1) || '). Una persona lo revisa.'));
    END IF;
    RAISE;
  END;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_guardar_reparto: live body plus the servicio_gate text mapping.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_guardar_reparto(p_conv uuid, p_t1 text, p_c1 text, p_m1 text, p_t2 text, p_c2 text, p_m2 text, p_t3 text, p_c3 text, p_m3 text, p_exec text, p_op uuid DEFAULT NULL::uuid, p_tool text DEFAULT 'registrar_reparto_multiple'::text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t text[] := ARRAY[cerebro_norm_tarjeta(p_t1), cerebro_norm_tarjeta(p_t2), cerebro_norm_tarjeta(p_t3)];
  v_c text[] := ARRAY[cerebro_norm_celular_cu(p_c1), cerebro_norm_celular_cu(p_c2), cerebro_norm_celular_cu(p_c3)];
  v_m text[] := ARRAY[NULLIF(btrim(coalesce(p_m1, '')), ''), NULLIF(btrim(coalesce(p_m2, '')), ''), NULLIF(btrim(coalesce(p_m3, '')), '')];
  v_pend text;
  v_r record; v_tiene boolean; v_deal uuid;
  v_ct text[] := ARRAY[NULL, NULL, NULL]; v_cc text[] := ARRAY[NULL, NULL, NULL];
  v_ca text[] := ARRAY[NULL, NULL, NULL];   -- saved share, as written in the block ("15000 CUP", "30 USD Clasica", "- USD Clasica")
  v_nt text[]; v_nc text[]; v_na text[];
  v_k int; v_num text; v_riel text; v_err text := '';
  v_lineas text := ''; v_resumen text := ''; v_falta text := ''; v_cambio boolean := false;
  v_b record;
  -- (358) guard against the verified deposit
  v_dsp record; v_nuevo boolean; v_slots int := 0; v_con int := 0; v_ncup int := 0; v_nusd int := 0;
  v_amt numeric; v_sum_gyd numeric := 0; v_sum_cup numeric := 0; v_sum_usd numeric := 0; v_tol numeric; v_rem numeric;
  v_suman text; v_aviso text := ''; v_s record;
  v_guardia text;
  -- (366) collapse of a reparto to the one person the call names
  v_men int := 0; v_k0 int; v_suma numeric := 0; v_otros int := 0; v_cup boolean := true;
BEGIN
  BEGIN
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] = '!' THEN v_err := v_err || 'La tarjeta ' || v_k || ' tiene que tener 16 digitos. '; END IF;
    IF v_c[v_k] = '!' THEN v_err := v_err || 'El celular ' || v_k || ' no es un celular cubano (8 digitos, empieza por 5 o 63). '; END IF;
  END LOOP;
  -- Shares: "45000 CUP" (CUP card), "30 USD clasica|tropical"; a bare USD amount takes the rail
  -- the customer named (cerebro_destino_pendiente) or is refused; a bare number is CUP. (174)
  SELECT CASE dp.tipo WHEN 'clasica' THEN 'Clasica' WHEN 'tropical' THEN 'Tropical' END INTO v_pend
    FROM cerebro_destino_pendiente dp WHERE dp.conversation_id = p_conv AND dp.actualizado > now() - interval '24 hours';
  v_na := ARRAY[NULL, NULL, NULL];
  FOR v_k IN 1..3 LOOP
    CONTINUE WHEN v_m[v_k] IS NULL;
    v_num := NULLIF(regexp_replace(v_m[v_k], '[^0-9]', '', 'g'), '');
    v_riel := CASE WHEN v_m[v_k] ~* 'tropical' THEN 'Tropical' WHEN v_m[v_k] ~* 'cl[aá]sica' THEN 'Clasica'
                   WHEN v_m[v_k] ~* '(usd|d[oó]lar)' THEN coalesce(v_pend, '?') END;
    IF v_riel = '?' THEN
      v_err := v_err || 'El monto ' || v_k || ' esta en dolares pero no dice si es tarjeta Clasica o Tropical: preguntaselo al cliente. ';
    ELSIF v_riel IS NOT NULL THEN
      v_na[v_k] := coalesce(v_num, '-') || ' USD ' || v_riel;
    ELSIF v_num IS NOT NULL THEN
      v_na[v_k] := v_num || ' CUP';
    END IF;
  END LOOP;
  IF v_err <> '' THEN
    RETURN QUERY SELECT NULL::uuid, ('ERROR: no se guardo nada. ' || v_err || 'Pide el dato que falta con naturalidad.')::text;
    RETURN;
  END IF;
  IF (SELECT bool_and(x IS NULL) FROM unnest(v_t || v_c || v_na) x) THEN
    RETURN QUERY SELECT NULL::uuid, 'sin cambios: no llego ningun dato'::text; RETURN;
  END IF;

  -- (184) cerebro_guardar_beneficiario patches a slot of the reparto of the operation it resolved.
  SELECT * INTO v_r FROM cerebro_resolver_para_guardar(p_conv, p_tool, p_exec,
                                                        jsonb_build_array(p_t1, p_c1, p_m1, p_t2, p_c2, p_m2, p_t3, p_c3, p_m3), p_op);
  IF v_r.o_ambigua THEN
    RETURN QUERY SELECT NULL::uuid, 'NO SE REGISTRO NADA. Hay varios envios abiertos y la conversacion ya paso a una persona del equipo. Dile al cliente que un companero le atiende enseguida. No confirmes ningun dato.'::text;
    RETURN;
  END IF;

  -- (360) Nothing open and nothing declared: a send completed within the window is not reopened by a recipient write.
  IF v_r.o_op IS NULL THEN
    v_guardia := cerebro_guardia_envio_nuevo(p_conv, ARRAY[v_t[1], v_t[2], v_t[3]], ARRAY[v_c[1], v_c[2], v_c[3]], ARRAY[]::text[]);
    IF v_guardia IS NOT NULL THEN
      RETURN QUERY SELECT NULL::uuid, v_guardia; RETURN;
    END IF;
  END IF;

  -- The reparto saved now, slot by slot.
  FOR v_b IN
    SELECT b.position, b.card_number, b.phone, b.amount, b.currency, b.beneficiary_type
      FROM remittance_beneficiaries b
     WHERE b.operation_id = v_r.o_op AND b.status = 'vigente'
       AND b.beneficiary_type IN ('multiple_distribution', 'clasica', 'tropical') AND b.position BETWEEN 1 AND 3
  LOOP
    v_ct[v_b.position] := v_b.card_number; v_cc[v_b.position] := v_b.phone;
    v_ca[v_b.position] := CASE WHEN v_b.beneficiary_type IN ('clasica', 'tropical')
                               THEN coalesce(trim(to_char(v_b.amount, 'FM999999999')), '-') || ' USD ' || initcap(v_b.beneficiary_type)
                               WHEN v_b.amount IS NOT NULL THEN trim(to_char(v_b.amount, 'FM999999999')) || ' CUP' END;
  END LOOP;

  -- (366) The call names ONE person with an amount that is a raise of what that person already had in CUP and covers
  -- the whole saved reparto (it is >= the sum of every saved amount): the customer put everything on that card, so the other
  -- saved persons are dropped instead of being carried over. Anything smaller (a partial change, a card/phone patch, the
  -- amount of a person that had none) still patches by position and keeps the persons not sent.
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] IS NOT NULL OR v_c[v_k] IS NOT NULL OR v_na[v_k] IS NOT NULL THEN v_men := v_men + 1; v_k0 := v_k; END IF;
  END LOOP;
  IF v_men = 1 AND v_na[v_k0] ~ '^[0-9]+ CUP$' AND v_ca[v_k0] ~ '^[0-9]+ CUP$' THEN
    FOR v_k IN 1..3 LOOP
      IF v_ca[v_k] IS NOT NULL THEN
        IF v_ca[v_k] ~ '^[0-9]+ CUP$' THEN v_suma := v_suma + (regexp_match(v_ca[v_k], '^[0-9]+'))[1]::numeric; ELSE v_cup := false; END IF;
        IF v_k <> v_k0 AND (regexp_match(v_ca[v_k], '^[0-9]+'))[1]::numeric > 0 THEN v_otros := v_otros + 1; END IF;
      END IF;
    END LOOP;
    IF v_cup AND v_otros > 0 AND (regexp_match(v_na[v_k0], '^[0-9]+'))[1]::numeric >= v_suma THEN
      FOR v_k IN 1..3 LOOP
        IF v_k <> v_k0 THEN v_ct[v_k] := NULL; v_cc[v_k] := NULL; v_ca[v_k] := NULL; END IF;
      END LOOP;
      v_cambio := true;
    END IF;
  END IF;

  -- (358) Is this call setting at least one amount? (decided before the merge with the saved slots)
  v_nuevo := EXISTS (SELECT 1 FROM unnest(v_na) x WHERE x ~ '^[0-9]');

  -- D1 per slot: a different card in a slot starts without phone and share; otherwise patch.
  v_nt := v_ct; v_nc := v_cc;
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] IS NOT NULL AND v_ct[v_k] IS NOT NULL AND v_t[v_k] <> v_ct[v_k] THEN
      v_nt[v_k] := v_t[v_k]; v_nc[v_k] := v_c[v_k]; v_na[v_k] := v_na[v_k];
    ELSE
      v_nt[v_k] := coalesce(v_t[v_k], v_ct[v_k]); v_nc[v_k] := coalesce(v_c[v_k], v_cc[v_k]);
      v_na[v_k] := coalesce(v_na[v_k], v_ca[v_k]);
    END IF;
    -- (366) A person with amount 0 (or none) and no card and no phone is not a recipient: never written.
    IF v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] ~ '^0+ ' THEN v_na[v_k] := NULL; END IF;
    IF v_nt[v_k] IS DISTINCT FROM v_ct[v_k] OR v_nc[v_k] IS DISTINCT FROM v_cc[v_k] OR v_na[v_k] IS DISTINCT FROM v_ca[v_k] THEN
      v_cambio := true;
    END IF;
    CONTINUE WHEN v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] IS NULL;
    v_lineas := v_lineas || E'\n' || v_k || ') Tarjeta: ' || coalesce(v_nt[v_k], '-') || ' | Celular: ' || coalesce(v_nc[v_k], '-')
                || ' | Recibe: ' || coalesce(v_na[v_k], '-');
    v_resumen := v_resumen || CASE WHEN v_resumen = '' THEN '' ELSE ' | ' END
                 || v_k || ') tarjeta ' || coalesce(v_nt[v_k], '(falta)') || ', celular ' || coalesce(v_nc[v_k], '(falta)')
                 || ', recibe ' || coalesce(replace(v_na[v_k], '- ', '(falta monto) '), '(falta)');
    v_falta := v_falta || concat_ws(', ',
                 CASE WHEN v_nt[v_k] IS NULL THEN 'la tarjeta ' || v_k END,
                 CASE WHEN v_nc[v_k] IS NULL THEN 'el celular de la tarjeta ' || v_k END,
                 CASE WHEN v_na[v_k] IS NULL OR v_na[v_k] LIKE '- %' THEN 'cuanto recibe la tarjeta ' || v_k END)
               || CASE WHEN v_nt[v_k] IS NULL OR v_nc[v_k] IS NULL OR v_na[v_k] IS NULL OR v_na[v_k] LIKE '- %' THEN '; ' ELSE '' END;
  END LOOP;
  v_falta := rtrim(v_falta, '; ');

  -- (358) The merged amounts (saved + new) cannot contradict a VERIFIED deposit. Compared in GYD with the rate the bot quotes
  -- with (CUP / gyd rate, USD * usd rate); tolerance: 1 CUP per CUP card and 1 USD per USD card (per-card rounding).
  -- Over the deposit: nothing is written. Some cards without amount: saved, the reply says what is left. Every card with
  -- amount but under the deposit: saved, but never "Completo" (the leftover is a FALTA). Unverified deposit or a call
  -- without amounts (card / phone patches): exactly the previous behavior.
  IF v_nuevo AND v_r.o_op IS NOT NULL THEN
    SELECT * INTO v_dsp FROM cerebro_reparto_disponible(v_r.o_op);
    IF v_dsp.base_gyd IS NOT NULL AND coalesce(v_dsp.tasa_cup, 0) > 0 AND coalesce(v_dsp.tasa_usd, 0) > 0 THEN
      FOR v_k IN 1..3 LOOP
        IF NOT (v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] IS NULL) THEN v_slots := v_slots + 1; END IF;
      END LOOP;
      -- (359) the arithmetic is shared with cerebro_reparto_cuadre (the conversation context): one function, one verdict
      SELECT * INTO v_s FROM cerebro_reparto_sumas(v_na, v_slots, v_dsp.base_gyd, v_dsp.tasa_cup, v_dsp.tasa_usd);
      v_con := v_s.con; v_ncup := v_s.ncup; v_nusd := v_s.nusd; v_sum_cup := v_s.sum_cup; v_sum_usd := v_s.sum_usd;
      v_sum_gyd := v_s.sum_gyd; v_tol := v_s.tol; v_rem := v_s.rem;
      v_suman := concat_ws(' + ', CASE WHEN v_ncup > 0 THEN trim_scale(v_sum_cup)::text || ' CUP' END,
                                  CASE WHEN v_nusd > 0 THEN trim_scale(v_sum_usd)::text || ' USD' END)
                 || CASE WHEN v_nusd > 0 THEN ', que equivalen a ' || trim_scale(round(v_sum_gyd))::text || ' GYD' ELSE '' END;
      IF v_s.estado = 'excede' THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: el deposito verificado de este envio es ' || trim_scale(v_dsp.base_gyd)::text
          || ' GYD = ' || trim_scale(v_dsp.total_cup)::text || ' CUP (o ' || trim_scale(v_dsp.total_usd)::text
          || ' USD en tarjeta Clasica/Tropical) y los montos de las tarjetas suman ' || v_suman
          || '. Eso es mas de lo que deposito el cliente: preguntale como quiere repartir ese total entre las tarjetas. No se cambio nada.')::text;
        RETURN;
      ELSIF v_s.estado = 'faltan_montos' THEN
        v_aviso := CASE WHEN v_rem > v_tol
          THEN ' Del deposito verificado (' || trim_scale(v_dsp.base_gyd)::text || ' GYD = ' || trim_scale(v_dsp.total_cup)::text
               || ' CUP) ya asignaste ' || v_suman || ': quedan ' || trim_scale(round(v_rem * v_dsp.tasa_cup))::text
               || ' CUP para las demas tarjetas (o unos ' || trim_scale(floor(v_rem / v_dsp.tasa_usd))::text || ' USD si alguna es Clasica/Tropical).'
          ELSE ' Los montos que ya asignaste (' || v_suman || ') cubren todo el deposito verificado (' || trim_scale(v_dsp.base_gyd)::text
               || ' GYD): no queda nada para las tarjetas sin monto; preguntale al cliente como ajusta el reparto.' END;
      ELSIF v_s.estado = 'sobra' THEN
        v_falta := concat_ws('; ', NULLIF(v_falta, ''), 'sobran ' || trim_scale(round(v_rem * v_dsp.tasa_cup))::text
          || ' CUP del deposito verificado (' || trim_scale(v_dsp.base_gyd)::text || ' GYD = ' || trim_scale(v_dsp.total_cup)::text
          || ' CUP): pide al cliente que reparta todo el deposito o que diga que hacer con ese monto');
      END IF;
    END IF;
  END IF;

  IF NOT v_cambio THEN
    RETURN QUERY SELECT NULL::uuid, ('sin cambios: ese reparto ya estaba guardado'
      || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta ELSE '' END || v_aviso)::text;
    RETURN;
  END IF;

  SELECT EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = v_r.o_op) INTO v_tiene;
  v_deal := cerebro_escribir_bloque_beneficiario(p_conv, v_r.o_op,
      CASE WHEN v_tiene THEN 'REPARTO ACTUALIZADO ENTRE VARIOS BENEFICIARIOS - reemplaza lo anterior'
           ELSE 'REPARTO ENTRE VARIOS BENEFICIARIOS' END || v_lineas);
  RETURN QUERY SELECT v_deal, ('reparto guardado: ' || v_resumen
    || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta || '. Pideselo al cliente, una pregunta por mensaje.' ELSE '. Completo.' END
    || v_aviso
    || CASE WHEN _cerebro_envio_abierto_ahora(v_deal) THEN ' SE ABRIO UN ENVIO NUEVO para estos datos, a la espera de su deposito (queda auditado).' ELSE '' END)::text;
  EXCEPTION WHEN OTHERS THEN
    -- (404) A gate rejection is a normal answer, never a DB error at the tool node.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN QUERY SELECT NULL::uuid,
        ('no se guardo el destinatario: el servicio ya resuelto de esta conversacion es otro (' ||
         substr(SQLERRM, length('servicio_gate:') + 1) || '). Una persona lo revisa.')::text;
      RETURN;
    END IF;
    RAISE;
  END;
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_guardar_zelle: live body plus the servicio_gate text mapping.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_guardar_zelle(p_conv uuid, p_nombre text, p_cuenta text, p_exec text, p_op uuid DEFAULT NULL::uuid, p_tool text DEFAULT 'registrar_beneficiario_zelle'::text, p_posicion integer DEFAULT NULL::integer, p_agregar boolean DEFAULT false, p_monto numeric DEFAULT NULL::numeric)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_a text := cerebro_norm_cuenta_zelle(p_cuenta);
  v_n text := NULLIF(btrim(coalesce(p_nombre, '')), '');
  v_r record; v_tiene boolean;
  v_names text[] := ARRAY[]::text[]; v_accts text[] := ARRAY[]::text[]; v_amts numeric[] := ARRAY[]::numeric[];
  v_cnt int := 0; v_i int; v_k int; v_hit int := NULL;
  v_cn text; v_ca text; v_cm numeric;
  v_name text; v_acc text; v_amt numeric;
  v_legacy_replace boolean := false;
  v_block text; v_lineas text := ''; v_lista text := ''; v_falta text := ''; v_deal uuid; v_b record;
  v_cambio boolean;
  v_sum numeric; v_hueco boolean; v_dep numeric; v_need numeric; v_aviso text := '';
  v_guardia text;
  v_corte timestamptz; v_dig text; v_visto boolean; v_pidio boolean;
BEGIN
  BEGIN
  IF p_monto IS NOT NULL AND p_monto <= 0 THEN
    RETURN QUERY SELECT NULL::uuid, 'ERROR: el monto de ese destinatario tiene que ser mayor que 0. No se guardo nada.'::text; RETURN;
  END IF;
  IF v_a IS NULL AND v_n IS NULL AND p_monto IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, 'sin cambios: no llego ningun dato'::text; RETURN;
  END IF;
  SELECT * INTO v_r FROM cerebro_resolver_para_guardar(p_conv, p_tool, p_exec,
                                                        jsonb_build_array(p_nombre, p_cuenta), p_op);
  IF v_r.o_ambigua THEN
    RETURN QUERY SELECT NULL::uuid, 'NO SE REGISTRO NADA. Hay varios envios abiertos y la conversacion ya paso a una persona del equipo. Dile al cliente que un companero le atiende enseguida. No confirmes ningun dato.'::text;
    RETURN;
  END IF;

  -- (360) Nothing open and nothing declared: a send completed within the window is not reopened by a recipient write.
  IF v_r.o_op IS NULL THEN
    v_guardia := cerebro_guardia_envio_nuevo(p_conv, ARRAY[]::text[], ARRAY[]::text[], ARRAY[v_a]);
    IF v_guardia IS NOT NULL THEN
      RETURN QUERY SELECT NULL::uuid, v_guardia; RETURN;
    END IF;
  END IF;

  -- The recipients in force on the operation, in slot order.
  IF v_r.o_op IS NOT NULL THEN
    FOR v_b IN SELECT b.name, b.zelle_account, b.amount FROM remittance_beneficiaries b
                WHERE b.operation_id = v_r.o_op AND b.status = 'vigente' AND b.beneficiary_type = 'zelle'
                ORDER BY b.position, b.block_index, b.created_at LOOP
      v_cnt := v_cnt + 1;
      v_names := v_names || v_b.name; v_accts := v_accts || v_b.zelle_account; v_amts := v_amts || v_b.amount;
    END LOOP;
  END IF;

  -- (367) History guard. The bot's tools may not take a NEW account for this send from a previous send: unless the account is already one of
  -- this operation's recipients, it must appear in a customer message written after the last closed (completed / cancelled) send of the
  -- conversation, or the customer must ask for the same account as before ("la misma cuenta", "la de siempre", ...). Only the bot's tools are
  -- guarded (p_tool); a send without any closed operation has no history to take it from. The check reads the messages at call time, so an
  -- account that arrives in a later message of the same batch passes on its own call.
  IF v_a IS NOT NULL AND p_tool IN ('registrar_beneficiario_zelle', 'Registrar zelle auto')
     AND NOT (lower(v_a) = ANY (ARRAY(SELECT lower(x) FROM unnest(v_accts) x WHERE x IS NOT NULL))) THEN
    SELECT max(coalesce(o.completed_at, o.cancelled_at, o.status_changed_at, o.updated_at)) INTO v_corte
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled') AND o.id IS DISTINCT FROM v_r.o_op;
    IF v_corte IS NOT NULL THEN
      v_dig := regexp_replace(v_a, '[^0-9]', '', 'g');
      -- typed text
      SELECT coalesce(bool_or(
               CASE WHEN v_a LIKE '%@%' THEN position(lower(v_a) IN lower(m.content_text)) > 0
                    WHEN length(v_dig) >= 10 THEN regexp_replace(m.content_text, '[^0-9]', '', 'g') LIKE '%' || right(v_dig, 10) || '%'
                    ELSE position(lower(v_a) IN lower(m.content_text)) > 0 END), false),
             coalesce(bool_or(m.content_text ~* '(\mmisma\s+cuenta\M|\mmismo\s+zelle\M|\mel\s+mismo\s+(zelle|correo|n[uú]mero|titular|beneficiario)\M|\mla\s+misma\s+(zelle|persona|de\s+(siempre|antes))\M|\mmism[oa]\s+persona\M|\ma\s+la\s+misma(\s*[.,!?;]|\s*$|\s+(porfa|por\s+favor|que\s+la\s+otra))|\mla\s+de\s+siempre\M|\mla\s+anterior\M|\mcuenta\s+anterior\M|\migual\s+que\s+(la|el)\s+(otra|anterior|vez\s+pasada|[uú]ltim[ao])|\mla\s+de\s+la\s+(otra|[uú]ltima)\s+vez\M)'), false)
        INTO v_visto, v_pidio
        FROM messages m
       WHERE m.conversation_id = p_conv AND m.sender_type = 'customer' AND m.created_at > v_corte
         AND coalesce(m.content_text, '') <> '';
      -- screenshots: what the vision node read from the customer's images (cerebro_lecturas_vision, saved before the model runs)
      IF NOT v_visto THEN
        SELECT EXISTS (
          SELECT 1 FROM cerebro_lecturas_vision l
           WHERE l.conversation_id = p_conv AND l.creado > v_corte
             AND ((v_a LIKE '%@%' AND lower(coalesce(l.correo, '')) = lower(v_a))
               OR (v_a NOT LIKE '%@%' AND length(v_dig) >= 10 AND length(regexp_replace(coalesce(l.celular_us, ''), '[^0-9]', '', 'g')) >= 10
                   AND right(regexp_replace(l.celular_us, '[^0-9]', '', 'g'), 10) = right(v_dig, 10)))
        ) INTO v_visto;
      END IF;
      -- voice notes: no transcription is stored per conversation, so a customer audio after the last closed send means the bot may have
      -- heard the account there: not refused
      IF NOT v_visto AND NOT v_pidio THEN
        SELECT EXISTS (SELECT 1 FROM messages m WHERE m.conversation_id = p_conv AND m.sender_type = 'customer'
                          AND m.content_type = 'audio' AND m.created_at > v_corte) INTO v_pidio;
      END IF;
      IF NOT v_visto AND NOT v_pidio THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: el cliente no ha dado esa cuenta (' || v_a || ') para este envio; solo aparece en un envio anterior. '
          || 'No asumas ni uses una cuenta anterior. Preguntale al cliente a que cuenta Zelle (correo o celular de EEUU) quiere enviar y guarda solo la que el te diga.')::text;
        RETURN;
      END IF;
    END IF;
  END IF;

  -- Which slot this call is about.
  IF v_a IS NOT NULL THEN
    FOR v_i IN 1 .. v_cnt LOOP
      IF lower(v_accts[v_i]) = lower(v_a) THEN v_hit := v_i; EXIT; END IF;
    END LOOP;
  END IF;
  IF p_agregar THEN
    v_k := coalesce(v_hit, v_cnt + 1);
  ELSIF p_posicion IS NOT NULL THEN
    IF p_posicion < 1 OR p_posicion > v_cnt + 1 THEN
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: la posicion ' || p_posicion || ' no existe. Hay ' || v_cnt
        || ' destinatario(s) Zelle: usa una posicion de 1 a ' || (v_cnt + 1) || ' (' || (v_cnt + 1) || ' es para sumar uno nuevo).')::text;
      RETURN;
    END IF;
    v_k := p_posicion;
  ELSIF v_cnt = 0 THEN
    v_k := 1;
  ELSIF v_hit IS NOT NULL THEN
    v_k := v_hit;
  ELSIF v_cnt = 1 AND (v_a IS NULL OR v_accts[1] IS NULL OR p_tool = 'Registrar zelle auto') THEN
    v_k := 1;   -- the lone recipient is completed (a missing account) or its holder corrected; the automatic reader keeps replacing (it still runs in production)
  ELSIF v_cnt = 1 THEN
    -- (285) A DIFFERENT account with one recipient in force and no agregar / posicion is ambiguous (another person or a correction of the
    -- account): it used to replace the first recipient and lose it. Nothing is written; the bot asks the customer.
    RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: este envio ya tiene un destinatario Zelle (1) ' || coalesce(v_names[1], '(falta nombre)') || ' / '
      || coalesce(v_accts[1], '(falta cuenta)') || ' y esa cuenta (' || v_a || ') es otra. Preguntale al cliente si es OTRA persona (llama con agregar=true) '
      || 'o si corrige la cuenta de ese destinatario (llama con posicion=1). No se cambio nada.')::text;
    RETURN;
  ELSE
    FOR v_i IN 1 .. v_cnt LOOP
      v_lista := v_lista || CASE WHEN v_lista = '' THEN '' ELSE '; ' END
                 || v_i || ') ' || coalesce(v_names[v_i], '(falta nombre)') || ' / ' || coalesce(v_accts[v_i], '(falta cuenta)');
    END LOOP;
    RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: este envio ya tiene ' || v_cnt || ' destinatarios Zelle (' || v_lista
      || ') y esa cuenta no es ninguna de ellas. Si es OTRO destinatario llama con agregar=true; si corriges uno, indica su posicion (1 a '
      || v_cnt || '). Si no esta claro, preguntaselo al cliente.')::text;
    RETURN;
  END IF;

  v_cn := CASE WHEN v_k <= v_cnt THEN v_names[v_k] END;
  v_ca := CASE WHEN v_k <= v_cnt THEN v_accts[v_k] END;
  v_cm := CASE WHEN v_k <= v_cnt THEN v_amts[v_k] END;
  -- A different account starts without a holder (the name belongs to the account it came with).
  IF v_a IS NOT NULL AND v_ca IS NOT NULL AND lower(v_a) <> lower(v_ca) THEN
    -- (285) the amount belongs to the slot (what that person receives), not to the account: a corrected account keeps it.
    v_acc := v_a; v_name := v_n; v_amt := coalesce(p_monto, v_cm);
    v_legacy_replace := NOT p_agregar AND p_posicion IS NULL AND v_cnt = 1;
  ELSE
    v_acc := coalesce(v_a, v_ca); v_name := coalesce(v_n, v_cn); v_amt := coalesce(p_monto, v_cm);
  END IF;

  v_cambio := v_k > v_cnt OR v_acc IS DISTINCT FROM v_ca OR v_name IS DISTINCT FROM v_cn OR v_amt IS DISTINCT FROM v_cm;
  IF v_k > v_cnt THEN
    v_names := v_names || v_name; v_accts := v_accts || v_acc; v_amts := v_amts || v_amt;
    v_cnt := v_cnt + 1;
  ELSE
    v_names[v_k] := v_name; v_accts[v_k] := v_acc; v_amts[v_k] := v_amt;
  END IF;

  FOR v_i IN 1 .. v_cnt LOOP
    v_falta := v_falta || concat_ws(' y ', CASE WHEN v_names[v_i] IS NULL THEN 'el nombre del titular' END,
                                          CASE WHEN v_accts[v_i] IS NULL THEN 'la cuenta (correo o celular de EEUU)' END)
               || CASE WHEN v_names[v_i] IS NULL OR v_accts[v_i] IS NULL
                       THEN CASE WHEN v_cnt > 1 THEN ' del destinatario ' || v_i ELSE '' END || '; ' ELSE '' END;
    v_lista := CASE WHEN v_i = 1 THEN '' ELSE v_lista END
               || CASE WHEN v_i = 1 THEN '' ELSE '; ' END || v_i || ') ' || coalesce(v_names[v_i], '(falta nombre)') || ' / '
               || coalesce(v_accts[v_i], '(falta cuenta)') || CASE WHEN v_amts[v_i] IS NOT NULL THEN ' / ' || trim_scale(v_amts[v_i])::text || ' USD' ELSE '' END;
  END LOOP;
  v_falta := rtrim(v_falta, '; ');

  IF NOT v_cambio THEN
    RETURN QUERY SELECT NULL::uuid, ('sin cambios: esos datos ya estaban guardados'
      || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta ELSE '' END)::text;
    RETURN;
  END IF;

  -- (336) Register everything; never block. When every recipient in force has
  -- an amount, the destination total is their sum and the objective is
  -- re-targeted to what that sum needs in GYD, so the panel shows the gap.
  IF v_r.o_op IS NOT NULL AND v_cnt > 0 THEN
    v_sum := 0; v_hueco := false;
    FOR v_i IN 1 .. v_cnt LOOP
      IF v_amts[v_i] IS NULL THEN v_hueco := true; ELSE v_sum := v_sum + v_amts[v_i]; END IF;
    END LOOP;
    IF NOT v_hueco AND v_sum > 0 THEN
      UPDATE remittance_operations
         SET quoted_destination_amount = v_sum,
             destination_currency = 'USD'
       WHERE id = v_r.o_op
         AND quoted_destination_amount IS DISTINCT FROM v_sum;
      PERFORM cerebro_fijar_objetivo(p_conv, v_sum, 'USD');
      SELECT f.depositado INTO v_dep FROM cerebro_fondos_operacion(v_r.o_op) f;
      v_need := round(v_sum * coalesce(cerebro_tasa_zelle(floor(v_sum)), 0));
      IF v_need > coalesce(v_dep, 0) THEN
        v_aviso := ' AVISO: los destinatarios suman ' || trim_scale(v_sum)::text || ' USD y el deposito cubre '
                   || trim_scale(coalesce(v_dep, 0))::text || ' GYD; faltan '
                   || trim_scale(v_need - coalesce(v_dep, 0))::text || ' GYD para completarlo.';
      END IF;
    END IF;
  END IF;
  SELECT EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = v_r.o_op) INTO v_tiene;
  IF v_cnt = 1 AND v_amts[1] IS NULL THEN
    v_block := CASE WHEN v_tiene THEN 'BENEFICIARIO ZELLE ACTUALIZADO - reemplaza al anterior' ELSE 'BENEFICIARIO ZELLE' END
               || E'\nNombre: ' || coalesce(v_names[1], '-') || E'\nCuenta Zelle: ' || coalesce(v_accts[1], '-');
  ELSE
    FOR v_i IN 1 .. v_cnt LOOP
      v_lineas := v_lineas || E'\n' || v_i || ') Nombre: ' || coalesce(replace(replace(v_names[v_i], E'\n', ' '), E'\r', ' '), '-')
                  || ' | Cuenta Zelle: ' || coalesce(replace(replace(v_accts[v_i], E'\n', ' '), E'\r', ' '), '-')
                  || ' | Recibe: ' || CASE WHEN v_amts[v_i] IS NOT NULL THEN trim_scale(v_amts[v_i])::text || ' USD' ELSE '-' END;
    END LOOP;
    v_block := 'ZELLE VARIOS DESTINATARIOS' || v_lineas;
  END IF;
  v_deal := cerebro_escribir_bloque_beneficiario(p_conv, v_r.o_op, v_block);

  RETURN QUERY SELECT v_deal, (
    CASE WHEN v_cnt = 1 AND v_amts[1] IS NULL THEN 'guardado: titular ' || coalesce(v_name, '(falta)') || ', cuenta ' || coalesce(v_acc, '(falta)')
         ELSE 'guardado (destinatario ' || v_k || ' de ' || v_cnt || '): titular ' || coalesce(v_name, '(falta)') || ', cuenta ' || coalesce(v_acc, '(falta)')
              || CASE WHEN v_amt IS NOT NULL THEN ', monto ' || trim_scale(v_amt)::text || ' USD' ELSE '' END END
    || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta || '. Pideselo al cliente.' ELSE '. Completo.' END
    || CASE WHEN v_cnt > 1 THEN ' Destinatarios Zelle ahora: ' || v_lista || '.' ELSE '' END
    || CASE WHEN v_legacy_replace THEN ' (Reemplazo al destinatario anterior; si es OTRA persona, no una correccion, vuelve a llamar con agregar=true.)' ELSE '' END || v_aviso
    || CASE WHEN _cerebro_envio_abierto_ahora(v_deal) THEN ' SE ABRIO UN ENVIO NUEVO para estos datos, a la espera de su deposito (queda auditado).' ELSE '' END)::text;
  EXCEPTION WHEN OTHERS THEN
    -- (404) A gate rejection is a normal answer, never a DB error at the tool node.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN QUERY SELECT NULL::uuid,
        ('no se guardo el destinatario: el servicio ya resuelto de esta conversacion es otro (' ||
         substr(SQLERRM, length('servicio_gate:') + 1) || '). Una persona lo revisa.')::text;
      RETURN;
    END IF;
    RAISE;
  END;
END $function$;

-- ---------------------------------------------------------------------
-- crm_registrar_datos_entrega_efectivo: live body plus the advisory lock
-- and the return-object gate.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.crm_registrar_datos_entrega_efectivo(p_conv uuid, p_phone text DEFAULT NULL::text, p_address text DEFAULT NULL::text, p_id_photo_wamid text DEFAULT NULL::text, p_name text DEFAULT NULL::text, p_posicion integer DEFAULT NULL::integer, p_monto numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op_id       uuid;
  v_account_id  uuid;
  v_existing    remittance_beneficiaries%ROWTYPE;
  v_row         remittance_beneficiaries%ROWTYPE;
  v_new_phone   text;
  v_new_address text;
  v_new_photo   text;
  v_new_name    text;
  v_changed     boolean;
  v_next_block  integer;
  v_was_complete boolean;
  v_is_complete  boolean;
  v_cliente     text;
  v_pos         integer;
  v_new_amount  numeric;
BEGIN
  IF p_conv IS NULL THEN
    RAISE EXCEPTION 'conversation id is required' USING ERRCODE = '22023';
  END IF;

  -- (404) Same lock as the resolver and the other writers: the gate reads a stable persisted state.
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  -- (404) Cash delivery data is written only when the persisted service is cash. Before every write:
  -- the FOR UPDATE, the declarada call, the beneficiary rows, the notification and the audit.
  DECLARE
    v_gate jsonb := public._cerebro_servicio_verificar(p_conv, 'efectivo_usd');
  BEGIN
    IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
      RETURN jsonb_build_object(
        'ok', false,
        'motivo', CASE WHEN v_gate ->> 'motivo' = 'declaracion_pendiente' THEN 'declaracion_pendiente' ELSE 'servicio_no_efectivo' END,
        'mensaje', CASE WHEN v_gate ->> 'motivo' = 'declaracion_pendiente'
                        THEN 'No se guardaron datos de entrega en efectivo: hay una duda del cliente pendiente de resolver.'
                        ELSE 'No se guardaron datos de entrega en efectivo: el servicio resuelto de esta conversacion no es efectivo.' END,
        'id', NULL, 'name', NULL, 'phone', NULL, 'address', NULL,
        'id_photo_wamid', NULL, 'complete', false, 'changed', false,
        'position', NULL, 'amount', NULL);
    END IF;
  END;

  SELECT o.id, o.account_id INTO v_op_id, v_account_id
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv
     AND o.service_type = 'remesa'
     AND o.delivery_method = 'efectivo_usd'
     AND o.status NOT IN ('completed', 'cancelled')
   ORDER BY o.created_at DESC
   LIMIT 1
   FOR UPDATE;

  IF v_op_id IS NULL THEN
    -- (275) The agent declared efectivo_usd and no operation exists yet: it opens now (0 GYD, awaiting its deposit).
    IF _cerebro_operacion_declarada(p_conv, 'efectivo_usd', 'agent:registrar_datos_entrega_efectivo') IS NOT NULL THEN
      SELECT o.id, o.account_id INTO v_op_id, v_account_id
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.service_type = 'remesa' AND o.delivery_method = 'efectivo_usd'
         AND o.status NOT IN ('completed', 'cancelled')
       ORDER BY o.created_at DESC LIMIT 1
       FOR UPDATE;
    END IF;
  END IF;

  IF v_op_id IS NULL THEN
    RAISE EXCEPTION 'no open cash-delivery (efectivo_usd) operation for this conversation'
      USING ERRCODE = '22023';
  END IF;

  -- (342) One cash recipient per position; without a position the single/first one, as before.
  v_pos := coalesce(p_posicion, 1);

  SELECT * INTO v_existing
    FROM remittance_beneficiaries
   WHERE operation_id = v_op_id AND beneficiary_type = 'efectivo_usd' AND status = 'vigente'
     AND position = v_pos
   LIMIT 1;

  v_new_phone   := coalesce(p_phone, v_existing.phone);
  v_new_address := coalesce(p_address, v_existing.address);
  v_new_photo   := coalesce(p_id_photo_wamid, v_existing.id_photo_wamid);
  -- (191) The recipient's name: optional, never required for completeness, kept once given.
  v_new_name    := coalesce(nullif(btrim(p_name), ''), v_existing.name);
  v_new_amount  := coalesce(p_monto, v_existing.amount);

  IF v_existing.id IS NOT NULL THEN
    v_changed := v_new_phone   IS DISTINCT FROM v_existing.phone
              OR v_new_address IS DISTINCT FROM v_existing.address
              OR v_new_photo   IS DISTINCT FROM v_existing.id_photo_wamid
              OR v_new_name    IS DISTINCT FROM v_existing.name
              OR v_new_amount  IS DISTINCT FROM v_existing.amount;
  ELSE
    v_changed := p_phone IS NOT NULL OR p_address IS NOT NULL OR p_id_photo_wamid IS NOT NULL OR v_new_name IS NOT NULL OR p_monto IS NOT NULL;
  END IF;

  v_was_complete := v_existing.id IS NOT NULL
                AND v_existing.phone IS NOT NULL
                AND v_existing.address IS NOT NULL
                AND v_existing.id_photo_wamid IS NOT NULL;

  IF NOT v_changed THEN
    v_row := v_existing;
  ELSE
    IF v_existing.id IS NOT NULL THEN
      UPDATE remittance_beneficiaries
         SET status = 'reemplazado', replaced_at = now()
       WHERE id = v_existing.id;
    END IF;

    SELECT coalesce(max(block_index), 0) + 1 INTO v_next_block
      FROM remittance_beneficiaries WHERE operation_id = v_op_id;

    INSERT INTO remittance_beneficiaries (
      operation_id, beneficiary_type, name, phone, address, id_photo_wamid,
      position, status, source, block_index, amount, currency
    ) VALUES (
      v_op_id, 'efectivo_usd', v_new_name, v_new_phone, v_new_address, v_new_photo,
      v_pos, 'vigente', 'reparto_auto', v_next_block, v_new_amount,
      CASE WHEN v_new_amount IS NOT NULL THEN 'USD' END
    ) RETURNING * INTO v_row;

    INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, before, after)
    VALUES (v_account_id, 'remittance_beneficiaries', v_row.id, 'name,phone,address,id_photo_wamid',
            'automation_cash_delivery_data_registered', wacrm_current_actor(),
            CASE WHEN v_existing.id IS NULL THEN NULL ELSE
              jsonb_build_object('name', v_existing.name, 'phone', v_existing.phone, 'address', v_existing.address, 'id_photo_wamid', v_existing.id_photo_wamid)
            END,
            jsonb_build_object('name', v_row.name, 'phone', v_row.phone, 'address', v_row.address, 'id_photo_wamid', v_row.id_photo_wamid));
  END IF;

  v_is_complete := v_row.phone IS NOT NULL
               AND v_row.address IS NOT NULL
               AND v_row.id_photo_wamid IS NOT NULL;

  -- (151) Aviso al admin, SOLO en la transicion a completo. El chat NO se
  -- asigna ni se pausa: el bot sigue atendiendo (decision del usuario).
  IF v_is_complete AND NOT v_was_complete THEN
    SELECT coalesce(nullif(c.name, ''), c.phone) || ' (' || c.phone || ')'
      INTO v_cliente
      FROM conversations v JOIN contacts c ON c.id = v.contact_id
     WHERE v.id = p_conv;

    INSERT INTO notifications (account_id, user_id, type, title, body)
    SELECT v_account_id, p.user_id, 'entrega_efectivo_lista',
           'Entrega en efectivo lista para coordinar: ' || coalesce(v_cliente, 'cliente'),
           'El cliente ' || coalesce(v_cliente, '') || ' ya dio los tres datos de quien recibe el efectivo.'
           || chr(10) || chr(10)
           || coalesce('Nombre: ' || v_row.name || chr(10), '')
           || 'Telefono: ' || v_row.phone || chr(10)
           || 'Direccion: ' || v_row.address || chr(10)
           || 'Foto del carnet: recibida en el chat.'
           || chr(10) || chr(10)
           || 'Falta coordinar zona y horario de la entrega. El bot sigue atendiendo la conversacion.'
      FROM profiles p
     WHERE p.account_id = v_account_id
       AND p.account_role IN ('owner', 'admin')
       AND EXISTS (SELECT 1 FROM auth.users au WHERE au.id = p.user_id);
  END IF;

  RETURN jsonb_build_object(
    'id', v_row.id,
    'name', v_row.name,
    'phone', v_row.phone,
    'address', v_row.address,
    'id_photo_wamid', v_row.id_photo_wamid,
    'complete', v_is_complete,
    'changed', v_changed,
    'position', v_row.position,
    'amount', v_row.amount
  );
END $function$;

-- ---------------------------------------------------------------------
-- cerebro_guardar_beneficiario_auto: live body plus the servicio_gate
-- branch in its recarga handler.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.cerebro_guardar_beneficiario_auto(p_conv uuid, p_tarjeta text, p_celular text, p_tarjeta_acum text, p_celular_acum text, p_exec text, p_texto_lote text DEFAULT NULL::text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t text := cerebro_norm_tarjeta(p_tarjeta);
  v_c text := cerebro_norm_celular_cu(p_celular);
  v_ta text := cerebro_norm_tarjeta(p_tarjeta_acum);
  v_ca text := cerebro_norm_celular_cu(p_celular_acum);
  v_res record; v_out record;
  v_cash jsonb;
  v_falta text;
  -- (392) the written text of the batch (voice-note lines never register data), the Cuban mobiles it carries and the open operations
  v_txt text := nullif(btrim(regexp_replace(coalesce(p_texto_lote, ''), '^[ \t]*\[(Nota de voz|El cliente mand)[^\n]*$', '', 'gn')), '');
  v_movs text[];
  v_n_open int;
  v_ph uuid;
  v_msg text;
  v_prev_origin text;
  v_prev_actor text;
  c_actor constant text := 'automation:guardar_beneficiario_auto';
BEGIN
  BEGIN
  -- (213) Only while the combo is COLLECTING its recipients: once its deposit arrived a typed card or phone is a new
  -- remesa and goes the normal way below. A visa never blocks (it takes no recipients).
  -- (210) An open COMBO: typed numbers belong to its recipients, which the assistant saves with
  -- registrar_destinatario_combo (by combo number). Nothing is written here.
  IF EXISTS (SELECT 1 FROM remittance_operations o
              WHERE o.conversation_id = p_conv AND o.service_type = 'combo' AND o.status = 'collecting_information') THEN
    RETURN QUERY SELECT (SELECT o.id FROM remittance_operations o
                          WHERE o.conversation_id = p_conv AND o.service_type = 'combo' AND o.status = 'collecting_information'
                          ORDER BY o.created_at DESC LIMIT 1),
      'combo en curso: los datos de los destinatarios los guarda el asistente con registrar_destinatario_combo'::text;
    RETURN;
  END IF;
  -- (392) The batch text, not the agent, asks for a recarga: it names a recarga (negations honoured), carries Cuban mobiles and no card, a
  -- promo runs and no recarga is open yet. The recarga is declared and ALL the mobiles go through crm_registrar_numeros_recarga:
  --   * nothing open and the bot paused: only the declaration is kept (no operation is opened while a person handles the chat, 390);
  --   * nothing open: the registration opens the recarga;
  --   * exactly one open operation, an unfunded remesa whose recipients are phone-only (the bare-mobile cuban_card of a recarga
  --     typed in capture mode): it BECOMES the recarga (_cambiar_servicio_core keeps its phone-only recipients as recarga numbers),
  --     never a second operation (2026-10-22);
  --   * any other open operation: nothing here, the usual rules below apply.
  IF v_txt IS NOT NULL THEN
    SELECT array_agg(DISTINCT coalesce(m[1] || m[2], m[3] || m[4]) || m[5]) INTO v_movs
      FROM regexp_matches(v_txt, '(?<![0-9])(?:\+?53[ -]?([56])[ .-]?([0-9]{3})|([56])([0-9]{3}))[ .-]?([0-9]{4})(?![0-9])', 'g') AS m;
  END IF;
  IF v_txt IS NOT NULL AND coalesce(cardinality(v_movs), 0) >= 1
     AND coalesce(NULLIF(v_t, '!'), '') = '' AND coalesce(NULLIF(v_ta, '!'), '') = ''
     AND cerebro_texto_pide_recarga(v_txt) AND v_txt !~* 'zelle'
     AND (EXISTS (SELECT 1 FROM cerebro_promo_vigente()) OR EXISTS (SELECT 1 FROM cerebro_promo_proxima()))
     AND NOT EXISTS (SELECT 1 FROM remittance_operations o
                      WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled')) THEN
    SELECT count(*) INTO v_n_open FROM remittance_operations o WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled');
    IF v_n_open = 0 THEN
      PERFORM cerebro_declarar_servicio(p_conv, 'recarga', c_actor);
      IF _cerebro_conversacion_pausada(p_conv) THEN
        RETURN QUERY SELECT NULL::uuid,
          'recarga anotada con ' || cardinality(v_movs) || ' numero(s), pero el bot esta pausado: no se abre ninguna operacion; los numeros se guardan cuando haya una'::text;
        RETURN;
      END IF;
    ELSIF v_n_open = 1 THEN
      PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
      SELECT o.id INTO v_ph FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status IN ('collecting_information', 'awaiting_deposit') AND o.service_type = 'remesa'
         AND o.mixed_group_id IS NULL AND NOT _cerebro_op_tiene_dinero(o.id)
         AND NOT (coalesce(o.quoted_source_amount, 0) > 0 AND NOT _cerebro_op_monto_acordado(o.id))
         AND NOT EXISTS (SELECT 1 FROM unnest(ARRAY['delivery_method', 'service_type', 'beneficiaries']) k
                          WHERE coalesce(o.admin_locked_fields, '{}'::jsonb) ? k
                            AND coalesce(o.admin_locked_fields -> k ->> 'by', '') NOT LIKE 'automation:%')
         AND NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                          WHERE b.operation_id = o.id AND b.status = 'vigente'
                            AND (nullif(btrim(coalesce(b.card_number, '')), '') IS NOT NULL
                                 OR nullif(btrim(coalesce(b.zelle_account, '')), '') IS NOT NULL
                                 OR nullif(btrim(coalesce(b.address, '')), '') IS NOT NULL
                                 OR b.beneficiary_type NOT IN ('cuban_card', 'recarga')));
      IF v_ph IS NULL THEN v_n_open := -1; END IF;
    ELSE
      v_n_open := -1;
    END IF;
    IF v_n_open >= 0 THEN
      BEGIN
        PERFORM cerebro_declarar_servicio(p_conv, 'recarga', c_actor);
        IF v_ph IS NOT NULL THEN
          v_prev_origin := coalesce(current_setting('wacrm.origin', true), '');
          v_prev_actor := coalesce(current_setting('wacrm.actor', true), '');
          PERFORM set_config('wacrm.origin', 'admin', true);
          PERFORM set_config('wacrm.actor', c_actor, true);
          PERFORM _cambiar_servicio_core(v_ph, 'recarga', 'automation_service_change', c_actor, 'recarga typed in the batch: ' || c_actor);
          PERFORM set_config('wacrm.origin', v_prev_origin, true);
          PERFORM set_config('wacrm.actor', v_prev_actor, true);
        END IF;
        v_msg := crm_registrar_numeros_recarga(p_conv, v_txt, false, c_actor);
      EXCEPTION WHEN OTHERS THEN
        -- (404) A gate rejection is a normal answer: name the motivo instead of the generic failure.
        IF SQLERRM LIKE 'servicio_gate:%' THEN
          RETURN QUERY SELECT NULL::uuid,
            ('no se pudo registrar la recarga: el servicio ya resuelto de esta conversacion es otro (' ||
             substr(SQLERRM, length('servicio_gate:') + 1) || '): una persona lo revisa')::text;
          RETURN;
        END IF;
        RAISE WARNING '[wacrm] guardar_beneficiario_auto recarga by text failed for %: %', p_conv, SQLERRM;
        RETURN QUERY SELECT NULL::uuid, 'no se pudo registrar la recarga: una persona lo revisa'::text;
        RETURN;
      END;
      RETURN QUERY SELECT (SELECT o.id FROM remittance_operations o
                            WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled')
                            ORDER BY o.created_at DESC LIMIT 1), v_msg;
      RETURN;
    END IF;
  END IF;
  -- (268) A Cuban number with no card is a recharge number when a recharge is OPEN, or when the agent DECLARED one
  -- (cerebro_servicio_declarado). Customer words never open a service. The recharge tool owns the write: it converts a
  -- remesa holder only when the resolver allows it, and never opens a second operation.
  IF coalesce(NULLIF(v_t, '!'), '') = ''
     AND (EXISTS (SELECT 1 FROM remittance_operations o
                   WHERE o.conversation_id = p_conv AND o.service_type = 'recarga' AND o.status NOT IN ('completed', 'cancelled'))
          OR (v_c IS NOT NULL AND v_c <> '!'
              AND EXISTS (SELECT 1 FROM cerebro_servicio_declarado d
                           WHERE d.conversation_id = p_conv AND d.servicio = 'recarga'))) THEN
    RETURN QUERY SELECT (SELECT o.id FROM remittance_operations o
                          WHERE o.conversation_id = p_conv AND o.service_type = 'recarga' AND o.status NOT IN ('completed', 'cancelled')
                          ORDER BY o.created_at DESC LIMIT 1),
      crm_registrar_numeros_recarga(p_conv, coalesce(cerebro_textos_cliente_recientes(p_conv), '') || ' ' || coalesce(p_celular, '') || ' ' || coalesce(v_txt, ''),
                                    false, 'automation:guardar_beneficiario_auto');
    RETURN;
  END IF;
  SELECT * INTO v_res FROM cerebro_resolver_operacion_beneficiario(p_conv,
           ARRAY['collecting_information','deposit_verification','ready_to_transfer','incident'],
           coalesce(NULLIF(v_t, '!'), NULLIF(v_ta, '!'), ''));
  -- (194) A CASH delivery has no card: a Cuban phone arriving alone is the cash recipient's phone. It used to be
  -- saved as a cuban_card beneficiary without card (a second vigente row: the remesa read incomplete) and the agent
  -- was told to ask for a card. A real card in the burst still goes the card way below.
  IF v_res.operation_id IS NOT NULL
     AND (SELECT o.delivery_method FROM remittance_operations o WHERE o.id = v_res.operation_id) = 'efectivo_usd'
     AND coalesce(NULLIF(v_t, '!'), '') = '' THEN
    IF v_c IS NULL OR v_c = '!' THEN
      RETURN QUERY SELECT v_res.operation_id, 'entrega en efectivo: no llego ningun celular valido de quien recibe'::text; RETURN;
    END IF;
    v_cash := crm_registrar_datos_entrega_efectivo(p_conv, v_c, NULL, NULL);
    -- (404) The cash writer refused before writing: surface its message, never a saved-looking report.
    IF v_cash ? 'ok' AND coalesce((v_cash ->> 'ok')::boolean, true) IS FALSE THEN
      RETURN QUERY SELECT v_res.operation_id,
        coalesce(nullif(v_cash ->> 'mensaje', ''),
                 'No se guardaron datos de entrega en efectivo: el servicio resuelto de esta conversacion no es efectivo.')::text;
      RETURN;
    END IF;
    v_falta := array_to_string(array_remove(ARRAY[
                 CASE WHEN v_cash ->> 'address' IS NULL THEN 'la direccion' END,
                 CASE WHEN v_cash ->> 'id_photo_wamid' IS NULL THEN 'la foto del carnet' END], NULL), ' y ');
    RETURN QUERY SELECT v_res.operation_id,
      ('guardado: celular ' || v_c || ' de quien recibe la entrega en efectivo.'
       || CASE WHEN v_falta = '' THEN ' Datos de la entrega completos.' ELSE ' FALTA: ' || v_falta || '. Pideselo al cliente.' END)::text;
    RETURN;
  END IF;
  -- (392) More than one Cuban mobile and no card: a bare mobile is never written as a cuban_card recipient (which of them is the
  -- recipient, and for what, is the customer's to say). A cash delivery above already took its phone.
  IF v_txt IS NOT NULL AND coalesce(NULLIF(v_t, '!'), '') = '' AND coalesce(NULLIF(v_ta, '!'), '') = '' AND coalesce(cardinality(v_movs), 0) > 1 THEN
    RETURN QUERY SELECT v_res.operation_id,
      'llegaron ' || cardinality(v_movs) || ' celulares sin tarjeta: no se guarda ningun destinatario; preguntale al cliente para que es cada numero'::text;
    RETURN;
  END IF;
  IF v_res.operation_id IS NOT NULL THEN
    -- An open remesa: what arrived in this burst, partial, D1 (179).
    SELECT * INTO v_out FROM cerebro_guardar_beneficiario(p_conv, '', coalesce(p_tarjeta, ''), coalesce(p_celular, ''), p_exec, v_res.operation_id, 'Registrar beneficiario auto');
  ELSIF v_res.resultado = 'ninguna' THEN
    -- No open remesa: only the complete pair opens one (as before).
    IF v_ta IS NOT NULL AND v_ta <> '!' AND v_ca IS NOT NULL AND v_ca <> '!' THEN
      SELECT * INTO v_out FROM cerebro_guardar_beneficiario(p_conv, '', v_ta, v_ca, p_exec, NULL, 'Registrar beneficiario auto');
    ELSE
      RETURN QUERY SELECT NULL::uuid, 'sin envio abierto: se espera el dato que falta para abrirlo'::text; RETURN;
    END IF;
  ELSE
    -- Several open remesas the resolver cannot tell apart: the 179 path derives to a person.
    SELECT * INTO v_out FROM cerebro_guardar_beneficiario(p_conv, '', coalesce(p_tarjeta, ''), coalesce(p_celular, ''), p_exec, NULL, 'Registrar beneficiario auto');
  END IF;
  IF v_out.accion LIKE '%Completo.%' THEN
    DELETE FROM cerebro_beneficiario_parcial WHERE conversation_id = p_conv;
  END IF;
  RETURN QUERY SELECT v_out.deal_id, v_out.accion;
  EXCEPTION WHEN OTHERS THEN
    -- (404) The same answer for the recipient writer (cerebro_escribir_bloque_beneficiario) further down.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN QUERY SELECT NULL::uuid,
        ('no se guardo el dato: el servicio ya resuelto de esta conversacion es otro (' ||
         substr(SQLERRM, length('servicio_gate:') + 1) || '): una persona lo revisa')::text;
      RETURN;
    END IF;
    RAISE;
  END;
END $function$;

-- ACLs of the redefined functions, copied from the live database.
REVOKE ALL ON FUNCTION public.cerebro_registrar_deposito(uuid, numeric, text, uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_registrar_deposito(uuid, numeric, text, uuid, text, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.crm_registrar_numeros_recarga(uuid, text, boolean, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_registrar_numeros_recarga(uuid, text, boolean, text, text)
  TO service_role;
REVOKE ALL ON FUNCTION public._cerebro_operacion_declarada(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public._cerebro_op_parte(uuid, text, text, text)
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.cerebro_marcar_destino_usd(uuid, text, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_marcar_destino_usd(uuid, text, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_escribir_bloque_beneficiario(uuid, uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_escribir_bloque_beneficiario(uuid, uuid, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_guardar_beneficiario(uuid, text, text, text, text, uuid, text, integer, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_guardar_beneficiario(uuid, text, text, text, text, uuid, text, integer, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_guardar_beneficiario_mexico(uuid, text, text, text, text, text, text, integer, boolean, numeric)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_guardar_beneficiario_mexico(uuid, text, text, text, text, text, text, integer, boolean, numeric)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_guardar_reparto(uuid, text, text, text, text, text, text, text, text, text, text, uuid, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_guardar_reparto(uuid, text, text, text, text, text, text, text, text, text, text, uuid, text)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_guardar_zelle(uuid, text, text, text, uuid, text, integer, boolean, numeric)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_guardar_zelle(uuid, text, text, text, uuid, text, integer, boolean, numeric)
  TO service_role;
REVOKE ALL ON FUNCTION public.crm_registrar_datos_entrega_efectivo(uuid, text, text, text, text, integer, numeric)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_registrar_datos_entrega_efectivo(uuid, text, text, text, text, integer, numeric)
  TO service_role;
REVOKE ALL ON FUNCTION public.cerebro_guardar_beneficiario_auto(uuid, text, text, text, text, text, text)
  FROM PUBLIC, anon, authenticated;
