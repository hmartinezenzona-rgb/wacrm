\set ON_ERROR_STOP on
-- pago-por-tercero.sql -- self-reverting assertion for 428_pago_por_tercero.sql
--
-- odd/tasks/pago-por-tercero.md (T1). "Paid through a third party" is ONLY a mark on a CUP / Clasica / Tropical delivery: no balance
-- block, no CUP / USD inventory consumption, and NO invented cost: the calculator line waits as a pending line (status verified_pending,
-- missing_inputs = {tasaTercero}, facturado / invertido / retorno NULL) until the admin completes it with the existing rate edit
-- (crm_corregir_tasas_entrada_calculadora), which takes nothing from the inventory either.
-- Fixture account: rates cup_global_rate 2, usdt_buy_gyd 238, usdt_sell_gyd 260 (26,000 GYD = 100 USD), one Clasica card with NO balance,
-- one CUP card with a 500,000 CUP lot.
--   case a   CLASICA, active zero-balance card + mark via crm_entregar_operacion completes: no usd consumption, the line is pending
--            without an invented invertido, the column and the audit row carry the mark
--   case b   the same through crm_cerrar_operacion_manual (service chosen in the panel)
--   case c   CUP with the mark takes nothing from the CUP lots, raises no 'inventario_cup' alert, pending line; without it the same CUP op consumes
--   case d   without the mark the USD block still raises usd_inventory_insufficient (also with an explicit false)
--   case e   refusals (22023): por_tercero_con_tarjeta_origen, por_tercero_servicio_invalido (ZELLE, COMBO, mixed parts)
--   case f   false clears a stored mark and the block applies again (with balance it completes, consumes and books the lot cost);
--            NULL keeps the stored mark on a re-complete
--   case g   revert + re-complete keeps the mark and consumes nothing (plain status update and RPC): the same line is revived pending
--   case h   a rates re-cost completes the pending third-party line: CUP with cup_rate 1200 gives invertido = (amount / 1200) * usdt_buy_gyd,
--            Clasica with a buy rate gives amount * buy; nothing is consumed; a CUP re-cost without cup_rate is refused; an unmarked
--            entry is still re-costed; a completed third-party line stays editable
--   case s   old overloads are gone, new ones are executable by authenticated and not by anon
--
-- Run it as: BEGIN; \i 428_pago_por_tercero.sql; \i this file; ROLLBACK;  (STAGING only). Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

CREATE FUNCTION pg_temp.pt_claims(p_uid uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN p_uid IS NULL THEN '' ELSE json_build_object('sub', p_uid, 'role', 'authenticated')::text END, true);
END $f$;

CREATE FUNCTION pg_temp.pt_chk(p_label text, p_ok boolean, p_detail text DEFAULT '') RETURNS integer LANGUAGE plpgsql AS $f$
BEGIN
  IF p_ok IS TRUE THEN RAISE NOTICE 'PASS [%]', p_label; RETURN 0; END IF;
  RAISE WARNING 'FAIL [%] %', p_label, p_detail; RETURN 1;
END $f$;

CREATE FUNCTION pg_temp.pt_near(a numeric, b numeric) RETURNS boolean LANGUAGE sql IMMUTABLE AS $f$
  SELECT a IS NOT NULL AND b IS NOT NULL AND abs(a - b) < 0.000000001;
$f$;

-- Runs a statement as p_uid; returns 'OK' or '<sqlstate>|<message>'.
CREATE FUNCTION pg_temp.pt_try(p_sql text, p_uid uuid) RETURNS text LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.pt_claims(p_uid);
  BEGIN
    EXECUTE p_sql;
    PERFORM pg_temp.pt_claims(NULL);
    RETURN 'OK';
  EXCEPTION WHEN OTHERS THEN
    PERFORM pg_temp.pt_claims(NULL);
    RETURN SQLSTATE || '|' || SQLERRM;
  END;
END $f$;

-- A ready_to_transfer remesa (no beneficiary yet).
CREATE FUNCTION pg_temp.pt_op(p_acct uuid, p_conv uuid, p_gyd numeric, p_method text DEFAULT NULL) RETURNS uuid LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO remittance_operations (id, account_id, conversation_id, status, service_type, source_currency, quoted_source_amount, delivery_method)
  VALUES (gen_random_uuid(), p_acct, p_conv, 'ready_to_transfer', 'remesa', 'GYD', p_gyd, p_method) RETURNING id INTO v;
  RETURN v;
END $f$;

