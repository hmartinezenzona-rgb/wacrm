\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft F3 slices (migrations 445a-445b).
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Sections are guarded on their slice: 445a (A), 445b (B). Run with the
-- staging dry-run of the slice under test; the success line is
-- "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t445_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test445') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t445_event(p_conv uuid, p_tipo text, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test445', p_tipo, p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t445_op(p_conv uuid, p_amount numeric,
                                p_service text DEFAULT 'remesa',
                                p_delivery text DEFAULT 'cuban_card',
                                p_status text DEFAULT 'collecting_information') RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount,
                                     completed_at)
  VALUES (v_acc, p_conv, v_contact, p_status, p_service, p_delivery, 'GYD', p_amount,
          CASE WHEN p_status = 'completed' THEN now() END)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t445_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T445-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t445_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric,
                                   p_personas int DEFAULT 1) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, personas)
  VALUES (p_draft, p_pos, p_serv, p_monto, greatest(1, p_personas)) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t445_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text,
                                  p_estado text DEFAULT 'given', p_candidatos jsonb DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, candidatos)
  VALUES (p_draft, p_parte, p_campo, p_valor, p_estado, 'text', p_candidatos);
END $f$;

CREATE FUNCTION pg_temp.t445_modo(p_modo text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE cerebro_config SET valor = p_modo WHERE clave = 'pedido_borrador_modo';
END $f$;

-- One vigente order_draft recipient for an operation (the shape the N-ary writer leaves).
CREATE FUNCTION pg_temp.t445_recip(p_op uuid, p_type text, p_card text, p_phone text,
                                   p_amount numeric, p_currency text DEFAULT 'CUP') RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO remittance_beneficiaries
    (operation_id, beneficiary_type, name, card_number, phone, amount, currency,
     position, block_index, source, status)
  VALUES (p_op, p_type, NULL, p_card, p_phone, p_amount, p_currency,
          1, 1, 'order_draft', 'vigente');
END $f$;

-- ── §A 445a: mixed services, combo/visa, amount precedence, service gate ─────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_1 uuid; v_2 uuid; v_3 uuid; v_p uuid;
  v_res jsonb; v_rec jsonb; v_n int; v_ng int; v_amt numeric;
  v_min_card numeric := public._cerebro_minimo_servicio('cuban_card');
  v_min_rec numeric := coalesce(public._cerebro_minimo_servicio('recarga'), 3000);
  v_combo numeric := coalesce(public._cerebro_minimo_servicio('combo'), 25000);
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc
                  WHERE pronamespace = 'public'::regnamespace
                    AND proname = '_cerebro_borrador_parte_completa'
                    AND prosrc LIKE '%(445a)%') THEN
    RAISE NOTICE 'SKIP A: 445a not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- A1: a complete combo part is materializable in F3 (it was excluded in F1)
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904510001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'combo', v_combo);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'nombre', 'Ana Combo');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900101');
  v_res := public._cerebro_borrador_partes_materializables(v_conv);
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_res) e WHERE e ->> 'parte_id' = v_p::text) THEN
    RAISE EXCEPTION 'A1: a complete combo part must be materializable in F3, got %', v_res;
  END IF;

  -- A2: mixed services (recarga + card + combo) materialize as ONE mixed send
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904510002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_1 := pg_temp.t445_parte(v_d, 1, 'recarga', greatest(v_min_rec, 3000));
  PERFORM pg_temp.t445_dato(v_d, v_1, 'numero_recarga', '59900111');
  v_2 := pg_temp.t445_parte(v_d, 2, 'cuban_card', greatest(v_min_card, 5000));
  PERFORM pg_temp.t445_dato(v_d, v_2, 'tarjeta', '9200000000000112');
  PERFORM pg_temp.t445_dato(v_d, v_2, 'celular', '59900112');
  v_3 := pg_temp.t445_parte(v_d, 3, 'combo', v_combo);
  PERFORM pg_temp.t445_dato(v_d, v_3, 'nombre', 'Luis Combo');
  PERFORM pg_temp.t445_dato(v_d, v_3, 'celular', '59900113');
  v_res := public._cerebro_escribir_envio(v_conv,
             public._cerebro_borrador_partes_materializables(v_conv), 'test', 'execA2');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A2: a mixed draft with combo must materialize, got %', v_res;
  END IF;
  -- each service wrote its own recipient
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.beneficiary_type = 'recarga' AND b.phone = '59900111') THEN
    RAISE EXCEPTION 'A2: the recarga recipient is missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.card_number = '9200000000000112' AND b.phone = '59900112') THEN
    RAISE EXCEPTION 'A2: the card recipient is missing';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.beneficiary_type = 'combo' AND b.phone = '59900113') THEN
    RAISE EXCEPTION 'A2: the combo recipient is missing';
  END IF;
  -- the operations share ONE mixed_group_id
  SELECT count(DISTINCT o.mixed_group_id) INTO v_ng
    FROM remittance_operations o
   WHERE o.conversation_id = v_conv AND o.status NOT IN ('completed', 'cancelled')
     AND o.mixed_group_id IS NOT NULL;
  IF v_ng <> 1 THEN
    RAISE EXCEPTION 'A2: the mixed operations must share one mixed_group_id, distinct=%, %',
      v_ng, (SELECT jsonb_agg(jsonb_build_object('id', o.id, 'svc', o.service_type, 'grupo', o.mixed_group_id))
               FROM remittance_operations o WHERE o.conversation_id = v_conv);
  END IF;
  -- the draft projects into cerebro_servicio_resuelto.partes
  IF NOT EXISTS (SELECT 1 FROM cerebro_servicio_resuelto r
                  WHERE r.conversation_id = v_conv
                    AND (r.servicio = 'recarga'    OR r.partes @> '[{"servicio": "recarga"}]'::jsonb)
                    AND (r.servicio = 'cuban_card' OR r.partes @> '[{"servicio": "cuban_card"}]'::jsonb)
                    AND (r.servicio = 'combo'      OR r.partes @> '[{"servicio": "combo"}]'::jsonb)) THEN
    RAISE EXCEPTION 'A2: servicio_resuelto.partes must carry the draft services, got %',
      (SELECT r.partes FROM cerebro_servicio_resuelto r WHERE r.conversation_id = v_conv);
  END IF;

  -- A3: the draft amount (newer provenance) wins over a stale quote
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904510003');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 15000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000113');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900113');
  INSERT INTO tool_execution_log (idempotency_key, tool_name, conversation_id, arguments, outcome, created_at)
  VALUES ('t445-a3-quote', 'calcular_envio', v_conv, '["8000"]'::jsonb, 'cuban_card', now());
  v_res := public._cerebro_escribir_envio(v_conv,
             public._cerebro_borrador_partes_materializables(v_conv), 'test', 'execA3');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A3: the single-card draft must materialize, got %', v_res;
  END IF;
  SELECT o.quoted_source_amount INTO v_amt
    FROM remittance_operations o
   WHERE o.conversation_id = v_conv
   ORDER BY o.created_at DESC, o.id DESC LIMIT 1;
  IF v_amt IS DISTINCT FROM 15000 THEN
    RAISE EXCEPTION 'A3: the draft amount (15000 GYD) must win over the stale quote (8000), got %', v_amt;
  END IF;

  -- A4: a draft part service is accepted even if the resolver points elsewhere
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904510004');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000114');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900114');
  INSERT INTO cerebro_servicio_resuelto (conversation_id, servicio, partes, intencion, version)
  VALUES (v_conv, 'zelle', '[]'::jsonb, 'cambiar', 1);
  v_res := public._cerebro_servicio_verificar(v_conv, 'cuban_card');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'A4: a draft part service must be accepted, got %', v_res;
  END IF;

  PERFORM pg_temp.t445_modo('off');
