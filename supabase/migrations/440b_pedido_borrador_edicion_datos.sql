-- 440b -- order draft edits: datum operations, duplicate phone confirmation,
-- cancel and the agent text wrapper.
--
-- Adds the second half of the single edit entry point (440a dispatches these
-- ops to _cerebro_borrador_editar_dato):
--   * fijar_dato      provenance-checked datum, supersedes the previous current
--                     value of its (part, field); a phone already on another
--                     card is refused duplicate_phone_unconfirmed and asked.
--   * mover_dato      correction by card last-4 (`a` ref); supersedes the value
--                     on its old part and stores it `confirmed`.
--   * confirmar_dato  resolves a doubtful phone/role (attaches a card_contact
--                     phone or a recarga/saldo target number); the part becomes
--                     complete. An admin-locked part rejects recipient edits
--                     with protected_recipient.
--   * confirmar_celular_duplicado  REQUIRES a cited customer message
--                     (mensaje_id) of this conversation, text/audio, at most
--                     24 h old and later than the duplicate question; else
--                     not_customer_written. A valid citation stores the phone
--                     on both cards, `confirmed` and `duplicado_confirmado`.
--   * cancelar_pedido closes `cancelled` when nothing materialized; otherwise
--                     use_modificar_operacion.
--   * cerebro_borrador_editar_texto  the tool wrapper: bad JSON returns an
--                     instruction text (bad_edit) and NEVER raises.
--
-- SECURITY DEFINER, fixed search_path, EXECUTE only for service_role.
--
-- Rollback: ROLLBACK-440b-pedido-borrador-edicion-datos.sql

