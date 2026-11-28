\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 405: the declaration persists the resolved state
-- and the vision branch survives a gate refusal.
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA producer N', phones 5990253xxxx.
-- Cases:
--   a  a declaration persists the state (servicio = declared, version >= 1);
--      before 405 the state stayed empty and every gate was inert
--   b  a declared change reaches the core already agreeing with the state:
--      zelle -> clasica through cerebro_aplicar_servicio applies and the
--      operation's rail becomes clasica
--   c  an undeclared change is still rejected: _cambiar_servicio_core with an
--      agent actor raises servicio_gate:servicio_distinto, the operation keeps
--      its rail and the state keeps its version
--   d  the doubt is money ambiguity only: a moving operation
--      (estado_no_permite) and two empty operations persist no doubt (a
--      declaration keeps the declared service and the other open services as
--      parts, so the whole send stays writable)
--   e  cerebro_registrar_deposito_auto maps servicio_gate:* to one refused
--      row (accion servicio_rechazado, NULL deal_id, motivo) and writes no
--      deposit and no operation
--   f  a mixed send persists the HOLDER in `servicio` and the added service in
--      `partes` (an aparte over a mexico holder declaring saldo), so the gate
--      accepts the real split and still rejects a foreign part
--   h  a declaration waiting for its money persists the declared service
--   i  a persisted part is accepted by its own single-service writer (and
--      the holder too; a foreign service is still rejected)
--   g  a mixed send through cerebro_aplicar_servicio (agregar recarga over a
--      card remesa holding 13,000) applies and persists the holder and the
--      added part; before the intent-aware producer the split was refused
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990253' || lpad(p_n::text, 4, '0'), 'PRUEBA producer ' || p_n, v_acc)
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
  c3       record;
  c4       record;
  c5       record;
  c6       record;
  c7       record;
  c8       record;
  c9       record;
  c10      record;
  v_op     uuid;
  v_op2    uuid;
  v_op3    uuid;
  v_op4    uuid;
  v_r      jsonb;
  v_e      jsonb;
  v_d      jsonb;
  v_ver    bigint;
  v_svc    text;
  v_rail   text;
  v_act    text;
  v_mot    text;
  v_n      integer;
