-- 439a -- order draft provenance and formats.
--
-- A datum belongs to the draft only when the customer wrote it (message text,
-- a customer image read by vision, or an audio transcript) within the last 24
-- hours, and it passes the format guard of its field. This slice adds:
--   * _cerebro_borrador_normalizar(campo, valor): the format guard, returning
--     the normalized value or a rejection reason (bad_card_format,
--     bad_phone_format, bad_zelle_format, invalid_amount, empty_value).
--   * _cerebro_borrador_texto_contiene / _vision_contiene /
--     _cotizacion_coincide: where a value can be found (customer text,
--     cerebro_lecturas_vision, or a quote in tool_execution_log) for amounts.
--   * _cerebro_borrador_dato_del_cliente(conv, campo, valor, evento_id):
--     provenance, returning {ok, valor, origen, evento_id, mensaje_ts, wamid}
--     or {ok:false, reason: not_customer_written | datum_too_old | <format>}.
--   * _cerebro_borrador_registrar_dato(...): the one insert path used by
--     ingestion and edits; it supersedes the previous current value of a
--     (part, field), keeps multiple recarga numbers, and upgrades an
--     audio-origin value to confirmed when the customer later writes it.
--
-- All functions are SECURITY DEFINER with a fixed search_path and EXECUTE only
-- for service_role. No draft table is written here except by registrar_dato.
--
-- Rollback: ROLLBACK-439a-pedido-borrador-proveniencia.sql

