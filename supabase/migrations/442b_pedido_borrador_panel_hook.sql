-- =====================================================================
-- 442b — A deposit verified from the panel materializes the draft at once.
--
-- WU6.3. The panel writes remittance_admin_audit rows for a verification
-- (human_deposit_verification from crm_verificar_deposito, 191/192;
-- human_forced_verification; automation_late_deposit_verification from the
-- late MMG re-cross, 168/170). An AFTER INSERT trigger on that audit table
-- calls the single writer for the conversation, so a human verifying a
-- deposit materializes the draft immediately:
--   * with NO customer message (the writer sends none);
--   * EVEN WHILE THE BOT IS SILENT (the human pause does not gate this path:
--     a human verifying implies the bot could not);
--   * idempotently with a bot turn (whichever runs second reports 'unchanged'
--     through the writer's huella);
--   * under the per-conversation lock. 442a makes the two panel functions
--     take it before any row lock, so the hook (same transaction) re-enters
--     it. The late re-cross of 168/170 does NOT take it: it holds the
--     operation row first (FOR UPDATE OF o SKIP LOCKED), so the hook uses
--     pg_try_advisory_xact_lock and, when the lock is busy, logs
--     'pending_materialization' and lets the next ingestion materialize.
--     (design open question 3: confirmed, 168/170 take a row lock first.)
--   * a writer exception is caught in a subtransaction, logged as a 'failure'
--     event plus a pedido_borrador_fallo notification, and NEVER aborts the
--     verification that produced the audit row.
--   * mode 'off' / 'sombra' -> the hook returns before touching anything.
--
-- The optional p_audit carries the audit row id (the design's panel
-- idempotency key 'pan:<audit id>'); a one-argument call still works.
--
-- Rollback: ROLLBACK-442b-pedido-borrador-panel-hook.sql
-- Guarded by supabase/staging/assertions/pedido-borrador-panel.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public._cerebro_borrador_tras_verificacion(p_op uuid, p_audit uuid DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv uuid;
  v_borr uuid;
  v_modo text;
  v_res  jsonb;
  v_err  text;
BEGIN
  IF p_op IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'sin_operacion');
  END IF;

  SELECT o.conversation_id INTO v_conv
    FROM public.remittance_operations o
   WHERE o.id = p_op;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'sin_operacion');
  END IF;

  v_modo := public._cerebro_borrador_modo(v_conv);
  IF v_modo IS DISTINCT FROM 'activo' THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'modo_' || coalesce(v_modo, 'desconocido'));
  END IF;

  SELECT b.id INTO v_borr
    FROM public.cerebro_borrador b
   WHERE b.conversation_id = v_conv AND b.estado = 'open'
   ORDER BY b.creado_at DESC, b.id DESC
   LIMIT 1;
  IF v_borr IS NULL THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'sin_borrador');
  END IF;

  -- The panel functions already hold this transaction's advisory lock (442a), so
  -- the try-lock succeeds there. The late re-cross does not take it (it holds the
  -- operation row first); a busy lock only defers materialization.
  IF NOT pg_try_advisory_xact_lock(hashtextextended('cerebro_servicio:' || v_conv::text, 0)) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, v_borr,
            'pan_pend:' || coalesce(p_audit::text, p_op::text),
            'signal', 'automation:pedido_borrador_panel',
            jsonb_build_object('resultado', 'pending_materialization', 'operacion_id', p_op))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('ok', true, 'resultado', 'pending_materialization');
  END IF;

  BEGIN
    v_res := public.cerebro_registrar_envio(v_conv, NULL, 'automation:pedido_borrador_panel', NULL);
    RETURN jsonb_build_object(
      'ok', true,
      'resultado', coalesce(v_res ->> 'resultado',
                            CASE WHEN coalesce((v_res ->> 'ok')::boolean, false)
                                 THEN 'sin_cambio' ELSE 'blocked' END),
      'detalle', v_res);
  EXCEPTION WHEN OTHERS THEN
    -- The verification that produced this audit row must survive a writer failure.
    v_err := left(SQLERRM, 300);
    BEGIN
      PERFORM public.cerebro_borrador_registrar_fallo(
        v_conv, coalesce(p_audit::text, 'panel'), 'materializacion', v_err, true);
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
    RETURN jsonb_build_object('ok', true, 'resultado', 'fallo', 'error', v_err);
  END;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_tras_verificacion(uuid, uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_tras_verificacion(uuid, uuid) TO service_role;

CREATE OR REPLACE FUNCTION public.trg_borrador_deposito_verificado()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv uuid;
  v_err  text;
BEGIN
  IF NEW.table_name <> 'remittance_operations' OR NEW.row_id IS NULL THEN
    RETURN NULL;
  END IF;

  BEGIN
    PERFORM public._cerebro_borrador_tras_verificacion(NEW.row_id, NEW.id);
  EXCEPTION WHEN OTHERS THEN
    -- Last line of defence: nothing the hook does may roll back the verification.
    v_err := left(SQLERRM, 300);
    BEGIN
      SELECT o.conversation_id INTO v_conv
        FROM public.remittance_operations o
       WHERE o.id = NEW.row_id;
      IF v_conv IS NOT NULL THEN
        PERFORM public.cerebro_borrador_registrar_fallo(
          v_conv, NEW.id::text, 'materializacion', v_err, true);
      END IF;
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END;

  RETURN NULL;
END $function$;

REVOKE EXECUTE ON FUNCTION public.trg_borrador_deposito_verificado() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_borrador_deposito_verificado ON public.remittance_admin_audit;

CREATE TRIGGER trg_borrador_deposito_verificado
  AFTER INSERT ON public.remittance_admin_audit
  FOR EACH ROW
  WHEN (NEW.table_name = 'remittance_operations'
        AND NEW.action IN ('human_deposit_verification',
                           'human_forced_verification',
                           'automation_late_deposit_verification'))
  EXECUTE FUNCTION public.trg_borrador_deposito_verificado();
