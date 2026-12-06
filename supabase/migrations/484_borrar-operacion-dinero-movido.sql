-- =====================================================================
-- 484 — an operation that already moved money can be deleted from the panel.
--
-- Owner decision 2026-12-05: "Eliminar operación" must be available for every
-- non-closed operation, not only the ones without a verified deposit. The
-- soft delete keeps every money record: the consumed MMG deposit stays linked,
-- the EnZona attempt stays as it was, and the audit row records the deletion.
-- The panel warns first and asks for an acknowledgment when money moved.
--
-- crm_eliminar_operacion (191) refused ready_to_transfer, transferring and any
-- operation holding a consumed deposit; that hid the option on every card the
-- owner could see. This version keeps the role gate, the reason limit, the
-- completed/cancelled refusal and the audit, and drops those two refusals.
--
-- Guards that stay: not found (P0002), not owner/admin (42501), reason over
-- 500 characters (22023), completed or cancelled (22023).
-- ROLLBACK: ROLLBACK-484-borrar-operacion-dinero-movido.sql
-- Assertion: supabase/staging/assertions/484_borrar-operacion-dinero-movido.sql
-- =====================================================================

CREATE OR REPLACE FUNCTION public.crm_eliminar_operacion(p_operation_id uuid, p_motivo text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_account_id    uuid;
  v_status_before text;
  v_motivo        text := coalesce(nullif(btrim(p_motivo), ''), 'Deleted from the panel');
BEGIN
  SELECT account_id, status INTO v_account_id, v_status_before
    FROM remittance_operations WHERE id = p_operation_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'operation not found' USING ERRCODE = 'P0002';
  END IF;
  IF NOT is_account_member(v_account_id, 'admin'::account_role_enum) THEN
    RAISE EXCEPTION 'only an owner or admin can delete an operation' USING ERRCODE = '42501';
  END IF;
  IF length(v_motivo) > 500 THEN
    RAISE EXCEPTION 'the reason must be at most 500 characters' USING ERRCODE = '22023';
  END IF;
  -- (484) Only a closed operation is refused now. A verified deposit or an
  -- operation already in transfer is deletable: the deposit and the EnZona
  -- attempt are never released, and the panel warns the operator first.
  IF v_status_before IN ('completed', 'cancelled') THEN
    RAISE EXCEPTION 'an operation that is % cannot be deleted', v_status_before USING ERRCODE = '22023';
  END IF;

  UPDATE remittance_operations SET status = 'cancelled' WHERE id = p_operation_id;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_operation_deleted', wacrm_current_actor(),
          v_motivo, jsonb_build_object('status', v_status_before), jsonb_build_object('status', 'cancelled'));

  RETURN jsonb_build_object('new_status', 'cancelled');
END $function$;

REVOKE ALL ON FUNCTION public.crm_eliminar_operacion(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_eliminar_operacion(uuid, text) TO authenticated, service_role;
