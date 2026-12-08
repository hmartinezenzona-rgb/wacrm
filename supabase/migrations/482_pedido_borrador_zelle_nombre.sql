-- 482 -- order draft: a Zelle part needs its holder name
-- (production canary 529de785, 2026-12-08).
--
-- Defect: the customer wrote "Juan Pérez" / "Roberto Carlos" next to the two
-- Zelle accounts, the extractor emitted no name, and the part was still
-- judged complete: _cerebro_borrador_parte_completa and
-- _cerebro_borrador_parte_datos_completos required only zelle_cuenta, so the
-- operation was written with two nameless Zelle recipients. The registrar_envio
-- contract always said Zelle = account AND name; the draft rules drifted from it.
--
-- Rule: a Zelle part is complete (materializable, and fillable by the deposit
-- remainder) only with a current, non-doubtful 'nombre'. A missing name now
-- appears in faltantes, so the agent asks for it instead of writing a
-- nameless recipient. Bodies are the live ones (staging = production md5
-- 19890e45 / a2e8161a); only the Zelle requirement changes.
--
-- Rollback: ROLLBACK-482-pedido-borrador-zelle-nombre.sql

CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_completa(p_parte uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p public.cerebro_borrador_parte%ROWTYPE;
  v_borrador uuid; v_serv text; v_faltan text[] := ARRAY[]::text[];
  v_campo text; v_req text[]; v_n_num int; v_uni int; v_tipo text; v_dudo boolean;
  v_rec record;
BEGIN
  SELECT * INTO v_p FROM public.cerebro_borrador_parte WHERE id = p_parte;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('completa', false, 'faltan', jsonb_build_array('parte'));
  END IF;
  v_borrador := v_p.borrador_id;
  v_serv := v_p.servicio;
  IF v_serv IS NULL THEN v_faltan := v_faltan || 'servicio'::text; END IF;
  IF v_p.monto_gyd IS NULL OR v_p.monto_gyd <= 0 THEN v_faltan := v_faltan || 'monto'::text; END IF;

  IF v_serv IS NOT NULL THEN
    v_req := CASE v_serv
               WHEN 'cuban_card' THEN ARRAY['tarjeta','celular']
               WHEN 'clasica' THEN ARRAY['tarjeta','celular']
               WHEN 'tropical' THEN ARRAY['tarjeta','celular']
               WHEN 'zelle' THEN ARRAY['zelle_cuenta','nombre']   -- (482) the holder name
               WHEN 'efectivo_usd' THEN ARRAY['celular','direccion']
               WHEN 'mexico' THEN ARRAY['tipo_mexico']
               WHEN 'recarga' THEN ARRAY[]::text[]
               WHEN 'saldo' THEN ARRAY[]::text[]
               WHEN 'combo' THEN ARRAY['nombre','celular']   -- (445a) a combo needs its recipient
               WHEN 'visa' THEN ARRAY[]::text[]
               ELSE ARRAY[]::text[] END;
    FOREACH v_campo IN ARRAY v_req LOOP
      IF NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                      WHERE d.parte_id = p_parte AND d.campo = v_campo
                        AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_dudo := EXISTS (
          SELECT 1 FROM public.cerebro_borrador_dato d
           WHERE d.borrador_id = v_borrador AND d.campo = v_campo
             AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
             AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                          WHERE c ->> 'parte_id' = p_parte::text));
        v_faltan := v_faltan || (CASE WHEN v_dudo THEN v_campo || ' (en duda)' ELSE v_campo END)::text;
      END IF;
    END LOOP;

    -- mexico: a cuenta also needs its CLABE
    IF v_serv = 'mexico' THEN
      SELECT lower(btrim(d.valor)) INTO v_tipo
        FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'tipo_mexico'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
       ORDER BY d.id DESC LIMIT 1;
      IF v_tipo = 'cuenta' AND NOT EXISTS (
            SELECT 1 FROM public.cerebro_borrador_dato d
             WHERE d.parte_id = p_parte AND d.campo = 'clabe'
               AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'clabe'::text;
      END IF;
    END IF;

    -- recarga / saldo: their numbers and no card
    IF v_serv IN ('recarga', 'saldo') THEN
      IF EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                  WHERE d.parte_id = p_parte AND d.campo = 'tarjeta'
                    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
        v_faltan := v_faltan || 'tarjeta (no aplica)'::text;
      END IF;
      SELECT count(*) INTO v_n_num FROM public.cerebro_borrador_dato d
       WHERE d.parte_id = p_parte AND d.campo = 'numero_recarga'
         AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
      v_dudo := EXISTS (
        SELECT 1 FROM public.cerebro_borrador_dato d
         WHERE d.borrador_id = v_borrador AND d.campo = 'numero_recarga'
           AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
           AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                        WHERE c ->> 'parte_id' = p_parte::text));
      IF v_serv = 'saldo' THEN
        -- (467) a saldo part needs at least one mobile; it always accepts more.
        IF v_n_num < 1 THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      ELSE
        v_uni := greatest(1, coalesce(public.cerebro_recarga_unidades(v_p.monto_gyd), 1));
        IF v_n_num < v_uni THEN
          v_faltan := v_faltan || (CASE WHEN v_dudo THEN 'numero_recarga (en duda)' ELSE 'numero_recarga' END)::text;
        END IF;
      END IF;
    END IF;
  END IF;

  -- any current doubtful datum of the draft that names this part blocks it
  FOR v_rec IN
    SELECT DISTINCT d.campo
      FROM public.cerebro_borrador_dato d
     WHERE d.borrador_id = v_borrador AND d.estado = 'doubtful' AND d.reemplazado_en IS NULL
       AND EXISTS (SELECT 1 FROM jsonb_array_elements(coalesce(d.candidatos, '[]'::jsonb)) c
                    WHERE c ->> 'parte_id' = p_parte::text)
  LOOP
    IF NOT EXISTS (SELECT 1 FROM unnest(v_faltan) f WHERE f = v_rec.campo OR f LIKE v_rec.campo || ' %') THEN
      v_faltan := v_faltan || ('en duda: ' || v_rec.campo)::text;
    END IF;
  END LOOP;

  RETURN jsonb_build_object('completa', cardinality(v_faltan) = 0, 'faltan', to_jsonb(v_faltan));
