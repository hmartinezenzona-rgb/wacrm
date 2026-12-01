\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 429: crm_operaciones_de_conversacion returns operation_pagado_por_tercero and
-- operation_costo_tercero_gyd.
-- Self-reverting: BEGIN ... ROLLBACK is in this file; any failure RAISEs. Run it wrapped as
--   BEGIN; <this file without its own BEGIN/ROLLBACK/\set>; ROLLBACK;
-- Cases: 1 a marked operation returns true + its cost; 2 an unmarked one returns false + NULL; 3 the pre-existing
-- columns of the fixture are unchanged (status, service, amounts, beneficiary, history flag, mixed group id).
-- odd/tasks/pago-por-tercero.md (T3b). Needs 428 applied.
-- =====================================================================

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid; v_marked uuid; v_plain uuid; v_ben uuid;
  v_r record;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '59902590001', 'T429', v_acc) RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;

  INSERT INTO remittance_operations (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     source_currency, quoted_source_amount, pagado_por_tercero, costo_tercero_gyd)
  VALUES (gen_random_uuid(), v_acc, v_cv, v_ct, 'collecting_information', 'remesa', 'clasica', 'GYD', 18200, true, 17500.50)
  RETURNING id INTO v_marked;
  INSERT INTO remittance_operations (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
                                     source_currency, quoted_source_amount)
  VALUES (gen_random_uuid(), v_acc, v_cv, v_ct, 'collecting_information', 'remesa', 'tropical', 'GYD', 5000)
  RETURNING id INTO v_plain;
  INSERT INTO remittance_beneficiaries (operation_id, beneficiary_type, name, card_number, phone, amount, currency, position, block_index, status, source)
  VALUES (v_plain, 'clasica', 'Ben 429', '9225000000000001', '53000000', 100, 'USD', 1, 1, 'vigente', 'manual')
  RETURNING id INTO v_ben;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_user, 'role', 'authenticated')::text, true);

  -- 1. marked operation: true + its cost
  SELECT * INTO v_r FROM crm_operaciones_de_conversacion(v_cv) WHERE operation_id = v_marked;
  IF v_r.operation_id IS NULL THEN RAISE EXCEPTION 'FAIL 1: marked operation missing'; END IF;
  IF v_r.operation_pagado_por_tercero IS DISTINCT FROM true OR v_r.operation_costo_tercero_gyd IS DISTINCT FROM 17500.50 THEN
    RAISE EXCEPTION 'FAIL 1b: marked returned % / %', v_r.operation_pagado_por_tercero, v_r.operation_costo_tercero_gyd;
  END IF;

  -- 2. unmarked operation: false + NULL
  SELECT * INTO v_r FROM crm_operaciones_de_conversacion(v_cv) WHERE operation_id = v_plain;
  IF v_r.operation_id IS NULL THEN RAISE EXCEPTION 'FAIL 2: unmarked operation missing'; END IF;
  IF v_r.operation_pagado_por_tercero IS DISTINCT FROM false OR v_r.operation_costo_tercero_gyd IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL 2b: unmarked returned % / %', v_r.operation_pagado_por_tercero, v_r.operation_costo_tercero_gyd;
  END IF;

  -- 3. pre-existing columns unchanged for the fixture
  IF v_r.operation_status <> 'collecting_information' OR v_r.operation_service_type <> 'remesa'
     OR v_r.operation_delivery_method <> 'tropical' OR v_r.operation_quoted_source_amount <> 5000
     OR v_r.operation_is_history IS NOT FALSE OR v_r.operation_mixed_group_id IS NOT NULL
     OR v_r.beneficiary_id IS DISTINCT FROM v_ben OR v_r.beneficiary_name <> 'Ben 429' OR v_r.beneficiary_amount <> 100
     OR v_r.resolver_resultado <> 'ambigua' OR v_r.resolver_candidatas <> 2 THEN
    RAISE EXCEPTION 'FAIL 3: pre-existing columns changed: %', v_r;
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;

ROLLBACK;
