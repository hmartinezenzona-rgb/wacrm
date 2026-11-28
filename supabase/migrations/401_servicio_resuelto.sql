-- =====================================================================
-- 401 -- service resolution: one persisted, versioned state and one gate
--
-- odd/tasks/service-resolution.md. The pure resolver (265/344) already merges the
-- five sources of intent, but every writer re-resolves on its own. This migration
-- persists the resolver's output once per conversation, with a monotonic version,
-- and adds the gate every writer will call (integration is 402).
--
--   cerebro_servicio_resuelto      one row per conversation: servicio, intencion,
--                                  partes, duda, origen, ejecucion, version,
--                                  resuelto_at, consumido_en.
--   cerebro_resolver_servicio_fijar(conv, declarado, intencion, monto, exec)
--                                  VOLATILE, advisory lock, calls the pure
--                                  resolver, upserts and bumps version; fail-open
--                                  (never overwrites a good state with an error).
--   cerebro_servicio_estado(conv)  read-only state; {version:0,...} when absent.
--   _cerebro_servicio_verificar(conv, servicio, partes, version)
--                                  bootstrap when no state and no open op; a doubt
--                                  blocks; a mixed resolution accepts only its
--                                  persisted parts; otherwise the service must
--                                  equal the persisted one.
--   cerebro_servicio_consumir(conv, version)
--                                  marks the exact state as consumed once.
--   cerebro_limpiar_servicio_declarado
--                                  live 277 body plus the resolved row delete.
--
-- Guarded by supabase/staging/assertions/servicio-resuelto.sql.
-- Rollback: ROLLBACK-401-servicio-resuelto.sql
-- =====================================================================

CREATE TABLE public.cerebro_servicio_resuelto (
  conversation_id uuid PRIMARY KEY REFERENCES public.conversations (id) ON DELETE CASCADE,
  servicio   text CHECK (servicio IS NULL OR servicio IN (
               'remesa', 'cuban_card', 'clasica', 'tropical', 'zelle', 'efectivo_usd',
               'recarga', 'saldo', 'combo', 'visa', 'mexico')),
  intencion  text NOT NULL DEFAULT 'cambiar' CHECK (intencion IN ('cambiar', 'agregar')),
  partes     jsonb NOT NULL DEFAULT '[]'::jsonb CHECK (jsonb_typeof(partes) = 'array'),
  duda       jsonb,
  origen     text NOT NULL DEFAULT 'automation:resolver',
  ejecucion  text,
  version    bigint NOT NULL DEFAULT 1 CHECK (version > 0),
  resuelto_at   timestamptz NOT NULL DEFAULT now(),
  consumido_en  timestamptz
);

ALTER TABLE public.cerebro_servicio_resuelto ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.cerebro_servicio_resuelto FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.cerebro_servicio_resuelto TO service_role;

