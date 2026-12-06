-- ROLLBACK 484 — restore crm_eliminar_operacion as migration 191 left it:
-- ready_to_transfer, transferring and any operation holding a consumed
-- deposit are refused again.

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
  -- (191) No typed reason any more: the fixed note above is audited unless one is given.
  IF length(v_motivo) > 500 THEN
    RAISE EXCEPTION 'the reason must be at most 500 characters' USING ERRCODE = '22023';
  END IF;
  IF v_status_before IN ('completed', 'cancelled', 'ready_to_transfer', 'transferring') THEN
    RAISE EXCEPTION 'an operation that is % cannot be deleted', v_status_before USING ERRCODE = '22023';
  END IF;
  IF EXISTS (SELECT 1 FROM depositos_mmg d
              WHERE d.operation_id = p_operation_id AND d.consumido_en IS NOT NULL AND d.anulado_en IS NULL) THEN
    RAISE EXCEPTION 'an operation with a verified deposit cannot be deleted' USING ERRCODE = '22023';
  END IF;

  UPDATE remittance_operations SET status = 'cancelled' WHERE id = p_operation_id;

  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_account_id, 'remittance_operations', p_operation_id, 'status', 'human_operation_deleted', wacrm_current_actor(),
          v_motivo, jsonb_build_object('status', v_status_before), jsonb_build_object('status', 'cancelled'));

  RETURN jsonb_build_object('new_status', 'cancelled');
END $function$;

REVOKE ALL ON FUNCTION public.crm_eliminar_operacion(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_eliminar_operacion(uuid, text) TO authenticated, service_role;
