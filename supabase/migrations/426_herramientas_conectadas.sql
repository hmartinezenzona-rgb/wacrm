-- =====================================================================
-- 426 the agent is never told about a tool it does not have (and partial data)
--
-- 2026-11-30/12-01: the Decisor still ordered tools disconnected on 2026-11-28;
-- execution 902392 ran 12 model calls with zero tool nodes and failed. Two SQL
-- functions also returned messages naming those tools, and registrar_envio could
-- not accept the partial data the disconnected writers accepted.
--
--   cerebro_guardar_beneficiario: messages name registrar_envio, not the dead tools.
--   cerebro_registrar_envio:
--     * a part may omit monto_gyd when one open operation of that rail already has
--       an agreed amount (the money did not change, only the recipient arrived);
--     * a card reparto slot may omit it too: the slot is written and the writer
--       reports what is still missing, like registrar_reparto_multiple did;
--     * the quote sum is only checked when every part of the service has an amount.
--
-- Guarded by supabase/staging/assertions/registrar-envio-parcial.sql.
-- Rollback: ROLLBACK-426-herramientas-conectadas.sql
-- =====================================================================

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

CREATE OR REPLACE FUNCTION public.cerebro_registrar_envio(p_conv uuid, p_plan jsonb, p_actor text DEFAULT 'agent:registrar_envio'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_partes   jsonb := coalesce(p_plan -> 'partes', '[]'::jsonb);
  v_total    numeric := nullif(p_plan ->> 'total_gyd', '')::numeric;
  v_actor    text := coalesce(nullif(btrim(p_actor), ''), 'agent:registrar_envio');
  v_p        jsonb;
  v_serv     text;
  v_monto    numeric;
  v_tarjeta  text;
  v_cel      text;
  v_nombre   text;
  v_zelle    text;
  v_clabe    text;
  v_banco    text;
  v_direccion text;
  v_tipo_mex text;
  v_nums     text[];
  v_cel_tarjetas text[] := ARRAY[]::text[];
  v_faltantes text[] := ARRAY[]::text[];
  v_suma     numeric := 0;
  v_primera  boolean := true;
  v_escrito  jsonb := '[]'::jsonb;
  v_plan     jsonb;
  v_aplicado boolean := false;
  v_servs    jsonb := '[]'::jsonb;   -- (423) one entry per service, amounts summed
  v_s        jsonb;
  v_i        int;
  v_idx      int;
  v_ord      bigint;                 -- (424) position of the part in the plan
  v_ops      numeric;                -- (426) agreed amount of the open operation
  v_nops     int;
  v_rep      int;
  v_res2     jsonb := '[]'::jsonb;   -- (426) parts after the partial-amount pass
  v_srv2     text;
  v_m2       numeric;
  v_parte    jsonb;                  -- (426) part under the partial-amount pass
  v_slot     int;                    -- (424) position of the part within its service
  c_servicios constant text[] := ARRAY['remesa','cuban_card','clasica','tropical','zelle',
                                       'efectivo_usd','recarga','saldo','combo','visa','mexico'];
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));
  -- (419) This call owns the split: the declaration path must not split on its own.
  PERFORM set_config('wacrm.registrar_envio', '1', true);

  -- (419) LAW: the amount of each part comes from the quote the bot already gave, never
  -- from the plan the model sends. Same evidence as _cerebro_sembrar_montos_cotizados:
  -- the tool_execution_log rows 231 leaves. Quotes before the last closed send do not count.
  DECLARE
    v_corte    timestamptz;
    v_q        numeric;
    v_parte    jsonb;
    v_res      jsonb := '[]'::jsonb;
    v_quotes   jsonb := '{}'::jsonb;   -- (425) last quote per service, in GYD
    v_nparts   int;
    v_sum_serv numeric;
    v_srv      text;
  BEGIN
    SELECT max(coalesce(o.completed_at, o.status_changed_at, o.updated_at)) INTO v_corte
      FROM remittance_operations o
     WHERE o.conversation_id = p_conv AND o.status IN ('completed', 'cancelled');
    -- (425) the quote is the amount of the SERVICE, read once per service
    FOR v_srv IN SELECT DISTINCT lower(btrim(coalesce(e ->> 'servicio', '')))
                   FROM jsonb_array_elements(v_partes) e LOOP
      SELECT (l.arguments ->> 0)::numeric INTO v_q
        FROM tool_execution_log l
       WHERE l.conversation_id = p_conv
         AND l.outcome = v_srv
         AND l.tool_name IN ('calcular_usd', 'calcular_usd_desde_gyd', 'calcular_envio', 'calcular_inverso')
         AND (l.arguments ->> 0) ~ '^[0-9]+([.][0-9]+)?$'
         AND (v_corte IS NULL OR l.created_at > v_corte)
       ORDER BY l.created_at DESC, l.id DESC LIMIT 1;
      IF coalesce(v_q, 0) > 0 THEN
        v_quotes := jsonb_set(v_quotes, ARRAY[v_srv], to_jsonb(v_q));
      END IF;
    END LOOP;
    -- A service quoted once with ONE part takes the quote. With SEVERAL parts the quote
    -- belongs to their sum: each part keeps the amount the customer agreed, or the plan
    -- is refused below. It never replaces one person's part with the whole.
    FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
      v_srv := lower(btrim(coalesce(v_parte ->> 'servicio', '')));
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      IF v_nparts = 1 THEN
        v_q := (v_quotes ->> v_srv)::numeric;
        IF coalesce(v_q, 0) > 0 THEN
          v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_q));
        END IF;
      END IF;
      v_res := v_res || v_parte;
    END LOOP;
    v_partes := v_res;
    -- Several parts of one service must add up to the quote of that service.
    FOR v_srv IN SELECT k FROM jsonb_object_keys(v_quotes) k LOOP
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      CONTINUE WHEN v_nparts < 2;
      -- (426) a slot without amount is completed later; the sum is only checked when
      -- every part of the service has one.
      SELECT count(*) INTO v_nparts FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv
         AND nullif(e ->> 'monto_gyd', '')::numeric IS NULL;
      CONTINUE WHEN v_nparts > 0;
      SELECT sum(nullif(e ->> 'monto_gyd', '')::numeric) INTO v_sum_serv
        FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv;
      v_q := (v_quotes ->> v_srv)::numeric;
      IF abs(coalesce(v_sum_serv, 0) - v_q) > 0.01 THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
          'faltantes', jsonb_build_array(
            format('%s: las partes suman %s GYD y la cotizacion es %s GYD; reparte el monto cotizado entre las partes',
                   v_srv, trim_scale(coalesce(v_sum_serv, 0)), trim_scale(v_q))));
      END IF;
    END LOOP;
    v_total := NULL;   -- the plan's total is the sum of the resolved amounts
  END;

  -- (426) Partial data. A part may arrive without an amount when the money is already
  -- known (the open operation's agreed amount) or when it is one slot of a card reparto
  -- that the writer completes later. The quote law above still wins.
  FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_srv2 := lower(btrim(coalesce(v_parte ->> 'servicio', '')));
    v_m2 := nullif(v_parte ->> 'monto_gyd', '')::numeric;
    IF coalesce(v_m2, 0) <= 0 THEN
      SELECT count(*) INTO v_rep FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_srv2;
      SELECT sum(o.quoted_source_amount), count(*) INTO v_ops, v_nops
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv
         AND o.status NOT IN ('completed', 'cancelled')
         AND coalesce(o.quoted_source_amount, 0) > 0
         AND (public.cerebro_riel_op(o.id) = v_srv2
              OR (v_srv2 IN ('clasica', 'tropical', 'cuban_card')
                  AND public.cerebro_riel_op(o.id) = 'multiple_distribution'));
      IF v_rep = 1 AND coalesce(v_ops, 0) > 0 AND coalesce(v_nops, 0) = 1 THEN
        v_parte := jsonb_set(v_parte, '{monto_gyd}', to_jsonb(v_ops));
      END IF;
    END IF;
    v_res2 := v_res2 || v_parte;
  END LOOP;
  v_partes := v_res2;

  IF jsonb_typeof(v_partes) IS DISTINCT FROM 'array' OR jsonb_array_length(v_partes) = 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', jsonb_build_array('el plan no tiene partes'));
  END IF;

  -- 1. validate every part per service
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    IF NOT (v_serv = ANY (c_servicios)) THEN
      v_faltantes := v_faltantes || ('servicio invalido: ' || coalesce(v_serv, '?'))::text;
      CONTINUE;
    END IF;
    -- (416) Services this function does not write yet are refused loudly instead of
    -- passing with ok=true and no recipient (production 2026-11-29).
    IF v_serv IN ('combo', 'visa', 'saldo') THEN
      v_faltantes := v_faltantes || (v_serv || ': registrar_envio todavia no lo escribe; lo registra una persona')::text;
      CONTINUE;
    END IF;
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    IF v_monto IS NULL OR v_monto <= 0 THEN
      -- (426) a card reparto slot may arrive without an amount: the writer keeps the slot
      -- and the answer says what is still missing. Any other part needs a monto.
      IF NOT (v_serv IN ('clasica', 'tropical', 'cuban_card')
              AND (SELECT count(*) FROM jsonb_array_elements(v_partes) e
                    WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_serv) >= 2) THEN
        v_faltantes := v_faltantes || (v_serv || ': falta el monto en GYD')::text;
      END IF;
    ELSE
      v_suma := v_suma + v_monto;
    END IF;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := nullif(btrim(coalesce(v_p ->> 'nombre', '')), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := nullif(btrim(coalesce(v_p ->> 'banco', '')), '');
    v_direccion := nullif(btrim(coalesce(v_p ->> 'direccion', '')), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));

    IF v_serv = 'recarga' THEN
      IF v_tarjeta IS NOT NULL THEN
        v_faltantes := v_faltantes || 'recarga: una recarga no lleva tarjeta'::text;
      END IF;
      IF jsonb_array_length(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) = 0 THEN
        v_faltantes := v_faltantes || 'recarga: falta el numero de Cuba'::text;
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF v_zelle IS NULL THEN
        v_faltantes := v_faltantes || 'zelle: falta el correo o la cuenta'::text;
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF coalesce(v_cel, '') = '' THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta el celular de quien recibe'::text;
      END IF;
      IF v_direccion IS NULL THEN
        v_faltantes := v_faltantes || 'efectivo_usd: falta la direccion en Cuba'::text;
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF v_tipo_mex NOT IN ('cuenta', 'retiro') THEN
        v_faltantes := v_faltantes || 'mexico: tipo debe ser cuenta o retiro'::text;
      END IF;
      IF v_tipo_mex = 'cuenta' AND v_clabe IS NULL THEN
        v_faltantes := v_faltantes || 'mexico: falta la CLABE'::text;
      END IF;
    ELSE
      IF v_tarjeta IS NOT NULL AND length(v_tarjeta) <> 16 THEN
        v_faltantes := v_faltantes || (v_serv || ': la tarjeta no tiene 16 digitos')::text;
      END IF;
      IF v_cel IS NOT NULL THEN
        v_cel_tarjetas := v_cel_tarjetas || v_cel;
      END IF;
    END IF;
  END LOOP;

  -- 2. a phone of a card recipient is never a recarga number
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    IF lower(btrim(coalesce(v_p ->> 'servicio', ''))) = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF v_nums && v_cel_tarjetas THEN
        v_faltantes := v_faltantes || 'la recarga trae un celular que es de una tarjeta'::text;
      END IF;
    END IF;
  END LOOP;

  IF v_total IS NOT NULL AND abs(v_suma - v_total) > 0.01 THEN
    v_faltantes := v_faltantes || format('las partes suman %s GYD y el total es %s GYD', v_suma, v_total)::text;
  END IF;

  IF cardinality(v_faltantes) > 0 THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                              'faltantes', to_jsonb(v_faltantes));
  END IF;

  -- (423) A service may appear in several parts (two Zelle recipients of ONE deposit).
  -- The split of the deposit is per service, so the parts are grouped by service: each
  -- service is declared once with the sum of its parts, and every part then writes its
  -- own recipient.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_idx := NULL;
    FOR v_i IN 0 .. jsonb_array_length(v_servs) - 1 LOOP
      IF v_servs -> v_i ->> 'servicio' = v_serv THEN v_idx := v_i; EXIT; END IF;
    END LOOP;
    IF v_idx IS NULL THEN
      v_servs := v_servs || jsonb_build_array(
        jsonb_build_object('servicio', v_serv, 'monto_gyd', coalesce(v_monto, 0)));
    ELSE
      v_servs := jsonb_set(v_servs, ARRAY[v_idx::text, 'monto_gyd'],
                           to_jsonb((v_servs -> v_idx ->> 'monto_gyd')::numeric + coalesce(v_monto, 0)));
    END IF;
  END LOOP;

  -- 3a. the service is declared once per distinct service, with the sum of its parts
  FOR v_s IN SELECT * FROM jsonb_array_elements(v_servs) LOOP
    DECLARE
      v_monto_serv numeric;
      v_sin int;
    BEGIN
      -- (426) the declared amount is the sum of the parts; when a slot has no amount
      -- yet, the open operation's agreed amount rules instead of a partial sum.
      SELECT sum(nullif(e ->> 'monto_gyd', '')::numeric),
             count(*) FILTER (WHERE nullif(e ->> 'monto_gyd', '') IS NULL)
        INTO v_monto_serv, v_sin
        FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio';
      IF coalesce(v_sin, 0) > 0 THEN
        SELECT sum(o.quoted_source_amount) INTO v_monto_serv
          FROM remittance_operations o
         WHERE o.conversation_id = p_conv
           AND o.status NOT IN ('completed', 'cancelled')
           AND coalesce(o.quoted_source_amount, 0) > 0
           AND (public.cerebro_riel_op(o.id) = v_s ->> 'servicio'
                OR (v_s ->> 'servicio' IN ('clasica', 'tropical', 'cuban_card')
                    AND public.cerebro_riel_op(o.id) = 'multiple_distribution'));
      END IF;
      v_monto_serv := coalesce(v_monto_serv, (v_s ->> 'monto_gyd')::numeric);
      IF v_primera THEN
        PERFORM public.cerebro_declarar_servicio(p_conv, v_s ->> 'servicio', v_actor, v_monto_serv);
        v_primera := false;
      ELSE
        PERFORM public.cerebro_aplicar_servicio(p_conv, v_s ->> 'servicio', 'agregar', v_actor, p_exec,
                                                v_monto_serv);
      END IF;
    END;
  END LOOP;

  -- 3b0. (424) A card service with two or more parts is a reparto: ONE call with
  -- every card and its own share, so each person gets a slot and an amount (the
  -- blocks retired with registrar_reparto_multiple cannot do it any more).
  DECLARE
    v_slots_t text[] := ARRAY[NULL, NULL, NULL];
    v_slots_c text[] := ARRAY[NULL, NULL, NULL];
    v_slots_m text[] := ARRAY[NULL, NULL, NULL];
    v_slot    int;
    v_cards   int;
  BEGIN
    FOR v_s IN SELECT * FROM jsonb_array_elements(v_servs) LOOP
      CONTINUE WHEN (v_s ->> 'servicio') NOT IN ('clasica', 'tropical', 'cuban_card');
      SELECT count(*) INTO v_cards FROM jsonb_array_elements(v_partes) e
       WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio';
      CONTINUE WHEN v_cards < 2;
      IF v_cards > 3 THEN
        RETURN jsonb_build_object('ok', false, 'motivo', 'plan_incompleto',
                                  'faltantes', jsonb_build_array(
                                    (v_s ->> 'servicio') || ': un envio admite hasta 3 tarjetas'));
      END IF;
      v_slot := 0;
      v_slots_t := ARRAY[NULL, NULL, NULL];
      v_slots_c := ARRAY[NULL, NULL, NULL];
      v_slots_m := ARRAY[NULL, NULL, NULL];
      FOR v_p IN SELECT e FROM jsonb_array_elements(v_partes) e
                  WHERE lower(btrim(coalesce(e ->> 'servicio', ''))) = v_s ->> 'servicio' LOOP
        v_slot := v_slot + 1;
        v_slots_t[v_slot] := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
        v_slots_c[v_slot] := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
        v_slots_m[v_slot] := CASE WHEN (v_s ->> 'servicio') = 'cuban_card'
                                  THEN trim_scale(nullif(v_p ->> 'monto_gyd', '')::numeric)::text || ' CUP'
                                  ELSE trim_scale(public._cerebro_usd_parte(v_s ->> 'servicio',
                                                                            nullif(v_p ->> 'monto_gyd', '')::numeric))::text
                                       || ' USD ' || initcap(v_s ->> 'servicio') END;
      END LOOP;
      PERFORM public.cerebro_guardar_reparto(p_conv,
        v_slots_t[1], v_slots_c[1], v_slots_m[1],
        v_slots_t[2], v_slots_c[2], v_slots_m[2],
        v_slots_t[3], v_slots_c[3], v_slots_m[3], p_exec);
    END LOOP;
  END;

  -- 3b. every part writes its own recipient
  FOR v_p, v_ord IN SELECT e.value, e.ord
                       FROM jsonb_array_elements(v_partes) WITH ORDINALITY e(value, ord) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_monto := nullif(v_p ->> 'monto_gyd', '')::numeric;
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_nombre := coalesce(nullif(btrim(coalesce(v_p ->> 'nombre', '')), ''), '');
    v_zelle := coalesce(nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), ''), '');
    v_clabe := nullif(regexp_replace(coalesce(v_p ->> 'clabe', ''), '\D', '', 'g'), '');
    v_banco := coalesce(nullif(btrim(coalesce(v_p ->> 'banco', '')), ''), '');
    v_direccion := coalesce(nullif(btrim(coalesce(v_p ->> 'direccion', '')), ''), '');
    v_tipo_mex := lower(btrim(coalesce(v_p ->> 'tipo_mexico', 'cuenta')));
    -- (424) the slot this part occupies within its service: 1, 2, 3...
    SELECT count(*) INTO v_slot
      FROM jsonb_array_elements(v_partes) WITH ORDINALITY x(e, ord)
     WHERE x.ord <= v_ord
       AND lower(btrim(coalesce(x.e ->> 'servicio', ''))) = v_serv;

    -- (424) a card service with several parts is written above, all at once
    IF v_serv IN ('clasica', 'tropical', 'cuban_card') AND v_tarjeta IS NOT NULL
       AND (SELECT count(*) FROM jsonb_array_elements(v_partes) x
             WHERE lower(btrim(coalesce(x ->> 'servicio', ''))) = v_serv) >= 2 THEN
      v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
      CONTINUE;
    END IF;

    IF v_serv = 'recarga' THEN
      DECLARE
        v_nums_txt text;
      BEGIN
        SELECT coalesce(string_agg(x, ' '), '') INTO v_nums_txt
          FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
        PERFORM public.crm_registrar_numeros_recarga(p_conv, v_nums_txt, true, v_actor);
      END;
    ELSIF v_serv = 'zelle' THEN
      -- (423) agregar=true: a new account is a NEW recipient, never the 285 ambiguity
      -- refusal. p_monto is USD, so the part's GYD is converted by the service's rate.
      PERFORM public.cerebro_guardar_zelle(p_conv, v_nombre, v_zelle, p_exec,
                                           NULL, 'registrar_beneficiario_zelle', NULL, true,
                                           public._cerebro_usd_parte('zelle', v_monto));
    ELSIF v_serv = 'efectivo_usd' THEN
      -- (424) one cash recipient per position, each with its own amount (342)
      PERFORM public.crm_registrar_datos_entrega_efectivo(p_conv, v_cel, v_direccion, NULL, v_nombre,
                                                          v_slot,
                                                          public._cerebro_usd_parte('efectivo_usd', v_monto));
    ELSIF v_serv = 'mexico' THEN
      -- (415) The part's amount is already on the operation (the apply above set it).
      -- Passing it again to the Mexico writer with p_agregar=false made it refuse and the
      -- recipient was never written (production 2026-11-29: registrar_envio_no_escribio).
      PERFORM public.cerebro_guardar_beneficiario_mexico(
        p_conv,
        CASE WHEN v_tipo_mex = 'retiro' THEN 'mexico_retiro' ELSE 'mexico_cuenta' END,
        CASE WHEN v_tipo_mex = 'retiro' THEN NULL ELSE v_clabe END,
        v_banco, v_nombre, v_cel, p_exec, NULL,
        -- (424) the second and later recipients of the plan are appended, each with its amount
        v_slot > 1,
        CASE WHEN v_slot > 1 THEN public._cerebro_usd_parte('mexico', v_monto) END);
    ELSIF v_tarjeta IS NOT NULL THEN
      -- (421) clasica / tropical take only the card and the phone: never a name.
      IF v_serv IN ('clasica', 'tropical') THEN v_nombre := ''; END IF;
      PERFORM public.cerebro_guardar_beneficiario(p_conv, v_nombre, v_tarjeta, coalesce(v_cel, ''), p_exec);
    END IF;

    v_escrito := v_escrito || jsonb_build_object('servicio', v_serv, 'monto_gyd', v_monto);
  END LOOP;

  -- (413) Every writer is checked: PERFORM discarded the answer and Mexico could fail
  -- silently while the tool said ok=true (production 2026-11-29). If a recipient the plan
  -- asked for is not there, the whole statement is rolled back and the tool reports it.
  FOR v_p IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    v_serv := lower(btrim(coalesce(v_p ->> 'servicio', '')));
    v_tarjeta := nullif(regexp_replace(coalesce(v_p ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_p ->> 'celular', ''), '\D', '', 'g'), '');
    v_zelle := nullif(btrim(coalesce(v_p ->> 'zelle_cuenta', '')), '');
    IF v_serv = 'recarga' THEN
      SELECT coalesce(array_agg(x), ARRAY[]::text[]) INTO v_nums
        FROM jsonb_array_elements_text(coalesce(v_p -> 'numeros_recarga', '[]'::jsonb)) x;
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'recarga' AND b.phone = ANY (v_nums)) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: recarga' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'zelle' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.zelle_account = v_zelle) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: zelle' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'efectivo_usd' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.beneficiary_type = 'efectivo_usd' AND b.phone = v_cel) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: efectivo_usd' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_serv = 'mexico' THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND o.service_type = 'mexico') THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: mexico' USING ERRCODE = 'P0001';
      END IF;
    ELSIF v_tarjeta IS NOT NULL THEN
      IF NOT EXISTS (SELECT 1 FROM public.remittance_beneficiaries b
                       JOIN public.remittance_operations o ON o.id = b.operation_id
                      WHERE o.conversation_id = p_conv AND b.status = 'vigente'
                        AND b.card_number = v_tarjeta) THEN
        RAISE EXCEPTION 'registrar_envio_no_escribio: %', v_serv USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  -- (419) ONE writer: with two or more parts this call also leaves the planned split, so
  -- the deposit applies it by itself. If the deposit was already verified before the plan,
  -- it is applied here; the agent never calls repartir_envio.
  DECLARE
    v_servs_n     int;
    v_plan_partes jsonb := '[]'::jsonb;
    v_holder      uuid;
  BEGIN
    SELECT count(*) INTO v_servs_n FROM jsonb_array_elements(v_servs);
    IF v_servs_n >= 2 THEN
      v_plan_partes := v_servs;
      v_plan := _cerebro_reparto_planear(p_conv, v_plan_partes, true, v_actor);
      IF NOT coalesce((v_plan ->> 'ok')::boolean, false) THEN
        RAISE EXCEPTION 'registrar_envio_sin_plan: %', coalesce(v_plan ->> 'texto', v_plan ->> 'motivo') USING ERRCODE = 'P0001';
      END IF;
      SELECT o.id INTO v_holder
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.status NOT IN ('completed', 'cancelled')
         AND o.mixed_group_id IS NULL
         AND (EXISTS (SELECT 1 FROM depositos_mmg d WHERE d.operation_id = o.id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL)
              OR EXISTS (SELECT 1 FROM remittance_operation_receipts r WHERE r.operation_id = o.id))
       ORDER BY o.created_at DESC, o.id LIMIT 1;
      IF v_holder IS NOT NULL THEN
        v_aplicado := _cerebro_aplicar_plan_reparto(p_conv, v_holder);
      END IF;
    END IF;
  END;

  -- (420) The resolved state keeps each part's real amount (the operations are written now);
  -- the resolver's minimum is never stored as if it were the agreed amount.
  UPDATE cerebro_servicio_resuelto r
     SET partes = _cerebro_partes_con_monto_real(p_conv, r.partes),
         version = r.version + 1
   WHERE r.conversation_id = p_conv
     AND r.partes IS DISTINCT FROM _cerebro_partes_con_monto_real(p_conv, r.partes);

  RETURN jsonb_build_object('ok', true, 'escrito', v_escrito, 'total_gyd', v_suma,
                            'faltantes', '[]'::jsonb,
                            'plan', v_plan,
                            'plan_aplicado', v_aplicado);
END $function$;
