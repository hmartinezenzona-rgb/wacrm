-- 439c -- order draft D1 card pairing, with the later-card re-evaluation.
--
-- A phone whose role is card_contact (or undecided after the role signals) is
-- attached deterministically in message order, never by burst:
--   * _cerebro_borrador_cards(borrador): every card part with the arrival key
--     of its card datum, whether it still lacks a phone and whether it is
--     materialized or admin-locked.
--   * _cerebro_borrador_pareo_d1(borrador, dato): D1. A phone attaches to the
--     OLDEST card lacking a phone that arrived before it (or in the same
--     message); two cards from one vision reading are `doubtful` (tie). With no
--     earlier card it waits: exactly one card that arrives later attaches
--     `later_single` (provisional until materialized), two or more make it
--     `doubtful` (later_cards). A phone already on another card is refused with
--     `duplicate_phone_unconfirmed`; a confirmed datum or an admin-locked part is
--     never overwritten (`protected_recipient`).
--   * _cerebro_borrador_reevaluar_pendientes(borrador): re-runs D1 for loose and
--     provisional datums after every ingestion, so a burst and its split pieces
--     reach the same final draft. A provisional attachment that survives
--     materialization logs `later_card_after_materialization`.
--
-- Functions are SECURITY DEFINER with a fixed search_path and EXECUTE only for
-- service_role. They never create a part or an operation.
--
-- Rollback: ROLLBACK-439c-pedido-borrador-pareo.sql

CREATE OR REPLACE FUNCTION public._cerebro_borrador_cards(p_borrador uuid)
 RETURNS TABLE(parte_id uuid, card_ts timestamptz, card_ev bigint, card_orden integer,
               lacking_phone boolean, materialized boolean, locked boolean)
 LANGUAGE sql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT p.id,
         coalesce(min(coalesce(td.mensaje_ts, td.creado_at)), now()),
         coalesce((array_agg(coalesce(td.evento_id, -1) ORDER BY coalesce(td.mensaje_ts, td.creado_at), td.evento_id, td.orden))[1], -1),
         coalesce((array_agg(td.orden ORDER BY coalesce(td.mensaje_ts, td.creado_at), td.evento_id, td.orden))[1], 0),
         NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato c
                      WHERE c.parte_id = p.id AND c.campo = 'celular'
                        AND c.reemplazado_en IS NULL AND c.estado <> 'doubtful'),
         (p.operacion_id IS NOT NULL),
         coalesce(o.admin_locked_fields ? 'beneficiaries', false)
    FROM public.cerebro_borrador_parte p
    JOIN public.cerebro_borrador_dato td
      ON td.parte_id = p.id AND td.campo = 'tarjeta'
     AND td.reemplazado_en IS NULL AND td.estado <> 'doubtful'
    LEFT JOIN public.remittance_operations o ON o.id = p.operacion_id
   WHERE p.borrador_id = p_borrador AND p.estado = 'active'
     AND p.servicio IN ('cuban_card', 'clasica', 'tropical')
   GROUP BY p.id, p.operacion_id, o.admin_locked_fields;