CREATE OR REPLACE FUNCTION public.cerebro_resolver_servicio_fijar(
  p_conv uuid,
  p_declarado text DEFAULT NULL,
  p_intencion text DEFAULT NULL,
  p_monto numeric DEFAULT NULL,
  p_exec text DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_r        jsonb;
  v_latest   bigint;
  v_ver      bigint;
  v_servicio text;
  v_intencion text;
  v_partes   jsonb;
  v_duda     jsonb;
  v_origen   text;
  v_motivo   text;
  v_bloqueado boolean;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('version', 0, 'guardado', false, 'motivo', 'sin_conversacion');
  END IF;

  PERFORM pg_advisory_xact_lock(hashtextextended('cerebro_servicio:' || p_conv::text, 0));

  SELECT coalesce(max(r.version), 0) INTO v_latest
    FROM public.cerebro_servicio_resuelto r
   WHERE r.conversation_id = p_conv;

  v_r := public.cerebro_resolver_servicio(p_conv, p_declarado, p_intencion, p_monto, now());
  v_motivo := coalesce(v_r ->> 'motivo', '');

  IF v_motivo = 'error' THEN
    RETURN v_r || jsonb_build_object(
      'resolucion', v_r,
      'resolver_version', coalesce((v_r ->> 'version')::int, 2),
      'version', v_latest,
      'guardado', false);
  END IF;

  v_servicio := nullif(v_r ->> 'servicio', '');
  v_intencion := CASE WHEN lower(coalesce(p_intencion, '')) = 'agregar'
                      THEN 'agregar' ELSE 'cambiar' END;

  v_partes := CASE
    WHEN v_r ->> 'accion' = 'mixto' THEN coalesce(v_r -> 'adicionales', '[]'::jsonb)
    WHEN v_r ->> 'accion' = 'aparte' THEN coalesce(
      nullif(v_r -> 'adicionales', 'null'::jsonb),
      jsonb_build_array(jsonb_build_object(
        'servicio', coalesce(nullif(v_r ->> 'convertir_a', ''), v_servicio),
        'monto_gyd', v_r -> 'minimo_gyd',
        'aparte', true)))
    ELSE '[]'::jsonb
  END;
  IF v_partes IS NULL OR jsonb_typeof(v_partes) <> 'array' THEN
    v_partes := '[]'::jsonb;
  END IF;

  v_bloqueado := NOT coalesce((v_r ->> 'permitido')::boolean, false)
    AND v_motivo IN (
      'grupo_mixto', 'depositos_separados', 'varias_operaciones', 'bloqueada',
      'estado_no_permite', 'recarga_sin_promo', 'deposito_bajo_minimo',
      'servicio_invalido', 'intencion_invalida', 'error');
  v_duda := CASE WHEN v_bloqueado THEN jsonb_build_object(
      'motivo', v_motivo,
      'mensaje', v_r ->> 'mensaje',
      'minimo_gyd', v_r -> 'minimo_gyd',
      'faltante_gyd', v_r -> 'faltante_gyd')
    ELSE NULL END;

  v_origen := coalesce(nullif(btrim(public.wacrm_current_actor()), ''),
                       'automation:resolver');

  INSERT INTO public.cerebro_servicio_resuelto
    (conversation_id, servicio, intencion, partes, duda, origen, ejecucion, version)
  VALUES (p_conv, v_servicio, v_intencion, v_partes, v_duda, v_origen, p_exec, 1)
  ON CONFLICT (conversation_id) DO UPDATE
    SET servicio     = EXCLUDED.servicio,
        intencion    = EXCLUDED.intencion,
        partes       = EXCLUDED.partes,
        duda         = EXCLUDED.duda,
        origen       = EXCLUDED.origen,
        ejecucion    = EXCLUDED.ejecucion,
        version      = public.cerebro_servicio_resuelto.version + 1,
        resuelto_at  = now(),
        consumido_en = NULL
  RETURNING version INTO v_ver;

  RETURN v_r || jsonb_build_object(
    'resolucion', v_r,
    'resolver_version', coalesce((v_r ->> 'version')::int, 2),
    'version', v_ver,
    'intencion', v_intencion,
    'partes', v_partes,
    'duda', v_duda,
    'origen', v_origen,
    'ejecucion', p_exec,
    'guardado', true);
EXCEPTION WHEN OTHERS THEN
  RETURN jsonb_build_object(
    'version', coalesce(v_latest, 0),
    'guardado', false,
    'motivo', 'error',
    'sqlstate', SQLSTATE,
    'detalle', SQLERRM);
END
$function$;

CREATE OR REPLACE FUNCTION public.cerebro_servicio_estado(p_conv uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT coalesce(
    (SELECT jsonb_build_object(
       'version', r.version,
       'servicio', r.servicio,
       'intencion', r.intencion,
       'partes', r.partes,
       'duda', r.duda,
       'origen', r.origen,
       'ejecucion', r.ejecucion,
       'resuelto_at', r.resuelto_at,
       'consumido_en', r.consumido_en)
       FROM public.cerebro_servicio_resuelto r
      WHERE r.conversation_id = p_conv),
    jsonb_build_object(
      'version', 0, 'servicio', NULL, 'intencion', 'cambiar',
      'partes', '[]'::jsonb, 'duda', NULL, 'origen', NULL,
      'ejecucion', NULL, 'resuelto_at', NULL, 'consumido_en', NULL));
$function$;

CREATE OR REPLACE FUNCTION public._cerebro_servicio_verificar(
  p_conv uuid,
  p_servicio text,
  p_partes text[] DEFAULT NULL,
  p_version bigint DEFAULT NULL)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_e        jsonb;
  v_v        bigint;
  v_serv     text;
  v_duda     jsonb;
  v_partes   jsonb;
  v_abiertas int;
  v_es_parte boolean;
BEGIN
  v_e := public.cerebro_servicio_estado(p_conv);
  v_v := coalesce((v_e ->> 'version')::bigint, 0);
  v_serv := nullif(v_e ->> 'servicio', '');
  v_duda := v_e -> 'duda';
  v_partes := coalesce(v_e -> 'partes', '[]'::jsonb);

  SELECT count(*) INTO v_abiertas
    FROM public.remittance_operations o
   WHERE o.conversation_id = p_conv
     AND o.status NOT IN ('completed', 'cancelled');

  IF v_v = 0 AND v_abiertas = 0 THEN
    RETURN jsonb_build_object('ok', true, 'bootstrap', true, 'motivo', NULL, 'version', v_v);
  END IF;

  IF v_duda IS NOT NULL AND v_duda <> 'null'::jsonb THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'declaracion_pendiente', 'version', v_v);
  END IF;

  IF p_version IS NOT NULL AND p_version <> v_v THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'version_obsoleta', 'version', v_v);
  END IF;

  IF p_partes IS NOT NULL AND jsonb_array_length(v_partes) > 0 THEN
    SELECT EXISTS (
      SELECT 1 FROM jsonb_array_elements(v_partes) e
       WHERE e ->> 'servicio' = p_servicio) INTO v_es_parte;
    IF NOT coalesce(v_es_parte, false) THEN
      RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                                'motivo', 'servicio_distinto', 'version', v_v);
    END IF;
    RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
  END IF;

  IF p_servicio IS NOT NULL AND v_serv IS NOT NULL AND p_servicio <> v_serv THEN
    RETURN jsonb_build_object('ok', false, 'bootstrap', false,
                              'motivo', 'servicio_distinto', 'version', v_v);
  END IF;

  RETURN jsonb_build_object('ok', true, 'bootstrap', false, 'motivo', NULL, 'version', v_v);
