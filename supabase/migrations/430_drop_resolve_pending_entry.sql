-- 430: drop crm_resolve_pending_entry(uuid, jsonb, text). Nothing calls it any more.
-- Evidence (owner decision 2026-12-01):
--   * no client code calls /api/calculator/entries/[entryId]/resolve, the only caller of this RPC;
--   * the finanzas "Poner tasa" button only opens the global rate edit, it never resolves one line;
--   * no reference in mcp-server/ or infra/, and no other function on staging calls it
--     (pg_proc.prosrc scan), no view or trigger depends on it;
--   * production remittance_admin_audit has 0 rows with action 'calculator_pending_resolved', ever.
-- A line left pending is priced by the feed once the rate exists; the rate screen is the repair path.
-- Single overload, so a single DROP. Its ACL (authenticated, service_role) goes with it.
-- ROLLBACK-430-drop-resolve-pending-entry.sql recreates the live body and the ACL.

DROP FUNCTION public.crm_resolve_pending_entry(uuid, jsonb, text);
