-- 443a_pedido_borrador_escritor_unico.sql
-- F1 single-writer guard (WU14, part a).
--
-- A draft-handled conversation (mode activo for that conversation) is written
-- only by cerebro_registrar_envio -> _cerebro_escribir_envio, which sets the
-- transaction-local marker cerebro.escritor_borrador for the conversation
-- (441c, D-2). Every legacy recipient writer below is restated from
-- pg_get_functiondef on staging (2026-12-03) with ONE added first statement:
-- when the helper says "omit", log a signal event leg:<function>:<exec> and
-- return a no-op of the function's own shape carrying
-- 'legacy_skipped_order_draft'. Nothing else in the bodies changes; signature,
-- owner and grants are preserved by CREATE OR REPLACE.
--
-- The table trigger covers the inline upsert of the n8n Merge beneficiario node
-- and the restore in _cerebro_aplicar_servicio_base without editing them.
--
-- This slice: helper + trigger + three writers (auto, reparto, mexico).
-- 443b: the other four writers.
SET search_path TO 'public';

CREATE OR REPLACE FUNCTION public._cerebro_borrador_legacy_omitir(p_conv uuid)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p_conv IS NOT NULL
     AND public._cerebro_borrador_modo(p_conv) = 'activo'
     AND coalesce(current_setting('cerebro.escritor_borrador', true), '') <> p_conv::text;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_legacy_omitir(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_legacy_omitir(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_parcial_guard()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF public._cerebro_borrador_legacy_omitir(NEW.conversation_id) THEN
    RETURN NULL;
  END IF;
  RETURN NEW;
END
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_parcial_guard() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_parcial_borrador_guard ON public.cerebro_beneficiario_parcial;
CREATE TRIGGER trg_parcial_borrador_guard
  BEFORE INSERT OR UPDATE ON public.cerebro_beneficiario_parcial
  FOR EACH ROW EXECUTE FUNCTION public._cerebro_borrador_parcial_guard();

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
  -- D-2 single-writer guard (443): only the draft writer passes, through the
  -- transaction-local marker it sets in cerebro_registrar_envio.
  IF public._cerebro_borrador_legacy_omitir(p_conv) THEN
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv,
            (SELECT b.id FROM public.cerebro_borrador b
              WHERE b.conversation_id = p_conv AND b.estado = 'open'
              ORDER BY b.creado_at DESC, b.id DESC LIMIT 1),
            'leg:cerebro_guardar_beneficiario_auto:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_beneficiario_auto'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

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

CREATE OR REPLACE FUNCTION public.cerebro_guardar_reparto(p_conv uuid, p_t1 text, p_c1 text, p_m1 text, p_t2 text, p_c2 text, p_m2 text, p_t3 text, p_c3 text, p_m3 text, p_exec text, p_op uuid DEFAULT NULL::uuid, p_tool text DEFAULT 'registrar_reparto_multiple'::text)
 RETURNS TABLE(deal_id uuid, accion text)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t text[] := ARRAY[cerebro_norm_tarjeta(p_t1), cerebro_norm_tarjeta(p_t2), cerebro_norm_tarjeta(p_t3)];
  v_c text[] := ARRAY[cerebro_norm_celular_cu(p_c1), cerebro_norm_celular_cu(p_c2), cerebro_norm_celular_cu(p_c3)];
  v_m text[] := ARRAY[NULLIF(btrim(coalesce(p_m1, '')), ''), NULLIF(btrim(coalesce(p_m2, '')), ''), NULLIF(btrim(coalesce(p_m3, '')), '')];
  v_pend text;
  v_r record; v_tiene boolean; v_deal uuid;
  v_ct text[] := ARRAY[NULL, NULL, NULL]; v_cc text[] := ARRAY[NULL, NULL, NULL];
  v_ca text[] := ARRAY[NULL, NULL, NULL];   -- saved share, as written in the block ("15000 CUP", "30 USD Clasica", "- USD Clasica")
  v_nt text[]; v_nc text[]; v_na text[];
  v_k int; v_num text; v_riel text; v_err text := '';
  v_lineas text := ''; v_resumen text := ''; v_falta text := ''; v_cambio boolean := false;
  v_b record;
  -- (358) guard against the verified deposit
  v_dsp record; v_nuevo boolean; v_slots int := 0; v_con int := 0; v_ncup int := 0; v_nusd int := 0;
  v_amt numeric; v_sum_gyd numeric := 0; v_sum_cup numeric := 0; v_sum_usd numeric := 0; v_tol numeric; v_rem numeric;
  v_suman text; v_aviso text := ''; v_s record;
  v_guardia text;
  -- (366) collapse of a reparto to the one person the call names
  v_men int := 0; v_k0 int; v_suma numeric := 0; v_otros int := 0; v_cup boolean := true;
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
            'leg:cerebro_guardar_reparto:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_reparto'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN QUERY SELECT NULL::uuid, 'legacy_skipped_order_draft'::text;
    RETURN;
  END IF;

  BEGIN
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] = '!' THEN v_err := v_err || 'La tarjeta ' || v_k || ' tiene que tener 16 digitos. '; END IF;
    IF v_c[v_k] = '!' THEN v_err := v_err || 'El celular ' || v_k || ' no es un celular cubano (8 digitos, empieza por 5 o 63). '; END IF;
  END LOOP;
  -- Shares: "45000 CUP" (CUP card), "30 USD clasica|tropical"; a bare USD amount takes the rail
  -- the customer named (cerebro_destino_pendiente) or is refused; a bare number is CUP. (174)
  SELECT CASE dp.tipo WHEN 'clasica' THEN 'Clasica' WHEN 'tropical' THEN 'Tropical' END INTO v_pend
    FROM cerebro_destino_pendiente dp WHERE dp.conversation_id = p_conv AND dp.actualizado > now() - interval '24 hours';
  v_na := ARRAY[NULL, NULL, NULL];
  FOR v_k IN 1..3 LOOP
    CONTINUE WHEN v_m[v_k] IS NULL;
    v_num := NULLIF(regexp_replace(v_m[v_k], '[^0-9]', '', 'g'), '');
    v_riel := CASE WHEN v_m[v_k] ~* 'tropical' THEN 'Tropical' WHEN v_m[v_k] ~* 'cl[aá]sica' THEN 'Clasica'
                   WHEN v_m[v_k] ~* '(usd|d[oó]lar)' THEN coalesce(v_pend, '?') END;
    IF v_riel = '?' THEN
      v_err := v_err || 'El monto ' || v_k || ' esta en dolares pero no dice si es tarjeta Clasica o Tropical: preguntaselo al cliente. ';
    ELSIF v_riel IS NOT NULL THEN
      v_na[v_k] := coalesce(v_num, '-') || ' USD ' || v_riel;
    ELSIF v_num IS NOT NULL THEN
      v_na[v_k] := v_num || ' CUP';
    END IF;
  END LOOP;
  IF v_err <> '' THEN
    RETURN QUERY SELECT NULL::uuid, ('ERROR: no se guardo nada. ' || v_err || 'Pide el dato que falta con naturalidad.')::text;
    RETURN;
  END IF;
  IF (SELECT bool_and(x IS NULL) FROM unnest(v_t || v_c || v_na) x) THEN
    RETURN QUERY SELECT NULL::uuid, 'sin cambios: no llego ningun dato'::text; RETURN;
  END IF;

  -- (184) cerebro_guardar_beneficiario patches a slot of the reparto of the operation it resolved.
  SELECT * INTO v_r FROM cerebro_resolver_para_guardar(p_conv, p_tool, p_exec,
                                                        jsonb_build_array(p_t1, p_c1, p_m1, p_t2, p_c2, p_m2, p_t3, p_c3, p_m3), p_op);
  IF v_r.o_ambigua THEN
    RETURN QUERY SELECT NULL::uuid, 'NO SE REGISTRO NADA. Hay varios envios abiertos y la conversacion ya paso a una persona del equipo. Dile al cliente que un companero le atiende enseguida. No confirmes ningun dato.'::text;
    RETURN;
  END IF;

  -- (360) Nothing open and nothing declared: a send completed within the window is not reopened by a recipient write.
  IF v_r.o_op IS NULL THEN
    v_guardia := cerebro_guardia_envio_nuevo(p_conv, ARRAY[v_t[1], v_t[2], v_t[3]], ARRAY[v_c[1], v_c[2], v_c[3]], ARRAY[]::text[]);
    IF v_guardia IS NOT NULL THEN
      RETURN QUERY SELECT NULL::uuid, v_guardia; RETURN;
    END IF;
  END IF;

  -- The reparto saved now, slot by slot.
  FOR v_b IN
    SELECT b.position, b.card_number, b.phone, b.amount, b.currency, b.beneficiary_type
      FROM remittance_beneficiaries b
     WHERE b.operation_id = v_r.o_op AND b.status = 'vigente'
       AND b.beneficiary_type IN ('multiple_distribution', 'clasica', 'tropical') AND b.position BETWEEN 1 AND 3
  LOOP
    v_ct[v_b.position] := v_b.card_number; v_cc[v_b.position] := v_b.phone;
    v_ca[v_b.position] := CASE WHEN v_b.beneficiary_type IN ('clasica', 'tropical')
                               THEN coalesce(trim(to_char(v_b.amount, 'FM999999999')), '-') || ' USD ' || initcap(v_b.beneficiary_type)
                               WHEN v_b.amount IS NOT NULL THEN trim(to_char(v_b.amount, 'FM999999999')) || ' CUP' END;
  END LOOP;

  -- (366) The call names ONE person with an amount that is a raise of what that person already had in CUP and covers
  -- the whole saved reparto (it is >= the sum of every saved amount): the customer put everything on that card, so the other
  -- saved persons are dropped instead of being carried over. Anything smaller (a partial change, a card/phone patch, the
  -- amount of a person that had none) still patches by position and keeps the persons not sent.
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] IS NOT NULL OR v_c[v_k] IS NOT NULL OR v_na[v_k] IS NOT NULL THEN v_men := v_men + 1; v_k0 := v_k; END IF;
  END LOOP;
  IF v_men = 1 AND v_na[v_k0] ~ '^[0-9]+ CUP$' AND v_ca[v_k0] ~ '^[0-9]+ CUP$' THEN
    FOR v_k IN 1..3 LOOP
      IF v_ca[v_k] IS NOT NULL THEN
        IF v_ca[v_k] ~ '^[0-9]+ CUP$' THEN v_suma := v_suma + (regexp_match(v_ca[v_k], '^[0-9]+'))[1]::numeric; ELSE v_cup := false; END IF;
        IF v_k <> v_k0 AND (regexp_match(v_ca[v_k], '^[0-9]+'))[1]::numeric > 0 THEN v_otros := v_otros + 1; END IF;
      END IF;
    END LOOP;
    IF v_cup AND v_otros > 0 AND (regexp_match(v_na[v_k0], '^[0-9]+'))[1]::numeric >= v_suma THEN
      FOR v_k IN 1..3 LOOP
        IF v_k <> v_k0 THEN v_ct[v_k] := NULL; v_cc[v_k] := NULL; v_ca[v_k] := NULL; END IF;
      END LOOP;
      v_cambio := true;
    END IF;
  END IF;

  -- (358) Is this call setting at least one amount? (decided before the merge with the saved slots)
  v_nuevo := EXISTS (SELECT 1 FROM unnest(v_na) x WHERE x ~ '^[0-9]');

  -- D1 per slot: a different card in a slot starts without phone and share; otherwise patch.
  v_nt := v_ct; v_nc := v_cc;
  FOR v_k IN 1..3 LOOP
    IF v_t[v_k] IS NOT NULL AND v_ct[v_k] IS NOT NULL AND v_t[v_k] <> v_ct[v_k] THEN
      v_nt[v_k] := v_t[v_k]; v_nc[v_k] := v_c[v_k]; v_na[v_k] := v_na[v_k];
    ELSE
      v_nt[v_k] := coalesce(v_t[v_k], v_ct[v_k]); v_nc[v_k] := coalesce(v_c[v_k], v_cc[v_k]);
      v_na[v_k] := coalesce(v_na[v_k], v_ca[v_k]);
    END IF;
    -- (366) A person with amount 0 (or none) and no card and no phone is not a recipient: never written.
    IF v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] ~ '^0+ ' THEN v_na[v_k] := NULL; END IF;
    IF v_nt[v_k] IS DISTINCT FROM v_ct[v_k] OR v_nc[v_k] IS DISTINCT FROM v_cc[v_k] OR v_na[v_k] IS DISTINCT FROM v_ca[v_k] THEN
      v_cambio := true;
    END IF;
    CONTINUE WHEN v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] IS NULL;
    v_lineas := v_lineas || E'\n' || v_k || ') Tarjeta: ' || coalesce(v_nt[v_k], '-') || ' | Celular: ' || coalesce(v_nc[v_k], '-')
                || ' | Recibe: ' || coalesce(v_na[v_k], '-');
    v_resumen := v_resumen || CASE WHEN v_resumen = '' THEN '' ELSE ' | ' END
                 || v_k || ') tarjeta ' || coalesce(v_nt[v_k], '(falta)') || ', celular ' || coalesce(v_nc[v_k], '(falta)')
                 || ', recibe ' || coalesce(replace(v_na[v_k], '- ', '(falta monto) '), '(falta)');
    v_falta := v_falta || concat_ws(', ',
                 CASE WHEN v_nt[v_k] IS NULL THEN 'la tarjeta ' || v_k END,
                 CASE WHEN v_nc[v_k] IS NULL THEN 'el celular de la tarjeta ' || v_k END,
                 CASE WHEN v_na[v_k] IS NULL OR v_na[v_k] LIKE '- %' THEN 'cuanto recibe la tarjeta ' || v_k END)
               || CASE WHEN v_nt[v_k] IS NULL OR v_nc[v_k] IS NULL OR v_na[v_k] IS NULL OR v_na[v_k] LIKE '- %' THEN '; ' ELSE '' END;
  END LOOP;
  v_falta := rtrim(v_falta, '; ');

  -- (358) The merged amounts (saved + new) cannot contradict a VERIFIED deposit. Compared in GYD with the rate the bot quotes
  -- with (CUP / gyd rate, USD * usd rate); tolerance: 1 CUP per CUP card and 1 USD per USD card (per-card rounding).
  -- Over the deposit: nothing is written. Some cards without amount: saved, the reply says what is left. Every card with
  -- amount but under the deposit: saved, but never "Completo" (the leftover is a FALTA). Unverified deposit or a call
  -- without amounts (card / phone patches): exactly the previous behavior.
  IF v_nuevo AND v_r.o_op IS NOT NULL THEN
    SELECT * INTO v_dsp FROM cerebro_reparto_disponible(v_r.o_op);
    IF v_dsp.base_gyd IS NOT NULL AND coalesce(v_dsp.tasa_cup, 0) > 0 AND coalesce(v_dsp.tasa_usd, 0) > 0 THEN
      FOR v_k IN 1..3 LOOP
        IF NOT (v_nt[v_k] IS NULL AND v_nc[v_k] IS NULL AND v_na[v_k] IS NULL) THEN v_slots := v_slots + 1; END IF;
      END LOOP;
      -- (359) the arithmetic is shared with cerebro_reparto_cuadre (the conversation context): one function, one verdict
      SELECT * INTO v_s FROM cerebro_reparto_sumas(v_na, v_slots, v_dsp.base_gyd, v_dsp.tasa_cup, v_dsp.tasa_usd);
      v_con := v_s.con; v_ncup := v_s.ncup; v_nusd := v_s.nusd; v_sum_cup := v_s.sum_cup; v_sum_usd := v_s.sum_usd;
      v_sum_gyd := v_s.sum_gyd; v_tol := v_s.tol; v_rem := v_s.rem;
      v_suman := concat_ws(' + ', CASE WHEN v_ncup > 0 THEN trim_scale(v_sum_cup)::text || ' CUP' END,
                                  CASE WHEN v_nusd > 0 THEN trim_scale(v_sum_usd)::text || ' USD' END)
                 || CASE WHEN v_nusd > 0 THEN ', que equivalen a ' || trim_scale(round(v_sum_gyd))::text || ' GYD' ELSE '' END;
      IF v_s.estado = 'excede' THEN
        RETURN QUERY SELECT NULL::uuid, ('NO SE GUARDO NADA: el deposito verificado de este envio es ' || trim_scale(v_dsp.base_gyd)::text
          || ' GYD = ' || trim_scale(v_dsp.total_cup)::text || ' CUP (o ' || trim_scale(v_dsp.total_usd)::text
          || ' USD en tarjeta Clasica/Tropical) y los montos de las tarjetas suman ' || v_suman
          || '. Eso es mas de lo que deposito el cliente: preguntale como quiere repartir ese total entre las tarjetas. No se cambio nada.')::text;
        RETURN;
      ELSIF v_s.estado = 'faltan_montos' THEN
        v_aviso := CASE WHEN v_rem > v_tol
          THEN ' Del deposito verificado (' || trim_scale(v_dsp.base_gyd)::text || ' GYD = ' || trim_scale(v_dsp.total_cup)::text
               || ' CUP) ya asignaste ' || v_suman || ': quedan ' || trim_scale(round(v_rem * v_dsp.tasa_cup))::text
               || ' CUP para las demas tarjetas (o unos ' || trim_scale(floor(v_rem / v_dsp.tasa_usd))::text || ' USD si alguna es Clasica/Tropical).'
          ELSE ' Los montos que ya asignaste (' || v_suman || ') cubren todo el deposito verificado (' || trim_scale(v_dsp.base_gyd)::text
               || ' GYD): no queda nada para las tarjetas sin monto; preguntale al cliente como ajusta el reparto.' END;
      ELSIF v_s.estado = 'sobra' THEN
        v_falta := concat_ws('; ', NULLIF(v_falta, ''), 'sobran ' || trim_scale(round(v_rem * v_dsp.tasa_cup))::text
          || ' CUP del deposito verificado (' || trim_scale(v_dsp.base_gyd)::text || ' GYD = ' || trim_scale(v_dsp.total_cup)::text
          || ' CUP): pide al cliente que reparta todo el deposito o que diga que hacer con ese monto');
      END IF;
    END IF;
  END IF;

  IF NOT v_cambio THEN
    RETURN QUERY SELECT NULL::uuid, ('sin cambios: ese reparto ya estaba guardado'
      || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta ELSE '' END || v_aviso)::text;
    RETURN;
  END IF;

  SELECT EXISTS (SELECT 1 FROM remittance_beneficiaries b WHERE b.operation_id = v_r.o_op) INTO v_tiene;
  v_deal := cerebro_escribir_bloque_beneficiario(p_conv, v_r.o_op,
      CASE WHEN v_tiene THEN 'REPARTO ACTUALIZADO ENTRE VARIOS BENEFICIARIOS - reemplaza lo anterior'
           ELSE 'REPARTO ENTRE VARIOS BENEFICIARIOS' END || v_lineas);
  RETURN QUERY SELECT v_deal, ('reparto guardado: ' || v_resumen
    || CASE WHEN v_falta <> '' THEN '. FALTA: ' || v_falta || '. Pideselo al cliente, una pregunta por mensaje.' ELSE '. Completo.' END
    || v_aviso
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

CREATE OR REPLACE FUNCTION public.cerebro_guardar_beneficiario_mexico(p_conv uuid, p_tipo text, p_clabe text, p_banco text, p_nombre text, p_telefono text, p_exec text, p_posicion integer DEFAULT NULL::integer, p_agregar boolean DEFAULT false, p_monto numeric DEFAULT NULL::numeric)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tipo   text := lower(btrim(coalesce(p_tipo, '')));
  v_exec   text := nullif(btrim(coalesce(p_exec, '')), '');
  -- The tool passes its own name and the execution in p_exec: 'agent:<tool> n8n:<execution>'. No prefix = the default tool.
  v_actor  text;
  v_op     record;
  v_nombre text := nullif(btrim(coalesce(p_nombre, '')), '');
  v_banco  text := nullif(btrim(coalesce(p_banco, '')), '');
  v_clabe  text;
  v_tel    text := nullif(regexp_replace(coalesce(p_telefono, ''), '[^0-9]', '', 'g'), '');
  v_ex     remittance_beneficiaries%ROWTYPE;
  v_id     uuid;
  v_pos    int;
  v_block  int;
  v_lock   jsonb;
  v_cnt    int;
  v_k      int;
  v_slot   uuid[];
  v_monto  numeric;
  v_msg    text;
  v_lista  text;
  v_otro   int;
  v_usa_slot boolean := false;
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
            'leg:cerebro_guardar_beneficiario_mexico:' || coalesce(p_exec, '-'), 'signal', 'system', p_exec,
            jsonb_build_object('motivo', 'legacy_write_skipped', 'funcion', 'cerebro_guardar_beneficiario_mexico'))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'legacy_skipped_order_draft');
  END IF;

  BEGIN
  v_actor := CASE WHEN v_exec LIKE 'agent:%' THEN split_part(v_exec, ' ', 1) ELSE 'agent:registrar_destinatario_mexico' END;

  IF v_tipo NOT IN ('mexico_cuenta', 'mexico_retiro') THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'El tipo de destinatario debe ser mexico_cuenta (cuenta bancaria) o mexico_retiro (retiro sin tarjeta en Bancoppel o BBVA).');
  END IF;
  IF p_monto IS NOT NULL AND p_monto <= 0 THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'El monto de ese destinatario tiene que ser mayor que 0. No se guardo nada.');
  END IF;

  SELECT o.id, o.account_id, o.delivery_method, o.admin_locked_fields INTO v_op
    FROM remittance_operations o
   WHERE o.conversation_id = p_conv AND o.service_type = 'mexico' AND o.status NOT IN ('completed', 'cancelled')
   ORDER BY o.created_at DESC LIMIT 1
   FOR UPDATE;
  IF v_op.id IS NULL THEN
    -- (275) The agent declared mexico and nothing is open yet: the declared operation opens now (0 GYD, awaiting its deposit).
    IF _cerebro_operacion_declarada(p_conv, 'mexico', v_actor) IS NOT NULL THEN
      SELECT o.id, o.account_id, o.delivery_method, o.admin_locked_fields INTO v_op
        FROM remittance_operations o
       WHERE o.conversation_id = p_conv AND o.service_type = 'mexico' AND o.status NOT IN ('completed', 'cancelled')
       ORDER BY o.created_at DESC LIMIT 1
       FOR UPDATE;
    END IF;
  END IF;
  IF v_op.id IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'No hay un envio a Mexico abierto en esta conversacion: no se guardo el destinatario. Primero hay que declarar el servicio mexico o registrar el deposito.');
  END IF;

  -- (290) The recipients in force, in slot order, and which slot this call is about.
  SELECT coalesce(array_agg(b.id ORDER BY b.position, b.block_index, b.created_at), ARRAY[]::uuid[]) INTO v_slot
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type IN ('mexico_cuenta', 'mexico_retiro');
  v_cnt := coalesce(array_length(v_slot, 1), 0);

  IF v_tipo = 'mexico_cuenta' THEN
    v_clabe := nullif(regexp_replace(coalesce(p_clabe, ''), '[ -]', '', 'g'), '');
  END IF;

  -- Same CLABE (or the same withdrawal receiver and phone) already current: that slot.
  IF v_tipo = 'mexico_cuenta' AND v_clabe IS NOT NULL THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b
     WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.clabe = v_clabe LIMIT 1;
  ELSIF v_tipo = 'mexico_retiro' AND v_tel IS NOT NULL THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b
     WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type = 'mexico_retiro'
       AND b.phone = v_tel AND lower(b.bank_name) = lower(coalesce(v_banco, '')) LIMIT 1;
  END IF;

  IF p_posicion IS NOT NULL AND NOT coalesce(p_agregar, false) THEN
    IF p_posicion < 1 OR p_posicion > v_cnt + 1 THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'NO SE GUARDO NADA: la posicion ' || p_posicion || ' no existe. Hay ' || v_cnt || ' destinatario(s) de Mexico: usa una posicion de 1 a '
                   || (v_cnt + 1) || ' (' || (v_cnt + 1) || ' es para sumar uno nuevo).');
    END IF;
    v_k := p_posicion;
    IF v_ex.id IS NOT NULL AND v_k <= v_cnt AND v_ex.id <> v_slot[v_k] THEN
      SELECT i INTO v_otro FROM generate_subscripts(v_slot, 1) AS i WHERE v_slot[i] = v_ex.id;
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'NO SE GUARDO NADA: esa cuenta ya es la del destinatario ' || v_otro || ' y no puedes ponerla tambien en la posicion ' || v_k
                   || '. Si solo cambias su monto, llama con posicion=' || v_otro || '.');
    END IF;
  ELSIF v_ex.id IS NOT NULL THEN
    SELECT i INTO v_k FROM generate_subscripts(v_slot, 1) AS i WHERE v_slot[i] = v_ex.id;
  ELSE
    v_k := v_cnt + 1;
  END IF;

  -- The slot being corrected: what the call does not send is taken from it (same kind of recipient only).
  IF v_k <= v_cnt THEN
    SELECT * INTO v_ex FROM remittance_beneficiaries b WHERE b.id = v_slot[v_k];
    IF p_posicion IS NOT NULL AND v_ex.beneficiary_type = v_tipo THEN
      v_nombre := coalesce(v_nombre, v_ex.name);
      v_banco  := coalesce(v_banco, v_ex.bank_name);
      v_tel    := coalesce(v_tel, v_ex.phone);
      IF v_tipo = 'mexico_cuenta' THEN v_clabe := coalesce(v_clabe, v_ex.clabe); END IF;
    END IF;
  ELSE
    v_ex := NULL;
  END IF;

  IF v_nombre IS NULL AND v_tipo = 'mexico_cuenta' THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
      'mensaje', 'Falta el nombre completo del titular de la cuenta.');
  END IF;
  IF v_tel IS NOT NULL AND v_tel !~ '^[0-9]{8,15}$' THEN
    RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'El telefono no es valido: debe tener entre 8 y 15 digitos.');
  END IF;

  IF v_tipo = 'mexico_cuenta' THEN
    v_clabe := coalesce(v_clabe, '');
    IF v_clabe !~ '^[0-9]{18}$' THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', 'La CLABE debe tener exactamente 18 digitos (tiene ' || length(v_clabe) || '). Pidesela de nuevo al cliente, no la adivines.');
    END IF;
    IF v_banco IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'Falta el banco de la cuenta (por ejemplo Banco Azteca o Mercado Pago).');
    END IF;
  ELSE
    v_clabe := NULL;
    v_banco := CASE lower(coalesce(v_banco, '')) WHEN 'coppel' THEN 'Bancoppel' WHEN 'bancopel' THEN 'Bancoppel' WHEN 'bancoppel' THEN 'Bancoppel' WHEN 'bbva' THEN 'BBVA' END;
    IF v_banco IS NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', 'El retiro sin tarjeta solo se hace en Bancoppel o BBVA: pregunta cual prefiere el cliente.');
    END IF;
  END IF;

  -- (290) The amount belongs to the slot (what that person receives): kept when the call has none. The sum of all amounts fits the operation's USD.
  v_monto := coalesce(p_monto, CASE WHEN v_ex.id IS NOT NULL AND v_ex.currency = 'USD' THEN v_ex.amount END);
  IF p_monto IS NOT NULL THEN
    v_msg := _cerebro_mexico_tope_usd(v_op.id, v_ex.id, p_monto);
    IF v_msg IS NOT NULL THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL, 'mensaje', v_msg);
    END IF;
  END IF;

  IF v_ex.id IS NOT NULL THEN
    UPDATE remittance_beneficiaries
       SET beneficiary_type = v_tipo, name = v_nombre, bank_name = v_banco, phone = v_tel, clabe = v_clabe,
           amount = v_monto, currency = CASE WHEN v_monto IS NULL THEN currency ELSE 'USD' END,
           amount_origin = CASE WHEN p_monto IS NOT NULL THEN 'manual' ELSE amount_origin END
     WHERE id = v_ex.id;
    v_id := v_ex.id;
  ELSE
    SELECT coalesce(max(position), 0) + 1 INTO v_pos FROM remittance_beneficiaries WHERE operation_id = v_op.id AND status = 'vigente';
    SELECT coalesce(max(block_index), 0) + 1 INTO v_block FROM remittance_beneficiaries WHERE operation_id = v_op.id;
    INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, phone, clabe, bank_name, amount, currency, amount_origin,
                                          position, block_index, source, status)
    VALUES (v_op.id, v_tipo, v_nombre, v_tel, v_clabe, v_banco, v_monto, CASE WHEN v_monto IS NOT NULL THEN 'USD' END,
            CASE WHEN v_monto IS NOT NULL THEN 'manual' END, v_pos, v_block, 'agente', 'vigente')
    RETURNING id INTO v_id;
    v_cnt := v_cnt + 1;
    v_k := v_cnt;
  END IF;

  -- The rail of the operation: where the money goes (a lock a person put on it stays). Automation (the notes parser)
  -- must not replace what the agent saved, so the recipients are locked like any recipient written on purpose.
  v_lock := coalesce(v_op.admin_locked_fields, '{}'::jsonb);
  IF NOT (v_lock ? 'delivery_method') OR coalesce(v_lock #>> '{delivery_method,by}', '') LIKE 'automation:%'
     OR coalesce(v_lock #>> '{delivery_method,by}', '') LIKE 'agent:%' THEN
    UPDATE remittance_operations
       SET admin_locked_fields = coalesce(admin_locked_fields, '{}'::jsonb) - 'delivery_method'
     WHERE id = v_op.id AND admin_locked_fields ? 'delivery_method';
    UPDATE remittance_operations SET delivery_method = v_tipo WHERE id = v_op.id AND delivery_method IS DISTINCT FROM v_tipo;
  END IF;
  UPDATE remittance_operations
     SET admin_locked_fields = coalesce(admin_locked_fields, '{}'::jsonb)
         || jsonb_build_object('beneficiaries', jsonb_build_object('by', v_actor, 'at', now()))
   WHERE id = v_op.id;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_op.account_id, 'remittance_beneficiaries', v_id, 'beneficiary_type,name,phone,clabe,bank_name,amount,currency',
          'agent_mexico_recipient_registered', v_actor,
          CASE WHEN v_exec IS NOT NULL THEN left(v_exec, 200) END, NULL,
          jsonb_build_object('tipo', v_tipo, 'banco', v_banco, 'deduplicado', v_ex.id IS NOT NULL, 'posicion', v_k, 'monto_usd', v_monto));

  -- The recipients now, with their amounts (shown when there are several or an amount).
  SELECT string_agg(r.n || ') ' || r.name || ' / ' || coalesce(r.bank_name, '') || CASE WHEN r.amount IS NOT NULL THEN ' / ' || trim_scale(r.amount)::text || ' USD' ELSE '' END,
                    '; ' ORDER BY r.n)
    INTO v_lista
    FROM (SELECT row_number() OVER (ORDER BY b.position, b.block_index, b.created_at) AS n, b.name, b.bank_name, b.amount
            FROM remittance_beneficiaries b
           WHERE b.operation_id = v_op.id AND b.status = 'vigente' AND b.beneficiary_type IN ('mexico_cuenta', 'mexico_retiro')) r;

  RETURN jsonb_build_object('ok', true, 'beneficiary_id', v_id,
    'mensaje', CASE WHEN v_ex.id IS NOT NULL THEN 'Ese destinatario ya estaba guardado; se actualizaron sus datos.' ELSE 'Destinatario guardado.' END
      || CASE WHEN v_monto IS NOT NULL THEN ' Monto de este destinatario: ' || trim_scale(v_monto)::text || ' USD.' ELSE '' END
      || CASE WHEN crm_beneficiarios_completos(v_op.id) THEN ' Los datos del destinatario estan completos.'
              ELSE ' Aun faltan datos de algun destinatario.' END
      || CASE WHEN v_cnt > 1 OR v_monto IS NOT NULL THEN ' Destinatarios de Mexico ahora: ' || v_lista || '.' ELSE '' END);
  EXCEPTION WHEN OTHERS THEN
    -- (404) A gate rejection is a normal answer, never a DB error at the tool node.
    IF SQLERRM LIKE 'servicio_gate:%' THEN
      RETURN jsonb_build_object('ok', false, 'beneficiary_id', NULL,
        'mensaje', ('No se guardo el destinatario: el servicio ya resuelto de esta conversacion es otro (' ||
                    substr(SQLERRM, length('servicio_gate:') + 1) || '). Una persona lo revisa.'));
    END IF;
    RAISE;
  END;
END $function$;