$function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_cards(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_cards(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_pareo_d1(p_borrador uuid, p_dato bigint)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_d       public.cerebro_borrador_dato%ROWTYPE;
  v_conv    uuid;
  v_ts      timestamptz;
  v_ev      bigint;
  v_ord     int;
  v_c1      record;
  v_c2      record;
  v_later   int;
  v_parts   uuid[];
  v_att     int;
  v_dup     bigint;
  v_key     text;
BEGIN
  SELECT * INTO v_d FROM public.cerebro_borrador_dato WHERE id = p_dato;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'sin_dato'); END IF;
  IF v_d.campo <> 'celular' THEN RETURN jsonb_build_object('ok', false, 'reason', 'not_a_phone'); END IF;
  IF v_d.reemplazado_en IS NOT NULL THEN RETURN jsonb_build_object('ok', true, 'skipped', 'superseded'); END IF;
  IF v_d.estado = 'confirmed' THEN RETURN jsonb_build_object('ok', true, 'skipped', 'confirmed'); END IF;
  IF v_d.duplicado_confirmado THEN RETURN jsonb_build_object('ok', true, 'skipped', 'duplicate_confirmed'); END IF;
  IF v_d.duda_motivo = 'correction_hint' THEN RETURN jsonb_build_object('ok', true, 'pendiente', 'correction_hint'); END IF;

  SELECT b.conversation_id INTO v_conv FROM public.cerebro_borrador b WHERE b.id = p_borrador;
  v_ts := coalesce(v_d.mensaje_ts, v_d.creado_at);
  v_ev := coalesce(v_d.evento_id, -1);
  v_ord := coalesce(v_d.orden, 0);

  -- The same phone on a second card needs the customer's explicit confirmation.
  SELECT x.id INTO v_dup
    FROM public.cerebro_borrador_dato x
   WHERE x.borrador_id = p_borrador AND x.campo = 'celular' AND x.valor = v_d.valor
     AND x.parte_id IS NOT NULL AND x.id <> p_dato AND x.reemplazado_en IS NULL
     AND NOT x.duplicado_confirmado
   ORDER BY x.id LIMIT 1;
  IF v_dup IS NOT NULL THEN
    UPDATE public.cerebro_borrador_dato
       SET estado = 'doubtful', parte_id = NULL, pareo = NULL,
           duda_motivo = 'duplicate_phone_unconfirmed',
           candidatos = jsonb_build_array(jsonb_build_object('parte_id',
                          (SELECT parte_id FROM public.cerebro_borrador_dato WHERE id = v_dup)))
     WHERE id = p_dato;
    RETURN jsonb_build_object('ok', false, 'reason', 'duplicate_phone_unconfirmed');
  END IF;

  -- Oldest earlier (or same-message) card lacking a phone.
  SELECT * INTO v_c1
    FROM public._cerebro_borrador_cards(p_borrador) c
   WHERE c.lacking_phone
     AND (c.card_ts, c.card_ev) <= (v_ts, v_ev)
   ORDER BY c.card_ts, c.card_ev, c.card_orden
   LIMIT 1;
  IF v_c1.parte_id IS NOT NULL THEN
    IF v_c1.locked THEN
      RETURN jsonb_build_object('ok', false, 'reason', 'protected_recipient');
    END IF;
    SELECT * INTO v_c2
      FROM public._cerebro_borrador_cards(p_borrador) c
     WHERE c.lacking_phone
       AND (c.card_ts, c.card_ev) <= (v_ts, v_ev)
     ORDER BY c.card_ts, c.card_ev, c.card_orden
     OFFSET 1 LIMIT 1;
    IF v_c2.parte_id IS NOT NULL AND v_c2.card_ev = v_c1.card_ev THEN
      UPDATE public.cerebro_borrador_dato
         SET estado = 'doubtful', parte_id = NULL, pareo = NULL, duda_motivo = 'tie',
             candidatos = jsonb_build_array(jsonb_build_object('parte_id', v_c1.parte_id),
                                            jsonb_build_object('parte_id', v_c2.parte_id))
       WHERE id = p_dato;
      RETURN jsonb_build_object('doubtful', true, 'motivo', 'tie');
    END IF;
    UPDATE public.cerebro_borrador_dato
       SET parte_id = v_c1.parte_id, rol = 'card_contact', estado = 'given',
           pareo = CASE WHEN v_c1.card_ev = v_ev AND v_c1.card_ts = v_ts
                        THEN 'same_message' ELSE 'earlier_oldest' END
     WHERE id = p_dato;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_c1.parte_id,
      'pareo', CASE WHEN v_c1.card_ev = v_ev AND v_c1.card_ts = v_ts
                    THEN 'same_message' ELSE 'earlier_oldest' END);
  END IF;

  -- No earlier card. Cards that arrived later and still lack a phone; the
  -- provisional attachment (if any) counts as one of the later cards.
  SELECT count(*), array_agg(c.parte_id ORDER BY c.card_ts, c.card_ev, c.card_orden)
    INTO v_later, v_parts
    FROM public._cerebro_borrador_cards(p_borrador) c
   WHERE c.lacking_phone AND NOT c.locked
     AND (c.card_ts, c.card_ev) > (v_ts, v_ev);
  v_att := CASE WHEN v_d.parte_id IS NOT NULL THEN 1 ELSE 0 END;

  IF v_later + v_att >= 2 THEN
    IF v_d.parte_id IS NOT NULL AND EXISTS (
         SELECT 1 FROM public.cerebro_borrador_parte p
          WHERE p.id = v_d.parte_id AND p.operacion_id IS NOT NULL) THEN
      v_key := 'later_card_after_materialization:' || p_dato::text || ':' || v_d.parte_id::text;
      INSERT INTO public.cerebro_borrador_evento (conversation_id, borrador_id, clave, tipo, actor, entrada)
      VALUES (v_conv, p_borrador, v_key, 'signal', 'system',
              jsonb_build_object('motivo', 'later_card_after_materialization', 'dato', p_dato))
      ON CONFLICT (conversation_id, clave) DO NOTHING;
      RETURN jsonb_build_object('ok', true, 'kept', 'materialized');
    END IF;
    IF v_d.parte_id IS NOT NULL THEN
      v_parts := coalesce(v_parts, ARRAY[]::uuid[]) || v_d.parte_id;
    END IF;
    UPDATE public.cerebro_borrador_dato
       SET estado = 'doubtful', parte_id = NULL, pareo = NULL, duda_motivo = 'later_cards',
           candidatos = (SELECT jsonb_agg(jsonb_build_object('parte_id', x)) FROM unnest(v_parts) x)
     WHERE id = p_dato;
    RETURN jsonb_build_object('doubtful', true, 'motivo', 'later_cards');
  END IF;

  IF v_later = 1 THEN
    -- exactly one later card: attach provisionally
    UPDATE public.cerebro_borrador_dato
       SET parte_id = v_parts[1], rol = 'card_contact', estado = 'given', pareo = 'later_single'
     WHERE id = p_dato;
    RETURN jsonb_build_object('ok', true, 'parte_id', v_parts[1], 'pareo', 'later_single');
  END IF;

  IF v_att = 1 THEN
    RETURN jsonb_build_object('ok', true, 'kept', 'later_single');
  END IF;

  -- No card yet: hold it pending, shown as "dueno pendiente".
  RETURN jsonb_build_object('ok', true, 'pendiente', true);
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_pareo_d1(uuid, bigint) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_pareo_d1(uuid, bigint) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_reevaluar_pendientes(p_borrador uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_rec record;
  v_n int := 0;
BEGIN
  FOR v_rec IN
    SELECT d.id
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = p_borrador AND d.campo = 'celular'
       AND d.reemplazado_en IS NULL AND d.estado = 'given'
       AND (d.parte_id IS NULL OR d.pareo = 'later_single')
       AND (d.rol IS NULL OR d.rol = 'card_contact')
       AND (d.duda_motivo IS NULL
            OR d.duda_motivo NOT IN ('correction_hint', 'duplicate_phone_unconfirmed', 'tie', 'later_cards'))
     ORDER BY d.id
  LOOP
    PERFORM public._cerebro_borrador_pareo_d1(p_borrador, v_rec.id);
    v_n := v_n + 1;
  END LOOP;
  RETURN v_n;
END $function$;

REVOKE ALL ON FUNCTION public._cerebro_borrador_reevaluar_pendientes(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_reevaluar_pendientes(uuid) TO service_role;
