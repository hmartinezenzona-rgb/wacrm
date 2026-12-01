\set ON_ERROR_STOP on
-- Assertion for migration 430 (drop crm_resolve_pending_entry). Self-reverting.
-- Cases: 1. no function named crm_resolve_pending_entry exists in any schema.
--        2. no function body still calls it.
-- Load order: migration 430 first.
BEGIN;
DO $$
DECLARE v_n int;
BEGIN
  SELECT count(*) INTO v_n FROM pg_proc WHERE proname = 'crm_resolve_pending_entry';
  IF v_n <> 0 THEN RAISE EXCEPTION 'case 1: % crm_resolve_pending_entry overload(s) still exist', v_n; END IF;

  SELECT count(*) INTO v_n FROM pg_proc
   WHERE pronamespace = 'public'::regnamespace AND prosrc ILIKE '%crm_resolve_pending_entry%';
  IF v_n <> 0 THEN RAISE EXCEPTION 'case 2: % function(s) still call crm_resolve_pending_entry', v_n; END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
