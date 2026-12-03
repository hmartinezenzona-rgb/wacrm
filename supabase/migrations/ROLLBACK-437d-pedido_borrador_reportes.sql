-- ROLLBACK 437d -- order draft failure logger and reports: drop the three
-- functions and restore the notifications type CHECK without the new value.

DROP FUNCTION IF EXISTS public.cerebro_borrador_salud(timestamptz);
DROP FUNCTION IF EXISTS public.cerebro_borrador_comparar(timestamptz);
DROP FUNCTION IF EXISTS public.cerebro_borrador_registrar_fallo(uuid, text, text, text, boolean);

ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check
  CHECK (type = ANY (ARRAY[
    'conversation_assigned','deal_incidencia','mensaje_fallido','promo_etecsa','chat_atascado',
    'ingesta_caida','deposito_sin_cruzar','mensaje_perdido','envio_incompleto','pide_mlc',
    'envio_sin_beneficiario','remesa_abierta_vieja','entrega_efectivo_lista','coherencia_servicio',
    'inventario_cup','resumen_diario']::text[]));