END $function$;
REVOKE ALL ON FUNCTION public._cerebro_borrador_parte_completa(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_parte_completa(uuid) TO service_role;

CREATE OR REPLACE FUNCTION public._cerebro_borrador_parte_datos_completos(p_parte uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_p public.cerebro_borrador_parte%ROWTYPE;
  v_req text[]; v_campo text; v_n int; v_tipo text;
BEGIN
  SELECT * INTO v_p FROM public.cerebro_borrador_parte WHERE id = p_parte;
  IF NOT FOUND OR v_p.servicio IS NULL THEN
    RETURN false;
  END IF;
  v_req := CASE v_p.servicio
             WHEN 'cuban_card' THEN ARRAY['tarjeta','celular']
             WHEN 'clasica' THEN ARRAY['tarjeta','celular']
             WHEN 'tropical' THEN ARRAY['tarjeta','celular']
             WHEN 'zelle' THEN ARRAY['zelle_cuenta','nombre']   -- (482) the holder name
             WHEN 'efectivo_usd' THEN ARRAY['celular','direccion']
             WHEN 'mexico' THEN ARRAY['tipo_mexico']
             ELSE ARRAY[]::text[] END;
  FOREACH v_campo IN ARRAY v_req LOOP
    IF NOT EXISTS (SELECT 1 FROM public.cerebro_borrador_dato d
                    WHERE d.parte_id = p_parte AND d.campo = v_campo
                      AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
      RETURN false;
    END IF;
  END LOOP;
  IF v_p.servicio = 'mexico' THEN
    SELECT lower(btrim(d.valor)) INTO v_tipo
      FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = p_parte AND d.campo = 'tipo_mexico'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful'
     ORDER BY d.id DESC LIMIT 1;
    IF v_tipo = 'cuenta' AND NOT EXISTS (
          SELECT 1 FROM public.cerebro_borrador_dato d
           WHERE d.parte_id = p_parte AND d.campo = 'clabe'
             AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful') THEN
      RETURN false;
    END IF;
  END IF;
  IF v_p.servicio IN ('recarga', 'saldo') THEN
    SELECT count(*) INTO v_n
      FROM public.cerebro_borrador_dato d
     WHERE d.parte_id = p_parte AND d.campo = 'numero_recarga'
       AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
    IF v_n < 1 THEN
      RETURN false;
    END IF;
  END IF;
  RETURN true;
END $function$;
REVOKE ALL ON FUNCTION public._cerebro_borrador_parte_datos_completos(uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._cerebro_borrador_parte_datos_completos(uuid) TO service_role;
