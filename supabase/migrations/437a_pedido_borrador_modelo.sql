-- 437a -- order draft model: tables, indexes, RLS/grants, mode flag and vocabulary.
--
-- The draft is the single source of truth of a customer request (change
-- pedido-borrador, F1). This slice creates its storage and the mode switch:
--   * cerebro_borrador            one row per draft; one OPEN per conversation
--   * cerebro_borrador_parte      ordered parts (service, amount, position, state)
--   * cerebro_borrador_dato       one row per datum version (state, role, provenance)
--   * cerebro_borrador_evento     append-only edit log with a per-conversation key
-- plus cerebro_config keys pedido_borrador_modo / _canario / _palabras_rol and
-- _cerebro_borrador_modo(conv). All functions are SECURITY DEFINER with a fixed
-- search_path and EXECUTE only for service_role; the tables are RLS-on without
-- policies and are reachable only by service_role.

CREATE TABLE public.cerebro_borrador (
  id               uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  conversation_id  uuid NOT NULL REFERENCES public.conversations (id) ON DELETE CASCADE,
  estado           text NOT NULL DEFAULT 'open' CHECK (estado IN ('open', 'closed')),
  motivo_cierre    text CHECK (motivo_cierre IN ('completed', 'cancelled', 'expired')),
  total_gyd        numeric CHECK (total_gyd IS NULL OR total_gyd > 0),
  total_original   numeric, total_moneda text CHECK (total_moneda IN ('GYD','CUP','USD')),
  total_tasa       numeric, total_evento_id bigint,
  ultima_parte_id  uuid,
  version          bigint NOT NULL DEFAULT 1 CHECK (version > 0),
  creado_at        timestamptz NOT NULL DEFAULT now(),
  actividad_at     timestamptz NOT NULL DEFAULT now(),
  cerrado_at       timestamptz,
  CHECK ((estado = 'closed') = (cerrado_at IS NOT NULL AND motivo_cierre IS NOT NULL))
);
CREATE UNIQUE INDEX cerebro_borrador_uno_abierto ON public.cerebro_borrador (conversation_id) WHERE estado = 'open';

CREATE TABLE public.cerebro_borrador_parte (
  id                uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  borrador_id       uuid NOT NULL REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  posicion          int  NOT NULL CHECK (posicion > 0),          -- display order, never reused
  servicio          text CHECK (servicio IS NULL OR servicio IN ('cuban_card','clasica','tropical','zelle','efectivo_usd',
                                                                  'recarga','saldo','combo','visa','mexico')),
  personas          int  NOT NULL DEFAULT 1 CHECK (personas > 0),  -- combo/visa minimum
  monto_gyd         numeric CHECK (monto_gyd IS NULL OR monto_gyd > 0),
  monto_original    numeric, moneda_original text CHECK (moneda_original IN ('GYD','CUP','USD')),
  tasa              numeric, tasa_at timestamptz,
  monto_origen      text CHECK (monto_origen IN ('customer','quote','total')),
  monto_evento_id   bigint,
  estado            text NOT NULL DEFAULT 'active' CHECK (estado IN ('active', 'removed')),
  operacion_id      uuid REFERENCES public.remittance_operations (id) ON DELETE SET NULL,
  beneficiario_block int, huella text, materializada_at timestamptz,
  creada_at timestamptz NOT NULL DEFAULT now(), actualizada_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (borrador_id, posicion)
);

CREATE TABLE public.cerebro_borrador_dato (
  id                  bigserial PRIMARY KEY,
  borrador_id         uuid NOT NULL REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  parte_id            uuid REFERENCES public.cerebro_borrador_parte (id) ON DELETE CASCADE,  -- NULL = loose
  campo               text NOT NULL CHECK (campo IN ('tarjeta','celular','nombre','zelle_cuenta','zelle_nombre',
                                                     'clabe','banco','direccion','tipo_mexico','numero_recarga','monto')),
  valor               text NOT NULL,                  -- normalized
  estado              text NOT NULL CHECK (estado IN ('given', 'confirmed', 'doubtful')),
  rol                 text CHECK (rol IN ('card_contact','recarga_target','saldo_target')),  -- numbers only
  pareo               text CHECK (pareo IN ('same_message','earlier_oldest','later_single','role','edit')),
  candidatos          jsonb,                          -- doubtful: [{parte_id}|{rol}|{lectura}]
  duda_motivo         text,                           -- e.g. later_cards, tie, role_conflict, amount_readings
  origen              text NOT NULL CHECK (origen IN ('text', 'vision', 'audio', 'agent', 'human')),
  evento_id bigint, wamid text, mensaje_ts timestamptz, orden int NOT NULL DEFAULT 0,
  duplicado_confirmado boolean NOT NULL DEFAULT false,
  confirmacion_evento_id bigint,                      -- customer message that confirmed a duplicate
  reemplazado_en timestamptz, reemplazado_por bigint REFERENCES public.cerebro_borrador_dato (id),
  creado_at timestamptz NOT NULL DEFAULT now(),
  CHECK (estado <> 'doubtful' OR parte_id IS NULL),
  CHECK (NOT duplicado_confirmado OR confirmacion_evento_id IS NOT NULL)
);
CREATE UNIQUE INDEX cerebro_borrador_dato_actual ON public.cerebro_borrador_dato (parte_id, campo)
  WHERE reemplazado_en IS NULL AND parte_id IS NOT NULL AND campo <> 'numero_recarga';
