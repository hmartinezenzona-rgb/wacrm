\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for the order-draft single writer (migrations 441a-441c).
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Sections are guarded on their slice: 441a (A, B), 441b (C, D), 441c (E, F, G).
-- F (ingest wiring, D-3) SKIPs until 439d is applied. Run with the staging
-- dry-run of the slice under test; the success line is
-- "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

-- ── shared fixtures ───────────────────────────────────────────────────────────
CREATE FUNCTION pg_temp.t441_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test441') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t441_event(p_conv uuid, p_tipo text, p_contenido text, p_wamid text,
                                    p_ts timestamptz DEFAULT now()) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test441', p_tipo, p_contenido, p_wamid, p_ts) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t441_op(p_conv uuid, p_amount numeric,
                                p_service text DEFAULT 'remesa',
                                p_delivery text DEFAULT 'cuban_card',
                                p_status text DEFAULT 'collecting_information') RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, p_status, p_service, p_delivery, 'GYD', p_amount)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t441_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T441-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

CREATE FUNCTION pg_temp.t441_parte(p_draft uuid, p_pos int, p_serv text, p_monto numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_id uuid;
BEGIN
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
  VALUES (p_draft, p_pos, p_serv, p_monto) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t441_dato(p_draft uuid, p_parte uuid, p_campo text, p_valor text,
                                  p_estado text DEFAULT 'given', p_candidatos jsonb DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, candidatos)
  VALUES (p_draft, p_parte, p_campo, p_valor, p_estado, 'text', p_candidatos);
END $f$;

CREATE FUNCTION pg_temp.t441_dato_suelto(p_draft uuid, p_campo text, p_valor text,
                                         p_estado text DEFAULT 'given', p_candidatos jsonb DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen, candidatos)
  VALUES (p_draft, NULL, p_campo, p_valor, p_estado, 'text', p_candidatos);
END $f$;

CREATE FUNCTION pg_temp.t441_modo(p_modo text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE cerebro_config SET valor = p_modo WHERE clave = 'pedido_borrador_modo';
END $f$;

-- The lock map is immutable for automation (096 trigger); a human write is asserted.
CREATE FUNCTION pg_temp.t441_lock(p_op uuid) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('wacrm.origin', 'admin', true);
  UPDATE remittance_operations SET admin_locked_fields = '{"beneficiaries": true}' WHERE id = p_op;
  PERFORM set_config('wacrm.origin', '', true);
END $f$;

CREATE FUNCTION pg_temp.t441_rows_cards(p_n int, p_monto numeric) RETURNS jsonb
LANGUAGE plpgsql AS $f$
DECLARE v_out jsonb := '[]'::jsonb; v_i int;
BEGIN
  FOR v_i IN 1 .. p_n LOOP
    v_out := v_out || jsonb_build_array(jsonb_build_object(
      'posicion', v_i, 'tipo', 'multiple_distribution', 'nombre', NULL,
      'tarjeta', '92000000000000' || lpad(v_i::text, 2, '0'),
      'celular', '59900' || lpad(v_i::text, 3, '0'),
      'zelle_cuenta', NULL, 'monto', p_monto, 'moneda', 'CUP'));
  END LOOP;
  RETURN v_out;
END $f$;

-- ── §A 441a: _cerebro_borrador_partes_materializables ─────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid;
  v_ok uuid; v_below uuid; v_combo uuid; v_locked uuid; v_zelle uuid;
  v_nocel uuid; v_dudo uuid; v_op uuid;
  v_min numeric := public._cerebro_minimo_servicio('cuban_card');
  v_res jsonb; v_n int; v_ids text[];
BEGIN
  IF to_regprocedure('public._cerebro_borrador_partes_materializables(uuid)') IS NULL THEN
    RAISE NOTICE 'SKIP A: 441a not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904410001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;

  -- complete card part, at the minimum
  v_ok := pg_temp.t441_parte(v_d, 1, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_ok, 'tarjeta', '9200000000000001');
  PERFORM pg_temp.t441_dato(v_d, v_ok, 'celular', '59900001');
  -- below the service minimum
  v_below := pg_temp.t441_parte(v_d, 2, 'cuban_card', greatest(1, v_min - 1000));
  PERFORM pg_temp.t441_dato(v_d, v_below, 'tarjeta', '9200000000000002');
  PERFORM pg_temp.t441_dato(v_d, v_below, 'celular', '59900002');
  -- combo is tracked, never materialized in F1
  v_combo := pg_temp.t441_parte(v_d, 3, 'combo', 25000);
  -- complete card part whose operation is admin locked
  v_locked := pg_temp.t441_parte(v_d, 4, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_locked, 'tarjeta', '9200000000000004');
  PERFORM pg_temp.t441_dato(v_d, v_locked, 'celular', '59900004');
  v_op := pg_temp.t441_op(v_conv, greatest(v_min, 1));
  PERFORM pg_temp.t441_lock(v_op);
  UPDATE cerebro_borrador_parte SET operacion_id = v_op WHERE id = v_locked;
  -- complete zelle part
  v_zelle := pg_temp.t441_parte(v_d, 5, 'zelle', 100000);
  PERFORM pg_temp.t441_dato(v_d, v_zelle, 'zelle_cuenta', 'cliente@example.com');
  -- card part missing its phone
  v_nocel := pg_temp.t441_parte(v_d, 6, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_nocel, 'tarjeta', '9200000000000006');
  -- card part with a doubtful phone naming it
  v_dudo := pg_temp.t441_parte(v_d, 7, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_dudo, 'tarjeta', '9200000000000007');
  PERFORM pg_temp.t441_dato_suelto(v_d, 'celular', '59900007', 'doubtful',
                                   jsonb_build_array(jsonb_build_object('parte_id', v_dudo)));
  -- a loose number is never a part
  PERFORM pg_temp.t441_dato_suelto(v_d, 'celular', '59900008');

  v_res := public._cerebro_borrador_partes_materializables(v_conv);
  v_n := jsonb_array_length(v_res);
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'A1: expected 2 materializable parts (card + zelle), got %: %', v_n, v_res;
  END IF;
  SELECT array_agg(e ->> 'parte_id') INTO v_ids FROM jsonb_array_elements(v_res) e;
  IF NOT (v_ok::text = ANY (v_ids)) OR NOT (v_zelle::text = ANY (v_ids)) THEN
    RAISE EXCEPTION 'A2: the materializable set must be the complete card and the zelle part, got %', v_ids;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res) e
              WHERE e ->> 'servicio' IN ('combo') OR e ->> 'parte_id' = v_locked::text
                 OR e ->> 'parte_id' = v_below::text OR e ->> 'parte_id' = v_nocel::text
                 OR e ->> 'parte_id' = v_dudo::text) THEN
    RAISE EXCEPTION 'A3: an excluded part leaked into the materializable set: %', v_res;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res) e
              WHERE nullif(e ->> 'huella', '') IS NULL) THEN
    RAISE EXCEPTION 'A4: every materializable part must carry its huella: %', v_res;
  END IF;
  IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_res) e WHERE e -> 'parte_id' IS NULL) THEN
    RAISE EXCEPTION 'A5: a loose number must never yield a part: %', v_res;
  END IF;
