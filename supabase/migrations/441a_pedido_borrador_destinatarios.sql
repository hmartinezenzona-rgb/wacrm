-- 441a -- order draft materialization, part 1: materializable parts and the N-ary
-- recipient writer.
--
--   * _cerebro_borrador_huella(part): canonical fingerprint of a part, used to
--     detect an unchanged draft (materialization is idempotent by this hash).
--   * _cerebro_borrador_partes_materializables(conv): the draft parts the single
--     writer may materialize, already in the 436 `partes` shape plus `parte_id`.
--     Only active, complete, non-doubtful parts with a service minimum reached,
--     service not combo/visa, no admin-locked operation and, for card services,
--     a current card datum. A loose number is never a part, so it never yields
--     one.
--   * _cerebro_escribir_destinatarios(conv, op, filas, actor): the structured
--     N-ary card recipient writer. One generation (`block_index`) holds any
--     number of recipients with positions 1..N and source 'order_draft'. It is
--     idempotent by fingerprint: unchanged rows write nothing, an appended
--     recipient joins the current generation, and a changed set starts a new
--     generation with the older ones `reemplazado` (the latest Zelle kept).

-- (441a) Canonical fingerprint of a draft part in the 436 part shape.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_huella(p jsonb)
 RETURNS text
 LANGUAGE sql
 IMMUTABLE
AS $function$
  SELECT md5(jsonb_build_object(
    'servicio',      coalesce(p ->> 'servicio', ''),
    'monto_gyd',     coalesce(p ->> 'monto_gyd', ''),
    'tarjeta',       coalesce(p ->> 'tarjeta', ''),
    'celular',       coalesce(p ->> 'celular', ''),
    'nombre',        coalesce(p ->> 'nombre', ''),
    'zelle_cuenta',  coalesce(p ->> 'zelle_cuenta', ''),
    'zelle_nombre',  coalesce(p ->> 'zelle_nombre', ''),
    'clabe',         coalesce(p ->> 'clabe', ''),
    'banco',         coalesce(p ->> 'banco', ''),
    'direccion',     coalesce(p ->> 'direccion', ''),
    'tipo_mexico',   coalesce(p ->> 'tipo_mexico', ''),
    'numeros',       coalesce(p -> 'numeros_recarga', '[]'::jsonb)
  )::text);
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_huella(jsonb) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_huella(jsonb) TO service_role;

