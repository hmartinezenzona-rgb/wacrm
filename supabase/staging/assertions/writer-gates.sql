\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 404: the remaining bot writers honour the
-- persisted resolved state.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA writer gate N', phones
-- 5990253xxxx. The persisted state is seeded explicitly: the n8n producer
-- (cerebro_resolver_servicio_fijar) is not wired into the callers yet.
-- Cases:
--   a  a deposit cannot join an operation of a foreign service (state
--      recarga, open remesa/zelle operation): servicio_gate:servicio_distinto
--      and nothing is written
--   b  a recarga text with no declaration opens nothing: no operation, no
--      beneficiary and no declaration
--   c  _cerebro_operacion_declarada only opens the declared service
--      (declaration recarga: 'zelle' returns NULL; 'recarga' opens); with a
--      foreign declaration the gate re-raises servicio_gate:servicio_distinto
--   d  _cerebro_op_parte opens a persisted part and rejects a foreign part
--      with servicio_gate:partes_distintas, writing nothing
--   e  cerebro_marcar_destino_usd is rejected when the fresh resolution is
--      blocked (two operations with their own deposit -> declaracion_pendiente):
--      it returns ERROR, logs outcome 'rechazado' and does not change
--      delivery_method
--   f  the recipient writer adds no beneficiary to an operation of a foreign
--      service and does not cancel it
--   g  the cash writer on a non-cash service returns servicio_no_efectivo,
--      changed=false, and writes zero rows, zero audit and zero notification
--   h  bootstrap: no state and no open operation -> the gate is ok/bootstrap
--      and the first write proceeds
--   i  a first Zelle deposit is accepted while the persisted service is
--      'zelle' (creado), because the gate uses the resolver's service
--   j  a Zelle sum is accepted while the persisted service is 'zelle'
--      (sumado), because the gate uses the operation's own rail
--   k  a legitimate CUP rail change (cuban_card -> clasica) is accepted:
--      marcar_destino persists the new rail first and gates the fresh state
--   l  a recarga text with p_abrir=true and a foreign state returns the
--      refusal and saves nothing (no operation, no beneficiary, no declaration)
--   m  cerebro_guardar_beneficiario surfaces the cash refusal message and
--      writes no recipient
--   n  cerebro_guardar_beneficiario_mexico maps the gate to its jsonb
--      contract (ok=false) and writes no recipient
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA writer gate ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_op(p_c record, p_status text, p_svc text, p_rail text, p_amt numeric)
RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), p_c.acc, p_c.conv, p_c.contact, p_status, p_svc, p_rail, 'GYD', p_amt, clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

DO $$
DECLARE
  c        record;
  c2       record;
  v_op     uuid;
  v_id     uuid;
  v_txt    text;
  v_g      jsonb;
  v_j      jsonb;
  v_n      integer;
  v_n2     integer;
  v_sum    numeric;
  v_svc    text;
  v_dm     text;
  v_st     text;
  v_out    text;
  v_aud    integer;
  v_not    integer;
  v_exec   constant text := 'assertion-404-e';
  c_dep    constant text := 'servicio_gate:servicio_distinto';
  c_parts  constant text := 'servicio_gate:partes_distintas';
  c_norec  constant text := 'sin recarga en curso: no se guarda ningun numero de recarga';
  c_rej    constant text := 'no se abrio la recarga: el servicio ya resuelto de esta conversacion es otro. No se guardo nada.';
  c_cash   constant text := 'No se guardaron datos de entrega en efectivo: el servicio resuelto de esta conversacion no es efectivo.';
