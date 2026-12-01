\set ON_ERROR_STOP on
-- pago-por-tercero.sql -- self-reverting assertion for 428_pago_por_tercero.sql
--
-- odd/tasks/pago-por-tercero.md (T1). Proves a CUP / Clasica / Tropical delivery can be marked "paid through a third party": no balance
-- block, no CUP / USD inventory consumption, and the admin's real GYD cost becomes the ledger line's invested amount.
-- Fixture account: rates cup_global_rate 2, usdt_buy_gyd 238, usdt_sell_gyd 260 (26,000 GYD = 100 USD), one Clasica card with NO balance,
-- one CUP card with a 500,000 CUP lot.
--   case 1   CLASICA, zero card balance, flag + cost via crm_entregar_operacion completes: no usd consumptions, entry invertido = cost,
--            retorno = facturado - cost, cost_gyd = cost, the columns and the audit row carry the mark
--   case 2   the same through crm_cerrar_operacion_manual (service chosen in the panel)
--   case 3   CUP with the flag takes nothing from the CUP lots and raises no 'inventario_cup' alert; without it the same CUP op consumes
--   case 4   without the flag the USD block still raises usd_inventory_insufficient
--   case 5   refusals (22023): por_tercero_costo_invalido (no cost, zero, negative), por_tercero_con_tarjeta_origen,
--            por_tercero_servicio_invalido (ZELLE, COMBO, mixed parts); the operation stays ready_to_transfer; CHECK constraint
--   case 6   revert + re-complete keeps the mark and the cost, feeds the same cost, consumes nothing (also when the RPC is re-run)
--   case 7   a rates re-cost of a third-party entry is refused (22023 por_tercero_sin_tasas) and leaves it untouched
--   case i   p_por_tercero NULL keeps the stored mark (a given cost replaces the stored one; a cost on an unmarked operation is refused)
--   case j   false together with a cost is refused (por_tercero_costo_invalido)
--   case h   false clears the stored mark: the USD block applies again, with balance it completes, consumes and books the lot cost
--   case 8   old overloads are gone, new ones are executable by authenticated and not by anon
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

