-- 443b_pedido_borrador_escritor_unico_resto.sql
-- F1 single-writer guard (WU14, part b). Depends on 443a (helper + trigger).
-- The other four legacy writers, restated from pg_get_functiondef on staging
-- (2026-12-03) with the same ONE added first statement. Signature, owner and
-- grants are preserved by CREATE OR REPLACE.
SET search_path TO 'public';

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
  v_opx uuid; v_cands uuid[]; v_lista text; v_cambios text[] := ARRAY[]::text[]; v_n2 text; v_card2 text; v_phone2 text; v_nn int;
  v_guardia text;
BEGIN
  -- D-2 single-writer guard (443): only the draft writer passes, through the
  -- transaction-local marker it sets in cerebro_registrar_envio.
  IF public._cerebro_borrador_legacy_omitir(p_conv) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv,
            (SELECT b.id FROM public.cerebro_borrador b
              WHERE b.conversation_id = p_conv AND b.estado = 'open'
              ORDER BY b.creado_at DESC, b.id DESC LIMIT 1),
            'leg:cerebro_guardar_beneficiario:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_beneficiario'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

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
      RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: ese destinatario es ' || v_pick.beneficiary_type || ' y no tiene tarjeta ni celular de tarjeta: su cuenta o numero se corrige con registrar_envio (una parte de ese servicio). Aqui solo se corrige el nombre.')::text; RETURN;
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

  -- (407) The data's service must belong to the target operation: a card is never
  -- written on a cash, zelle, recarga or mexico operation (production 4afda26a: the
  -- card data landed on the cash operation and the CUP part was lost). A rail-less
  -- operation still takes the card: it is the card that gives it its rail.
  IF v_r.o_op IS NOT NULL AND v_t IS NOT NULL
     AND cerebro_riel_op(v_r.o_op) IS NOT NULL
     AND cerebro_riel_op(v_r.o_op) NOT IN ('cuban_card', 'clasica', 'tropical', 'multiple_distribution') THEN
    RETURN QUERY SELECT NULL::uuid,
      ('NO SE GUARDO NADA: esa operacion es ' || cerebro_riel_op(v_r.o_op) || ' y la tarjeta no le pertenece; '
       || 'la tarjeta se guarda en la operacion de la tarjeta'
       || CASE WHEN cerebro_riel_op(v_r.o_op) = 'efectivo_usd'
               THEN ' (los datos de la entrega en efectivo se guardan con registrar_datos_entrega_efectivo)' ELSE '' END
       || '.')::text;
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
        || '. Usa registrar_envio, una parte por tarjeta. Si no esta claro a que tarjeta va el dato, o si el'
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
  -- D-2 single-writer guard (443): only the draft writer passes, through the
  -- transaction-local marker it sets in cerebro_registrar_envio.
  IF public._cerebro_borrador_legacy_omitir(p_conv) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv,
            (SELECT b.id FROM public.cerebro_borrador b
              WHERE b.conversation_id = p_conv AND b.estado = 'open'
              ORDER BY b.creado_at DESC, b.id DESC LIMIT 1),
            'leg:cerebro_guardar_zelle:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_zelle'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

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