-- One complete beneficiary of a rail (amount in the rail's currency) so the delivery readiness gate passes.
CREATE FUNCTION pg_temp.pt_ben(p_op uuid, p_type text, p_amount numeric, p_cur text, p_pos integer DEFAULT 1) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, card_number, phone, amount, currency, position, block_index, status, source)
  VALUES (p_op, p_type, 'PRUEBA PT ' || p_pos, '9225000000000001', '53000000', p_amount, p_cur, p_pos, p_pos, 'vigente', 'manual');
END $f$;

CREATE FUNCTION pg_temp.pt_fund(p_op uuid, p_gyd numeric) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, consumido_en, operation_id)
  VALUES ('428' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 12), p_gyd, 'GYD', 'PRUEBA 428', now(), now(), p_op);
END $f$;

CREATE FUNCTION pg_temp.pt_revert(p_op uuid, p_actor uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.pt_claims(p_actor);
  UPDATE remittance_operations SET status = 'ready_to_transfer' WHERE id = p_op;
  PERFORM pg_temp.pt_claims(NULL);
END $f$;

CREATE FUNCTION pg_temp.pt_done(p_op uuid, p_actor uuid) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN
  PERFORM pg_temp.pt_claims(p_actor);
  UPDATE remittance_operations SET status = 'completed', completed_at = now(), delivery_mode = 'proof_sent', delivered_by = p_actor WHERE id = p_op;
  PERFORM pg_temp.pt_claims(NULL);
END $f$;

-- The new column is read through jsonb so this file still compiles (and fails cleanly) before the migration exists.
CREATE FUNCTION pg_temp.pt_flag(p_op uuid) RETURNS text LANGUAGE sql AS $f$
  SELECT coalesce(to_jsonb(o) ->> 'pagado_por_tercero', 'absent') FROM remittance_operations o WHERE o.id = p_op;
$f$;

CREATE FUNCTION pg_temp.pt_entry(p_op uuid, p_service text) RETURNS remittance_calculator_entries LANGUAGE sql AS $f$
  SELECT e FROM remittance_calculator_entries e WHERE e.operation_id = p_op AND e.service = p_service AND e.status <> 'void' LIMIT 1;
$f$;

CREATE FUNCTION pg_temp.pt_usd_rows(p_op uuid) RETURNS bigint LANGUAGE sql AS $f$
  SELECT count(*) FROM usd_lot_consumptions WHERE operation_id = p_op;
$f$;

CREATE FUNCTION pg_temp.pt_cup_rows(p_op uuid) RETURNS bigint LANGUAGE sql AS $f$
  SELECT count(*) FROM cup_lot_consumptions WHERE operation_id = p_op
     OR calculator_entry_id IN (SELECT e.id FROM remittance_calculator_entries e WHERE e.operation_id = p_op);
$f$;

DO $$
DECLARE
  v_owner uuid := gen_random_uuid(); v_admin uuid := gen_random_uuid(); v_agent uuid := gen_random_uuid();
  v_hash  CONSTANT text := '$2a$10$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK';
  v_acc uuid; v_contact uuid; v_conv uuid;
  v_ca usd_cards; v_cup cup_cards; v_lot cup_lots;
  v_op1 uuid; v_op2 uuid; v_op3 uuid; v_op4 uuid; v_op5 uuid; v_opc uuid; v_opm uuid; v_opx uuid;
  v_e remittance_calculator_entries; v_e1 remittance_calculator_entries; v_ec remittance_calculator_entries;
  v_res text; v_notif bigint; v_aud jsonb; v_lot_before numeric; v_lot_mid numeric;
  v_fail integer := 0;
BEGIN
  -- ---- fixtures ---------------------------------------------------------------------------------------------------------------
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  SELECT u, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', 'pt-' || u || '@test.invalid', v_hash, now(), now(), now(), '{}'::jsonb, '{}'::jsonb, false, false
    FROM unnest(ARRAY[v_owner, v_admin, v_agent]) AS u;
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'third party test account', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'pt owner', 'pt-' || v_owner || '@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_admin, 'pt admin', 'pt-' || v_admin || '@test.invalid', v_acc, 'admin'),
    (gen_random_uuid(), v_agent, 'pt agent', 'pt-' || v_agent || '@test.invalid', v_acc, 'agent');
  INSERT INTO contacts (id, user_id, phone, account_id, name) VALUES (gen_random_uuid(), v_owner, '15550004280', v_acc, 'Cliente PT') RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id) VALUES (gen_random_uuid(), v_owner, v_contact, v_acc) RETURNING id INTO v_conv;

  PERFORM pg_temp.pt_claims(v_admin);
  PERFORM crm_set_calculator_rates(v_acc, jsonb_build_object('cup_global_rate', 2, 'usdt_buy_gyd', 238, 'usdt_sell_gyd', 260, 'usdt_sell_cup', 1100));
  v_ca  := crm_guardar_tarjeta_usd(v_acc, NULL, 'CLASICA', 'Clasica PT', '1111', 1, NULL, NULL);   -- active, NO lot: balance 0
  v_cup := crm_guardar_tarjeta_cup(v_acc, NULL, 'Tarjeta PT', '2222', 1, 1000000, NULL);
  v_lot := crm_cargar_lote_cup(v_acc, v_cup.id, 500000, 960, 'lote PT', NULL);
  PERFORM pg_temp.pt_claims(NULL);

  -- ---- case d first (control): without the mark the USD block still raises ----------------------------------------------------------
  v_op4 := pg_temp.pt_op(v_acc, v_conv, 26000, 'clasica');
  PERFORM pg_temp.pt_ben(v_op4, 'clasica', 100, 'USD');
  PERFORM pg_temp.pt_fund(v_op4, 26000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('d.without the mark a Clasica delivery with no balance is blocked', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('d.an explicit false is the same block', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('d.the operation stays ready_to_transfer and carries no mark',
    (SELECT status FROM remittance_operations WHERE id = v_op4) = 'ready_to_transfer' AND pg_temp.pt_flag(v_op4) = 'false', pg_temp.pt_flag(v_op4));

  -- ---- case a: CLASICA delivery paid through a third party --------------------------------------------------------------------------
  v_op1 := pg_temp.pt_op(v_acc, v_conv, 26000, 'clasica');
  PERFORM pg_temp.pt_ben(v_op1, 'clasica', 100, 'USD');
  PERFORM pg_temp.pt_fund(v_op1, 26000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('a.delivery with the mark completes with an active card of zero balance', v_res = 'OK', v_res);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('a.no usd consumption rows', pg_temp.pt_usd_rows(v_op1) = 0 AND NOT EXISTS (SELECT 1 FROM usd_lot_consumptions WHERE calculator_entry_id = v_e.id));
  v_fail := v_fail + pg_temp.pt_chk('a.the line waits pending: no invented facturado / invertido / retorno / cost, missing tasaTercero, the real amount kept',
    v_e.status = 'verified_pending' AND v_e.facturado_gyd IS NULL AND v_e.invertido_gyd IS NULL AND v_e.retorno_gyd IS NULL AND v_e.cost_gyd IS NULL
    AND v_e.missing_inputs = ARRAY['tasaTercero'] AND v_e.amount = 100 AND v_e.basis_gyd = 26000,
    format('status=%s fact=%s inv=%s ret=%s missing=%s amount=%s basis=%s', v_e.status, v_e.facturado_gyd, v_e.invertido_gyd, v_e.retorno_gyd, v_e.missing_inputs, v_e.amount, v_e.basis_gyd));
  v_fail := v_fail + pg_temp.pt_chk('a.the operation row holds the mark', pg_temp.pt_flag(v_op1) = 'true', pg_temp.pt_flag(v_op1));
  SELECT after INTO v_aud FROM remittance_admin_audit WHERE row_id = v_op1 AND action = 'human_delivery';
  v_fail := v_fail + pg_temp.pt_chk('a.the audit row carries the mark and nothing else (status, evidence, por_tercero)', v_aud ->> 'por_tercero' = 'true' AND (SELECT count(*) FROM jsonb_object_keys(v_aud)) = 3, v_aud::text);

  -- ---- case b: manual close through a third party -----------------------------------------------------------------------------------
  v_op2 := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, true)', v_op2), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('b.manual close with the mark completes with zero card balance', v_res = 'OK', v_res);
  v_e := pg_temp.pt_entry(v_op2, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('b.the line is pending without an invented cost, nothing consumed',
    v_e.status = 'verified_pending' AND v_e.invertido_gyd IS NULL AND v_e.retorno_gyd IS NULL AND v_e.missing_inputs = ARRAY['tasaTercero'] AND pg_temp.pt_usd_rows(v_op2) = 0,
    format('status=%s inv=%s missing=%s', v_e.status, v_e.invertido_gyd, v_e.missing_inputs));
  SELECT after INTO v_aud FROM remittance_admin_audit WHERE row_id = v_op2 AND action = 'human_manual_close';
  v_fail := v_fail + pg_temp.pt_chk('b.the audit row carries the mark', v_aud ->> 'por_tercero' = 'true', v_aud::text);
  v_opx := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'')', v_opx), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('b.manual close without the mark keeps the block', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:50%', v_res);

  -- ---- case c: CUP -------------------------------------------------------------------------------------------------------------------
  SELECT coalesce(sum(remaining_cup), 0) INTO v_lot_before FROM cup_lots WHERE card_id = v_cup.id;
  SELECT count(*) INTO v_notif FROM notifications WHERE account_id = v_acc AND type = 'inventario_cup';
  v_opc := pg_temp.pt_op(v_acc, v_conv, 50000, 'cuban_card');
  PERFORM pg_temp.pt_ben(v_opc, 'cuban_card', 100000, 'CUP');
  PERFORM pg_temp.pt_fund(v_opc, 50000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true)', v_opc), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('c.a CUP delivery with the mark completes', v_res = 'OK', v_res);
  v_ec := pg_temp.pt_entry(v_opc, 'CUP');
  v_fail := v_fail + pg_temp.pt_chk('c.no cup consumption, the lot is untouched, no inventory alert',
    pg_temp.pt_cup_rows(v_opc) = 0 AND (SELECT coalesce(sum(remaining_cup), 0) FROM cup_lots WHERE card_id = v_cup.id) = v_lot_before
    AND (SELECT count(*) FROM notifications WHERE account_id = v_acc AND type = 'inventario_cup') = v_notif);
  v_fail := v_fail + pg_temp.pt_chk('c.the CUP line waits pending without an invented cost, the real amount kept',
    v_ec.status = 'verified_pending' AND v_ec.facturado_gyd IS NULL AND v_ec.invertido_gyd IS NULL AND v_ec.retorno_gyd IS NULL
    AND v_ec.missing_inputs = ARRAY['tasaTercero'] AND v_ec.amount = 100000,
    format('status=%s inv=%s missing=%s amount=%s', v_ec.status, v_ec.invertido_gyd, v_ec.missing_inputs, v_ec.amount));
  -- control: the same CUP operation without the mark consumes the lot
  v_op3 := pg_temp.pt_op(v_acc, v_conv, 50000, 'cuban_card');
  PERFORM pg_temp.pt_ben(v_op3, 'cuban_card', 100000, 'CUP');
  PERFORM pg_temp.pt_fund(v_op3, 50000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op3), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('c.control: without the mark the CUP operation consumes the lots', v_res = 'OK' AND pg_temp.pt_cup_rows(v_op3) > 0, v_res);
  SELECT coalesce(sum(remaining_cup), 0) INTO v_lot_mid FROM cup_lots WHERE card_id = v_cup.id;

  -- ---- case e: refusals ---------------------------------------------------------------------------------------------------------------
  v_op5 := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', %L, true)', v_op5, v_cup.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('e.manual close: mark + source card -> por_tercero_con_tarjeta_origen', v_res LIKE '22023|por_tercero_con_tarjeta_origen%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''zelle'', NULL, true)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('e.mark on a Zelle operation -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''combo'', NULL, true)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('e.mark on a combo operation -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, %L, true)', v_op4, v_cup.id), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('e.delivery: mark + source card -> por_tercero_con_tarjeta_origen', v_res LIKE '22023|por_tercero_con_tarjeta_origen%', v_res);
  -- a mixed delivery (CUP + Clasica parts in one row) is refused
  v_opm := pg_temp.pt_op(v_acc, v_conv, 26000 + 26000, NULL);
  PERFORM pg_temp.pt_ben(v_opm, 'cuban_card', 52000, 'CUP', 1);
  PERFORM pg_temp.pt_ben(v_opm, 'clasica', 100, 'USD', 2);
  PERFORM pg_temp.pt_fund(v_opm, 52000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true)', v_opm), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('e.delivery of a row with several services -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('e.every refused operation stays ready_to_transfer, unmarked, without entries',
    (SELECT count(*) FROM remittance_operations WHERE id IN (v_op4, v_op5, v_opm) AND status = 'ready_to_transfer') = 3
    AND pg_temp.pt_flag(v_op5) = 'false' AND pg_temp.pt_flag(v_opm) = 'false'
    AND NOT EXISTS (SELECT 1 FROM remittance_calculator_entries WHERE operation_id IN (v_op4, v_op5, v_opm)));

  -- ---- case g: revert + re-complete ---------------------------------------------------------------------------------------------------
  v_e1 := pg_temp.pt_entry(v_op1, 'CLASICA');
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_fail := v_fail + pg_temp.pt_chk('g.revert: the entry is void, nothing consumed, the mark survives',
    (SELECT status FROM remittance_calculator_entries WHERE id = v_e1.id) = 'void' AND pg_temp.pt_usd_rows(v_op1) = 0 AND pg_temp.pt_flag(v_op1) = 'true', pg_temp.pt_flag(v_op1));
  PERFORM pg_temp.pt_done(v_op1, v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('g.re-complete (plain status update): the same entry is revived pending, nothing consumed',
    v_e.id = v_e1.id AND v_e.status = 'verified_pending' AND v_e.invertido_gyd IS NULL AND v_e.missing_inputs = ARRAY['tasaTercero'] AND pg_temp.pt_usd_rows(v_op1) = 0,
    format('id_same=%s status=%s inv=%s', v_e.id = v_e1.id, v_e.status, v_e.invertido_gyd));
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('g.re-complete through the RPC without the argument keeps the stored mark (no block, nothing consumed, pending)',
    v_res = 'OK' AND pg_temp.pt_flag(v_op1) = 'true' AND v_e.status = 'verified_pending' AND pg_temp.pt_usd_rows(v_op1) = 0, format('res=%s status=%s', v_res, v_e.status));

  -- ---- case h: the existing rates edit completes the pending third-party line ----------------------------------------------------------
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', v_ec.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('h.a pending CUP third-party line needs the CUP-per-USDT rate: a buy rate alone is refused', v_res LIKE '22023|%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('h.the refused edit left it pending',
    (SELECT status FROM remittance_calculator_entries WHERE id = v_ec.id) = 'verified_pending');
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, NULL, 1200)', v_ec.id), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('h.a non-admin cannot complete it', v_res LIKE '42501|%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, NULL, 1200)', v_ec.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('h.CUP cup_rate 1200 completes the third-party line', v_res = 'OK', v_res);
  SELECT * INTO v_e FROM remittance_calculator_entries WHERE id = v_ec.id;
  v_fail := v_fail + pg_temp.pt_chk('h.completed: invertido = (amount / 1200) * usdt_buy_gyd, facturado = the deposit, retorno follows, missing cleared',
    v_e.status = 'completed' AND pg_temp.pt_near(v_e.invertido_gyd, (100000.0 / 1200) * 238) AND v_e.facturado_gyd = 50000
    AND pg_temp.pt_near(v_e.retorno_gyd, 50000 - (100000.0 / 1200) * 238) AND v_e.cup_rate = 1200 AND v_e.missing_inputs IS NULL,
    format('status=%s fact=%s inv=%s ret=%s cup_rate=%s missing=%s', v_e.status, v_e.facturado_gyd, v_e.invertido_gyd, v_e.retorno_gyd, v_e.cup_rate, v_e.missing_inputs));
  v_fail := v_fail + pg_temp.pt_chk('h.the rate edit consumed nothing from the CUP inventory and raised no alert',
    pg_temp.pt_cup_rows(v_opc) = 0 AND (SELECT coalesce(sum(remaining_cup), 0) FROM cup_lots WHERE card_id = v_cup.id) = v_lot_mid
    AND (SELECT count(*) FROM notifications WHERE account_id = v_acc AND type = 'inventario_cup') = v_notif);
  -- Clasica: the usual formula amount * buy (a buy rate is required for the pending line)
  v_ec := pg_temp.pt_entry(v_op2, 'CLASICA');
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, NULL, NULL)', v_ec.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('h.an edit with no rate is refused', v_res LIKE '22023|%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', v_ec.id), v_admin);
  SELECT * INTO v_e FROM remittance_calculator_entries WHERE id = v_ec.id;
  v_fail := v_fail + pg_temp.pt_chk('h.Clasica completes with the buy rate: invertido = amount * 240, nothing consumed',
    v_res = 'OK' AND v_e.status = 'completed' AND v_e.invertido_gyd = 50 * 240 AND v_e.facturado_gyd = 13000 AND v_e.retorno_gyd = 13000 - 50 * 240
    AND pg_temp.pt_usd_rows(v_op2) = 0, format('res=%s status=%s inv=%s fact=%s', v_res, v_e.status, v_e.invertido_gyd, v_e.facturado_gyd));
  -- a completed third-party line stays editable with the same function
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 241)', v_ec.id), v_admin);
  SELECT * INTO v_e FROM remittance_calculator_entries WHERE id = v_ec.id;
  v_fail := v_fail + pg_temp.pt_chk('h.a completed third-party line is re-costed again (no refusal)', v_res = 'OK' AND v_e.invertido_gyd = 50 * 241, format('res=%s inv=%s', v_res, v_e.invertido_gyd));
  -- control: an unmarked chat entry is still re-costed (CUP op of case c took lots, rate 238 -> 240)
  v_e := pg_temp.pt_entry(v_op3, 'CUP');
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', v_e.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('h.control: an entry of an unmarked operation is still re-costed', v_res = 'OK', v_res);
  -- the line revived pending by the re-complete of case g completes the same way
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', (pg_temp.pt_entry(v_op1, 'CLASICA')).id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('h.the line revived pending by a re-complete completes with a buy rate too', v_res = 'OK', v_res);

  -- ---- case f: false clears the stored mark and the normal path applies again; NULL keeps it ---------------------------------------------------
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('f.false on a marked operation with no balance hits the USD block again', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('f.the refused call left the stored mark as it was', pg_temp.pt_flag(v_op1) = 'true', pg_temp.pt_flag(v_op1));
  PERFORM pg_temp.pt_claims(v_admin);
  PERFORM crm_cargar_lote_usd(v_acc, v_ca.id, 100, 100, now() - interval '1 day', 'L428');
  PERFORM pg_temp.pt_claims(NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('f.with balance, false completes: mark cleared, 100 USD consumed, line completed at invertido = 100 USDT * 238',
    v_res = 'OK' AND pg_temp.pt_flag(v_op1) = 'false' AND pg_temp.pt_usd_rows(v_op1) > 0 AND v_e.status = 'completed' AND pg_temp.pt_near(v_e.invertido_gyd, 100 * 238),
    format('res=%s flag=%s status=%s inv=%s rows=%s', v_res, pg_temp.pt_flag(v_op1), v_e.status, v_e.invertido_gyd, pg_temp.pt_usd_rows(v_op1)));
  v_fail := v_fail + pg_temp.pt_chk('f.the audit row says the mark was cleared',
    EXISTS (SELECT 1 FROM remittance_admin_audit WHERE row_id = v_op1 AND action = 'human_delivery' AND after ->> 'por_tercero' = 'false'));
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('f.NULL on an unmarked operation stays unmarked and consumes again', v_res = 'OK' AND pg_temp.pt_flag(v_op1) = 'false' AND pg_temp.pt_usd_rows(v_op1) > 0, v_res);
  -- NULL keeps a stored mark on a re-complete (op2 was marked by its manual close)
  PERFORM pg_temp.pt_revert(v_op2, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'')', v_op2), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('f.NULL keeps the stored mark on a manual re-close (no block)', v_res = 'OK' AND pg_temp.pt_flag(v_op2) = 'true' AND pg_temp.pt_usd_rows(v_op2) = 0, v_res);

  -- ---- case s: signatures and grants -----------------------------------------------------------------------------------------------------
  v_fail := v_fail + pg_temp.pt_chk('s.the old overloads are gone',
    to_regprocedure('public.crm_entregar_operacion(uuid, jsonb, boolean, uuid)') IS NULL
    AND to_regprocedure('public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid)') IS NULL
    AND to_regprocedure('public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric)') IS NULL
    AND to_regprocedure('public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric)') IS NULL);
  v_fail := v_fail + pg_temp.pt_chk('s.the new overloads exist and the cost column is gone',
    to_regprocedure('public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean)') IS NOT NULL
    AND to_regprocedure('public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean)') IS NOT NULL
    AND NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'remittance_operations' AND column_name LIKE 'costo%'));
  v_fail := v_fail + pg_temp.pt_chk('s.grants: authenticated and service_role execute, anon does not',
    coalesce(has_function_privilege('authenticated', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean)', 'EXECUTE'), false)
    AND coalesce(has_function_privilege('service_role', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean)', 'EXECUTE'), false)
    AND NOT coalesce(has_function_privilege('anon', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean)', 'EXECUTE'), true)
    AND coalesce(has_function_privilege('authenticated', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean)', 'EXECUTE'), false)
    AND coalesce(has_function_privilege('service_role', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean)', 'EXECUTE'), false)
    AND NOT coalesce(has_function_privilege('anon', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean)', 'EXECUTE'), true));

  IF v_fail > 0 THEN
    RAISE EXCEPTION 'pago-por-tercero: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