-- (441a) Parts the single writer may materialize, in the 436 `partes` shape plus parte_id.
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
    -- combo and visa are tracked but not materializable in F1 (416 refusal stays)
    CONTINUE WHEN v_p.servicio IN ('combo', 'visa');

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
      'numeros_recarga', v_nums
    );
    v_part := jsonb_set(v_part, '{huella}', to_jsonb(public._cerebro_borrador_huella(v_part)));
    v_out := v_out || jsonb_build_array(v_part);
  END LOOP;

  RETURN v_out;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_partes_materializables(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_partes_materializables(uuid) TO service_role;

-- (441a) N-ary structured recipient writer for card repartos.
CREATE OR REPLACE FUNCTION public._cerebro_escribir_destinatarios(p_conv uuid, p_op uuid, p_filas jsonb, p_actor text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_op       uuid := p_op;
  v_gate     jsonb;
  v_locked   boolean;
  v_account  uuid;
  v_block    int;
  v_cur_fp   text;
  v_new_fp   text;
  v_extra    boolean := false;
  v_pos      int;
  v_max_cur  int := 0;
  v_count    int := 0;
  v_zelle    int;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  IF v_op IS NULL THEN
    SELECT o.id INTO v_op
      FROM public.remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status NOT IN ('completed', 'cancelled')
       AND public.cerebro_riel_op(o.id) IN ('multiple_distribution', 'cuban_card', 'clasica', 'tropical')
     ORDER BY o.created_at DESC, o.id DESC
     LIMIT 1;
  END IF;
  -- The caller has just declared the service; fall back to any open operation of the
  -- conversation (the declaration may still be resolving its rail).
  IF v_op IS NULL THEN
    SELECT o.id INTO v_op
      FROM public.remittance_operations o
     WHERE o.conversation_id = p_conv
       AND o.status NOT IN ('completed', 'cancelled')
     ORDER BY o.created_at DESC, o.id DESC
     LIMIT 1;
  END IF;
  IF v_op IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'resultado', 'no_operation');
  END IF;

  v_gate := public._cerebro_servicio_verificar(p_conv, NULL);
  IF NOT coalesce((v_gate ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'servicio_gate:%', coalesce(v_gate ->> 'motivo', 'desconocido') USING ERRCODE = 'P0001';
  END IF;

  SELECT admin_locked_fields ? 'beneficiaries', account_id INTO v_locked, v_account
    FROM public.remittance_operations WHERE id = v_op;
  IF coalesce(v_locked, false) THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'protected_recipient', 'operation_id', v_op);
  END IF;

  -- Fingerprint of the incoming rows, ordered by position.
  SELECT coalesce(string_agg(concat_ws('|', x.posicion, x.tipo, coalesce(x.nombre, ''), coalesce(x.tarjeta, ''),
                                           coalesce(x.celular, ''), coalesce(x.zelle_cuenta, ''),
                                           coalesce(x.monto::text, ''), coalesce(x.moneda, '')), ';'
                             ORDER BY x.posicion), '')
    INTO v_new_fp
    FROM jsonb_to_recordset(coalesce(p_filas, '[]'::jsonb))
         AS x(posicion int, tipo text, nombre text, tarjeta text, celular text,
              zelle_cuenta text, monto numeric, moneda text);

  -- Fingerprint of the current order_draft generation.
  SELECT coalesce(string_agg(concat_ws('|', b.position, b.beneficiary_type, coalesce(b.name, ''),
                                           coalesce(b.card_number, ''), coalesce(b.phone, ''),
                                           coalesce(b.zelle_account, ''), coalesce(b.amount::text, ''),
                                           coalesce(b.currency, '')), ';' ORDER BY b.position), ''),
         coalesce(max(b.position), 0)
    INTO v_cur_fp, v_max_cur
    FROM public.remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.status = 'vigente' AND b.source = 'order_draft';

  IF v_cur_fp <> '' AND v_cur_fp = v_new_fp THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'unchanged', 'operation_id', v_op);
  END IF;

  -- An incoming set that only APPENDS positions after the current max joins the
  -- current generation (the existing recipients stay untouched).
  IF v_cur_fp <> '' THEN
    SELECT coalesce(string_agg(concat_ws('|', x.posicion, x.tipo, coalesce(x.nombre, ''), coalesce(x.tarjeta, ''),
                                           coalesce(x.celular, ''), coalesce(x.zelle_cuenta, ''),
                                           coalesce(x.monto::text, ''), coalesce(x.moneda, '')), ';'
                             ORDER BY x.posicion), '')
      INTO v_new_fp
      FROM jsonb_to_recordset(coalesce(p_filas, '[]'::jsonb))
           AS x(posicion int, tipo text, nombre text, tarjeta text, celular text,
                zelle_cuenta text, monto numeric, moneda text)
     WHERE x.posicion <= v_max_cur;
    v_extra := (v_new_fp = v_cur_fp)
               AND EXISTS (SELECT 1 FROM jsonb_to_recordset(coalesce(p_filas, '[]'::jsonb))
                                AS x(posicion int, tipo text, nombre text, tarjeta text, celular text,
                                     zelle_cuenta text, monto numeric, moneda text)
                            WHERE x.posicion > v_max_cur);
  END IF;

  IF v_extra THEN
    SELECT coalesce(max(b.block_index), 0) INTO v_block
      FROM public.remittance_beneficiaries b
     WHERE b.operation_id = v_op AND b.status = 'vigente' AND b.source = 'order_draft';
    INSERT INTO public.remittance_beneficiaries
      (operation_id, beneficiary_type, name, card_number, phone, zelle_account,
       amount, currency, position, block_index, source, status)
    SELECT v_op, x.tipo, x.nombre, x.tarjeta, x.celular, x.zelle_cuenta,
           x.monto, x.moneda, x.posicion, v_block, 'order_draft', 'vigente'
      FROM jsonb_to_recordset(coalesce(p_filas, '[]'::jsonb))
           AS x(posicion int, tipo text, nombre text, tarjeta text, celular text,
                zelle_cuenta text, monto numeric, moneda text)
     WHERE x.posicion > v_max_cur;
    GET DIAGNOSTICS v_count = ROW_COUNT;
    RETURN jsonb_build_object('ok', true, 'resultado', 'written', 'operation_id', v_op,
                              'block_index', v_block, 'filas', v_count, 'append', true);
  END IF;

  -- A changed set starts a new generation.
  SELECT coalesce(max(b.block_index), 0) + 1 INTO v_block
    FROM public.remittance_beneficiaries b WHERE b.operation_id = v_op;

  INSERT INTO public.remittance_beneficiaries
    (operation_id, beneficiary_type, name, card_number, phone, zelle_account,
     amount, currency, position, block_index, source, status)
  SELECT v_op, x.tipo, x.nombre, x.tarjeta, x.celular, x.zelle_cuenta,
         x.monto, x.moneda, x.posicion, v_block, 'order_draft', 'vigente'
    FROM jsonb_to_recordset(coalesce(p_filas, '[]'::jsonb))
         AS x(posicion int, tipo text, nombre text, tarjeta text, celular text,
              zelle_cuenta text, monto numeric, moneda text);
  GET DIAGNOSTICS v_count = ROW_COUNT;

  -- The newest generation replaces the older ones; the latest Zelle stays vigente
  -- (same rule as cerebro_escribir_bloque_beneficiario).
  SELECT max(b.block_index) INTO v_zelle
    FROM public.remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.beneficiary_type = 'zelle' AND b.block_index < v_block;

  UPDATE public.remittance_beneficiaries
     SET status = 'reemplazado', replaced_at = coalesce(replaced_at, now())
   WHERE operation_id = v_op AND block_index < v_block AND status <> 'reemplazado'
     AND block_index IS DISTINCT FROM v_zelle;

  UPDATE public.remittance_beneficiaries
     SET status = 'vigente', replaced_at = NULL
   WHERE operation_id = v_op AND block_index = v_zelle AND beneficiary_type = 'zelle'
     AND status <> 'vigente';

  RETURN jsonb_build_object('ok', true, 'resultado', 'written', 'operation_id', v_op,
                            'block_index', v_block, 'filas', v_count, 'append', false);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_escribir_destinatarios(uuid, uuid, jsonb, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_escribir_destinatarios(uuid, uuid, jsonb, text) TO service_role;