-- The new columns are read through jsonb so this file still compiles (and fails cleanly) before the migration exists.
CREATE FUNCTION pg_temp.pt_flag(p_op uuid) RETURNS text LANGUAGE sql AS $f$
  SELECT coalesce(to_jsonb(o) ->> 'pagado_por_tercero', 'absent') || '/' || coalesce(to_jsonb(o) ->> 'costo_tercero_gyd', 'null') FROM remittance_operations o WHERE o.id = p_op;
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
  v_op1 uuid; v_op2 uuid; v_op3 uuid; v_op3b uuid; v_op4 uuid; v_op5 uuid; v_opz uuid; v_opc uuid; v_opm uuid; v_opx uuid;
  v_e remittance_calculator_entries; v_e1 remittance_calculator_entries;
  v_res text; v_notif bigint; v_cnt bigint; v_aud jsonb; v_lot_before numeric;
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

  -- ---- case 4 first (control): without the flag the USD block still raises -------------------------------------------------------------
  v_op4 := pg_temp.pt_op(v_acc, v_conv, 26000, 'clasica');
  PERFORM pg_temp.pt_ben(v_op4, 'clasica', 100, 'USD');
  PERFORM pg_temp.pt_fund(v_op4, 26000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('4.without the flag a Clasica delivery with no balance is blocked', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false, NULL)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('4.an explicit false flag is the same block', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('4.the operation stays ready_to_transfer and carries no mark',
    (SELECT status FROM remittance_operations WHERE id = v_op4) = 'ready_to_transfer' AND pg_temp.pt_flag(v_op4) = 'false/null', pg_temp.pt_flag(v_op4));

  -- ---- case 1: CLASICA delivery paid through a third party --------------------------------------------------------------------------
  v_op1 := pg_temp.pt_op(v_acc, v_conv, 26000, 'clasica');
  PERFORM pg_temp.pt_ben(v_op1, 'clasica', 100, 'USD');
  PERFORM pg_temp.pt_fund(v_op1, 26000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true, 5000)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('1.delivery with the mark completes with zero card balance', v_res = 'OK', v_res);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('1.no usd consumption rows', pg_temp.pt_usd_rows(v_op1) = 0 AND NOT EXISTS (SELECT 1 FROM usd_lot_consumptions WHERE calculator_entry_id = v_e.id));
  v_fail := v_fail + pg_temp.pt_chk('1.entry invertido = the cost, retorno = facturado - cost, cost_gyd = cost',
    v_e.status = 'completed' AND v_e.facturado_gyd = 26000 AND v_e.invertido_gyd = 5000 AND v_e.retorno_gyd = 21000 AND v_e.cost_gyd = 5000,
    format('status=%s fact=%s inv=%s ret=%s cost=%s', v_e.status, v_e.facturado_gyd, v_e.invertido_gyd, v_e.retorno_gyd, v_e.cost_gyd));
  v_fail := v_fail + pg_temp.pt_chk('1.the operation row holds the mark and the cost', pg_temp.pt_flag(v_op1) IN ('true/5000', 'true/5000.00', 'true/5000.0'), pg_temp.pt_flag(v_op1));
  SELECT after INTO v_aud FROM remittance_admin_audit WHERE row_id = v_op1 AND action = 'human_delivery';
  v_fail := v_fail + pg_temp.pt_chk('1.the audit row carries the mark and the cost', v_aud ->> 'por_tercero' = 'true' AND (v_aud ->> 'costo_tercero_gyd')::numeric = 5000, v_aud::text);

  -- ---- case 2: manual close through a third party -----------------------------------------------------------------------------------
  v_op2 := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, true, 3000)', v_op2), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('2.manual close with the mark completes with zero card balance', v_res = 'OK', v_res);
  v_e := pg_temp.pt_entry(v_op2, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('2.entry invertido 3000, retorno 10000, cost_gyd 3000, nothing consumed',
    v_e.status = 'completed' AND v_e.invertido_gyd = 3000 AND v_e.retorno_gyd = 10000 AND v_e.cost_gyd = 3000 AND pg_temp.pt_usd_rows(v_op2) = 0,
    format('status=%s inv=%s ret=%s cost=%s', v_e.status, v_e.invertido_gyd, v_e.retorno_gyd, v_e.cost_gyd));
  SELECT after INTO v_aud FROM remittance_admin_audit WHERE row_id = v_op2 AND action = 'human_manual_close';
  v_fail := v_fail + pg_temp.pt_chk('2.the audit row carries the mark and the cost', v_aud ->> 'por_tercero' = 'true' AND (v_aud ->> 'costo_tercero_gyd')::numeric = 3000, v_aud::text);
  -- the manual close without the mark and no balance is still blocked
  v_opx := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'')', v_opx), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('2.manual close without the mark keeps the block', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:50%', v_res);

  -- ---- case 3: CUP ---------------------------------------------------------------------------------------------------------------------
  SELECT coalesce(sum(remaining_cup), 0) INTO v_lot_before FROM cup_lots WHERE card_id = v_cup.id;
  SELECT count(*) INTO v_notif FROM notifications WHERE account_id = v_acc AND type = 'inventario_cup';
  v_opc := pg_temp.pt_op(v_acc, v_conv, 50000, 'cuban_card');
  PERFORM pg_temp.pt_ben(v_opc, 'cuban_card', 100000, 'CUP');
  PERFORM pg_temp.pt_fund(v_opc, 50000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true, 20000)', v_opc), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('3.a CUP delivery with the mark completes', v_res = 'OK', v_res);
  v_e := pg_temp.pt_entry(v_opc, 'CUP');
  v_fail := v_fail + pg_temp.pt_chk('3.no cup consumption, the lot is untouched, no inventory alert',
    pg_temp.pt_cup_rows(v_opc) = 0 AND (SELECT coalesce(sum(remaining_cup), 0) FROM cup_lots WHERE card_id = v_cup.id) = v_lot_before
    AND (SELECT count(*) FROM notifications WHERE account_id = v_acc AND type = 'inventario_cup') = v_notif);
  v_fail := v_fail + pg_temp.pt_chk('3.CUP entry invertido 20000, retorno 30000, cost_gyd 20000',
    v_e.status = 'completed' AND v_e.facturado_gyd = 50000 AND v_e.invertido_gyd = 20000 AND v_e.retorno_gyd = 30000 AND v_e.cost_gyd = 20000,
    format('status=%s fact=%s inv=%s ret=%s cost=%s', v_e.status, v_e.facturado_gyd, v_e.invertido_gyd, v_e.retorno_gyd, v_e.cost_gyd));
  -- control: the same CUP operation without the mark consumes the lot
  v_op3 := pg_temp.pt_op(v_acc, v_conv, 50000, 'cuban_card');
  PERFORM pg_temp.pt_ben(v_op3, 'cuban_card', 100000, 'CUP');
  PERFORM pg_temp.pt_fund(v_op3, 50000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op3), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('3.control: without the mark the CUP operation consumes the lots', v_res = 'OK' AND pg_temp.pt_cup_rows(v_op3) > 0, v_res);

  -- ---- case 5: refusals --------------------------------------------------------------------------------------------------------------------
  v_op5 := pg_temp.pt_op(v_acc, v_conv, 13000, NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, true, NULL)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.flag without cost -> por_tercero_costo_invalido', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, true, 0)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.cost 0 -> por_tercero_costo_invalido', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, true, -5)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.negative cost -> por_tercero_costo_invalido', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', %L, true, 100)', v_op5, v_cup.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.flag + source card -> por_tercero_con_tarjeta_origen', v_res LIKE '22023|por_tercero_con_tarjeta_origen%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''zelle'', NULL, true, 100)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.flag on a Zelle operation -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''combo'', NULL, true, 100)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('5.flag on a combo operation -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true, NULL)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('5.delivery: flag without cost -> por_tercero_costo_invalido', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, %L, true, 100)', v_op4, v_cup.id), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('5.delivery: flag + source card -> por_tercero_con_tarjeta_origen', v_res LIKE '22023|por_tercero_con_tarjeta_origen%', v_res);
  -- a mixed delivery (CUP + Clasica parts in one row) is refused
  v_opm := pg_temp.pt_op(v_acc, v_conv, 26000 + 26000, NULL);
  PERFORM pg_temp.pt_ben(v_opm, 'cuban_card', 52000, 'CUP', 1);
  PERFORM pg_temp.pt_ben(v_opm, 'clasica', 100, 'USD', 2);
  PERFORM pg_temp.pt_fund(v_opm, 52000);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true, 100)', v_opm), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('5.delivery of a row with several services -> por_tercero_servicio_invalido', v_res LIKE '22023|por_tercero_servicio_invalido%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('5.every refused operation stays ready_to_transfer, unmarked, without entries',
    (SELECT count(*) FROM remittance_operations WHERE id IN (v_op4, v_op5, v_opm) AND status = 'ready_to_transfer') = 3
    AND pg_temp.pt_flag(v_op5) = 'false/null' AND pg_temp.pt_flag(v_opm) = 'false/null'
    AND NOT EXISTS (SELECT 1 FROM remittance_calculator_entries WHERE operation_id IN (v_op4, v_op5, v_opm)));
  -- the table's own CHECK
  v_fail := v_fail + pg_temp.pt_chk('5.CHECK: the mark without a cost is rejected by the table',
    pg_temp.pt_try(format('UPDATE remittance_operations SET pagado_por_tercero = true WHERE id = %L', v_op5), NULL) LIKE '23514|%');
  v_fail := v_fail + pg_temp.pt_chk('5.CHECK: a cost without the mark is rejected by the table',
    pg_temp.pt_try(format('UPDATE remittance_operations SET costo_tercero_gyd = 10 WHERE id = %L', v_op5), NULL) LIKE '23514|%');
  v_fail := v_fail + pg_temp.pt_chk('5.CHECK: a zero cost with the mark is rejected by the table',
    pg_temp.pt_try(format('UPDATE remittance_operations SET pagado_por_tercero = true, costo_tercero_gyd = 0 WHERE id = %L', v_op5), NULL) LIKE '23514|%');

  -- ---- case 6: revert + re-complete -----------------------------------------------------------------------------------------------------
  v_e1 := pg_temp.pt_entry(v_op1, 'CLASICA');
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_fail := v_fail + pg_temp.pt_chk('6.revert: the entry is void, nothing consumed, the mark and the cost survive',
    (SELECT status FROM remittance_calculator_entries WHERE id = v_e1.id) = 'void' AND pg_temp.pt_usd_rows(v_op1) = 0
    AND pg_temp.pt_flag(v_op1) IN ('true/5000', 'true/5000.00', 'true/5000.0'), pg_temp.pt_flag(v_op1));
  PERFORM pg_temp.pt_done(v_op1, v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('6.re-complete (plain status update): the same entry is revived with the same cost, nothing consumed',
    v_e.id = v_e1.id AND v_e.status = 'completed' AND v_e.invertido_gyd = 5000 AND v_e.retorno_gyd = 21000 AND v_e.cost_gyd = 5000 AND pg_temp.pt_usd_rows(v_op1) = 0,
    format('id_same=%s status=%s inv=%s cost=%s', v_e.id = v_e1.id, v_e.status, v_e.invertido_gyd, v_e.cost_gyd));
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, true, 7000)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('6.re-complete through the RPC with a new cost feeds the new cost (invertido 7000, retorno 19000), nothing consumed',
    v_res = 'OK' AND v_e.invertido_gyd = 7000 AND v_e.retorno_gyd = 19000 AND v_e.cost_gyd = 7000 AND pg_temp.pt_usd_rows(v_op1) = 0,
    format('res=%s inv=%s cost=%s', v_res, v_e.invertido_gyd, v_e.cost_gyd));
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('6.re-complete through the RPC without the argument keeps the stored mark and cost (no block, nothing consumed)',
    v_res = 'OK' AND v_e.invertido_gyd = 7000 AND v_e.cost_gyd = 7000 AND pg_temp.pt_usd_rows(v_op1) = 0, format('res=%s inv=%s', v_res, v_e.invertido_gyd));

  -- ---- case 7: rates re-cost refused ---------------------------------------------------------------------------------------------------
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', v_e.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('7.re-costing a third-party entry from rates is refused', v_res LIKE '22023|por_tercero_sin_tasas%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('7.the entry is untouched',
    (SELECT invertido_gyd FROM remittance_calculator_entries WHERE id = v_e.id) = 7000 AND (SELECT usdt_buy_gyd FROM remittance_calculator_entries WHERE id = v_e.id) = 238);
  -- control: an unmarked chat entry is still re-costable (CUP op of case 3 took lots, rate 238 -> 240)
  v_e := pg_temp.pt_entry(v_op3, 'CUP');
  v_res := pg_temp.pt_try(format('SELECT crm_corregir_tasas_entrada_calculadora(%L, 240)', v_e.id), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('7.control: an entry of an unmarked operation is still re-costed', v_res = 'OK', v_res);

  -- ---- case 9 (i): NULL keeps the stored mark; a given cost replaces the stored one ------------------------------------------------------
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, NULL, 9000)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('i.NULL mark + a cost keeps the mark and replaces the cost (invertido 9000, retorno 17000), nothing consumed',
    v_res = 'OK' AND v_e.invertido_gyd = 9000 AND v_e.retorno_gyd = 17000 AND v_e.cost_gyd = 9000 AND pg_temp.pt_usd_rows(v_op1) = 0
    AND pg_temp.pt_flag(v_op1) IN ('true/9000', 'true/9000.00', 'true/9000.0'), format('res=%s inv=%s flag=%s', v_res, v_e.invertido_gyd, pg_temp.pt_flag(v_op1)));
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, NULL, 100)', v_op4), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('i.NULL mark + a cost on an unmarked operation is refused (por_tercero_costo_invalido)', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, NULL, -1)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('i.a non-positive cost is refused even with a NULL mark', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);

  -- ---- case 10 (j): false together with a cost is refused ---------------------------------------------------------------------------------
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false, 100)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('j.false + cost is refused (delivery)', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_res := pg_temp.pt_try(format('SELECT crm_cerrar_operacion_manual(%L, NULL, false, ''clasica'', NULL, false, 100)', v_op5), v_admin);
  v_fail := v_fail + pg_temp.pt_chk('j.false + cost is refused (manual close)', v_res LIKE '22023|por_tercero_costo_invalido%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('j.the stored mark is untouched by the refusal',
    pg_temp.pt_flag(v_op1) IN ('true/9000', 'true/9000.00', 'true/9000.0') AND (SELECT status FROM remittance_operations WHERE id = v_op1) = 'ready_to_transfer', pg_temp.pt_flag(v_op1));

  -- ---- case 11 (h): false clears the stored mark and the normal path applies again ---------------------------------------------------------
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('h.false on a marked operation with no balance hits the USD block again', v_res LIKE '22023|usd_inventory_insufficient:CLASICA:100%', v_res);
  v_fail := v_fail + pg_temp.pt_chk('h.the refused call left the stored mark as it was',
    pg_temp.pt_flag(v_op1) IN ('true/9000', 'true/9000.00', 'true/9000.0'), pg_temp.pt_flag(v_op1));
  PERFORM pg_temp.pt_claims(v_admin);
  PERFORM crm_cargar_lote_usd(v_acc, v_ca.id, 100, 100, now() - interval '1 day', 'L428');
  PERFORM pg_temp.pt_claims(NULL);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL, false)', v_op1), v_agent);
  v_e := pg_temp.pt_entry(v_op1, 'CLASICA');
  v_fail := v_fail + pg_temp.pt_chk('h.with balance, false completes: mark and cost cleared, 100 USD consumed, invertido = 100 USDT * 238, cost_gyd NULL',
    v_res = 'OK' AND pg_temp.pt_flag(v_op1) = 'false/null' AND pg_temp.pt_usd_rows(v_op1) > 0 AND pg_temp.pt_near(v_e.invertido_gyd, 100 * 238) AND v_e.cost_gyd IS NULL,
    format('res=%s flag=%s inv=%s cost=%s rows=%s', v_res, pg_temp.pt_flag(v_op1), v_e.invertido_gyd, v_e.cost_gyd, pg_temp.pt_usd_rows(v_op1)));
  v_fail := v_fail + pg_temp.pt_chk('h.the audit row says the mark was cleared',
    EXISTS (SELECT 1 FROM remittance_admin_audit WHERE row_id = v_op1 AND action = 'human_delivery' AND after ->> 'por_tercero' = 'false'));
  -- and a plain re-delivery of the unmarked operation stays unmarked (NULL keeps "no mark")
  PERFORM pg_temp.pt_revert(v_op1, v_agent);
  v_res := pg_temp.pt_try(format('SELECT crm_entregar_operacion(%L, ''{"mode":"skip_proof"}''::jsonb, true, NULL)', v_op1), v_agent);
  v_fail := v_fail + pg_temp.pt_chk('h.NULL on an unmarked operation stays unmarked and consumes again', v_res = 'OK' AND pg_temp.pt_flag(v_op1) = 'false/null' AND pg_temp.pt_usd_rows(v_op1) > 0, v_res);

  -- ---- case 8: signatures and grants -----------------------------------------------------------------------------------------------------
  v_fail := v_fail + pg_temp.pt_chk('8.the old overloads are gone',
    to_regprocedure('public.crm_entregar_operacion(uuid, jsonb, boolean, uuid)') IS NULL
    AND to_regprocedure('public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid)') IS NULL);
  v_fail := v_fail + pg_temp.pt_chk('8.the new overloads exist',
    to_regprocedure('public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric)') IS NOT NULL
    AND to_regprocedure('public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric)') IS NOT NULL);
  v_fail := v_fail + pg_temp.pt_chk('8.grants: authenticated and service_role execute, anon does not',
    coalesce(has_function_privilege('authenticated', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric)', 'EXECUTE'), false)
    AND coalesce(has_function_privilege('service_role', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric)', 'EXECUTE'), false)
    AND NOT coalesce(has_function_privilege('anon', 'public.crm_entregar_operacion(uuid, jsonb, boolean, uuid, boolean, numeric)', 'EXECUTE'), true)
    AND coalesce(has_function_privilege('authenticated', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric)', 'EXECUTE'), false)
    AND coalesce(has_function_privilege('service_role', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric)', 'EXECUTE'), false)
    AND NOT coalesce(has_function_privilege('anon', 'public.crm_cerrar_operacion_manual(uuid, text, boolean, text, uuid, boolean, numeric)', 'EXECUTE'), true));

  IF v_fail > 0 THEN
    RAISE EXCEPTION 'pago-por-tercero: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