END $$;

-- ── §B 441a: _cerebro_escribir_destinatarios (N-ary, idempotent, generations) ─
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_op uuid;
  v_rows jsonb; v_rows2 jsonb; v_rows6 jsonb; v_res jsonb;
  v_count int; v_block int; v_block2 int;
BEGIN
  IF to_regprocedure('public._cerebro_escribir_destinatarios(uuid,uuid,jsonb,text)') IS NULL THEN
    RAISE NOTICE 'SKIP B: 441a not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904411001');
  v_op := pg_temp.t441_op(v_conv, 25000);

  v_rows := pg_temp.t441_rows_cards(5, 5000);
  v_res := public._cerebro_escribir_destinatarios(v_conv, v_op, v_rows, 'test');
  IF (v_res ->> 'resultado') <> 'written' OR (v_res ->> 'filas')::int <> 5 THEN
    RAISE EXCEPTION 'B1: five cards must write five rows in one generation, got %', v_res;
  END IF;
  SELECT count(*), max(block_index) INTO v_count, v_block
    FROM remittance_beneficiaries
   WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft';
  IF v_count <> 5 THEN RAISE EXCEPTION 'B1: expected 5 vigente order_draft rows, got %', v_count; END IF;
  IF (SELECT array_agg(position ORDER BY position) FROM remittance_beneficiaries
       WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft') <> ARRAY[1,2,3,4,5] THEN
    RAISE EXCEPTION 'B1: positions must be 1..5'; END IF;
  IF (SELECT count(DISTINCT block_index) FROM remittance_beneficiaries
       WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft') <> 1 THEN
    RAISE EXCEPTION 'B1: the five cards must share ONE generation'; END IF;

  -- unchanged second call writes nothing
  v_res := public._cerebro_escribir_destinatarios(v_conv, v_op, v_rows, 'test');
  IF (v_res ->> 'resultado') <> 'unchanged' THEN
    RAISE EXCEPTION 'B2: an unchanged call must report unchanged, got %', v_res; END IF;
  SELECT count(*) INTO v_count FROM remittance_beneficiaries
   WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft';
  IF v_count <> 5 THEN RAISE EXCEPTION 'B2: an unchanged call must not write, got %', v_count; END IF;

  -- a changed set starts a new generation and replaces the older one
  v_rows2 := pg_temp.t441_rows_cards(5, 5000);
  v_rows2 := jsonb_set(v_rows2, '{4,monto}', '6000'::jsonb);
  v_res := public._cerebro_escribir_destinatarios(v_conv, v_op, v_rows2, 'test');
  IF (v_res ->> 'resultado') <> 'written' OR (v_res ->> 'append')::boolean THEN
    RAISE EXCEPTION 'B3: a changed set must start a new generation, got %', v_res; END IF;
  v_block2 := (v_res ->> 'block_index')::int;
  IF v_block2 <= v_block THEN RAISE EXCEPTION 'B3: the new generation must advance the block index'; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries
              WHERE operation_id = v_op AND block_index = v_block AND status <> 'reemplazado') THEN
    RAISE EXCEPTION 'B3: the older generation must be reemplazado'; END IF;
  SELECT count(*) INTO v_count FROM remittance_beneficiaries
   WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft';
  IF v_count <> 5 THEN RAISE EXCEPTION 'B3: expected 5 vigente rows after the change, got %', v_count; END IF;

  -- appending after the current max joins the same generation
  v_rows6 := pg_temp.t441_rows_cards(6, 5000);
  v_rows6 := jsonb_set(v_rows6, '{4,monto}', '6000'::jsonb);   -- keep position 4's current amount
  v_res := public._cerebro_escribir_destinatarios(v_conv, v_op, v_rows6, 'test');
  IF (v_res ->> 'resultado') <> 'written' OR NOT (v_res ->> 'append')::boolean OR (v_res ->> 'filas')::int <> 1 THEN
    RAISE EXCEPTION 'B4: a sixth recipient must append one row to the current generation, got %', v_res; END IF;
  SELECT count(*) INTO v_count FROM remittance_beneficiaries
   WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft';
  IF v_count <> 6 THEN RAISE EXCEPTION 'B4: expected 6 vigente rows, got %', v_count; END IF;

  -- admin lock: protected_recipient, no write
  PERFORM pg_temp.t441_lock(v_op);
  v_res := public._cerebro_escribir_destinatarios(v_conv, v_op, pg_temp.t441_rows_cards(2, 7000), 'test');
  IF (v_res ->> 'resultado') <> 'protected_recipient' THEN
    RAISE EXCEPTION 'B5: an admin-locked op must report protected_recipient, got %', v_res; END IF;
  SELECT count(*) INTO v_count FROM remittance_beneficiaries
   WHERE operation_id = v_op AND status = 'vigente' AND source = 'order_draft';
  IF v_count <> 6 THEN RAISE EXCEPTION 'B5: an admin lock must not write, got %', v_count; END IF;
END $$;

-- ── §C 441b: extraction is the 436 body (off parity) ──────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_plan jsonb; v_res jsonb;
  v_op uuid; v_card text; v_phone text; v_n int;
BEGIN
  IF to_regprocedure('public._cerebro_escribir_envio(uuid,jsonb,text,text)') IS NULL THEN
    RAISE NOTICE 'SKIP C: 441b not applied'; RETURN;
  END IF;
  PERFORM pg_temp.t441_modo('off');
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904412001');
  v_plan := jsonb_build_object('partes', jsonb_build_array(jsonb_build_object(
    'servicio', 'cuban_card', 'tarjeta', '9200000000000001',
    'celular', '59900001', 'monto_gyd', 5000)));

  v_res := public.cerebro_registrar_envio(v_conv, v_plan, 'test', 'execC');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'C1: the 436 writer must accept a valid single-card plan, got %', v_res; END IF;
  -- off mode must return the 436 shape, not the draft result envelope
  IF v_res ? 'resultado' OR NOT (v_res ? 'escrito') OR NOT (v_res ? 'plan_aplicado') THEN
    RAISE EXCEPTION 'C1: off mode must return the 436 shape, got %', v_res; END IF;

  SELECT o.id INTO v_op FROM remittance_operations o
   WHERE o.conversation_id = v_conv ORDER BY o.created_at DESC LIMIT 1;
  IF v_op IS NULL THEN RAISE EXCEPTION 'C2: the writer must create an operation'; END IF;
  SELECT b.card_number, b.phone INTO v_card, v_phone
    FROM remittance_beneficiaries b
   WHERE b.operation_id = v_op AND b.status = 'vigente' LIMIT 1;
  IF v_card IS DISTINCT FROM '9200000000000001' OR v_phone IS DISTINCT FROM '59900001' THEN
    RAISE EXCEPTION 'C2: the plan card/phone must be written, got % / %', v_card, v_phone; END IF;

  -- the extracted body and the public function agree: a direct call gives the
  -- same written shape as the public off-mode call
  DECLARE
    v_conv2 uuid := pg_temp.t441_conv(v_user, v_acc, '59904412002');
    v_res2 jsonb;
  BEGIN
    v_res2 := public._cerebro_escribir_envio(v_conv2, v_plan -> 'partes', 'test', 'execC2');
    IF NOT coalesce((v_res2 ->> 'ok')::boolean, false) THEN
      RAISE EXCEPTION 'C3: the extracted body must accept the same parts, got %', v_res2; END IF;
    SELECT count(*) INTO v_n FROM remittance_beneficiaries b
      JOIN remittance_operations o ON o.id = b.operation_id
     WHERE o.conversation_id = v_conv2 AND b.status = 'vigente' AND b.card_number = '9200000000000001';
    IF v_n <> 1 THEN RAISE EXCEPTION 'C3: the extracted body must write one recipient, got %', v_n; END IF;
  END;
END $$;

-- ── §D 441b: N-ary card path, recarga/saldo hooks, 413 guard ─────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_op uuid;
  v_partes jsonb; v_res jsonb; v_n int; v_block int;
  v_saldo numeric := coalesce(public.cerebro_saldo_precio(), 1000);
BEGIN
  IF to_regprocedure('public._cerebro_escribir_envio(uuid,jsonb,text,text)') IS NULL THEN
    RAISE NOTICE 'SKIP D: 441b not applied'; RETURN;
  END IF;
  PERFORM pg_temp.t441_modo('off');
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;

  -- D1: five card parts carrying parte_id go through the N-ary writer
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904413001');
  SELECT jsonb_agg(jsonb_build_object(
           'parte_id', gen_random_uuid(), 'servicio', 'cuban_card',
           'tarjeta', '92000000000000' || lpad(i::text, 2, '0'),
           'celular', '59900' || lpad(i::text, 3, '0'),
           'monto_gyd', 5000) ORDER BY i)
    INTO v_partes
    FROM generate_series(1, 5) i;
  v_res := public._cerebro_escribir_envio(v_conv, v_partes, 'test', 'execD1');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'D1: five draft card parts must be accepted, got %', v_res; END IF;
  SELECT count(DISTINCT block_index), count(*) INTO v_block, v_n
    FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente' AND b.source = 'order_draft';
  IF v_n <> 5 OR v_block <> 1 THEN
    RAISE EXCEPTION 'D1: expected 5 order_draft rows in one generation, got % / %', v_n, v_block; END IF;

  -- D2: a recarga number goes through crm_registrar_numeros_recarga
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904413002');
  v_res := public._cerebro_escribir_envio(v_conv,
    jsonb_build_array(jsonb_build_object('servicio', 'recarga', 'monto_gyd', 5200,
                                         'numeros_recarga', jsonb_build_array('59900004'))),
    'test', 'execD2');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'D2: a recarga part must be written, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.beneficiary_type = 'recarga' AND b.phone = '59900004') THEN
    RAISE EXCEPTION 'D2: the recarga number must be registered'; END IF;

  -- D3: a saldo number goes through cerebro_registrar_numero_saldo
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904413003');
  v_res := public._cerebro_escribir_envio(v_conv,
    jsonb_build_array(jsonb_build_object('servicio', 'saldo', 'monto_gyd', v_saldo,
                                         'numeros_recarga', jsonb_build_array('59900005'))),
    'test', 'execD3');
  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RAISE EXCEPTION 'D3: a saldo part must be written, got %', v_res; END IF;
  IF NOT EXISTS (SELECT 1 FROM remittance_beneficiaries b
                   JOIN remittance_operations o ON o.id = b.operation_id
                  WHERE o.conversation_id = v_conv AND b.status = 'vigente'
                    AND b.beneficiary_type = 'recarga'
                    AND right(regexp_replace(b.phone, '\D', '', 'g'), 8) = '59900005') THEN
    RAISE EXCEPTION 'D3: the saldo number must be registered'; END IF;

  -- D4: a phone of a card recipient is never a recarga number (436 check 2)
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904413004');
  v_res := public._cerebro_escribir_envio(v_conv,
    jsonb_build_array(
      jsonb_build_object('servicio', 'cuban_card', 'tarjeta', '9200000000000009',
                         'celular', '59900009', 'monto_gyd', 5000),
      jsonb_build_object('servicio', 'recarga', 'monto_gyd', 5200,
                         'numeros_recarga', jsonb_build_array('59900009'))),
    'test', 'execD4');
  IF coalesce((v_res ->> 'ok')::boolean, true) THEN
    RAISE EXCEPTION 'D4: a card phone reused as a recarga number must be refused, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'D4: a refused plan must not write anything'; END IF;

  -- D5: an invalid part is refused before any write (atomic validation)
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904413005');
  v_res := public._cerebro_escribir_envio(v_conv,
    jsonb_build_array(jsonb_build_object('servicio', 'cuban_card',
                                         'tarjeta', '920000000000001',   -- 15 digits
                                         'celular', '59900010', 'monto_gyd', 5000)),
    'test', 'execD5');
  IF coalesce((v_res ->> 'ok')::boolean, true) THEN
    RAISE EXCEPTION 'D5: a 15-digit card must be refused, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'D5: a refused plan must not write anything'; END IF;
END $$;

-- ── §E 441c: public writer in `activo` ───────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_p uuid; v_op uuid; v_res jsonb;
  v_min numeric := public._cerebro_minimo_servicio('cuban_card');
  v_plan jsonb; v_n int; v_stamp record; v_marker text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc p
                  WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'cerebro_registrar_envio'
                    AND p.prosrc LIKE '%plan_ignorado%') THEN
    RAISE NOTICE 'SKIP E: 441c not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  PERFORM pg_temp.t441_modo('activo');

  -- E1: receipt-only deposit -> waiting_deposit, nothing written
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904414001');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t441_parte(v_d, 1, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_p, 'tarjeta', '9200000000000011');
  PERFORM pg_temp.t441_dato(v_d, v_p, 'celular', '59900011');
  v_op := pg_temp.t441_op(v_conv, greatest(v_min, 1));
  INSERT INTO remittance_operation_receipts (id, operation_id, conversation_id, source, created_at)
  VALUES (gen_random_uuid(), v_op, v_conv, 'admin', now());
  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test', 'execE1');
  IF (v_res ->> 'resultado') <> 'waiting_deposit' THEN
    RAISE EXCEPTION 'E1: a receipt-only deposit must wait, got %', v_res; END IF;

  -- E2: verified deposit -> written from the draft, plan ignored, part stamped
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904414002');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t441_parte(v_d, 1, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_p, 'tarjeta', '9200000000000012');
  PERFORM pg_temp.t441_dato(v_d, v_p, 'celular', '59900012');
  v_op := pg_temp.t441_op(v_conv, greatest(v_min, 1));
  PERFORM pg_temp.t441_dep(v_op, greatest(v_min, 1), 'E2');
  v_plan := jsonb_build_object('partes', jsonb_build_array(jsonb_build_object(
    'servicio', 'cuban_card', 'tarjeta', '9200000000000099',
    'celular', '59900099', 'monto_gyd', 999999)));
  v_res := public.cerebro_registrar_envio(v_conv, v_plan, 'test', 'execE2');
  IF (v_res ->> 'resultado') <> 'written' OR NOT (v_res ->> 'plan_ignorado')::boolean THEN
    RAISE EXCEPTION 'E2: activo must write from the draft and ignore the plan, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv AND b.card_number = '9200000000000099') THEN
    RAISE EXCEPTION 'E2: the plan card must never be written in activo'; END IF;
  SELECT operacion_id, beneficiario_block, huella, materializada_at INTO v_stamp
    FROM cerebro_borrador_parte WHERE id = v_p;
  IF v_stamp.operacion_id IS NULL OR v_stamp.beneficiario_block IS NULL
     OR nullif(v_stamp.huella, '') IS NULL OR v_stamp.materializada_at IS NULL THEN
    RAISE EXCEPTION 'E2: the part must be stamped, got %', v_stamp; END IF;
  v_marker := coalesce(current_setting('cerebro.escritor_borrador', true), '');
  IF v_marker <> '' THEN
    RAISE EXCEPTION 'E2: the writer marker must be cleared on exit, got "%"', v_marker; END IF;

  -- E3: second call is a no-op
  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test', 'execE3');
  IF (v_res ->> 'resultado') <> 'unchanged' THEN
    RAISE EXCEPTION 'E3: a second call must be unchanged, got %', v_res; END IF;
  SELECT count(*) INTO v_n FROM remittance_beneficiaries b
    JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente';
  IF v_n <> 1 THEN RAISE EXCEPTION 'E3: a second call must not duplicate the recipient, got %', v_n; END IF;

  -- E4: a loose number with a deposit writes nothing
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904414004');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  PERFORM pg_temp.t441_dato_suelto(v_d, 'celular', '59900014');
  v_op := pg_temp.t441_op(v_conv, 5000);
  PERFORM pg_temp.t441_dep(v_op, 5000, 'E4');
  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test', 'execE4');
  IF (v_res ->> 'resultado') = 'written' THEN
    RAISE EXCEPTION 'E4: a loose number must never be materialized, got %', v_res; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv) THEN
    RAISE EXCEPTION 'E4: a loose number must not write a recipient'; END IF;

  -- E5: a combo part is tracked, never materialized
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904414005');
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t441_parte(v_d, 1, 'combo', 25000);
  v_op := pg_temp.t441_op(v_conv, 25000);
  PERFORM pg_temp.t441_dep(v_op, 25000, 'E5');
  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test', 'execE5');
  IF (v_res ->> 'resultado') = 'written' THEN
    RAISE EXCEPTION 'E5: a combo part must not be materialized, got %', v_res; END IF;

  PERFORM pg_temp.t441_modo('off');
