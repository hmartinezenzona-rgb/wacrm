\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 442a: crm_verificar_deposito and
-- crm_forzar_verificacion take the per-conversation advisory lock before
-- the first row lock, and nothing else about them changed.
--
-- Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Structural only (no fixtures): the behavioural check is the two-session
-- harness infra/db/tests/probar_442_lock_panel.sh.
--
-- Cases:
--   a  both functions exist with the same signature and return type
--   b  owner postgres, SECURITY DEFINER, search_path pinned to public
--   c  grants unchanged: authenticated and service_role EXECUTE, anon denied
--   d  the advisory lock on 'cerebro_servicio:<conv>' appears BEFORE the
--      first FOR UPDATE in both bodies
--   e  the is_account_member guard and the audited action names survive
--      (the bodies are otherwise the live 191/192 definitions)
-- =====================================================================
DO $$
DECLARE
  v_def   text;
  v_pos   int;
  v_fupd  int;
BEGIN
  -- a. signatures unchanged
  IF to_regprocedure('public.crm_verificar_deposito(uuid,jsonb,boolean)') IS NULL THEN
    RAISE EXCEPTION 'case a: crm_verificar_deposito(uuid,jsonb,boolean) is missing';
  END IF;
  IF to_regprocedure('public.crm_forzar_verificacion(uuid,text,boolean)') IS NULL THEN
    RAISE EXCEPTION 'case a: crm_forzar_verificacion(uuid,text,boolean) is missing';
  END IF;

  -- b. owner / security / search_path
  IF EXISTS (
       SELECT 1 FROM pg_proc p
        WHERE p.oid IN ('public.crm_verificar_deposito(uuid,jsonb,boolean)'::regprocedure,
                        'public.crm_forzar_verificacion(uuid,text,boolean)'::regprocedure)
          AND (NOT p.prosecdef
               OR pg_get_userbyid(p.proowner) <> 'postgres'
               OR p.proconfig IS NULL
               OR NOT ('search_path=public' = ANY (p.proconfig)))) THEN
    RAISE EXCEPTION 'case b: a panel function lost its owner, SECURITY DEFINER or search_path';
  END IF;

  -- c. grants unchanged
  IF NOT has_function_privilege('authenticated',
        'public.crm_verificar_deposito(uuid,jsonb,boolean)', 'EXECUTE')
     OR NOT has_function_privilege('service_role',
        'public.crm_verificar_deposito(uuid,jsonb,boolean)', 'EXECUTE')
     OR has_function_privilege('anon',
        'public.crm_verificar_deposito(uuid,jsonb,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'case c: grants changed on crm_verificar_deposito';
  END IF;
  IF NOT has_function_privilege('authenticated',
        'public.crm_forzar_verificacion(uuid,text,boolean)', 'EXECUTE')
     OR NOT has_function_privilege('service_role',
        'public.crm_forzar_verificacion(uuid,text,boolean)', 'EXECUTE')
     OR has_function_privilege('anon',
        'public.crm_forzar_verificacion(uuid,text,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'case c: grants changed on crm_forzar_verificacion';
  END IF;

  -- d. lock first, rows after (in both bodies)
  v_def := pg_get_functiondef('public.crm_verificar_deposito(uuid,jsonb,boolean)'::regprocedure);
  v_pos := position('pg_advisory_xact_lock' in v_def);
  v_fupd := position('FOR UPDATE' in v_def);
  IF v_pos = 0 THEN
    RAISE EXCEPTION 'case d: crm_verificar_deposito takes no advisory lock';
  END IF;
  IF v_fupd > 0 AND v_pos > v_fupd THEN
    RAISE EXCEPTION 'case d: crm_verificar_deposito locks the advisory AFTER a row lock';
  END IF;
  IF position('cerebro_servicio:' in v_def) = 0 THEN
    RAISE EXCEPTION 'case d: crm_verificar_deposito uses the wrong lock key';
  END IF;

  v_def := pg_get_functiondef('public.crm_forzar_verificacion(uuid,text,boolean)'::regprocedure);
  v_pos := position('pg_advisory_xact_lock' in v_def);
  v_fupd := position('FOR UPDATE' in v_def);
  IF v_pos = 0 THEN
    RAISE EXCEPTION 'case d: crm_forzar_verificacion takes no advisory lock';
  END IF;
  IF v_fupd > 0 AND v_pos > v_fupd THEN
    RAISE EXCEPTION 'case d: crm_forzar_verificacion locks the advisory AFTER a row lock';
  END IF;
  IF position('cerebro_servicio:' in v_def) = 0 THEN
    RAISE EXCEPTION 'case d: crm_forzar_verificacion uses the wrong lock key';
  END IF;

  -- e. the rest of the bodies is the live definition
  v_def := pg_get_functiondef('public.crm_verificar_deposito(uuid,jsonb,boolean)'::regprocedure);
  IF position('not authorized to verify deposits on this operation' in v_def) = 0
     OR position('human_deposit_verification' in v_def) = 0
     OR position('is_account_member(v_account_id' in v_def) = 0 THEN
    RAISE EXCEPTION 'case e: crm_verificar_deposito lost part of its live body';
  END IF;
  v_def := pg_get_functiondef('public.crm_forzar_verificacion(uuid,text,boolean)'::regprocedure);
  IF position('not authorized to force-verify this operation' in v_def) = 0
     OR position('human_forced_verification' in v_def) = 0
     OR position('is_account_member(v_account_id' in v_def) = 0 THEN
    RAISE EXCEPTION 'case e: crm_forzar_verificacion lost part of its live body';
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