END $$;

-- ── §B 445b: part removal after materialization + edit propagation ───────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid; v_depop uuid;
  v_res jsonb; v_rej jsonb; v_status text; v_estado text; v_sum numeric;
  v_monto numeric; v_opmonto numeric; v_recip numeric; v_n int;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc
                  WHERE pronamespace = 'public'::regnamespace
                    AND proname = 'cerebro_borrador_editar'
                    AND prosrc LIKE '%(445b)%') THEN
    RAISE NOTICE 'SKIP B: 445b not applied'; RETURN;
  END IF;
  PERFORM pg_temp.t445_modo('off');
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- B1: a materialized part that does not hold the deposit is cancelled (F3)
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904520001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000201');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900201');
  v_op := pg_temp.t445_op(v_conv, 5000);
  UPDATE cerebro_borrador_parte SET operacion_id = v_op, materializada_at = now(), huella = 'h201'
   WHERE id = v_p;
  PERFORM pg_temp.t445_recip(v_op, 'multiple_distribution', '9200000000000201', '59900201', 5000);
  -- a separate, newer verified deposit holder so v_op is NOT the holder
  v_depop := pg_temp.t445_op(v_conv, 7000, 'saldo');
  PERFORM pg_temp.t445_dep(v_depop, 7000, 'B1');
  v_res := public.cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op', 'quitar_parte',
                                                  'ref', jsonb_build_object('ultimos4', '0201'))),
             'execB1');
  SELECT o.status INTO v_status FROM remittance_operations o WHERE o.id = v_op;
  SELECT p.estado INTO v_estado FROM cerebro_borrador_parte p WHERE p.id = v_p;
  v_rej := coalesce(v_res -> 'rechazados', '[]'::jsonb);
  IF v_status <> 'cancelled' OR v_estado <> 'removed' THEN
    RAISE EXCEPTION 'B1: quitar_parte must cancel the op and remove the part, got op=% estado=% res=%',
      v_status, v_estado, v_res;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_rej) e WHERE e ->> 'reason' = 'use_modificar_operacion') THEN
    RAISE EXCEPTION 'B1: F3 must not answer use_modificar_operacion, got %', v_rej;
  END IF;
  SELECT (public._cerebro_borrador_verificar_suma(v_d) ->> 'sobrante_gyd')::numeric INTO v_sum;
  IF coalesce(v_sum, 0) <= 0 THEN
    RAISE EXCEPTION 'B1: the removed amount must appear as surplus, got %', v_sum;
  END IF;

  -- B2: a part that holds the deposit is never cancelled by the draft
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904520002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000202');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900202');
  v_op := pg_temp.t445_op(v_conv, 5000);
  PERFORM pg_temp.t445_dep(v_op, 5000, 'B2');   -- v_op holds the deposit
  UPDATE cerebro_borrador_parte SET operacion_id = v_op, materializada_at = now(), huella = 'h202'
   WHERE id = v_p;
  v_res := public.cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op', 'quitar_parte',
                                                  'ref', jsonb_build_object('ultimos4', '0202'))),
             'execB2');
  SELECT o.status INTO v_status FROM remittance_operations o WHERE o.id = v_op;
  IF v_status = 'cancelled' THEN
    RAISE EXCEPTION 'B2: a deposit-holder part must not be cancelled';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) e
                  WHERE e ->> 'reason' = 'part_holds_deposit') THEN
    RAISE EXCEPTION 'B2: expected part_holds_deposit, got %', v_res;
  END IF;

  -- B3: a completed operation keeps operation_completed
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904520003');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000203');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900203');
  v_op := pg_temp.t445_op(v_conv, 5000, 'remesa', 'cuban_card', 'completed');
  UPDATE cerebro_borrador_parte SET operacion_id = v_op, materializada_at = now(), huella = 'h203'
   WHERE id = v_p;
  v_res := public.cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op', 'quitar_parte',
                                                  'ref', jsonb_build_object('ultimos4', '0203'))),
             'execB3');
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(v_res -> 'rechazados', '[]'::jsonb)) e
                  WHERE e ->> 'reason' = 'operation_completed') THEN
    RAISE EXCEPTION 'B3: a completed operation must stay operation_completed, got %', v_res;
  END IF;

  -- B4: an accepted amount edit propagates to the non-paid operation and recipient
  v_conv := pg_temp.t445_conv(v_user, v_acc, '59904520004');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t445_parte(v_d, 1, 'cuban_card', 5000);
  PERFORM pg_temp.t445_dato(v_d, v_p, 'tarjeta', '9200000000000204');
  PERFORM pg_temp.t445_dato(v_d, v_p, 'celular', '59900204');
  v_op := pg_temp.t445_op(v_conv, 5000);
  UPDATE cerebro_borrador_parte SET operacion_id = v_op, materializada_at = now(), huella = 'h204'
   WHERE id = v_p;
  PERFORM pg_temp.t445_recip(v_op, 'multiple_distribution', '9200000000000204', '59900204', 5000);
  PERFORM pg_temp.t445_event(v_conv, 'text', 'mando 8000', 'wamid.445.b4');
  v_res := public.cerebro_borrador_editar(v_conv,
             jsonb_build_array(jsonb_build_object('op', 'fijar_monto',
                                                  'ref', jsonb_build_object('ultimos4', '0204'),
                                                  'monto', '8000')),
             'execB4');
  SELECT p.monto_gyd INTO v_monto FROM cerebro_borrador_parte p WHERE p.id = v_p;
  SELECT o.quoted_source_amount INTO v_opmonto FROM remittance_operations o WHERE o.id = v_op;
  SELECT b.amount INTO v_recip FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.status = 'vigente' AND b.source = 'order_draft'
   ORDER BY b.block_index DESC LIMIT 1;
  IF v_monto IS DISTINCT FROM 8000 THEN
    RAISE EXCEPTION 'B4: the edit must land on the draft part, got % (% )', v_monto, v_res;
  END IF;
  IF v_opmonto IS DISTINCT FROM 8000 OR v_recip IS DISTINCT FROM 8000 THEN
    RAISE EXCEPTION 'B4: the edit must propagate to the op and recipient, op=%, recip=%',
      v_opmonto, v_recip;
  END IF;

  PERFORM pg_temp.t445_modo('off');
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