BEGIN
  -- a: state recarga, an open remesa/zelle operation. The deposit is diverted to
  -- that operation but the gate rejects it before any write.
  SELECT * INTO c FROM pg_temp.a_conv(401);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', 'zelle', 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);

  SELECT count(*), coalesce(sum(quoted_source_amount), 0) INTO v_n, v_sum
    FROM remittance_operations WHERE conversation_id = c.conv;
  BEGIN
    PERFORM public.cerebro_registrar_deposito(
      c.conv, 5000, 'GYD', '96cd4fec-21ec-4fe4-8b7f-2cc00f9ff109'::uuid, 'Ref: 404401', 'COMP-404401');
    RAISE EXCEPTION 'case a: the deposit was not rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM IS DISTINCT FROM c_dep THEN
      RAISE;
    END IF;
  END;
  IF (SELECT count(*) FROM remittance_operations WHERE conversation_id = c.conv) <> v_n THEN
    RAISE EXCEPTION 'case a: the rejected deposit changed the operation count';
  END IF;
  IF (SELECT coalesce(sum(quoted_source_amount), 0) FROM remittance_operations WHERE conversation_id = c.conv) <> v_sum THEN
    RAISE EXCEPTION 'case a: the rejected deposit changed the amount';
  END IF;
  SELECT status, quoted_source_amount INTO v_st, v_sum FROM remittance_operations WHERE id = v_op;
  IF v_st IS DISTINCT FROM 'collecting_information' OR v_sum IS DISTINCT FROM 0 THEN
    RAISE EXCEPTION 'case a: the rejected deposit touched the operation (% / %)', v_st, v_sum;
  END IF;
  SELECT count(*) INTO v_n FROM public.remittance_operation_receipts WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case a: the rejected deposit wrote % receipt(s)', v_n;
  END IF;
  SELECT version INTO v_n FROM public.cerebro_servicio_resuelto WHERE conversation_id = c.conv;
  IF v_n IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'case a: the rejected deposit changed the state version to %', v_n;
  END IF;

  -- b: a recarga text with no declaration and no open recharge opens nothing.
  SELECT * INTO c FROM pg_temp.a_conv(402);
  v_txt := public.crm_registrar_numeros_recarga(c.conv, '5559 9180', false, 'agent:test', 'agregar');
  IF v_txt IS DISTINCT FROM c_norec THEN
    RAISE EXCEPTION 'case b: unexpected answer: %', v_txt;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case b: the text opened % operation(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case b: the text saved % recipient(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM public.cerebro_servicio_declarado WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case b: the text wrote a declaration';
  END IF;

  -- c: only the declared service is opened. 'zelle' returns NULL (no zelle
  -- declaration); 'recarga' opens its operation.
  SELECT * INTO c FROM pg_temp.a_conv(403);
  INSERT INTO public.cerebro_servicio_declarado (conversation_id, servicio, declarado_at, actor)
  VALUES (c.conv, 'recarga', now(), 'test');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  v_id := public._cerebro_operacion_declarada(c.conv, 'zelle', 'agent:test');
  IF v_id IS NOT NULL THEN
    RAISE EXCEPTION 'case c: zelle was opened with only a recarga declaration';
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case c: zelle opened % operation(s)', v_n;
  END IF;
  v_id := public._cerebro_operacion_declarada(c.conv, 'recarga', 'agent:test');
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'case c: the declared recarga was not opened';
  END IF;
  SELECT service_type INTO v_svc FROM remittance_operations WHERE id = v_id;
  IF v_svc IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case c: the opened operation is % instead of recarga', v_svc;
  END IF;
  -- c2: a foreign declaration reaches the gate and the handler re-raises it.
  SELECT * INTO c2 FROM pg_temp.a_conv(404);
  INSERT INTO public.cerebro_servicio_declarado (conversation_id, servicio, declarado_at, actor)
  VALUES (c2.conv, 'zelle', now(), 'test');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c2.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  BEGIN
    PERFORM public._cerebro_operacion_declarada(c2.conv, 'zelle', 'agent:test');
    RAISE EXCEPTION 'case c2: the foreign declaration was not rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM IS DISTINCT FROM c_dep THEN
      RAISE;
    END IF;
  END;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c2.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case c2: the rejected declaration opened % operation(s)', v_n;
  END IF;

  -- d: a persisted part opens; a foreign part raises servicio_gate:partes_distintas.
  SELECT * INTO c FROM pg_temp.a_conv(405);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'agregar', '[{"servicio":"zelle"}]'::jsonb, NULL, 'test', 1);
  v_id := public._cerebro_op_parte(c.conv, 'zelle', 'agent:test', 'assertion persisted part');
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'case d: the persisted part was not opened';
  END IF;
  SELECT service_type, delivery_method INTO v_svc, v_dm FROM remittance_operations WHERE id = v_id;
  IF v_svc IS DISTINCT FROM 'remesa' OR v_dm IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION 'case d: the opened part is % / % instead of remesa / zelle', v_svc, v_dm;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  BEGIN
    PERFORM public._cerebro_op_parte(c.conv, 'cuban_card', 'agent:test', 'assertion foreign part');
    RAISE EXCEPTION 'case d: the foreign part was not rejected';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM IS DISTINCT FROM c_parts THEN
      RAISE;
    END IF;
  END;
  SELECT count(*) INTO v_n2 FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n2 <> v_n OR v_n <> 1 THEN
    RAISE EXCEPTION 'case d: the foreign part changed the operation count from % to %', v_n, v_n2;
  END IF;

  -- e: the fresh resolution is blocked. Two open operations hold their own
  -- deposit: the producer persists a depósitos-separados doubt, the gate answers
  -- declaracion_pendiente, and the tool logs the rejection without changing the
  -- operation's delivery_method.
  SELECT * INTO c FROM pg_temp.a_conv(406);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', 'zelle', 0);
  v_id := pg_temp.a_op(c, 'collecting_information', 'recarga', NULL, 0);
  INSERT INTO public.remittance_operation_receipts
    (operation_id, conversation_id, comp_id, amount, currency, receipt_status, source)
  VALUES (v_op, c.conv, 'COMP-406A', 1000, 'GYD', 'valido', 'bot'),
         (v_id, c.conv, 'COMP-406B', 1000, 'GYD', 'valido', 'bot');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT x.id, x.accion INTO v_id, v_txt
    FROM public.cerebro_marcar_destino_usd(c.conv, 'clasica', v_exec) x;
  IF (SELECT duda FROM public.cerebro_servicio_resuelto WHERE conversation_id = c.conv) IS NULL THEN
    RAISE EXCEPTION 'case e: the producer did not persist the blocking doubt';
  END IF;
  IF v_id IS NOT NULL THEN
    RAISE EXCEPTION 'case e: the foreign rail returned an operation id';
  END IF;
  IF v_txt NOT LIKE 'ERROR:%' THEN
    RAISE EXCEPTION 'case e: the foreign rail was not rejected: %', v_txt;
  END IF;
  SELECT delivery_method INTO v_dm FROM remittance_operations WHERE id = v_op;
  IF v_dm IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION 'case e: delivery_method changed to %', v_dm;
  END IF;
  SELECT outcome INTO v_out FROM public.tool_execution_log
   WHERE idempotency_key = v_exec || ':marcar_destino_usd:' || md5('clasica');
  IF v_out IS DISTINCT FROM 'rechazado' THEN
    RAISE EXCEPTION 'case e: the tool log outcome is % instead of rechazado', v_out;
  END IF;

  -- f: the recipient writer does not write on an operation of a foreign service.
  SELECT * INTO c FROM pg_temp.a_conv(407);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', 'zelle', 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'recarga', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  BEGIN
    PERFORM public.cerebro_escribir_bloque_beneficiario(
      c.conv, v_op, E'BENEFICIARIO\nTarjeta: 1234567890123456\nCelular: 55599180');
    RAISE EXCEPTION 'case f: the recipient writer did not raise';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM IS DISTINCT FROM c_dep THEN
      RAISE;
    END IF;
  END;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries WHERE operation_id = v_op;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case f: the rejected write saved % recipient(s)', v_n;
  END IF;
  SELECT status INTO v_st FROM remittance_operations WHERE id = v_op;
  IF v_st IS DISTINCT FROM 'collecting_information' THEN
    RAISE EXCEPTION 'case f: the operation is now % instead of collecting_information', v_st;
  END IF;

  -- g: cash data on a non-cash service returns the typed refusal with zero writes.
  SELECT * INTO c FROM pg_temp.a_conv(408);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT count(*) INTO v_aud FROM public.remittance_admin_audit WHERE account_id = c.acc;
  SELECT count(*) INTO v_not FROM public.notifications WHERE account_id = c.acc;
  v_j := public.crm_registrar_datos_entrega_efectivo(
    c.conv, '55599180', 'Calle 1, Vedado', NULL, 'PRUEBA', 1, NULL);
  IF (v_j ->> 'ok')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'case g: ok is not false: %', v_j;
  END IF;
  IF v_j ->> 'motivo' IS DISTINCT FROM 'servicio_no_efectivo' THEN
    RAISE EXCEPTION 'case g: motivo is not servicio_no_efectivo: %', v_j;
  END IF;
  IF v_j ->> 'mensaje' IS DISTINCT FROM c_cash THEN
    RAISE EXCEPTION 'case g: unexpected message: %', v_j;
  END IF;
  IF (v_j ->> 'changed')::boolean IS NOT FALSE OR (v_j ->> 'complete')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'case g: changed/complete are not false: %', v_j;
  END IF;
  IF (v_j ->> 'id') IS NOT NULL OR (v_j ->> 'name') IS NOT NULL OR (v_j ->> 'phone') IS NOT NULL
     OR (v_j ->> 'address') IS NOT NULL OR (v_j ->> 'id_photo_wamid') IS NOT NULL
     OR (v_j ->> 'position') IS NOT NULL OR (v_j ->> 'amount') IS NOT NULL THEN
    RAISE EXCEPTION 'case g: the refusal carries a value: %', v_j;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case g: the refusal opened % operation(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case g: the refusal wrote % recipient(s)', v_n;
  END IF;
  SELECT count(*) - v_aud INTO v_n FROM public.remittance_admin_audit WHERE account_id = c.acc;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case g: the refusal wrote % audit row(s)', v_n;
  END IF;
  SELECT count(*) - v_not INTO v_n FROM public.notifications WHERE account_id = c.acc;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case g: the refusal wrote % notification(s)', v_n;
  END IF;

  -- h: bootstrap. No state and no open operation: the gate is ok/bootstrap and
  -- the first write opens its operation.
  SELECT * INTO c FROM pg_temp.a_conv(409);
  v_g := public._cerebro_servicio_verificar(c.conv, 'recarga');
  IF coalesce((v_g ->> 'ok')::boolean, false) IS NOT TRUE
     OR coalesce((v_g ->> 'bootstrap')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case h: bootstrap was not allowed: %', v_g;
  END IF;
  v_id := public._cerebro_op_parte(c.conv, 'recarga', 'agent:test', 'assertion bootstrap first write');
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'case h: the first write was not allowed';
  END IF;
  SELECT service_type INTO v_svc FROM remittance_operations WHERE id = v_id;
  IF v_svc IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case h: the first write opened % instead of recarga', v_svc;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case h: expected 1 operation, found %', v_n;
  END IF;

  -- i: first Zelle deposit. State 'zelle', no open operation: the resolver names
  -- 'zelle' and the creado gate accepts it (the operation itself is a remesa).
  SELECT * INTO c FROM pg_temp.a_conv(410);
  INSERT INTO public.cerebro_servicio_declarado (conversation_id, servicio, declarado_at, actor)
  VALUES (c.conv, 'zelle', now(), 'test');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT x.deal_id, x.accion INTO v_id, v_txt
    FROM public.cerebro_registrar_deposito(
      c.conv, 5000, 'GYD', '96cd4fec-21ec-4fe4-8b7f-2cc00f9ff109'::uuid, 'Ref: 406410', 'COMP-406410') x;
  IF v_txt IS DISTINCT FROM 'creado' THEN
    RAISE EXCEPTION 'case i: the first Zelle deposit was not created: %', v_txt;
  END IF;
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'case i: the first Zelle deposit returned no operation';
  END IF;
  SELECT service_type INTO v_svc FROM remittance_operations WHERE id = v_id;
  IF v_svc IS DISTINCT FROM 'remesa' THEN
    RAISE EXCEPTION 'case i: the operation is % instead of remesa', v_svc;
  END IF;
  SELECT servicio, version::int INTO v_svc, v_n FROM public.cerebro_servicio_resuelto WHERE conversation_id = c.conv;
  IF v_svc IS DISTINCT FROM 'zelle' OR v_n <> 1 THEN
    RAISE EXCEPTION 'case i: the deposit changed the persisted state (% / v%)', v_svc, v_n;
  END IF;

  -- j: Zelle sum. State 'zelle' and an open remesa/zelle operation still waiting:
  -- the sumado gate uses the operation's own rail, so the extra deposit joins it.
  SELECT * INTO c FROM pg_temp.a_conv(411);
  v_op := pg_temp.a_op(c, 'deposit_verification', 'remesa', 'zelle', 5000);
  INSERT INTO public.remittance_operation_receipts
    (operation_id, conversation_id, comp_id, amount, currency, receipt_status, source)
  VALUES (v_op, c.conv, 'COMP-406411', 5000, 'GYD', 'valido', 'bot');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT x.deal_id, x.accion INTO v_id, v_txt
    FROM public.cerebro_registrar_deposito(
      c.conv, 3000, 'GYD', '96cd4fec-21ec-4fe4-8b7f-2cc00f9ff109'::uuid, 'Ref: 406411', 'COMP-406412') x;
  IF v_txt IS DISTINCT FROM 'sumado al envio abierto' THEN
    RAISE EXCEPTION 'case j: the Zelle sum was not applied: %', v_txt;
  END IF;
  IF v_id IS DISTINCT FROM v_op THEN
    RAISE EXCEPTION 'case j: the sum joined operation % instead of the open one', v_id;
  END IF;
  SELECT quoted_source_amount INTO v_sum FROM remittance_operations WHERE id = v_op;
  IF v_sum IS DISTINCT FROM 8000 THEN
    RAISE EXCEPTION 'case j: the summed amount is % instead of 8000', v_sum;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case j: the sum opened a second operation (count %)', v_n;
  END IF;

  -- k: a legitimate CUP rail change. marcar_destino persists the new rail first
  -- (cerebro_resolver_servicio_fijar) and gates the fresh state, so
  -- cuban_card -> clasica is accepted and the persisted state follows.
  SELECT * INTO c FROM pg_temp.a_conv(412);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', 'cuban_card', 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'cuban_card', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT x.id, x.accion INTO v_id, v_txt
    FROM public.cerebro_marcar_destino_usd(c.conv, 'clasica', 'assertion-404-k') x;
  IF v_id IS DISTINCT FROM v_op THEN
    RAISE EXCEPTION 'case k: the change returned operation % instead of the open one', v_id;
  END IF;
  IF v_txt NOT LIKE 'destino marcado:%' THEN
    RAISE EXCEPTION 'case k: the legitimate CUP change was rejected: %', v_txt;
  END IF;
  SELECT delivery_method INTO v_dm FROM remittance_operations WHERE id = v_op;
  IF v_dm IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION 'case k: delivery_method is % instead of clasica', v_dm;
  END IF;
  SELECT servicio, version::int INTO v_svc, v_n
    FROM public.cerebro_servicio_resuelto WHERE conversation_id = c.conv;
  IF v_svc IS DISTINCT FROM 'clasica' OR v_n <> 2 THEN
    RAISE EXCEPTION 'case k: the fresh state is % / v%', v_svc, v_n;
  END IF;
  SELECT outcome INTO v_out FROM public.tool_execution_log
   WHERE idempotency_key = 'assertion-404-k:marcar_destino_usd:' || md5('clasica');
  IF v_out IS DISTINCT FROM 'marcado' THEN
    RAISE EXCEPTION 'case k: the tool log outcome is % instead of marcado', v_out;
  END IF;

  -- l: recarga text with p_abrir=true and a foreign state. The amount is
  -- classified as saldo (no promo is running), so the promo gate is skipped and
  -- the service gate is reached. The refusal saves nothing at all: the gate now
  -- runs before the declaration and the operation INSERT.
  SELECT * INTO c FROM pg_temp.a_conv(413);
  INSERT INTO public.cerebro_objetivo_envio (conversation_id, monto, moneda, pedido)
  VALUES (c.conv, 1000, 'GYD', '1,000 GYD');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  v_txt := public.crm_registrar_numeros_recarga(c.conv, '5559 9180', true, 'agent:test', 'agregar');
  IF v_txt IS DISTINCT FROM c_rej THEN
    RAISE EXCEPTION 'case l: unexpected recarga answer: %', v_txt;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case l: the refused recarga opened % operation(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case l: the refused recarga saved % recipient(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM public.cerebro_servicio_declarado WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case l: the refused recarga wrote a declaration';
  END IF;

  -- m: cerebro_guardar_beneficiario surfaces the cash refusal. An open cash
  -- operation with a foreign resolved state: the cash writer returns ok=false
  -- and the wrapper reports its message, without writing a recipient.
  SELECT * INTO c FROM pg_temp.a_conv(414);
  v_op := pg_temp.a_op(c, 'collecting_information', 'remesa', 'efectivo_usd', 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  SELECT count(*) INTO v_aud FROM public.remittance_admin_audit WHERE account_id = c.acc;
  SELECT x.deal_id, x.accion INTO v_id, v_txt
    FROM public.cerebro_guardar_beneficiario(
      c.conv, 'PRUEBA', NULL, '55599180', 'exec-404-m', NULL, 'gestionar_beneficiario', NULL, NULL) x;
  IF v_txt IS DISTINCT FROM c_cash THEN
    RAISE EXCEPTION 'case m: the cash refusal was not surfaced: %', v_txt;
  END IF;
  IF v_id IS DISTINCT FROM v_op THEN
    RAISE EXCEPTION 'case m: the wrapper returned operation % instead of the cash one', v_id;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries WHERE operation_id = v_op;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case m: the refusal wrote % recipient(s)', v_n;
  END IF;
  SELECT count(*) - v_aud INTO v_n FROM public.remittance_admin_audit WHERE account_id = c.acc;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case m: the refusal wrote % audit row(s)', v_n;
  END IF;

  -- n: the Mexico recipient tool maps the gate to its jsonb contract instead of
  -- raising a P0001. Foreign state and a mexico declaration: no operation and
  -- no recipient are created.
  SELECT * INTO c FROM pg_temp.a_conv(415);
  INSERT INTO public.cerebro_servicio_declarado (conversation_id, servicio, declarado_at, actor)
  VALUES (c.conv, 'mexico', now(), 'test');
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);
  v_j := public.cerebro_guardar_beneficiario_mexico(
    c.conv, 'mexico_cuenta', '012345678901234567', 'Banco Azteca', 'PRUEBA', '55599180',
    'agent:test n8n:assertion', 1, false, 10);
  IF (v_j ->> 'ok')::boolean IS NOT FALSE THEN
    RAISE EXCEPTION 'case n: the Mexico tool did not return ok=false: %', v_j;
  END IF;
  IF (v_j ->> 'beneficiary_id') IS NOT NULL THEN
    RAISE EXCEPTION 'case n: the refusal carries a beneficiary id: %', v_j;
  END IF;
  IF coalesce(v_j ->> 'mensaje', '') NOT LIKE 'No se guardo el destinatario:%'
     OR coalesce(v_j ->> 'mensaje', '') NOT LIKE '%servicio_distinto%' THEN
    RAISE EXCEPTION 'case n: unexpected Mexico refusal: %', v_j;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case n: the refusal opened % operation(s)', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case n: the refusal wrote % recipient(s)', v_n;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
