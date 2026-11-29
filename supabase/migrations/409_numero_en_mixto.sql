-- =====================================================================
-- 409 a bare mobile in a mixed send is not a recarga number
--
-- Production 2026-11-29 (mixed-send retest): the customer gave the clasica
-- recipient's phone and the recarga number. The automatic path registered BOTH
-- as recarga numbers because a recarga was declared and the phone arrived in a
-- burst without a card: the recarga ended with 2 numbers for one 600 CUP promo.
--
--   cerebro_guardar_beneficiario_auto
--                                  live body (406) plus one guard: when the
--                                  conversation has TWO OR MORE open operations
--                                  with different rails (a mixed send), a bare
--                                  mobile is not registered as a recarga number;
--                                  the tool answers that the agent decides which
--                                  part the number belongs to and registers it
--                                  with registrar_numeros_recarga. A single
--                                  recarga (including one replacing an open
--                                  remesa) keeps the old path.
--
-- Guarded by supabase/staging/assertions/mobile-mixed-guard.sql.
-- Rollback: ROLLBACK-409-numero-en-mixto.sql
-- =====================================================================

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
  -- The Cuban mobiles the batch carries (still needed by the multi-mobile refusal below).
  IF v_txt IS NOT NULL THEN
    SELECT array_agg(DISTINCT coalesce(m[1] || m[2], m[3] || m[4]) || m[5]) INTO v_movs
      FROM regexp_matches(v_txt, '(?<![0-9])(?:\+?53[ -]?([56])[ .-]?([0-9]{3})|([56])([0-9]{3}))[ .-]?([0-9]{4})(?![0-9])', 'g') AS m;
  END IF;
  -- (406) Customer words never open a service: the 392 branch that declared a
  -- recarga from the batch text and registered every mobile is gone. A recarga
  -- exists only by declaration or by an open operation (the 268 branch below).
  -- What stays is the protection: when the text asks for a recarga and there is
  -- neither a declaration nor an open recarga, a bare Cuban mobile is NOT written
  -- as a cuban_card recipient (production 2026-11-24: the recarga numbers landed
  -- as one card recipient and the second number was lost). The agent declares
  -- the service and the tool registers the numbers.
  IF v_txt IS NOT NULL AND coalesce(cardinality(v_movs), 0) >= 1
     AND coalesce(NULLIF(v_t, '!'), '') = '' AND coalesce(NULLIF(v_ta, '!'), '') = ''
     AND cerebro_texto_pide_recarga(v_txt) AND v_txt !~* 'zelle'
     AND NOT EXISTS (SELECT 1 FROM remittance_operations o
                      WHERE o.conversation_id = p_conv AND o.service_type IN ('recarga', 'saldo') AND o.status NOT IN ('completed', 'cancelled'))
     AND NOT EXISTS (SELECT 1 FROM cerebro_servicio_declarado d
                      WHERE d.conversation_id = p_conv AND d.servicio = 'recarga') THEN
    RETURN QUERY SELECT NULL::uuid,
      'el cliente pide una recarga y todavia no esta declarada: el asistente declara la recarga y despues se guardan los numeros'::text;
    RETURN;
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
    -- (409) In a MIXED send a bare mobile is not a recarga number by itself: it may be the
    -- recipient's phone of another part (production 2026-11-29: the clasica card's phone was
    -- registered as a second recarga number). The agent decides which number belongs to which
    -- part and registers it with registrar_numeros_recarga.
    IF (SELECT count(DISTINCT coalesce(cerebro_riel_op(o.id), o.service_type))
          FROM remittance_operations o
         WHERE o.conversation_id = p_conv
           AND o.status NOT IN ('completed', 'cancelled')) >= 2 THEN
      RETURN QUERY SELECT NULL::uuid,
        ('envio mixto: el numero ' || coalesce(p_celular, '') || ' no se guarda solo. El asistente decide a que parte va y lo registra con registrar_numeros_recarga.')::text;
      RETURN;
    END IF;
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


REVOKE ALL ON FUNCTION public.cerebro_guardar_beneficiario_auto(uuid, text, text, text, text, text, text)
  FROM PUBLIC, anon, authenticated, service_role;