CREATE UNIQUE INDEX cerebro_borrador_celular_unico ON public.cerebro_borrador_dato (borrador_id, valor)
  WHERE campo = 'celular' AND reemplazado_en IS NULL AND parte_id IS NOT NULL AND NOT duplicado_confirmado;

CREATE TABLE public.cerebro_borrador_evento (
  id bigserial PRIMARY KEY, conversation_id uuid NOT NULL,
  borrador_id uuid REFERENCES public.cerebro_borrador (id) ON DELETE CASCADE,
  clave text NOT NULL,
  tipo text NOT NULL CHECK (tipo IN ('ingest','edit','materialize','close','expire','shadow','failure','signal')),
  actor text NOT NULL, ejecucion text, entrada jsonb NOT NULL, resultado jsonb,
  creado_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (conversation_id, clave)
);

-- Access: RLS on, no policies; anon/authenticated denied; service_role DML.
-- The edit log is append-only for service_role (SELECT/INSERT only).
ALTER TABLE public.cerebro_borrador ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cerebro_borrador_parte ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cerebro_borrador_dato ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.cerebro_borrador_evento ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.cerebro_borrador, public.cerebro_borrador_parte,
              public.cerebro_borrador_dato, public.cerebro_borrador_evento
  FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE
  ON public.cerebro_borrador, public.cerebro_borrador_parte, public.cerebro_borrador_dato
  TO service_role;
-- Supabase's default privileges give service_role ALL on new tables; strip the
-- UPDATE/DELETE the edit log must not have, then grant only SELECT/INSERT.
REVOKE UPDATE, DELETE ON public.cerebro_borrador_evento FROM service_role;
GRANT SELECT, INSERT ON public.cerebro_borrador_evento TO service_role;

REVOKE ALL ON SEQUENCE public.cerebro_borrador_dato_id_seq, public.cerebro_borrador_evento_id_seq
  FROM PUBLIC, anon, authenticated;
GRANT USAGE, SELECT ON SEQUENCE public.cerebro_borrador_dato_id_seq, public.cerebro_borrador_evento_id_seq
  TO service_role;

-- Mode and role vocabulary are data: flipping the mode is one audited UPDATE.
INSERT INTO public.cerebro_config (clave, valor, descripcion) VALUES
  ('pedido_borrador_modo', 'off',
   'Modo del pedido en borrador: off | sombra | activo. off restaura el camino legado.'),
  ('pedido_borrador_canario', '',
   'Conversaciones (uuid separados por comas) en activo mientras el modo global es sombra.'),
  ('pedido_borrador_palabras_rol',
   '{"recarga": "recarga_target", "promo": "recarga_target", "para recargar": "recarga_target", "saldo": "saldo_target", "tarjeta": "card_contact", "telefono de la tarjeta": "card_contact", "beneficiario": "card_contact"}',
   'Vocabulario de palabras que asignan rol a un numero suelto (jsonb palabra -> rol).')
ON CONFLICT (clave) DO NOTHING;

-- (437a) The mode for one conversation: canary -> activo; else the global value;
-- default off. A canary entry cannot switch anything on while the global mode is off.
CREATE OR REPLACE FUNCTION public._cerebro_borrador_modo(p_conv uuid)
 RETURNS text
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH cfg AS (
    SELECT coalesce(nullif(lower(btrim(cerebro_config_get('pedido_borrador_modo'))), ''), 'off') AS global,
           coalesce(cerebro_config_get('pedido_borrador_canario'), '') AS canario
  )
  SELECT CASE
           WHEN cfg.global = 'off' THEN 'off'
           WHEN p_conv IS NOT NULL
                AND EXISTS (
                      SELECT 1 FROM unnest(string_to_array(cfg.canario, ',')) x
                       WHERE btrim(x) <> '' AND lower(btrim(x)) = lower(p_conv::text))
             THEN 'activo'
           ELSE cfg.global
         END
    FROM cfg;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_modo(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_modo(uuid) TO service_role;