-- ── Format guards ────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_normalizar(p_campo text, p_valor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE
  v     text := btrim(coalesce(p_valor, ''));
  v_d   text;
  v_num text;
BEGIN
  CASE lower(coalesce(p_campo, ''))
    WHEN 'tarjeta' THEN
      v_d := regexp_replace(v, '\D', '', 'g');
      IF length(v_d) <> 16 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_card_format');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v_d);
    WHEN 'celular' THEN
      v_d := regexp_replace(v, '\D', '', 'g');
      IF left(v_d, 4) = '0053' THEN v_d := substr(v_d, 5); END IF;
      IF left(v_d, 2) = '53' THEN v_d := substr(v_d, 3); END IF;
      IF length(v_d) <> 8 OR NOT (left(v_d, 1) = '5' OR left(v_d, 2) = '63') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_phone_format');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v_d);
    WHEN 'numero_recarga' THEN
      v_d := regexp_replace(v, '\D', '', 'g');
      IF left(v_d, 4) = '0053' THEN v_d := substr(v_d, 5); END IF;
      IF left(v_d, 2) = '53' THEN v_d := substr(v_d, 3); END IF;
      IF length(v_d) <> 8 OR NOT (left(v_d, 1) = '5' OR left(v_d, 2) = '63') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_phone_format');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v_d);
    WHEN 'zelle_cuenta' THEN
      IF v ~* '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN
        RETURN jsonb_build_object('ok', true, 'valor', lower(v));
      END IF;
      v_d := regexp_replace(v, '\D', '', 'g');
      IF length(v_d) IN (10, 11) THEN
        RETURN jsonb_build_object('ok', true, 'valor', v_d);
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_zelle_format');
    WHEN 'monto' THEN
      v_num := regexp_replace(v, '[^0-9.]', '', 'g');
      IF v_num = '' OR v_num = '.' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'invalid_amount');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v_num);
    WHEN 'clabe' THEN
      v_d := regexp_replace(v, '\D', '', 'g');
      IF v_d = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'empty_value');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v_d);
    ELSE
      IF v = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'empty_value');
      END IF;
      RETURN jsonb_build_object('ok', true, 'valor', v);
  END CASE;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_normalizar(text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_normalizar(text, text) TO service_role;

-- ── Where a customer value can be found ──────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_texto_contiene(
  p_contenido text, p_campo text, p_valor text)
 RETURNS boolean
 LANGUAGE plpgsql
 IMMUTABLE
AS $function$
DECLARE
  v_txt text := coalesce(p_contenido, '');
  v_d   text;
BEGIN
  IF lower(coalesce(p_campo, '')) IN ('nombre', 'zelle_nombre', 'direccion', 'banco', 'tipo_mexico') THEN
    RETURN position(lower(p_valor) in lower(v_txt)) > 0;
  END IF;
  IF coalesce(p_valor, '') ~ '[A-Za-z@]' THEN
    RETURN position(lower(p_valor) in lower(v_txt)) > 0;
  END IF;
  IF lower(coalesce(p_campo, '')) = 'monto' THEN
    RETURN EXISTS (
      SELECT 1 FROM regexp_split_to_table(v_txt, '[^0-9]+') tok
       WHERE tok <> ''
         AND ( tok::numeric = p_valor::numeric
            OR tok::numeric * 1000 = p_valor::numeric
            OR (p_valor::numeric < 1000 AND tok::numeric = p_valor::numeric * 1000) ));
  END IF;
  v_d := regexp_replace(v_txt, '\D', '', 'g');
  RETURN position(regexp_replace(coalesce(p_valor, ''), '\D', '', 'g') in v_d) > 0;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_texto_contiene(text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_texto_contiene(text, text, text) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_vision_contiene(
  p_conv uuid, p_campo text, p_valor text, p_wamid text DEFAULT NULL)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.cerebro_lecturas_vision l
     WHERE l.conversation_id = p_conv
       AND l.creado > now() - interval '24 hours'
       AND (p_wamid IS NULL OR l.wamid = p_wamid)
       AND CASE lower(coalesce(p_campo, ''))
             WHEN 'tarjeta' THEN regexp_replace(coalesce(l.numero_tarjeta, ''), '\D', '', 'g') = p_valor
             WHEN 'celular' THEN regexp_replace(coalesce(l.celular, ''), '\D', '', 'g') LIKE '%' || p_valor || '%'
             WHEN 'nombre' THEN lower(coalesce(l.nombre, '')) = lower(p_valor)
             WHEN 'zelle_nombre' THEN lower(coalesce(l.nombre, '')) = lower(p_valor)
             WHEN 'zelle_cuenta' THEN (
                  lower(coalesce(l.correo, '')) = lower(p_valor)
                  OR regexp_replace(coalesce(l.celular_us, ''), '\D', '', 'g') = p_valor
                  OR regexp_replace(coalesce(l.celular, ''), '\D', '', 'g') = p_valor)
             WHEN 'monto' THEN l.monto IS NOT NULL AND l.monto::text = p_valor
             ELSE false END
  );
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_vision_contiene(uuid, text, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_vision_contiene(uuid, text, text, text) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_cotizacion_coincide(p_conv uuid, p_valor text)
 RETURNS boolean
 LANGUAGE sql
 STABLE
AS $function$
  SELECT EXISTS (
    SELECT 1 FROM public.tool_execution_log l
     WHERE l.conversation_id = p_conv
       AND l.created_at > now() - interval '24 hours'
       AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio',
                           'calcular_inverso', 'cerebro_cotizar')
       AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
       AND (l.arguments ->> 0)::numeric = p_valor::numeric
  );
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_cotizacion_coincide(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_cotizacion_coincide(uuid, text) TO service_role;

-- ── Provenance ───────────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_dato_del_cliente(
  p_conv uuid, p_campo text, p_valor text, p_evento_id bigint DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_n     jsonb;
  v_val   text;
  v_campo text := lower(coalesce(p_campo, ''));
  v_tipo  text;
  v_cont  text;
  v_ts    timestamptz;
  v_wamid text;
  v_id    bigint;
  v_old   timestamptz;
BEGIN
  v_n := public._cerebro_borrador_normalizar(p_campo, p_valor);
  IF NOT coalesce((v_n ->> 'ok')::boolean, false) THEN
    RETURN v_n;
  END IF;
  v_val := v_n ->> 'valor';

  IF p_evento_id IS NOT NULL THEN
    SELECT se.tipo, se.contenido, se.creado_at, se.whatsapp_message_id
      INTO v_tipo, v_cont, v_ts, v_wamid
      FROM public.session_events se
     WHERE se.id = p_evento_id AND se.conversation_id = p_conv;
    IF NOT FOUND THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    END IF;
    IF v_ts < now() - interval '24 hours' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'datum_too_old');
    END IF;
    IF lower(v_tipo) = 'text' AND v_campo <> 'monto' THEN
      IF public._cerebro_borrador_texto_contiene(v_cont, v_campo, v_val) THEN
        RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'text',
                                  'evento_id', p_evento_id, 'mensaje_ts', v_ts, 'wamid', v_wamid);
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    ELSIF lower(v_tipo) = 'text' THEN
      IF public._cerebro_borrador_texto_contiene(v_cont, v_campo, v_val)
         OR public._cerebro_borrador_cotizacion_coincide(p_conv, v_val) THEN
        RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'text',
                                  'evento_id', p_evento_id, 'mensaje_ts', v_ts, 'wamid', v_wamid);
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    ELSIF lower(v_tipo) = 'audio' THEN
      RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'audio',
                                'evento_id', p_evento_id, 'mensaje_ts', v_ts, 'wamid', v_wamid);
    ELSIF lower(v_tipo) IN ('image', 'document', 'sticker', 'video') THEN
      IF public._cerebro_borrador_vision_contiene(p_conv, v_campo, v_val, v_wamid) THEN
        RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'vision',
                                  'evento_id', p_evento_id, 'mensaje_ts', v_ts, 'wamid', v_wamid);
      END IF;
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    ELSE
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    END IF;
  END IF;

  -- No event id: the newest matching customer source within 24 h.
  SELECT se.id, se.contenido, se.creado_at, se.whatsapp_message_id
    INTO v_id, v_cont, v_ts, v_wamid
    FROM public.session_events se
   WHERE se.conversation_id = p_conv AND lower(se.tipo) = 'text'
     AND se.creado_at > now() - interval '24 hours'
     AND public._cerebro_borrador_texto_contiene(se.contenido, v_campo, v_val)
   ORDER BY se.creado_at DESC, se.id DESC LIMIT 1;
  IF FOUND THEN
    RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'text',
                              'evento_id', v_id, 'mensaje_ts', v_ts, 'wamid', v_wamid);
  END IF;
  IF public._cerebro_borrador_vision_contiene(p_conv, v_campo, v_val, NULL) THEN
    RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'vision',
                              'evento_id', NULL, 'mensaje_ts', now(), 'wamid', NULL);
  END IF;
  IF v_campo = 'monto' AND public._cerebro_borrador_cotizacion_coincide(p_conv, v_val) THEN
    RETURN jsonb_build_object('ok', true, 'valor', v_val, 'origen', 'agent',
                              'evento_id', NULL, 'mensaje_ts', now(), 'wamid', NULL);
  END IF;

  SELECT min(se.creado_at) INTO v_old
    FROM public.session_events se
   WHERE se.conversation_id = p_conv AND lower(se.tipo) = 'text'
     AND public._cerebro_borrador_texto_contiene(se.contenido, v_campo, v_val);
  IF v_old IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'datum_too_old');
  END IF;
  RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_dato_del_cliente(uuid, text, text, bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_dato_del_cliente(uuid, text, text, bigint) TO service_role;

-- ── The one insert path ──────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_registrar_dato(
  p_borrador uuid, p_parte uuid, p_campo text, p_valor text, p_estado text,
  p_origen text, p_rol text DEFAULT NULL, p_candidatos jsonb DEFAULT NULL,
  p_duda_motivo text DEFAULT NULL, p_evento_id bigint DEFAULT NULL,
  p_mensaje_ts timestamptz DEFAULT NULL, p_orden integer DEFAULT 0,
  p_wamid text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_conv  uuid;
  v_n     jsonb;
  v_val   text;
  v_origen text;
  v_id    bigint;
  v_prev  bigint;
  v_audio bigint;
BEGIN
  SELECT conversation_id INTO v_conv FROM public.cerebro_borrador WHERE id = p_borrador;
  IF v_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'sin_borrador');
  END IF;

  v_n := public._cerebro_borrador_dato_del_cliente(v_conv, p_campo, p_valor, p_evento_id);
  IF NOT coalesce((v_n ->> 'ok')::boolean, false) THEN
    RETURN v_n;
  END IF;
  v_val := v_n ->> 'valor';
  v_origen := coalesce(v_n ->> 'origen', p_origen, 'agent');

  -- A later customer text upgrades an audio-origin value to confirmed.
  IF lower(coalesce(p_origen, '')) = 'text' AND lower(coalesce(p_campo, '')) <> 'monto' THEN
    SELECT d.id INTO v_audio
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = p_borrador AND d.campo = p_campo AND d.valor = v_val
       AND d.origen = 'audio' AND d.reemplazado_en IS NULL AND d.estado = 'given'
     ORDER BY d.id DESC LIMIT 1;
    IF v_audio IS NOT NULL THEN
      UPDATE public.cerebro_borrador_dato
         SET estado = 'confirmed',
             evento_id = coalesce(p_evento_id, evento_id),
             mensaje_ts = coalesce(p_mensaje_ts, mensaje_ts),
             wamid = coalesce(p_wamid, wamid),
             orden = coalesce(p_orden, orden)
       WHERE id = v_audio;
      RETURN jsonb_build_object('ok', true, 'id', v_audio, 'valor', v_val,
                                'origen', 'text', 'upgraded', true);
    END IF;
  END IF;

  IF p_parte IS NOT NULL AND lower(coalesce(p_campo, '')) <> 'numero_recarga' THEN
    SELECT d.id INTO v_prev
      FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = p_parte AND d.campo = p_campo AND d.reemplazado_en IS NULL
     ORDER BY d.id DESC LIMIT 1;
    -- Mark it superseded BEFORE the insert: the partial unique index
    -- cerebro_borrador_dato_actual only covers rows with reemplazado_en IS NULL,
    -- so leaving the old row current while inserting the new one violates it.
    IF v_prev IS NOT NULL THEN
      UPDATE public.cerebro_borrador_dato SET reemplazado_en = now() WHERE id = v_prev;
    END IF;
  END IF;

  INSERT INTO public.cerebro_borrador_dato
    (borrador_id, parte_id, campo, valor, estado, rol, origen, candidatos, duda_motivo,
     evento_id, wamid, mensaje_ts, orden)
  VALUES
    (p_borrador, p_parte, p_campo, v_val, p_estado, p_rol, v_origen, p_candidatos, p_duda_motivo,
     p_evento_id, p_wamid, p_mensaje_ts, coalesce(p_orden, 0))
  RETURNING id INTO v_id;

  IF v_prev IS NOT NULL THEN
    UPDATE public.cerebro_borrador_dato SET reemplazado_por = v_id WHERE id = v_prev;
  END IF;

  RETURN jsonb_build_object('ok', true, 'id', v_id, 'valor', v_val, 'origen', v_origen);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_registrar_dato(uuid, uuid, text, text, text, text, text, jsonb, text, bigint, timestamptz, integer, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_registrar_dato(uuid, uuid, text, text, text, text, text, jsonb, text, bigint, timestamptz, integer, text)
  TO service_role;