END $$;

-- ── §F 441c: ingest wiring (D-3) ─────────────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid;
  v_conv uuid; v_ev bigint; v_dep uuid; v_amt numeric;
  v_items jsonb; v_res jsonb; v_res2 jsonb;
  v_ben1 int; v_ops1 int; v_ben2 int; v_ops2 int;
  v_conv2 uuid; v_ev2 bigint; v_dep2 uuid; v_items2 jsonb; v_res_s jsonb;
BEGIN
  IF to_regprocedure('public.cerebro_borrador_ingerir(uuid,jsonb,text)') IS NULL THEN
    RAISE NOTICE 'SKIP F: 439d not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_amt := public._cerebro_minimo_servicio('cuban_card') + 1;

  -- (a) activo + verified deposit + complete part -> materialized in the SAME call
  PERFORM pg_temp.t441_modo('activo');
  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904416001');
  v_ev := pg_temp.t441_event(v_conv, 'text',
            'mi tarjeta 9200 0000 0000 0021 y el telefono 59900021, mando ' || v_amt::text,
            'wamid.441f.1');
  v_dep := pg_temp.t441_op(v_conv, v_amt);
  PERFORM pg_temp.t441_dep(v_dep, v_amt, 'F1');
  v_items := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.441f.1', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000021'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.441f.1', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59900021'),
    jsonb_build_object('evento_id', v_ev, 'wamid', 'wamid.441f.1', 'ts', now(), 'orden', 2,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_amt::text, 'moneda', 'GYD'));
  v_res := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF1');
  IF v_res -> 'materializacion' IS NULL
     OR (v_res -> 'materializacion' ->> 'resultado') <> 'written' THEN
    RAISE EXCEPTION 'F1: activo + verified deposit + complete part must materialize in the same call, got %', v_res -> 'materializacion';
  END IF;
  SELECT count(*) INTO v_ben1
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente'
     AND b.card_number = '9200000000000021' AND b.phone = '59900021';
  IF v_ben1 <> 1 THEN RAISE EXCEPTION 'F1: the writer must write one card recipient, got %', v_ben1; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                   JOIN cerebro_borrador b ON b.id = p.borrador_id
                  WHERE b.conversation_id = v_conv AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'F1: the part must be stamped materialized'; END IF;
  SELECT count(*) INTO v_ops1 FROM remittance_operations WHERE conversation_id = v_conv;

  -- (c) a replayed ingest is idempotent: unchanged and no new rows
  v_res2 := public.cerebro_borrador_ingerir(v_conv, v_items, 'execF1b');
  IF v_res2 -> 'materializacion' IS NULL
     OR (v_res2 -> 'materializacion' ->> 'resultado') <> 'unchanged' THEN
    RAISE EXCEPTION 'F2: a replayed ingest must report unchanged, got %', v_res2 -> 'materializacion'; END IF;
  IF coalesce((v_res2 ->> 'duplicados')::int, 0) < 1 THEN
    RAISE EXCEPTION 'F2: a replayed ingest must report duplicate items, got %', v_res2 ->> 'duplicados'; END IF;
  SELECT count(*) INTO v_ben2
    FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.status = 'vigente'
     AND b.card_number = '9200000000000021';
  SELECT count(*) INTO v_ops2 FROM remittance_operations WHERE conversation_id = v_conv;
  IF v_ben2 <> 1 OR v_ops2 <> v_ops1 THEN
    RAISE EXCEPTION 'F2: a replay must not duplicate rows (ben %/%, ops %/%)', v_ben2, v_ben1, v_ops2, v_ops1; END IF;

  -- (b) sombra: ingestion writes draft rows only; the writer is never called
  PERFORM pg_temp.t441_modo('sombra');
  v_conv2 := pg_temp.t441_conv(v_user, v_acc, '59904416002');
  v_ev2 := pg_temp.t441_event(v_conv2, 'text',
             'tarjeta 9200 0000 0000 0022 telefono 59900022, ' || v_amt::text,
             'wamid.441f.2');
  v_dep2 := pg_temp.t441_op(v_conv2, v_amt);
  PERFORM pg_temp.t441_dep(v_dep2, v_amt, 'F3');
  v_items2 := jsonb_build_array(
    jsonb_build_object('evento_id', v_ev2, 'wamid', 'wamid.441f.2', 'ts', now(), 'orden', 0,
                       'origen', 'text', 'tipo', 'tarjeta', 'valor', '9200000000000022'),
    jsonb_build_object('evento_id', v_ev2, 'wamid', 'wamid.441f.2', 'ts', now(), 'orden', 1,
                       'origen', 'text', 'tipo', 'celular', 'valor', '59900022'),
    jsonb_build_object('evento_id', v_ev2, 'wamid', 'wamid.441f.2', 'ts', now(), 'orden', 2,
                       'origen', 'text', 'tipo', 'monto', 'valor', v_amt::text, 'moneda', 'GYD'));
  v_res_s := public.cerebro_borrador_ingerir(v_conv2, v_items2, 'execF3');
  -- The render always carries a default `materializacion`; the proof the writer was
  -- not called is that a complete part over a verified deposit stayed unwritten.
  IF (v_res_s ->> 'modo') <> 'sombra' THEN
    RAISE EXCEPTION 'F3: expected modo sombra, got %', v_res_s ->> 'modo'; END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = v_conv2) THEN
    RAISE EXCEPTION 'F3: sombra must not write a recipient'; END IF;
  IF (SELECT count(*) FROM remittance_operations WHERE conversation_id = v_conv2) <> 1 THEN
    RAISE EXCEPTION 'F3: sombra must not open an operation beyond the deposit one'; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_parte p
                   JOIN cerebro_borrador b ON b.id = p.borrador_id
                  WHERE b.conversation_id = v_conv2 AND p.servicio = 'cuban_card') THEN
    RAISE EXCEPTION 'F3: sombra must still write the draft part'; END IF;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_parte p
               JOIN cerebro_borrador b ON b.id = p.borrador_id
              WHERE b.conversation_id = v_conv2 AND p.materializada_at IS NOT NULL) THEN
    RAISE EXCEPTION 'F3: sombra must not materialize the part'; END IF;

  PERFORM pg_temp.t441_modo('off');
