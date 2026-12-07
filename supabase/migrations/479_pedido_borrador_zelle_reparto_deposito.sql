-- 479 -- cerebro_guardar_zelle: the deposit backs the Zelle split
-- (real case 9e338224, Raul, 2026-12-07). Body built from the LIVE staging
-- function (with the 443 single-writer guard), not from the 404 file.
-- With a verified deposit and a destination already fixed, the recipients
-- are split from that destination and it does not move (200 + 100 = 300
-- against a 200 USD deposit was the defect).
-- Rollback: ROLLBACK-479-pedido-borrador-zelle-reparto-deposito.sql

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
  v_dest_prev numeric; v_reparto numeric;  -- (479)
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

  -- (336/479) Register everything; never block. When every recipient in force
  -- has an amount, the destination total is their sum -- UNLESS a verified
  -- deposit backs a destination already fixed: then the money is split from
  -- that destination and the destination does not move (real case 9e338224:
  -- 200 + 100 = 300 against a 200 USD deposit).
  IF v_r.o_op IS NOT NULL AND v_cnt > 0 THEN
    v_sum := 0; v_hueco := false;
    SELECT o.quoted_destination_amount INTO v_dest_prev
      FROM remittance_operations o WHERE o.id = v_r.o_op;
    FOR v_i IN 1 .. v_cnt LOOP
      IF v_amts[v_i] IS NULL THEN v_hueco := true; ELSE v_sum := v_sum + v_amts[v_i]; END IF;
    END LOOP;
    IF NOT v_hueco AND v_sum > 0 THEN
      SELECT f.depositado INTO v_dep FROM cerebro_fondos_operacion(v_r.o_op) f;
      -- (479) The deposit decides the split: the block is rebalanced to the
      -- destination it already backs, so the recipients written from it never
      -- exceed the money. The rows are written later from these arrays.
      IF coalesce(current_setting('wacrm.registrar_envio', true), '') = ''
         AND coalesce(v_dep, 0) > 0 AND v_dest_prev IS NOT NULL AND v_sum > v_dest_prev THEN
        v_reparto := round(v_dest_prev / v_cnt, 2);
        FOR v_i IN 1 .. v_cnt LOOP
          v_amts[v_i] := CASE WHEN v_i = v_cnt THEN v_dest_prev - v_reparto * (v_cnt - 1) ELSE v_reparto END;
        END LOOP;
        v_sum := v_dest_prev;
        v_aviso := ' AVISO: el deposito cubre ' || trim_scale(v_dest_prev)::text
                   || ' USD; el reparto se ajusto a ' || trim_scale(v_reparto)::text || ' USD por destinatario.';
      END IF;
      UPDATE remittance_operations
         SET quoted_destination_amount = v_sum,
             destination_currency = 'USD'
       WHERE id = v_r.o_op
         AND quoted_destination_amount IS DISTINCT FROM v_sum;
      PERFORM cerebro_fijar_objetivo(p_conv, v_sum, 'USD');
      v_need := round(v_sum * coalesce(cerebro_tasa_zelle(floor(v_sum)), 0));
      IF v_need > coalesce(v_dep, 0) AND v_aviso = '' THEN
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
