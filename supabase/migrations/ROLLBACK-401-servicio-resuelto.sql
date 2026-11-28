-- ROLLBACK for 401_servicio_resuelto.sql.
-- Drops the new state, producer, reader, gate and consumer, and restores the live
-- cerebro_limpiar_servicio_declarado body (277, without the resolved row delete).

DROP FUNCTION IF EXISTS public.cerebro_servicio_consumir(uuid, bigint);
DROP FUNCTION IF EXISTS public._cerebro_servicio_verificar(uuid, text, text[], bigint);
DROP FUNCTION IF EXISTS public.cerebro_servicio_estado(uuid);
DROP FUNCTION IF EXISTS public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text);

CREATE OR REPLACE FUNCTION public.cerebro_limpiar_servicio_declarado()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  IF NEW.status IN ('completed', 'cancelled') AND OLD.status IS DISTINCT FROM NEW.status
     AND NEW.conversation_id IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM remittance_operations o
                      WHERE o.conversation_id = NEW.conversation_id AND o.id <> NEW.id
                        AND o.status NOT IN ('completed', 'cancelled')) THEN
    DELETE FROM public.cerebro_servicio_declarado WHERE conversation_id = NEW.conversation_id;
    DELETE FROM public.cerebro_reparto_planeado WHERE conversation_id = NEW.conversation_id;
  END IF;
  RETURN NULL;
END $function$;

DROP TABLE IF EXISTS public.cerebro_servicio_resuelto;
