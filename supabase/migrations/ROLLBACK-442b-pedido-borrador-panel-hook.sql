-- Rollback for 442b: remove the deposit-verification trigger, its trigger
-- function and the materialization hook. The two panel functions restated in
-- 442a are restored by ROLLBACK-442a.
DROP TRIGGER IF EXISTS trg_borrador_deposito_verificado ON public.remittance_admin_audit;
DROP FUNCTION IF EXISTS public.trg_borrador_deposito_verificado();
DROP FUNCTION IF EXISTS public._cerebro_borrador_tras_verificacion(uuid, uuid);
