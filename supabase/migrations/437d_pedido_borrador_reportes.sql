-- 437d -- order draft failure logger and health/compare reports.
--
--   * cerebro_borrador_registrar_fallo(conv, exec, donde, error, derivar): always
--     appends one 'failure' event; with derivar it also hands the conversation to
--     a human (cerebro_registrar_derivacion) and inserts a notifications row of the
--     new type pedido_borrador_fallo for owners/admins (same shape as cup_alertar).
--   * cerebro_borrador_comparar(desde): shadow report, draft card->phone against
--     the conversation's vigente recipients.
--   * cerebro_borrador_salud(desde): technical failures, rejections by reason,
--     doubtful items by motivo and the signal counters used by the rollout gate.
-- The notifications type CHECK is restated to accept the new type.

ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check
  CHECK (type = ANY (ARRAY[
    'conversation_assigned','deal_incidencia','mensaje_fallido','promo_etecsa','chat_atascado',
    'ingesta_caida','deposito_sin_cruzar','mensaje_perdido','envio_incompleto','pide_mlc',
    'envio_sin_beneficiario','remesa_abierta_vieja','entrega_efectivo_lista','coherencia_servicio',
    'inventario_cup','resumen_diario','pedido_borrador_fallo']::text[]));

CREATE OR REPLACE FUNCTION public.cerebro_borrador_registrar_fallo(
  p_conv uuid, p_exec text, p_donde text, p_error text, p_derivar boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_draft uuid; v_acc uuid; v_contact uuid; v_n int := 0; v_clave text;
BEGIN
  SELECT id INTO v_draft FROM public.cerebro_borrador
   WHERE conversation_id = p_conv AND estado = 'open'
   ORDER BY creado_at DESC, id DESC LIMIT 1;
  v_clave := 'fail:' || coalesce(nullif(btrim(p_exec), ''), '-') || ':' ||
             substr(md5(coalesce(p_donde, '') || ':' || coalesce(p_error, '')), 1, 12);
  INSERT INTO public.cerebro_borrador_evento
    (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
  VALUES (p_conv, v_draft, v_clave, 'failure', 'automation', p_exec,
          jsonb_build_object('donde', p_donde, 'error', left(coalesce(p_error, ''), 300),
                             'derivar', coalesce(p_derivar, false)))
  ON CONFLICT (conversation_id, clave) DO NOTHING;

  IF coalesce(p_derivar, false) THEN
    PERFORM public.cerebro_registrar_derivacion(
      p_conv, 'Fallo tecnico del pedido en borrador', left(coalesce(p_error, ''), 300), true);
    SELECT c.account_id, c.contact_id INTO v_acc, v_contact
      FROM public.conversations c WHERE c.id = p_conv;
    IF v_acc IS NOT NULL THEN
      INSERT INTO public.notifications (account_id, user_id, type, conversation_id, contact_id, title, body)
      SELECT v_acc, pr.user_id, 'pedido_borrador_fallo', p_conv, v_contact,
             left('Fallo tecnico del pedido en borrador', 200),
             left(coalesce(p_donde, 'ingesta') || ': ' || coalesce(p_error, ''), 1000)
        FROM public.profiles pr
       WHERE pr.account_id = v_acc AND pr.account_role IN ('owner', 'admin')
         AND EXISTS (SELECT 1 FROM auth.users au WHERE au.id = pr.user_id);
      GET DIAGNOSTICS v_n = ROW_COUNT;
    END IF;
  END IF;

  RETURN jsonb_build_object('ok', true, 'fallo', true, 'derivado', coalesce(p_derivar, false),
                            'notificaciones', v_n);
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_registrar_fallo(uuid, text, text, text, boolean)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_registrar_fallo(uuid, text, text, text, boolean) TO service_role;

CREATE OR REPLACE FUNCTION public.cerebro_borrador_comparar(p_desde timestamptz)
 RETURNS TABLE(conversation_id uuid, borrador_id uuid, parte_id uuid, tarjeta_ult4 text,
               celular_borrador text, celular_vigente text, discrepancia text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH partes AS (
    SELECT b.conversation_id, b.id AS borrador_id, bp.id AS parte_id,
           regexp_replace(dt.valor, '\D', '', 'g') AS tarjeta,
           (SELECT d2.valor FROM public.cerebro_borrador_dato d2
             WHERE d2.parte_id = bp.id AND d2.campo = 'celular'
               AND d2.reemplazado_en IS NULL AND d2.estado <> 'doubtful'
             ORDER BY d2.id DESC LIMIT 1) AS celular_borrador
      FROM public.cerebro_borrador b
      JOIN public.cerebro_borrador_parte bp ON bp.borrador_id = b.id
      JOIN public.cerebro_borrador_dato dt ON dt.parte_id = bp.id
       AND dt.campo = 'tarjeta' AND dt.reemplazado_en IS NULL AND dt.estado <> 'doubtful'
     WHERE b.creado_at >= p_desde OR b.actividad_at >= p_desde
  ), vig AS (
    SELECT p.conversation_id, p.borrador_id, p.parte_id, p.tarjeta, p.celular_borrador,
           array_agg(DISTINCT regexp_replace(ben.phone, '\D', '', 'g'))
             FILTER (WHERE ben.phone IS NOT NULL) AS phones
      FROM partes p
      LEFT JOIN public.remittance_operations o
        ON o.conversation_id = p.conversation_id AND o.status NOT IN ('cancelled')
      LEFT JOIN public.remittance_beneficiaries ben
        ON ben.operation_id = o.id AND ben.status = 'vigente'
       AND regexp_replace(coalesce(ben.card_number, ''), '\D', '', 'g') = p.tarjeta
     GROUP BY p.conversation_id, p.borrador_id, p.parte_id, p.tarjeta, p.celular_borrador
  )
  SELECT v.conversation_id, v.borrador_id, v.parte_id, right(v.tarjeta, 4),
         v.celular_borrador,
         array_to_string(v.phones, ','),
         CASE WHEN v.phones IS NULL OR cardinality(v.phones) = 0 THEN 'sin_destinatario'
              WHEN v.celular_borrador IS NULL THEN 'sin_celular_borrador'
              WHEN NOT (v.celular_borrador = ANY (v.phones)) THEN 'celular_distinto'
              ELSE NULL END
    FROM vig v
   WHERE CASE WHEN v.phones IS NULL OR cardinality(v.phones) = 0 THEN true
              WHEN v.celular_borrador IS NULL THEN true
              WHEN NOT (v.celular_borrador = ANY (v.phones)) THEN true
              ELSE false END;
$function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_comparar(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_comparar(timestamptz) TO service_role;

CREATE OR REPLACE FUNCTION public.cerebro_borrador_salud(p_desde timestamptz)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT jsonb_build_object(
    'desde', p_desde,
    'fallos_tecnicos', (SELECT count(*) FROM public.cerebro_borrador_evento e
                         WHERE e.tipo = 'failure' AND e.creado_at >= p_desde),
    'rechazos_por_motivo', coalesce((SELECT jsonb_object_agg(r.motivo, r.n) FROM (
        SELECT x ->> 'reason' AS motivo, count(*) AS n
          FROM public.cerebro_borrador_evento e,
               LATERAL jsonb_array_elements(coalesce(e.resultado -> 'rechazados', '[]'::jsonb)) x
         WHERE e.creado_at >= p_desde AND x ? 'reason'
         GROUP BY 1) r), '{}'::jsonb),
    'dudas_por_motivo', coalesce((SELECT jsonb_object_agg(coalesce(d.duda_motivo, 'sin_motivo'), d.n) FROM (
        SELECT duda_motivo, count(*) AS n
          FROM public.cerebro_borrador_dato
         WHERE estado = 'doubtful' AND reemplazado_en IS NULL AND creado_at >= p_desde
         GROUP BY 1) d), '{}'::jsonb),
    'signal_conflict', (SELECT count(*) FROM public.cerebro_borrador_evento e
                         WHERE e.tipo = 'signal' AND e.creado_at >= p_desde
                           AND (e.clave LIKE 'signal_conflict%' OR e.entrada ->> 'motivo' = 'signal_conflict')),
    'legacy_write_skipped', (SELECT count(*) FROM public.cerebro_borrador_evento e
                              WHERE e.tipo = 'signal' AND e.creado_at >= p_desde
                                AND e.clave LIKE 'leg:%'),
    'later_card_after_materialization', (SELECT count(*) FROM public.cerebro_borrador_evento e
                              WHERE e.tipo = 'signal' AND e.creado_at >= p_desde
                                AND (e.clave LIKE 'later_card%'
                                     OR e.entrada ->> 'motivo' = 'later_card_after_materialization')));
$function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_salud(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_salud(timestamptz) TO service_role;
