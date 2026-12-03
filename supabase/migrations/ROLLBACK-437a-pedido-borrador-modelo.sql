-- ROLLBACK 437a -- order draft model: drop the mode helper, the config keys and the
-- four draft tables (children first). Nothing else is touched.

DROP FUNCTION IF EXISTS public._cerebro_borrador_modo(uuid);

DELETE FROM public.cerebro_config
 WHERE clave IN ('pedido_borrador_modo', 'pedido_borrador_canario', 'pedido_borrador_palabras_rol');

DROP TABLE IF EXISTS public.cerebro_borrador_evento;
DROP TABLE IF EXISTS public.cerebro_borrador_dato;
DROP TABLE IF EXISTS public.cerebro_borrador_parte;
DROP TABLE IF EXISTS public.cerebro_borrador;