CREATE OR REPLACE FUNCTION public.cerebro_guardar_zelle_auto(p_conv uuid, p_nombre text, p_cuenta text, p_exec text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_a text := cerebro_norm_cuenta_zelle(p_cuenta);
  v_n text := NULLIF(btrim(coalesce(p_nombre, '')), '');
  v_res record;
BEGIN
  -- D-2 single-writer guard (443): only the draft writer passes, through the
  -- transaction-local marker it sets in cerebro_registrar_envio.
  IF public._cerebro_borrador_legacy_omitir(p_conv) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv,
            (SELECT b.id FROM public.cerebro_borrador b
              WHERE b.conversation_id = p_conv AND b.estado = 'open'
              ORDER BY b.creado_at DESC, b.id DESC LIMIT 1),
            'leg:cerebro_guardar_zelle_auto:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_zelle_auto'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

  SELECT * INTO v_res FROM cerebro_resolver_operacion_beneficiario(p_conv,
           ARRAY['collecting_information','deposit_verification','ready_to_transfer','incident'], coalesce(v_a, ''));
  IF v_res.operation_id IS NOT NULL THEN
    RETURN QUERY SELECT * FROM cerebro_guardar_zelle(p_conv, coalesce(p_nombre, ''), coalesce(p_cuenta, ''), p_exec, v_res.operation_id, 'Registrar zelle auto');
  ELSIF v_res.resultado = 'ninguna' THEN
    IF v_a IS NOT NULL AND v_n IS NOT NULL THEN
      RETURN QUERY SELECT * FROM cerebro_guardar_zelle(p_conv, p_nombre, p_cuenta, p_exec, NULL, 'Registrar zelle auto');
    ELSE
      RETURN QUERY SELECT NULL::uuid, 'sin envio abierto: se espera el dato que falta para abrirlo'::text;
    END IF;
  ELSE
    RETURN QUERY SELECT * FROM cerebro_guardar_zelle(p_conv, coalesce(p_nombre, ''), coalesce(p_cuenta, ''), p_exec, NULL, 'Registrar zelle auto');
  END IF;
END $function$;

CREATE OR REPLACE FUNCTION public.cerebro_capturar_en_silencio(p_conv uuid, p_motivo text, p_nombre text, p_cuentas text[], p_multi boolean, p_exec text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_normas text[];
  v_cuenta text;
  v_res    record;
BEGIN
  -- D-2 single-writer guard (443): only the draft writer passes, through the
  -- transaction-local marker it sets in cerebro_registrar_envio.
  IF public._cerebro_borrador_legacy_omitir(p_conv) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv,
            (SELECT b.id FROM public.cerebro_borrador b
              WHERE b.conversation_id = p_conv AND b.estado = 'open'
              ORDER BY b.creado_at DESC, b.id DESC LIMIT 1),
            'leg:cerebro_capturar_en_silencio:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_capturar_en_silencio'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

  IF p_conv IS NULL OR coalesce(p_motivo, '') !~* '(bot pausado|chat asignado|un humano del equipo)' THEN
    RETURN QUERY SELECT NULL::uuid, 'no aplica: el silencio no es por atencion humana'::text; RETURN;
  END IF;
  IF coalesce(p_multi, false) THEN
    RETURN QUERY SELECT NULL::uuid, 'no se guarda: el lote es un reparto entre varias personas'::text; RETURN;
  END IF;

  SELECT array_agg(DISTINCT t.n) INTO v_normas
    FROM (SELECT cerebro_norm_cuenta_zelle(x) AS n FROM unnest(coalesce(p_cuentas, ARRAY[]::text[])) x) t
   WHERE t.n IS NOT NULL;
  IF v_normas IS NULL THEN
    RETURN QUERY SELECT NULL::uuid, 'sin cuenta Zelle en este lote'::text; RETURN;
  END IF;
  IF cardinality(v_normas) > 1 THEN
    RETURN QUERY SELECT NULL::uuid, 'no se guarda: el lote trae varias cuentas Zelle'::text; RETURN;
  END IF;
  -- the account as the customer wrote it
  SELECT x INTO v_cuenta FROM unnest(p_cuentas) x WHERE cerebro_norm_cuenta_zelle(x) = v_normas[1] LIMIT 1;

  IF EXISTS (
    SELECT 1
      FROM remittance_beneficiaries b
      JOIN remittance_operations o ON o.id = b.operation_id
     WHERE o.conversation_id = p_conv
       AND o.status IN ('collecting_information', 'deposit_verification', 'ready_to_transfer', 'incident')
       AND b.status = 'vigente' AND b.beneficiary_type = 'zelle'
       AND cerebro_norm_cuenta_zelle(b.zelle_account) IS NOT NULL
       AND cerebro_norm_cuenta_zelle(b.zelle_account) <> v_normas[1]
  ) THEN
    RETURN QUERY SELECT NULL::uuid, 'no se guarda: el envio ya tiene otro destinatario Zelle'::text; RETURN;
  END IF;

  -- (376) NEVER open a send. Only an open send the resolver names with certainty receives the account.
  SELECT * INTO v_res FROM cerebro_resolver_operacion_beneficiario(p_conv,
           ARRAY['collecting_information', 'deposit_verification', 'ready_to_transfer', 'incident'], v_cuenta);
  IF v_res.operation_id IS NULL THEN
    IF v_res.resultado = 'ninguna' THEN
      RETURN QUERY SELECT NULL::uuid, 'no se guarda: no hay un envio abierto donde guardarlo'::text; RETURN;
    END IF;
    RETURN QUERY SELECT NULL::uuid, 'no se guarda: hay varios envios abiertos y no se sabe a cual pertenece'::text; RETURN;
  END IF;

  RETURN QUERY SELECT * FROM cerebro_guardar_zelle(p_conv, coalesce(p_nombre, ''), v_cuenta, p_exec, v_res.operation_id, 'Registrar zelle auto');
END $function$;

