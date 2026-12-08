-- ROLLBACK 437b -- order draft lifecycle: drop the closing trigger and the three
-- helpers. Nothing else is touched.

DROP TRIGGER IF EXISTS trg_borrador_cerrar ON public.remittance_operations;
DROP FUNCTION IF EXISTS public.trg_borrador_cerrar();
DROP FUNCTION IF EXISTS public._cerebro_borrador_abierto(uuid, boolean);
DROP FUNCTION IF EXISTS public._cerebro_borrador_tiene_deposito(uuid);