END $$;

-- ── §G 441c: old operations are not touched implicitly ───────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_old_op uuid; v_new_op uuid;
  v_h_op text; v_h_ben text; v_n_audit int;
  v_d uuid; v_p uuid; v_res jsonb;
  v_min numeric := public._cerebro_minimo_servicio('cuban_card');
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc p
                  WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'cerebro_registrar_envio'
                    AND p.prosrc LIKE '%plan_ignorado%') THEN
    RAISE NOTICE 'SKIP G: 441c not applied'; RETURN;
  END IF;
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  PERFORM pg_temp.t441_modo('activo');

  v_conv := pg_temp.t441_conv(v_user, v_acc, '59904415001');
  -- yesterday's completed operation, its recipient and audit
  v_old_op := pg_temp.t441_op(v_conv, 8000, 'remesa', 'cuban_card', 'completed');
  UPDATE remittance_operations SET created_at = now() - interval '1 day',
                                   completed_at = now() - interval '1 day'
   WHERE id = v_old_op;
  INSERT INTO remittance_beneficiaries
    (operation_id, beneficiary_type, name, card_number, phone, amount, currency,
     position, block_index, source, status)
  VALUES (v_old_op, 'multiple_distribution', NULL, '9200000000000088', '59900088',
          8000, 'CUP', 1, 1, 'notes_parse', 'vigente');
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, after)
  VALUES (v_acc, 'remittance_operations', v_old_op, 'status', 'human_correction', 'test',
          '{"status":"completed"}'::jsonb);
  SELECT md5(row_to_json(o)::text) INTO v_h_op FROM remittance_operations o WHERE o.id = v_old_op;
  SELECT md5(row_to_json(b)::text) INTO v_h_ben FROM remittance_beneficiaries b WHERE b.operation_id = v_old_op;
  SELECT count(*) INTO v_n_audit FROM remittance_admin_audit WHERE row_id = v_old_op;

  -- today's draft materializes
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_p := pg_temp.t441_parte(v_d, 1, 'cuban_card', greatest(v_min, 1));
  PERFORM pg_temp.t441_dato(v_d, v_p, 'tarjeta', '9200000000000015');
  PERFORM pg_temp.t441_dato(v_d, v_p, 'celular', '59900015');
  v_new_op := pg_temp.t441_op(v_conv, greatest(v_min, 1));
  PERFORM pg_temp.t441_dep(v_new_op, greatest(v_min, 1), 'G1');
  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test', 'execG1');
  IF (v_res ->> 'resultado') <> 'written' THEN
    RAISE EXCEPTION 'G1: today''s draft must materialize, got %', v_res; END IF;

  IF (SELECT md5(row_to_json(o)::text) FROM remittance_operations o WHERE o.id = v_old_op) <> v_h_op THEN
    RAISE EXCEPTION 'G1: yesterday''s operation must be untouched'; END IF;
  IF (SELECT md5(row_to_json(b)::text) FROM remittance_beneficiaries b WHERE b.operation_id = v_old_op) <> v_h_ben THEN
    RAISE EXCEPTION 'G1: yesterday''s recipient must be untouched'; END IF;
  IF (SELECT count(*) FROM remittance_admin_audit WHERE row_id = v_old_op) <> v_n_audit THEN
    RAISE EXCEPTION 'G1: yesterday''s audit must be untouched'; END IF;

  PERFORM pg_temp.t441_modo('off');
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
