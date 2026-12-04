-- ROLLBACK of 450_enzona_payouts.sql: drops the crm_enzona_* functions, the helper and enzona_transfer_attempts, removes the EnZona
-- link columns from cup_cards / usd_cards and restores the previous remittance_admin_audit_action_chk (live staging 2026-12-04).
-- Audit rows written by the four new actions are deleted (the constraint cannot be restored while they exist); the attempts they
-- describe disappear with the table. EnZona links and attempts already stored are lost. No BEGIN/COMMIT.

DROP FUNCTION IF EXISTS public.crm_enzona_preparar_intento(uuid, uuid);
DROP FUNCTION IF EXISTS public.crm_enzona_registrar_resultado(uuid, text, text, text);
DROP FUNCTION IF EXISTS public.crm_enzona_registrar_captura(uuid, text, text);
DROP FUNCTION IF EXISTS public.crm_enzona_vincular_tarjeta(text, uuid, text, text);
DROP FUNCTION IF EXISTS public.enzona_intento_json(enzona_transfer_attempts, text, text, text);
DROP TABLE IF EXISTS public.enzona_transfer_attempts;

DROP INDEX IF EXISTS public.cup_cards_enzona_uuid_uidx;
DROP INDEX IF EXISTS public.usd_cards_enzona_uuid_uidx;
ALTER TABLE public.cup_cards DROP COLUMN IF EXISTS enzona_account, DROP COLUMN IF EXISTS enzona_card_uuid;
ALTER TABLE public.usd_cards DROP COLUMN IF EXISTS enzona_account, DROP COLUMN IF EXISTS enzona_card_uuid;

DELETE FROM public.remittance_admin_audit
 WHERE action IN ('human_enzona_prepare', 'human_enzona_result', 'human_enzona_capture', 'human_enzona_card_link');
ALTER TABLE public.remittance_admin_audit DROP CONSTRAINT IF EXISTS remittance_admin_audit_action_chk;
ALTER TABLE public.remittance_admin_audit ADD CONSTRAINT remittance_admin_audit_action_chk CHECK (action = ANY (ARRAY[
  'automation_write_suppressed'::text, 'automation_completion_suppressed'::text, 'automation_revert_suppressed'::text,
  'human_correction'::text, 'human_reassignment'::text, 'human_deposit_verification'::text, 'human_forced_verification'::text,
  'human_delivery'::text, 'calculator_feed_failed'::text, 'calculator_pending_resolved'::text, 'human_beneficiary_added'::text,
  'automation_reparto_registered'::text, 'human_calculator_correction'::text, 'automation_cash_delivery_data_registered'::text,
  'automation_late_deposit_verification'::text, 'human_manual_close'::text, 'human_operation_deleted'::text,
  'automation_recharge_numbers_registered'::text, 'automation_combo_recipient_registered'::text, 'human_combo_cost_set'::text,
  'automation_visa_registered'::text, 'human_calculator_entry_deleted'::text, 'human_calculator_manual_added'::text,
  'automation_service_change'::text, 'automation_mixed_split'::text, 'agent_service_change'::text,
  'agent_mexico_recipient_registered'::text, 'agent_amount_change'::text, 'agent_operation_cancel'::text,
  'agent_operation_merge'::text, 'agent_recharge_number_removed'::text, 'agent_beneficiary_corrected'::text,
  'agent_deposit_move'::text, 'human_beneficiary_removed'::text, 'human_operation_created'::text, 'human_status_change'::text,
  'human_deposit_move'::text, 'human_deposit_release'::text, 'human_receipt_attached'::text, 'human_closed_operation_edit'::text,
  'migration_reseller_tag_added'::text, 'human_reseller_counter_reset'::text, 'human_reseller_adjustment'::text,
  'human_reseller_tag_added'::text, 'human_reseller_tag_removed'::text
]));