END
$function$;

CREATE OR REPLACE FUNCTION public.cerebro_servicio_consumir(p_conv uuid, p_version bigint)
 RETURNS boolean
 LANGUAGE plpgsql
 VOLATILE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_ok boolean;
BEGIN
  UPDATE public.cerebro_servicio_resuelto
     SET consumido_en = now()
   WHERE conversation_id = p_conv
     AND version = p_version
     AND consumido_en IS NULL
  RETURNING true INTO v_ok;
  RETURN coalesce(v_ok, false);
END
$function$;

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
    DELETE FROM public.cerebro_servicio_resuelto WHERE conversation_id = NEW.conversation_id;
  END IF;
  RETURN NULL;
END $function$;

REVOKE ALL ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_resolver_servicio_fijar(uuid, text, text, numeric, text)
  TO service_role;

REVOKE ALL ON FUNCTION public.cerebro_servicio_estado(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_servicio_estado(uuid) TO service_role;

REVOKE ALL ON FUNCTION public._cerebro_servicio_verificar(uuid, text, text[], bigint)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_servicio_verificar(uuid, text, text[], bigint)
  TO service_role;

REVOKE ALL ON FUNCTION public.cerebro_servicio_consumir(uuid, bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.cerebro_servicio_consumir(uuid, bigint) TO service_role;
