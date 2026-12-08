-- 437b -- order draft lifecycle: deposit helper, lazy open/expire, closing trigger.
--
--   * _cerebro_borrador_tiene_deposito(conv): adjunto (a receipt or any MMG) vs
--     verificado (consumed MMG or a non-superseded forced verification, 352 rule),
--     with the verified amount and the operation that holds it. Operations that
--     are terminal or belong to a part of another closed draft are ignored.
--   * _cerebro_borrador_abierto(conv, crear): expires an idle draft (24 h) only
--     when no deposit is attached; optionally opens a clean one.
--   * trg_borrador_cerrar: closes the draft when every linked operation is
--     terminal (completed if at least one completed, else cancelled).

-- (437b) Deposit attached vs deposit verified.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_tiene_deposito(p_conv uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH ops AS (
    SELECT o.id, o.quoted_source_amount, o.created_at
      FROM public.remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status NOT IN ('completed', 'cancelled')
       AND NOT EXISTS (
             SELECT 1
               FROM public.cerebro_borrador_parte bp
               JOIN public.cerebro_borrador b ON b.id = bp.borrador_id
              WHERE bp.operacion_id = o.id AND b.estado = 'closed')
  ), flags AS (
    SELECT o.id, o.quoted_source_amount, o.created_at,
           public._cerebro_op_tiene_dinero(o.id) AS adjunto,
           (EXISTS (SELECT 1 FROM public.depositos_mmg d
                     WHERE d.operation_id = o.id
                       AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL AND d.descartado_en IS NULL)
            OR EXISTS (
                 SELECT 1 FROM public.remittance_admin_audit a
                  WHERE a.table_name = 'remittance_operations' AND a.row_id = o.id
                    AND a.action = 'human_forced_verification'
                    AND NOT EXISTS (
                          SELECT 1 FROM public.remittance_admin_audit s
                           WHERE s.table_name = 'remittance_operations' AND s.row_id = o.id
                             AND s.created_at > a.created_at
                             AND (s.action = 'human_deposit_verification'
                                  OR s.after ->> 'status' IN ('deposit_verification', 'incident', 'cancelled'))))) AS verificado
      FROM ops o
  ), resumen AS (
    SELECT coalesce(bool_or(adjunto), false) AS adjunto,
           coalesce(bool_or(verificado), false) AS verificado
      FROM flags
  )
  SELECT jsonb_build_object(
           'adjunto', r.adjunto,
           'verificado', r.verificado,
           'monto_gyd', (SELECT sum(f.quoted_source_amount) FROM flags f WHERE f.verificado),
           'holder_op', (SELECT f.id FROM flags f WHERE f.verificado
                          ORDER BY f.created_at DESC, f.id DESC LIMIT 1))
    FROM resumen r;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_tiene_deposito(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_tiene_deposito(uuid) TO service_role;

-- (437b) Lazy lifecycle: expire only when idle 24 h and no deposit is attached.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_abierto(p_conv uuid, p_crear boolean)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_id uuid;
  v_act timestamptz;
  v_dep jsonb;
BEGIN
  IF p_conv IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT id, actividad_at INTO v_id, v_act
    FROM public.cerebro_borrador
   WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC
   LIMIT 1;
  IF v_id IS NOT NULL THEN
    v_dep := public._cerebro_borrador_tiene_deposito(p_conv);
    IF NOT coalesce((v_dep ->> 'adjunto')::boolean, false)
       AND v_act < now() - interval '24 hours' THEN
      UPDATE public.cerebro_borrador
         SET estado = 'closed', motivo_cierre = 'expired', cerrado_at = now(), version = version + 1
       WHERE id = v_id AND estado = 'open';
      INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
      VALUES (p_conv, v_id, 'expire:' || v_id::text, 'expire', 'system',
              jsonb_build_object('actividad_at', v_act))
      ON CONFLICT (conversation_id, clave) DO NOTHING;
      v_id := NULL;
    END IF;
  END IF;
  IF v_id IS NULL AND p_crear THEN
    INSERT INTO public.cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_abierto(uuid, boolean) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_abierto(uuid, boolean) TO service_role;

-- (437b) Close the draft when every operation linked to it is terminal.
CREATE OR REPLACE FUNCTION public.trg_borrador_cerrar()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_draft uuid;
  v_total int;
  v_term int;
  v_completed int;
  v_motivo text;
BEGIN
  SELECT b.id INTO v_draft
    FROM public.cerebro_borrador_parte bp
    JOIN public.cerebro_borrador b ON b.id = bp.borrador_id
   WHERE bp.operacion_id = NEW.id AND b.estado = 'open'
   ORDER BY b.creado_at DESC, b.id DESC
   LIMIT 1;
  IF v_draft IS NULL THEN
    RETURN NEW;
  END IF;
  SELECT count(*),
         count(*) FILTER (WHERE o.status IN ('completed', 'cancelled')),
         count(*) FILTER (WHERE o.status = 'completed')
    INTO v_total, v_term, v_completed
    FROM public.cerebro_borrador_parte bp
    JOIN public.remittance_operations o ON o.id = bp.operacion_id
   WHERE bp.borrador_id = v_draft AND bp.operacion_id IS NOT NULL;
  IF v_total > 0 AND v_term = v_total THEN
    v_motivo := CASE WHEN v_completed > 0 THEN 'completed' ELSE 'cancelled' END;
    UPDATE public.cerebro_borrador
       SET estado = 'closed', motivo_cierre = v_motivo, cerrado_at = now(), version = version + 1
     WHERE id = v_draft AND estado = 'open';
    INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (NEW.conversation_id, v_draft, 'close:' || v_draft::text || ':' || NEW.id::text,
            'close', 'system', jsonb_build_object('motivo', v_motivo))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
  END IF;
  RETURN NEW;
END $function$;

REVOKE ALL ON FUNCTION public.trg_borrador_cerrar() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.trg_borrador_cerrar() TO service_role;

DROP TRIGGER IF EXISTS trg_borrador_cerrar ON public.remittance_operations;
CREATE TRIGGER trg_borrador_cerrar
  AFTER UPDATE OF status ON public.remittance_operations
  FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION public.trg_borrador_cerrar();
