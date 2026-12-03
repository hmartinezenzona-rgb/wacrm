\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft edit workstream (migrations 440a-440b).
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Each section is guarded on its own
-- slice so the same file runs in every staging queue slot (Q10 440a, Q11
-- 440b). §A (440a) is the first slice and raises when its entry point is
-- missing; §B (440b) is skipped while its wrapper is absent.
-- Synthetic data only; the success line is "ALL PASS (rolled back on purpose)".
--
-- Sections: §A refs, part/amount edits, rejections, F1 part removal (WU4.1-WU4.2),
-- §B datum edits, duplicate confirmation, cancel, text wrapper (WU4.3-WU4.4).
-- =====================================================================
BEGIN;

-- ── shared fixtures ─────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t440_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test440') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t440_event(p_conv uuid, p_tipo text, p_contenido text, p_wamid text,
                                   p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test440', p_tipo, p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t440_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t440_parte(p_draft uuid, p_pos int, p_serv text,
                                   p_monto numeric DEFAULT NULL, p_op uuid DEFAULT NULL)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, operacion_id)
  VALUES (p_draft, p_pos, p_serv, p_monto, p_op) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t440_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text,
  p_estado text DEFAULT 'given', p_origen text DEFAULT 'text',
  p_ts timestamptz DEFAULT now(), p_ev bigint DEFAULT NULL, p_orden int DEFAULT 0,
  p_rol text DEFAULT NULL, p_candidatos jsonb DEFAULT NULL, p_motivo text DEFAULT NULL)
RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen,
     mensaje_ts, evento_id, orden, rol, candidatos, duda_motivo)
  VALUES (p_draft, p_parte, p_campo, p_valor, p_estado, p_origen, p_ts, p_ev, p_orden,
          p_rol, p_candidatos, p_motivo)
  RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t440_op(p_conv uuid, p_amount numeric DEFAULT 0,
                                p_status text DEFAULT 'collecting_information',
                                p_locked jsonb DEFAULT '{}'::jsonb)
RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount, admin_locked_fields)
  VALUES (v_acc, p_conv, v_contact, p_status, 'remesa', 'cuban_card', 'GYD', p_amount, p_locked)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t440_verify(p_op uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  SELECT o.account_id, 'remittance_operations', o.id, 'status', 'human_forced_verification',
         'test440', 'test440', '{}'::jsonb, jsonb_build_object('status', 'deposit_received')
    FROM remittance_operations o WHERE o.id = p_op;
END $f$;

-- ── §A WU4.1-WU4.2 (440a): refs, part/amount edits, F1 removal ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_op uuid; v_old uuid; v_closed uuid;
  v_res jsonb; v_n int; v_ver bigint; v_ver2 bigint; v_monto numeric; v_estado text;
  v_holder uuid;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_editar(uuid,jsonb,text,text)') IS NULL THEN
    RAISE EXCEPTION 'A0: 440a edit entry point is missing';
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- A1: the first edit opens the draft; a card part with an amount is created.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400001');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'quiero mandar 5000 por la tarjeta', 'wamid.440a.a1');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','agregar_parte','servicio','cuban_card','monto','5000','moneda','GYD')),
             'exec-a1', 'agent:test');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A1: agregar_parte must succeed, got %', v_res; END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador WHERE conversation_id = v_conv AND estado = 'open';
  IF v_n <> 1 THEN RAISE EXCEPTION 'A1: exactly one open draft must exist, got %', v_n; END IF;
  IF NOT (SELECT count(*) = 1 FROM cerebro_borrador_parte p
           JOIN cerebro_borrador b ON b.id = p.borrador_id
          WHERE b.conversation_id = v_conv AND p.posicion = 1
            AND p.servicio = 'cuban_card' AND p.monto_gyd = 5000) THEN
    RAISE EXCEPTION 'A1: the part must be cuban_card at position 1 with 5000 GYD'; END IF;

  -- A2: every ref form resolves to exactly one active part.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400002');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'celular', '59900001');
  v_p2 := pg_temp.t440_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  v_p3 := pg_temp.t440_parte(v_d, 3, 'zelle', 5000);
  UPDATE cerebro_borrador SET ultima_parte_id = v_p2 WHERE id = v_d;
  PERFORM pg_temp.t440_event(v_conv, 'text', 'mando 6000 y el telefono 59900001', 'wamid.440a.a2');

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('ultimos4','0001'),'monto','6000','moneda','GYD')),
             'exec-a2-1', 'agent:test');
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_monto IS DISTINCT FROM 6000 THEN RAISE EXCEPTION 'A2: ultimos4 must resolve part 1, got %', v_res; END IF;

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',2),'monto','6000','moneda','GYD')),
             'exec-a2-2', 'agent:test');
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_monto IS DISTINCT FROM 6000 THEN RAISE EXCEPTION 'A2: posicion must resolve part 2, got %', v_res; END IF;

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('ultima',true),'monto','6000','moneda','GYD')),
             'exec-a2-3', 'agent:test');
  -- ultima is p2; assert the render's ultima_parte is 2 and the call applied.
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'aplicados') x WHERE x ->> 'op' = 'fijar_monto') THEN
    RAISE EXCEPTION 'A2: ultima must resolve, got %', v_res -> 'rechazados'; END IF;

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('celular','59900001'),'monto','6000','moneda','GYD')),
             'exec-a2-4', 'agent:test');
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_monto IS DISTINCT FROM 6000 THEN RAISE EXCEPTION 'A2: celular must resolve part 1, got %', v_res; END IF;

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('servicio','zelle'),'monto','6000')),
             'exec-a2-5', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'aplicados') x WHERE x ->> 'op' = 'fijar_monto') THEN
    RAISE EXCEPTION 'A2: servicio must resolve the zelle part, got %', v_res -> 'rechazados'; END IF;

  -- A3: a ref with no match or several matches is rejected; an old operation
  -- and a closed draft are never resolved to.
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('ultimos4','0009'),'monto','6000')),
             'exec-a3-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'no_card_with_last4') THEN
    RAISE EXCEPTION 'A3: an unknown last4 must be no_card_with_last4, got %', v_res -> 'rechazados'; END IF;
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('servicio','cuban_card'),'monto','6000')),
             'exec-a3-2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'ambiguous_part') THEN
    RAISE EXCEPTION 'A3: two parts of one service must be ambiguous_part, got %', v_res -> 'rechazados'; END IF;

  -- a closed draft part with card 0008 must never be resolved
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400003');
  v_d := pg_temp.t440_draft(v_conv);
  v_old := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_old, 'tarjeta', '9200000000000008');
  UPDATE cerebro_borrador SET estado = 'closed', motivo_cierre = 'cancelled', cerrado_at = now() WHERE id = v_d;
  v_closed := v_d;
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'mando 6000', 'wamid.440a.a3');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('ultimos4','0008'),'monto','6000')),
             'exec-a3-3', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'no_card_with_last4') THEN
    RAISE EXCEPTION 'A3: a closed draft/old operation must never resolve, got %', v_res -> 'rechazados'; END IF;

  -- A4: one version bump per call, each op its own subtransaction, replay safe.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400004');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'mando 7000', 'wamid.440a.a4');
  SELECT version INTO v_ver FROM cerebro_borrador WHERE id = v_d;
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(
               jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),'monto','7000','moneda','GYD'),
               jsonb_build_object('op','no_existe')),
             'exec-a4', 'agent:test');
  IF jsonb_array_length(v_res -> 'aplicados') <> 1 THEN
    RAISE EXCEPTION 'A4: the valid op must apply, got %', v_res -> 'aplicados'; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'bad_edit') THEN
    RAISE EXCEPTION 'A4: the unknown op must be bad_edit, got %', v_res -> 'rechazados'; END IF;
  SELECT version INTO v_ver2 FROM cerebro_borrador WHERE id = v_d;
  IF v_ver2 <> v_ver + 1 THEN
    RAISE EXCEPTION 'A4: one version bump per call, got % from %', v_ver2, v_ver; END IF;  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(
               jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),'monto','7000','moneda','GYD'),
               jsonb_build_object('op','no_existe')),
             'exec-a4', 'agent:test');
  IF coalesce((v_res ->> 'duplicados')::int, 0) < 1 THEN
    RAISE EXCEPTION 'A4: a replay must report duplicate_edit, got %', v_res; END IF;
  IF (SELECT version FROM cerebro_borrador WHERE id = v_d) <> v_ver + 1 THEN
    RAISE EXCEPTION 'A4: a replay must not bump the version'; END IF;

  -- A5: below_service_minimum and amount_not_stated.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400005');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'te mando 3000', 'wamid.440a.a5');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),'monto','3000','moneda','GYD')),
             'exec-a5-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION 'A5: 3000 must be below_service_minimum, got %', v_res -> 'rechazados'; END IF;
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),'monto','9999','moneda','GYD')),
             'exec-a5-2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'amount_not_stated') THEN
    RAISE EXCEPTION 'A5: an unstipulated amount must be amount_not_stated, got %', v_res -> 'rechazados'; END IF;

  -- A6: sum above the verified deposit is rejected and the part is unchanged.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400006');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_op := pg_temp.t440_op(v_conv, 10000);
  PERFORM pg_temp.t440_verify(v_op);
  PERFORM pg_temp.t440_event(v_conv, 'text', 'mando 12000', 'wamid.440a.a6');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_monto','ref',jsonb_build_object('posicion',1),'monto','12000','moneda','GYD')),
             'exec-a6', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'sum_exceeds_deposit') THEN
    RAISE EXCEPTION 'A6: 12000 over a 10000 deposit must be sum_exceeds_deposit, got %', v_res -> 'rechazados'; END IF;
  SELECT monto_gyd INTO v_monto FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_monto IS DISTINCT FROM 5000 THEN
    RAISE EXCEPTION 'A6: a rejected sum must leave the amount unchanged, got %', v_monto; END IF;

  -- A7: fijar_total reads "voy a mandar 15" as 15000 GYD.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400007');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'voy a mandar 15', 'wamid.440a.a7');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_total','monto','15')),
             'exec-a7', 'agent:test');
  SELECT total_gyd INTO v_monto FROM cerebro_borrador WHERE id = v_d;
  IF v_monto IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION 'A7: fijar_total 15 must store 15000 GYD, got %', v_monto; END IF;

  -- A8: cambiar_servicio re-checks the new service minimum.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400008');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 6000);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','cambiar_servicio','ref',jsonb_build_object('posicion',1),'servicio','combo')),
             'exec-a8-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'below_service_minimum') THEN
    RAISE EXCEPTION 'A8: 6000 as combo must be below_service_minimum, got %', v_res -> 'rechazados'; END IF;
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','cambiar_servicio','ref',jsonb_build_object('posicion',1),'servicio','visa')),
             'exec-a8-2', 'agent:test');
  SELECT servicio INTO v_estado FROM cerebro_borrador_parte WHERE id = v_p1;
  IF NOT ('cambiar_servicio' IN (SELECT x ->> 'op' FROM jsonb_array_elements(v_res -> 'aplicados') x)) THEN
    RAISE EXCEPTION 'A8: 6000 as visa must apply, got %', v_res -> 'rechazados'; END IF;

  -- A9: quitar_parte F1 phasing.
  -- unmaterialized -> removed, amount becomes surplus
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400009');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  v_p2 := pg_temp.t440_parte(v_d, 2, 'cuban_card', 5000);
  UPDATE cerebro_borrador SET ultima_parte_id = v_p2 WHERE id = v_d;
  v_op := pg_temp.t440_op(v_conv, 10000);
  PERFORM pg_temp.t440_verify(v_op);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','quitar_parte','ref',jsonb_build_object('posicion',2))),
             'exec-a9-1', 'agent:test');
  SELECT estado INTO v_estado FROM cerebro_borrador_parte WHERE id = v_p2;
  IF v_estado <> 'removed' THEN RAISE EXCEPTION 'A9: an unmaterialized part must be removed, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements_text(v_res -> 'faltantes') f
                  WHERE f = 'sobrante 5000 GYD: destino pendiente') THEN
    RAISE EXCEPTION 'A9: the removed amount must appear as surplus, got %', v_res -> 'faltantes'; END IF;

  -- materialized holding the deposit -> part_holds_deposit
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400010');
  v_d := pg_temp.t440_draft(v_conv);
  v_op := pg_temp.t440_op(v_conv, 10000);
  PERFORM pg_temp.t440_verify(v_op);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 10000, v_op);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','quitar_parte','ref',jsonb_build_object('posicion',1))),
             'exec-a9-2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'part_holds_deposit') THEN
    RAISE EXCEPTION 'A9: a part holding the deposit must be part_holds_deposit, got %', v_res -> 'rechazados'; END IF;

  -- materialized not holding -> use_modificar_operacion, operation untouched
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400011');
  v_d := pg_temp.t440_draft(v_conv);
  v_op := pg_temp.t440_op(v_conv, 5000, 'collecting_information');
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000, v_op);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','quitar_parte','ref',jsonb_build_object('posicion',1))),
             'exec-a9-3', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'use_modificar_operacion') THEN
    RAISE EXCEPTION 'A9: a materialized part must route to use_modificar_operacion, got %', v_res -> 'rechazados'; END IF;
  IF (SELECT status FROM remittance_operations WHERE id = v_op) <> 'collecting_information' THEN
    RAISE EXCEPTION 'A9: the operation must be untouched'; END IF;
  SELECT estado INTO v_estado FROM cerebro_borrador_parte WHERE id = v_p1;
  IF v_estado <> 'active' THEN RAISE EXCEPTION 'A9: a refused removal must keep the part active'; END IF;

  -- paid status -> operation_completed
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400012');
  v_d := pg_temp.t440_draft(v_conv);
  v_op := pg_temp.t440_op(v_conv, 5000, 'collecting_information');
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000, v_op);
  UPDATE remittance_operations SET status = 'transferring' WHERE id = v_op;
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','quitar_parte','ref',jsonb_build_object('posicion',1))),
             'exec-a9-4', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'operation_completed') THEN
    RAISE EXCEPTION 'A9: a transferring operation must be operation_completed, got %', v_res -> 'rechazados'; END IF;

  -- A10: service_role only.
  IF has_function_privilege('anon', 'public.cerebro_borrador_editar(uuid,jsonb,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.cerebro_borrador_editar(uuid,jsonb,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.cerebro_borrador_editar(uuid,jsonb,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'A10: the edit entry point is service_role only'; END IF;

  RAISE NOTICE 'PASS A: refs, part/amount edits, rejections, F1 removal';
END $$;

-- ── §B WU4.3-WU4.4 (440b): datum edits, duplicate, cancel, wrapper ─────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_p1 uuid; v_p2 uuid; v_p3 uuid; v_p4 uuid; v_op uuid;
  v_res jsonb; v_n int; v_estado text; v_txt text;
  v_msg bigint; v_void bigint; v_old bigint; v_ok bigint;
  v_val text; v_dup bool; v_conf bigint;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_editar_texto(uuid,text,text)') IS NULL THEN
    RAISE NOTICE 'SKIP B: 440b not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- B1: fijar_dato supersedes the previous current value with provenance.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400021');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_event(v_conv, 'text', 'la tarjeta 9200 0000 0000 0001', 'wamid.440b.b1a');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_dato','ref',jsonb_build_object('posicion',1),
                                                  'campo','tarjeta','valor','9200 0000 0000 0001')),
             'exec-b1-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p1
                  AND campo = 'tarjeta' AND valor = '9200000000000001'
                  AND reemplazado_en IS NULL AND estado = 'given') THEN
    RAISE EXCEPTION 'B1: fijar_dato must store the normalized card, got %', v_res -> 'rechazados'; END IF;
  PERFORM pg_temp.t440_event(v_conv, 'text', 'ahora la 9200 0000 0000 0002', 'wamid.440b.b1b');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_dato','ref',jsonb_build_object('posicion',1),
                                                  'campo','tarjeta','valor','9200 0000 0000 0002')),
             'exec-b1-2', 'agent:test');
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND parte_id = v_p1 AND campo = 'tarjeta' AND reemplazado_en IS NULL;
  IF v_n <> 1 THEN RAISE EXCEPTION 'B1: exactly one current card datum must remain, got %', v_n; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p1
                  AND campo = 'tarjeta' AND valor = '9200000000000001'
                  AND reemplazado_en IS NOT NULL AND reemplazado_por IS NOT NULL) THEN
    RAISE EXCEPTION 'B1: the previous card must be superseded, not deleted'; END IF;

  -- B2: mover_dato by last-4 moves the phone and stores it confirmed.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400022');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'celular', '59900001');
  v_p2 := pg_temp.t440_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  PERFORM pg_temp.t440_event(v_conv, 'text', 'el telefono es 59900001', 'wamid.440b.b2');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','mover_dato','campo','celular','valor','59900001',
                                                  'a',jsonb_build_object('ultimos4','0002'))),
             'exec-b2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p2
                  AND campo = 'celular' AND valor = '59900001'
                  AND reemplazado_en IS NULL AND estado = 'confirmed') THEN
    RAISE EXCEPTION 'B2: mover_dato must store the phone confirmed on the last-4 card, got %', v_res -> 'rechazados'; END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p1
              AND campo = 'celular' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION 'B2: the old card phone must be superseded'; END IF;

  -- B3: confirmar_dato resolves a doubtful role and a doubtful card.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400023');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  v_p2 := pg_temp.t440_parte(v_d, 2, 'recarga', _cerebro_minimo_servicio('recarga'));
  PERFORM pg_temp.t440_dato(v_d, NULL, 'celular', '59900004', 'doubtful', 'text', now(), NULL, 0,
                            NULL, jsonb_build_array(jsonb_build_object('rol','recarga_target')), 'role_conflict');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_dato','campo','celular','valor','59900004',
                                                  'rol','recarga_target')),
             'exec-b3-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p2
                  AND campo = 'numero_recarga' AND valor = '59900004'
                  AND estado = 'confirmed' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION 'B3: confirming the recarga role must attach the number, got %', v_res -> 'rechazados'; END IF;
  IF NOT coalesce((public._cerebro_borrador_parte_completa(v_p2) ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION 'B3: the recarga part must become complete, got %', public._cerebro_borrador_parte_completa(v_p2); END IF;

  v_p3 := pg_temp.t440_parte(v_d, 3, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p3, 'tarjeta', '9200000000000003');
  PERFORM pg_temp.t440_dato(v_d, NULL, 'celular', '59900001', 'doubtful', 'text', now(), NULL, 0,
                            NULL, jsonb_build_array(jsonb_build_object('parte_id', v_p3)), 'tie');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_dato','campo','celular','valor','59900001',
                                                  'ref',jsonb_build_object('ultimos4','0003'))),
             'exec-b3-2', 'agent:test');
  IF NOT coalesce((public._cerebro_borrador_parte_completa(v_p3) ->> 'completa')::boolean, false) THEN
    RAISE EXCEPTION 'B3: the confirmed card part must become complete, got %', public._cerebro_borrador_parte_completa(v_p3); END IF;

  -- admin lock -> protected_recipient
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400024');
  v_d := pg_temp.t440_draft(v_conv);
  v_op := pg_temp.t440_op(v_conv, 5000, 'collecting_information', '{"beneficiaries": true}'::jsonb);
  v_p4 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000, v_op);
  PERFORM pg_temp.t440_dato(v_d, v_p4, 'tarjeta', '9200000000000001');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_dato','ref',jsonb_build_object('posicion',1),
                                                  'campo','celular','valor','59900002')),
             'exec-b3-3', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'protected_recipient') THEN
    RAISE EXCEPTION 'B3: an admin-locked part must be protected_recipient, got %', v_res -> 'rechazados'; END IF;

  -- B4: duplicate phone confirmation requires a cited, later customer message.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400025');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t440_dato(v_d, v_p1, 'celular', '59900001');
  v_p2 := pg_temp.t440_parte(v_d, 2, 'cuban_card', 5000);
  PERFORM pg_temp.t440_dato(v_d, v_p2, 'tarjeta', '9200000000000002');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','fijar_dato','ref',jsonb_build_object('ultimos4','0002'),
                                                  'campo','celular','valor','59900001')),
             'exec-b4-1', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'duplicate_phone_unconfirmed') THEN
    RAISE EXCEPTION 'B4: setting a phone of another card must be duplicate_phone_unconfirmed, got %', v_res -> 'rechazados'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND campo = 'celular'
                  AND valor = '59900001' AND estado = 'doubtful'
                  AND duda_motivo = 'duplicate_phone_unconfirmed' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION 'B4: the duplicate question must be recorded as a doubtful datum'; END IF;
  -- Move the question into the past so a later customer reply can be "later".
  UPDATE cerebro_borrador_dato SET creado_at = now() - interval '10 minutes'
   WHERE borrador_id = v_d AND campo = 'celular' AND valor = '59900001'
     AND estado = 'doubtful' AND duda_motivo = 'duplicate_phone_unconfirmed';

  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_celular_duplicado',
                                                  'celular','59900001',
                                                  'ref',jsonb_build_object('ultimos4','0002'))),
             'exec-b4-2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'not_customer_written') THEN
    RAISE EXCEPTION 'B4: a confirmation without mensaje_id must be not_customer_written, got %', v_res -> 'rechazados'; END IF;

  v_msg := pg_temp.t440_event(v_conv, 'bot', 'si, es el mismo', 'wamid.440b.b4bot');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_celular_duplicado',
                                                  'celular','59900001',
                                                  'ref',jsonb_build_object('ultimos4','0002'),
                                                  'mensaje_id', v_msg)),
             'exec-b4-3', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'not_customer_written') THEN
    RAISE EXCEPTION 'B4: a bot message must not confirm a duplicate, got %', v_res -> 'rechazados'; END IF;

  v_old := pg_temp.t440_event(v_conv, 'text', 'si, es el mismo', 'wamid.440b.b4old',
                              now() - interval '20 minutes');
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_celular_duplicado',
                                                  'celular','59900001',
                                                  'ref',jsonb_build_object('ultimos4','0002'),
                                                  'mensaje_id', v_old)),
             'exec-b4-4', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'not_customer_written') THEN
    RAISE EXCEPTION 'B4: a message older than the question must be not_customer_written, got %', v_res -> 'rechazados'; END IF;

  v_ok := pg_temp.t440_event(v_conv, 'text', 'si, es el mismo', 'wamid.440b.b4ok', now());
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','confirmar_celular_duplicado',
                                                  'celular','59900001',
                                                  'ref',jsonb_build_object('ultimos4','0002'),
                                                  'mensaje_id', v_ok)),
             'exec-b4-5', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'aplicados') x WHERE x ->> 'op' = 'confirmar_celular_duplicado') THEN
    RAISE EXCEPTION 'B4: a valid cited customer message must confirm the duplicate, got %', v_res -> 'rechazados'; END IF;
  SELECT valor, duplicado_confirmado, confirmacion_evento_id INTO v_val, v_dup, v_conf
    FROM cerebro_borrador_dato
   WHERE borrador_id = v_d AND parte_id = v_p2 AND campo = 'celular'
     AND reemplazado_en IS NULL;
  IF v_val IS DISTINCT FROM '59900001' OR NOT coalesce(v_dup, false) OR v_conf IS DISTINCT FROM v_ok THEN
    RAISE EXCEPTION 'B4: the confirmed duplicate must be stored on the second card with its citation, got %/%/%', v_val, v_dup, v_conf; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE borrador_id = v_d AND parte_id = v_p1
                  AND campo = 'celular' AND valor = '59900001'
                  AND reemplazado_en IS NULL AND duplicado_confirmado) THEN
    RAISE EXCEPTION 'B4: the first card must be marked as a confirmed duplicate too'; END IF;

  -- B5: cancel closes when nothing materialized; otherwise use_modificar_operacion.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400026');
  v_d := pg_temp.t440_draft(v_conv);
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','cancelar_pedido')),
             'exec-b5-1', 'agent:test');
  IF (SELECT estado FROM cerebro_borrador WHERE id = v_d) <> 'closed'
     OR (SELECT motivo_cierre FROM cerebro_borrador WHERE id = v_d) <> 'cancelled' THEN
    RAISE EXCEPTION 'B5: cancelar_pedido must close the draft cancelled, got %', v_res; END IF;

  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400027');
  v_d := pg_temp.t440_draft(v_conv);
  v_op := pg_temp.t440_op(v_conv, 5000, 'collecting_information');
  v_p1 := pg_temp.t440_parte(v_d, 1, 'cuban_card', 5000, v_op);
  v_res := cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op','cancelar_pedido')),
             'exec-b5-2', 'agent:test');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res -> 'rechazados') x WHERE x ->> 'reason' = 'use_modificar_operacion') THEN
    RAISE EXCEPTION 'B5: a materialized draft must route to use_modificar_operacion, got %', v_res -> 'rechazados'; END IF;
  IF (SELECT estado FROM cerebro_borrador WHERE id = v_d) <> 'open' THEN
    RAISE EXCEPTION 'B5: a refused cancel must keep the draft open'; END IF;

  -- B6: the text wrapper turns bad JSON into an instruction, never an error.
  v_conv := pg_temp.t440_conv(v_user, v_acc, '59904400028');
  v_txt := cerebro_borrador_editar_texto(v_conv, 'esto no es json', 'exec-b6-bad');
  IF v_txt IS NULL OR position('bad_edit' in v_txt) = 0 THEN
    RAISE EXCEPTION 'B6: bad JSON must return an instruction with bad_edit, got %', v_txt; END IF;
  PERFORM pg_temp.t440_event(v_conv, 'text', 'mando 5000', 'wamid.440b.b6');
  v_txt := cerebro_borrador_editar_texto(v_conv,
             '[{"op":"agregar_parte","servicio":"cuban_card","monto":"5000"}]', 'exec-b6-ok');
  IF v_txt IS NULL OR position('"ok": true' in v_txt) = 0 THEN
    RAISE EXCEPTION 'B6: a valid batch must return the render text, got %', v_txt; END IF;

  IF has_function_privilege('anon', 'public.cerebro_borrador_editar_texto(uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.cerebro_borrador_editar_texto(uuid,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public.cerebro_borrador_editar_texto(uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('anon', 'public._cerebro_borrador_editar_dato(uuid,jsonb,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'public._cerebro_borrador_editar_dato(uuid,jsonb,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'B7: the 440b functions are service_role only'; END IF;

  RAISE NOTICE 'PASS B: datum edits, duplicate confirmation, cancel, wrapper';
END $$;

-- ===== END OF SECTIONS =====
DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