BEGIN
  -- a: a declaration persists the resolved state.
  SELECT * INTO c FROM pg_temp.a_conv(501);
  v_r := public.cerebro_declarar_servicio(c.conv, 'zelle', 'agent:test', NULL);
  IF coalesce((v_r ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case a: the declaration failed: %', v_r;
  END IF;
  v_e := public.cerebro_servicio_estado(c.conv);
  IF (v_e ->> 'version')::bigint < 1 THEN
    RAISE EXCEPTION 'case a: the declaration persisted no state: %', v_e;
  END IF;
  IF v_e ->> 'servicio' IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION 'case a: the persisted service is % instead of zelle', v_e ->> 'servicio';
  END IF;

  -- b: a declared change applies because the state already holds the target.
  SELECT * INTO c2 FROM pg_temp.a_conv(502);
  v_op2 := pg_temp.a_op(c2, 'collecting_information', 'remesa', 'zelle', 0);
  PERFORM public.cerebro_declarar_servicio(c2.conv, 'zelle', 'agent:test', NULL);
  v_r := public.cerebro_aplicar_servicio(c2.conv, 'clasica', 'cambiar', 'agent:test', 'assertion: declared change');
  IF coalesce((v_r ->> 'aplicado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case b: the declared change was not applied: %', v_r;
  END IF;
  SELECT service_type, delivery_method INTO v_svc, v_rail
    FROM remittance_operations WHERE id = v_op2;
  IF v_svc IS DISTINCT FROM 'remesa' OR v_rail IS DISTINCT FROM 'clasica' THEN
    RAISE EXCEPTION 'case b: the operation is %/% instead of remesa/clasica', v_svc, v_rail;
  END IF;
  v_ver := (public.cerebro_servicio_estado(c2.conv) ->> 'version')::bigint;
  IF v_ver < 2 THEN
    RAISE EXCEPTION 'case b: the state was not refreshed by the declaration (% versions)', v_ver;
  END IF;

  -- c: an undeclared change is still rejected before any write.
  SELECT * INTO c3 FROM pg_temp.a_conv(503);
  v_op3 := pg_temp.a_op(c3, 'collecting_information', 'remesa', 'zelle', 0);
  PERFORM public.cerebro_declarar_servicio(c3.conv, 'zelle', 'agent:test', NULL);
  v_ver := (public.cerebro_servicio_estado(c3.conv) ->> 'version')::bigint;
  BEGIN
    PERFORM public._cambiar_servicio_core(v_op3, 'clasica', 'agent_service_change', 'agent:test',
                                          'assertion: undeclared change');
    RAISE EXCEPTION 'case c: the undeclared change was applied';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM IS DISTINCT FROM 'servicio_gate:servicio_distinto' THEN
      RAISE;
    END IF;
  END;
  SELECT service_type, delivery_method INTO v_svc, v_rail
    FROM remittance_operations WHERE id = v_op3;
  IF v_svc IS DISTINCT FROM 'remesa' OR v_rail IS DISTINCT FROM 'zelle' THEN
    RAISE EXCEPTION 'case c: the rejected change moved the operation to %/%', v_svc, v_rail;
  END IF;
  IF (public.cerebro_servicio_estado(c3.conv) ->> 'version')::bigint IS DISTINCT FROM v_ver THEN
    RAISE EXCEPTION 'case c: the rejected change bumped the state version';
  END IF;

  -- d: a business state is not a doubt; ambiguity is.
  SELECT * INTO c4 FROM pg_temp.a_conv(504);
  v_op4 := pg_temp.a_op(c4, 'transferring', 'remesa', 'zelle', 0);
  v_r := public.cerebro_resolver_servicio_fijar(c4.conv, NULL, NULL, NULL, 'assertion: business state');
  IF coalesce((v_r ->> 'guardado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case d: the producer did not persist: %', v_r;
  END IF;
  IF (v_r -> 'duda') IS NOT NULL AND (v_r -> 'duda') <> 'null'::jsonb THEN
    RAISE EXCEPTION 'case d: a business state persisted a doubt: %', v_r -> 'duda';
  END IF;
  IF v_r ->> 'motivo' IS DISTINCT FROM 'estado_no_permite' THEN
    RAISE EXCEPTION 'case d: motive is % instead of estado_no_permite', v_r ->> 'motivo';
  END IF;

  SELECT * INTO c5 FROM pg_temp.a_conv(505);
  PERFORM pg_temp.a_op(c5, 'collecting_information', 'remesa', 'zelle', 0);
  PERFORM pg_temp.a_op(c5, 'collecting_information', 'recarga', NULL, 0);
  v_r := public.cerebro_resolver_servicio_fijar(c5.conv, 'saldo', NULL, NULL, 'assertion: two open operations, declared saldo');
  v_d := v_r -> 'duda';
  IF v_d IS NOT NULL AND v_d <> 'null'::jsonb THEN
    RAISE EXCEPTION 'case d: two empty operations persisted a doubt: %', v_d;
  END IF;
  v_e := public.cerebro_servicio_estado(c5.conv);
  IF v_e ->> 'servicio' IS DISTINCT FROM 'saldo' THEN
    RAISE EXCEPTION 'case d: the persisted service is % instead of the declared saldo', v_e ->> 'servicio';
  END IF;
  v_d := public._cerebro_servicio_verificar(c5.conv, 'zelle', NULL, NULL);
  IF coalesce((v_d ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case d: an operation of the send was left unwritable: %', v_d;
  END IF;

  -- e: the deposit wrapper turns a gate refusal into one refused row.
  SELECT * INTO c6 FROM pg_temp.a_conv(506);
  v_op := pg_temp.a_op(c6, 'collecting_information', 'recarga', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c6.conv, 'zelle', 'cambiar', '[]'::jsonb, NULL, 'test', 1);

  SELECT x.accion, x.motivo INTO v_act, v_mot
    FROM public.cerebro_registrar_deposito_auto(
      c6.conv, 5000, 'GYD', '96cd4fec-21ec-4fe4-8b7f-2cc00f9ff109'::uuid, 'Ref: 406501', 'COMP-406501') x;
  IF v_act IS DISTINCT FROM 'servicio_rechazado' THEN
    RAISE EXCEPTION 'case e: the refusal was not mapped (accion %)', v_act;
  END IF;
  IF v_mot IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case e: the mapped motive is % instead of servicio_distinto', v_mot;
  END IF;
  SELECT count(*) INTO v_n FROM public.depositos_mmg
   WHERE operation_id = v_op AND anulado_en IS NULL AND descartado_en IS NULL;
  IF v_n <> 0 THEN
    RAISE EXCEPTION 'case e: the refused deposit wrote % deposit rows', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM remittance_operations WHERE conversation_id = c6.conv;
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'case e: the refused deposit changed the operation count to %', v_n;
  END IF;

  -- f: a mixed send keeps the holder in `servicio` and the added service in `partes`.
  SELECT * INTO c7 FROM pg_temp.a_conv(507);
  PERFORM pg_temp.a_op(c7, 'collecting_information', 'mexico', NULL, 0);
  v_r := public.cerebro_resolver_servicio_fijar(c7.conv, 'saldo', 'agregar', NULL, 'assertion: aparte');
  IF v_r ->> 'accion' IS DISTINCT FROM 'aparte' THEN
    RAISE EXCEPTION 'case f: the resolver action is % instead of aparte', v_r ->> 'accion';
  END IF;
  v_e := public.cerebro_servicio_estado(c7.conv);
  IF v_e ->> 'servicio' IS DISTINCT FROM 'mexico' THEN
    RAISE EXCEPTION 'case f: the persisted holder is % instead of mexico', v_e ->> 'servicio';
  END IF;
  IF v_e -> 'partes' -> 0 ->> 'servicio' IS DISTINCT FROM 'saldo' THEN
    RAISE EXCEPTION 'case f: the persisted part is % instead of saldo', v_e -> 'partes' -> 0 ->> 'servicio';
  END IF;
  v_d := public._cerebro_servicio_verificar(c7.conv, 'saldo', ARRAY['mexico', 'saldo'], NULL);
  IF coalesce((v_d ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case f: the real split was rejected: %', v_d;
  END IF;
  v_d := public._cerebro_servicio_verificar(c7.conv, 'cuban_card', ARRAY['cuban_card', 'saldo'], NULL);
  IF coalesce((v_d ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_d ->> 'motivo' IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case f: a foreign part was accepted: %', v_d;
  END IF;

  -- g: a mixed send through the apply path persists the holder and the part.
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 405', 'https://assert.invalid/v405', 'assert', md5('assert-vigente-405'), 'confirmada');

  SELECT * INTO c8 FROM pg_temp.a_conv(508);
  v_op := pg_temp.a_op(c8, 'deposit_verification', 'remesa', 'cuban_card', 13000);
  INSERT INTO remittance_operation_receipts (operation_id, conversation_id, comp_id, amount, currency, source)
  VALUES (v_op, c8.conv, 'R405-508', 13000, 'GYD', 'bot');
  v_r := public.cerebro_aplicar_servicio(c8.conv, 'recarga', 'agregar', 'agent:agregar_servicio', 'assertion: mixto');
  IF coalesce((v_r ->> 'aplicado')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case g: the mixed send was not applied: %', v_r - 'operaciones';
  END IF;
  v_e := public.cerebro_servicio_estado(c8.conv);
  IF v_e ->> 'servicio' IS DISTINCT FROM 'cuban_card' THEN
    RAISE EXCEPTION 'case g: the persisted holder is % instead of cuban_card', v_e ->> 'servicio';
  END IF;
  IF v_e -> 'partes' -> 0 ->> 'servicio' IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case g: the persisted part is % instead of recarga', v_e -> 'partes' -> 0 ->> 'servicio';
  END IF;

  -- h: a declaration waiting for its money is still the declared service.
  SELECT * INTO c9 FROM pg_temp.a_conv(509);
  PERFORM pg_temp.a_op(c9, 'collecting_information', 'remesa', NULL, 0);
  PERFORM public.cerebro_declarar_servicio(c9.conv, 'recarga', 'agent:test', NULL);
  v_e := public.cerebro_servicio_estado(c9.conv);
  IF v_e ->> 'servicio' IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION 'case h: the persisted service is % instead of the declared recarga', v_e ->> 'servicio';
  END IF;

  -- i: a persisted part is accepted by its own single-service writer.
  SELECT * INTO c10 FROM pg_temp.a_conv(510);
  PERFORM pg_temp.a_op(c10, 'collecting_information', 'mexico', NULL, 0);
  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, version)
  VALUES (c10.conv, 'mexico', 'agregar', '[{"servicio":"recarga","monto_gyd":6200}]'::jsonb, NULL, 'test', 1);
  v_d := public._cerebro_servicio_verificar(c10.conv, 'recarga', NULL, NULL);
  IF coalesce((v_d ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case i: the persisted part was rejected by its writer: %', v_d;
  END IF;
  v_d := public._cerebro_servicio_verificar(c10.conv, 'mexico', NULL, NULL);
  IF coalesce((v_d ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case i: the holder was rejected by its writer: %', v_d;
  END IF;
  v_d := public._cerebro_servicio_verificar(c10.conv, 'zelle', NULL, NULL);
  IF coalesce((v_d ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_d ->> 'motivo' IS DISTINCT FROM 'servicio_distinto' THEN
    RAISE EXCEPTION 'case i: a foreign service was accepted: %', v_d;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
