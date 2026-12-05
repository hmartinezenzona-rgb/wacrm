\set ON_ERROR_STOP on
-- 478_enzona_prepare_source_card.sql -- self-reverting assertion for 478_enzona_prepare_source_card.sql
--
-- odd/tasks/enzona-saldo.md (follow-up after the production double debit). The preparation must record the
-- paying card on the operation so the completion consumes the CUP from that same card, and it must prefer a
-- card the operator chose when that card still has room. Anchored on the live body: every guard of 450 stays.
--
-- Run it as: BEGIN; \i 478_enzona_prepare_source_card.sql (migration); \i this file; ROLLBACK;  (STAGING only).
-- Ends in RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.

CREATE FUNCTION pg_temp.en_chk(p_label text, p_ok boolean, p_detail text DEFAULT '') RETURNS integer LANGUAGE plpgsql AS $f$
BEGIN
  IF p_ok IS TRUE THEN RAISE NOTICE 'PASS [%]', p_label; RETURN 0; END IF;
  RAISE WARNING 'FAIL [%] %', p_label, p_detail; RETURN 1;
END $f$;

DO $assert$
DECLARE
  v_fail int := 0;
  v_def  text;
  v_res  text;
BEGIN
  SELECT pg_get_functiondef('public.crm_enzona_preparar_intento(uuid, uuid)'::regprocedure) INTO v_def;
  v_fail := v_fail + pg_temp.en_chk('function exists', v_def IS NOT NULL);
  v_fail := v_fail + pg_temp.en_chk('prefers the operator''s card when it has room',
    v_def LIKE '%ORDER BY (c.id = v_op.cup_source_card_id) DESC, c.priority%');
  v_fail := v_fail + pg_temp.en_chk('records the paying card on the operation',
    v_def LIKE '%UPDATE remittance_operations SET cup_source_card_id = v_card_id%');
  v_fail := v_fail + pg_temp.en_chk('keeps every guard of 450',
    v_def LIKE '%estado_no_listo%' AND v_def LIKE '%pagado_por_tercero%'
    AND v_def LIKE '%sin_tarjeta_origen%' AND v_def LIKE '%tarjeta_no_coincide_servicio%'
    AND v_def LIKE '%moneda_no_coincide%' AND v_def LIKE '%BIN guard%');
  v_fail := v_fail + pg_temp.en_chk('keeps the same ref formula',
    v_def LIKE '%wc'' || substr(md5(p_operation_id::text || '':'' || p_beneficiary_id::text), 1, 22)%');
  v_fail := v_fail + pg_temp.en_chk('stays SECURITY DEFINER',
    (SELECT prosecdef FROM pg_proc WHERE oid = 'public.crm_enzona_preparar_intento(uuid, uuid)'::regprocedure));
  v_fail := v_fail + pg_temp.en_chk('grants unchanged: authenticated and service_role only',
    has_function_privilege('authenticated', 'public.crm_enzona_preparar_intento(uuid, uuid)', 'EXECUTE')
    AND has_function_privilege('service_role', 'public.crm_enzona_preparar_intento(uuid, uuid)', 'EXECUTE')
    AND NOT has_function_privilege('anon', 'public.crm_enzona_preparar_intento(uuid, uuid)', 'EXECUTE'));

  BEGIN
    PERFORM public.crm_enzona_preparar_intento(gen_random_uuid(), gen_random_uuid());
    v_res := 'OK';
  EXCEPTION WHEN OTHERS THEN
    v_res := SQLSTATE;
  END;
  v_fail := v_fail + pg_temp.en_chk('runs and rejects an unknown operation with P0002', v_res = 'P0002', v_res);

  IF v_fail > 0 THEN
    RAISE EXCEPTION '478_enzona_prepare_source_card: % expectation(s) FAILED -- see WARNINGs above', v_fail;
  END IF;
  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $assert$;