-- ── Datum / duplicate / cancel operations ──────────────────────────────────
CREATE OR REPLACE FUNCTION public._cerebro_borrador_editar_dato(
  p_borrador uuid, p_edit jsonb, p_exec text, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op        text := lower(btrim(coalesce(p_edit ->> 'op', '')));
  v_conv      uuid;
  v_campo     text;
  v_rr        jsonb;
  v_pe        jsonb;
  v_parte     uuid;
  v_norm      jsonb;
  v_val       text;
  v_prov      jsonb;
  v_reg       jsonb;
  v_otro      uuid;
  v_otro_row  bigint;
  v_dd        public.cerebro_borrador_dato%ROWTYPE;
  v_rol       text;
  v_msg       bigint;
  v_tipo      text;
  v_ts        timestamptz;
  v_q         timestamptz;
  v_new       bigint;
  v_prev_id   bigint;
  v_recip     text[] := ARRAY['tarjeta','celular','nombre','zelle_cuenta','zelle_nombre',
                              'clabe','banco','direccion','tipo_mexico','numero_recarga'];
  v_campos    text[] := ARRAY['tarjeta','celular','nombre','zelle_cuenta','zelle_nombre',
                              'clabe','banco','direccion','tipo_mexico','numero_recarga'];
BEGIN
  SELECT b.conversation_id INTO v_conv
    FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  IF v_conv IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;

  IF v_op = 'fijar_dato' THEN
    v_campo := lower(btrim(coalesce(p_edit ->> 'campo', '')));
    IF v_campo = 'monto' THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;
    IF NOT (v_campo = ANY (v_campos)) THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    IF (v_campo = ANY (v_recip)) AND coalesce((v_pe ->> 'admin_locked')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'protected_recipient');
    END IF;
    v_norm := public._cerebro_borrador_normalizar(v_campo, p_edit ->> 'valor');
    IF NOT coalesce((v_norm ->> 'ok')::boolean, false) THEN RETURN v_norm; END IF;
    v_val := v_norm ->> 'valor';

    IF v_campo = 'celular' THEN
      SELECT p.id INTO v_otro
        FROM public.cerebro_borrador_parte p
        JOIN public.cerebro_borrador_dato d
          ON d.parte_id = p.id AND d.campo = 'celular'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       WHERE p.borrador_id = p_borrador AND p.estado = 'active'
         AND p.id <> v_parte AND d.valor = v_val
       ORDER BY p.posicion LIMIT 1;
      IF v_otro IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                        WHERE d.borrador_id = p_borrador AND d.campo = 'celular'
                          AND d.valor = v_val AND d.estado = 'doubtful'
                          AND d.reemplazado_en IS NULL
                          AND d.duda_motivo = 'duplicate_phone_unconfirmed') THEN
          INSERT INTO public.cerebro_borrador_dato
            (borrador_id, parte_id, campo, valor, estado, origen, candidatos, duda_motivo)
          VALUES (p_borrador, NULL, 'celular', v_val, 'doubtful', 'agent',
                  jsonb_build_array(jsonb_build_object('parte_id', v_parte)),
                  'duplicate_phone_unconfirmed');
        END IF;
        RETURN jsonb_build_object('ok', false, 'reason', 'duplicate_phone_unconfirmed');
      END IF;
    END IF;

    -- 439a's registrar_dato inserts before it supersedes, which collides with
    -- the partial unique index (parte_id, campo) on a second set of the same
    -- field. Supersede the previous value here first; the audio-origin
    -- upgrade candidate (same value, audio, given) is left for registrar_dato.
    IF v_campo <> 'numero_recarga' THEN
      SELECT d.id INTO v_prev_id
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = v_parte AND d.campo = v_campo AND d.reemplazado_en IS NULL
       ORDER BY d.id DESC LIMIT 1;
      UPDATE public.cerebro_borrador_dato d
         SET reemplazado_en = now()
       WHERE d.parte_id = v_parte AND d.campo = v_campo AND d.reemplazado_en IS NULL
         AND (d.valor <> v_val OR d.origen <> 'audio' OR d.estado <> 'given');
    END IF;

    v_reg := public._cerebro_borrador_registrar_dato(
               p_borrador, v_parte, v_campo, p_edit ->> 'valor', 'given', 'agent',
               NULL, NULL, NULL, NULL, NULL, 0, NULL);
    IF NOT coalesce((v_reg ->> 'ok')::boolean, false) THEN RETURN v_reg; END IF;
    IF v_prev_id IS NOT NULL THEN
      UPDATE public.cerebro_borrador_dato
         SET reemplazado_por = (v_reg ->> 'id')::bigint
       WHERE id = v_prev_id AND reemplazado_en IS NOT NULL;
    END IF;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'fijar_dato', 'parte', v_parte, 'campo', v_campo);

  ELSIF v_op = 'mover_dato' THEN
    v_campo := lower(btrim(coalesce(p_edit ->> 'campo', '')));
    IF NOT (v_campo = ANY (v_campos)) THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'a');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    IF (v_campo = ANY (v_recip)) AND coalesce((v_pe ->> 'admin_locked')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'protected_recipient');
    END IF;
    v_norm := public._cerebro_borrador_normalizar(v_campo, p_edit ->> 'valor');
    IF NOT coalesce((v_norm ->> 'ok')::boolean, false) THEN RETURN v_norm; END IF;
    v_val := v_norm ->> 'valor';
    -- Provenance first, before the value is moved away from its old part.
    v_prov := public._cerebro_borrador_dato_del_cliente(v_conv, v_campo, p_edit ->> 'valor', NULL);
    IF NOT coalesce((v_prov ->> 'ok')::boolean, false) THEN RETURN v_prov; END IF;
    -- Supersede the value wherever it currently sits outside the target part.
    UPDATE public.cerebro_borrador_dato d
       SET reemplazado_en = now()
      FROM public.cerebro_borrador_parte p
     WHERE d.parte_id = p.id AND p.borrador_id = p_borrador
       AND p.id <> v_parte AND d.campo = v_campo
       AND d.reemplazado_en IS NULL AND d.valor = v_val;
    -- Same index workaround as fijar_dato: clear the target's current value of
    -- the field first (the audio-origin upgrade candidate is left alone).
    IF v_campo <> 'numero_recarga' THEN
      SELECT d.id INTO v_prev_id
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = v_parte AND d.campo = v_campo AND d.reemplazado_en IS NULL
       ORDER BY d.id DESC LIMIT 1;
      UPDATE public.cerebro_borrador_dato d
         SET reemplazado_en = now()
       WHERE d.parte_id = v_parte AND d.campo = v_campo AND d.reemplazado_en IS NULL
         AND (d.valor <> v_val OR d.origen <> 'audio' OR d.estado <> 'given');
    END IF;
    v_reg := public._cerebro_borrador_registrar_dato(
               p_borrador, v_parte, v_campo, p_edit ->> 'valor', 'confirmed', 'agent',
               NULL, NULL, NULL, NULL, NULL, 0, NULL);
    IF NOT coalesce((v_reg ->> 'ok')::boolean, false) THEN RETURN v_reg; END IF;
    IF v_prev_id IS NOT NULL THEN
      UPDATE public.cerebro_borrador_dato
         SET reemplazado_por = (v_reg ->> 'id')::bigint
       WHERE id = v_prev_id AND reemplazado_en IS NOT NULL;
    END IF;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'mover_dato', 'parte', v_parte,
                              'campo', v_campo, 'estado', 'confirmed');

  ELSIF v_op = 'confirmar_dato' THEN
    v_campo := lower(btrim(coalesce(p_edit ->> 'campo', '')));
    IF v_campo NOT IN ('celular', 'tarjeta') THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
    END IF;
    v_norm := public._cerebro_borrador_normalizar(v_campo, p_edit ->> 'valor');
    IF NOT coalesce((v_norm ->> 'ok')::boolean, false) THEN RETURN v_norm; END IF;
    v_val := v_norm ->> 'valor';
    SELECT * INTO v_dd FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = p_borrador AND d.campo = v_campo AND d.valor = v_val
       AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
     ORDER BY d.id DESC LIMIT 1;
    IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;

    IF p_edit ? 'rol' THEN
      IF v_campo <> 'celular' THEN RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit'); END IF;
      v_rol := lower(btrim(coalesce(p_edit ->> 'rol', '')));
      IF v_rol NOT IN ('card_contact', 'recarga_target', 'saldo_target') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
      END IF;
      IF v_rol IN ('recarga_target', 'saldo_target') THEN
        IF v_rol = 'recarga_target' THEN
          v_parte := public._cerebro_borrador_recarga_pendiente(p_borrador);
        ELSE
          v_parte := public._cerebro_borrador_saldo_pendiente(p_borrador);
        END IF;
        IF v_parte IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'ambiguous_part'); END IF;
        UPDATE public.cerebro_borrador_dato
           SET campo = 'numero_recarga', parte_id = v_parte, rol = v_rol,
               estado = 'confirmed', pareo = 'edit', candidatos = NULL, duda_motivo = NULL
         WHERE id = v_dd.id;
      ELSE
        v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
        IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
        v_parte := (v_rr ->> 'parte_id')::uuid;
        v_pe := public._cerebro_borrador_parte_editable(v_parte);
        IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
        IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                     JOIN public.cerebro_borrador_parte p ON p.id = d.parte_id
                    WHERE p.borrador_id = p_borrador AND p.id <> v_parte
                      AND d.campo = 'celular' AND d.valor = v_val
                      AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
                      AND NOT d.duplicado_confirmado) THEN
          RETURN jsonb_build_object('ok', false, 'reason', 'duplicate_phone_unconfirmed');
        END IF;
        UPDATE public.cerebro_borrador_dato
           SET reemplazado_en = now()
         WHERE parte_id = v_parte AND campo = 'celular' AND reemplazado_en IS NULL;
        UPDATE public.cerebro_borrador_dato
           SET parte_id = v_parte, rol = 'card_contact', estado = 'confirmed',
               pareo = 'edit', candidatos = NULL, duda_motivo = NULL
         WHERE id = v_dd.id;
      END IF;
      UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
       WHERE id = p_borrador;
      RETURN jsonb_build_object('ok', true, 'op', 'confirmar_dato', 'parte', v_parte,
                                'rol', v_rol, 'estado', 'confirmed');
    END IF;

    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    IF v_campo = 'celular' THEN
      IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                   JOIN public.cerebro_borrador_parte p ON p.id = d.parte_id
                  WHERE p.borrador_id = p_borrador AND p.id <> v_parte
                    AND d.campo = 'celular' AND d.valor = v_val
                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
                    AND NOT d.duplicado_confirmado) THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'duplicate_phone_unconfirmed');
      END IF;
    END IF;
    UPDATE public.cerebro_borrador_dato
       SET reemplazado_en = now()
     WHERE parte_id = v_parte AND campo = v_campo AND reemplazado_en IS NULL;
    UPDATE public.cerebro_borrador_dato
       SET parte_id = v_parte, estado = 'confirmed', pareo = 'edit',
           candidatos = NULL, duda_motivo = NULL,
           rol = CASE WHEN v_campo = 'celular' THEN coalesce(rol, 'card_contact') ELSE rol END
     WHERE id = v_dd.id;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'confirmar_dato', 'parte', v_parte,
                              'campo', v_campo, 'estado', 'confirmed');

  ELSIF v_op = 'confirmar_celular_duplicado' THEN
    v_rr := public._cerebro_borrador_resolver_ref(p_borrador, p_edit -> 'ref');
    IF NOT coalesce((v_rr ->> 'ok')::boolean, false) THEN RETURN v_rr; END IF;
    v_parte := (v_rr ->> 'parte_id')::uuid;
    v_pe := public._cerebro_borrador_parte_editable(v_parte);
    IF NOT coalesce((v_pe ->> 'ok')::boolean, false) THEN RETURN v_pe; END IF;
    IF coalesce((v_pe ->> 'admin_locked')::boolean, false) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'protected_recipient');
    END IF;
    v_norm := public._cerebro_borrador_normalizar('celular', p_edit ->> 'celular');
    IF NOT coalesce((v_norm ->> 'ok')::boolean, false) THEN RETURN v_norm; END IF;
    v_val := v_norm ->> 'valor';
    v_msg := nullif(regexp_replace(coalesce(p_edit ->> 'mensaje_id', ''), '\D', '', 'g'), '')::bigint;
    IF v_msg IS NULL THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written'); END IF;
    SELECT lower(se.tipo), se.creado_at INTO v_tipo, v_ts
      FROM public.session_events se
     WHERE se.id = v_msg AND se.conversation_id = v_conv;
    IF NOT FOUND OR v_tipo NOT IN ('text', 'audio') THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    END IF;
    IF v_ts < now() - interval '24 hours' THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    END IF;
    SELECT max(d.creado_at) INTO v_q
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = p_borrador AND d.campo = 'celular' AND d.valor = v_val
       AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
       AND d.duda_motivo = 'duplicate_phone_unconfirmed';
    IF v_q IS NULL OR v_ts <= v_q THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'not_customer_written');
    END IF;
    SELECT d.id, d.parte_id INTO v_otro_row, v_otro
      FROM public.cerebro_borrador_dato d
      JOIN public.cerebro_borrador_parte p ON p.id = d.parte_id
     WHERE p.borrador_id = p_borrador AND p.id <> v_parte
       AND d.campo = 'celular' AND d.valor = v_val
       AND d.reemplazado_en IS NULL AND d.parte_id IS NOT NULL
     ORDER BY d.id LIMIT 1;
    IF v_otro_row IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'duplicate_phone_unconfirmed');
    END IF;
    -- Both cards keep the phone, formally confirmed by the cited message.
    UPDATE public.cerebro_borrador_dato
       SET duplicado_confirmado = true, confirmacion_evento_id = v_msg
     WHERE id = v_otro_row;
    UPDATE public.cerebro_borrador_dato
       SET reemplazado_en = now()
     WHERE borrador_id = p_borrador AND campo = 'celular'
       AND (parte_id = v_parte
            OR (parte_id IS NULL AND valor = v_val AND estado = 'doubtful'
                AND duda_motivo = 'duplicate_phone_unconfirmed'))
       AND reemplazado_en IS NULL;
    INSERT INTO public.cerebro_borrador_dato
      (borrador_id, parte_id, campo, valor, estado, rol, origen,
       evento_id, mensaje_ts, duplicado_confirmado, confirmacion_evento_id)
    VALUES (p_borrador, v_parte, 'celular', v_val, 'confirmed', 'card_contact',
            CASE WHEN v_tipo = 'audio' THEN 'audio' ELSE 'text' END,
            v_msg, v_ts, true, v_msg)
    RETURNING id INTO v_new;
    UPDATE public.cerebro_borrador SET ultima_parte_id = v_parte, actividad_at = now()
     WHERE id = p_borrador;
    RETURN jsonb_build_object('ok', true, 'op', 'confirmar_celular_duplicado',
                              'parte', v_parte, 'estado', 'confirmed');

  ELSIF v_op = 'cancelar_pedido' THEN
    UPDATE public.cerebro_borrador_parte p
       SET operacion_id = NULL
      FROM public.remittance_operations o
     WHERE o.id = p.operacion_id AND o.status = 'cancelled'
       AND p.borrador_id = p_borrador;
    IF EXISTS (SELECT 1 FROM public.cerebro_borrador_parte
                WHERE borrador_id = p_borrador AND operacion_id IS NOT NULL) THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'use_modificar_operacion');
    END IF;
    UPDATE public.cerebro_borrador
       SET estado = 'closed', motivo_cierre = 'cancelled', cerrado_at = now(),
           actividad_at = now()
     WHERE id = p_borrador AND estado = 'open';
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, entrada)
    VALUES (v_conv, p_borrador, 'close:' || p_borrador::text || ':cancel',
            'close', p_actor, jsonb_build_object('motivo', 'cancelled'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('ok', true, 'op', 'cancelar_pedido',
                              'estado', 'closed', 'motivo', 'cancelled');
  END IF;

  RETURN jsonb_build_object('ok', false, 'reason', 'bad_edit');
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_editar_dato(uuid, jsonb, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_editar_dato(uuid, jsonb, text, text) TO service_role;

-- ── The agent tool wrapper ─────────────────────────────────────────────────
-- Bad JSON is a data oddity: return an instruction text (bad_edit) and never
-- raise. A valid batch delegates to cerebro_borrador_editar and returns its
-- render as text for the tool.
CREATE OR REPLACE FUNCTION public.cerebro_borrador_editar_texto(
  p_conv uuid, p_ediciones text, p_exec text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_json jsonb;
  v_res  jsonb;
BEGIN
  BEGIN
    v_json := p_ediciones::jsonb;
  EXCEPTION WHEN OTHERS THEN
    RETURN 'Edicion invalida (bad_edit): envia un arreglo JSON de operaciones con el campo "op" '
        || '(agregar_parte, fijar_monto, fijar_total, cambiar_servicio, quitar_parte, fijar_dato, '
        || 'mover_dato, confirmar_dato, confirmar_celular_duplicado, cancelar_pedido).';
  END;
  IF v_json IS NULL THEN
    RETURN 'Edicion invalida (bad_edit): no se recibieron ediciones.';
  END IF;
  v_res := public.cerebro_borrador_editar(p_conv, v_json, p_exec);
  RETURN v_res::text;
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_borrador_editar_texto(uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_borrador_editar_texto(uuid, text, text) TO service_role;
