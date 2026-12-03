-- 441c -- order draft materialization, part 3: the public single writer and its
-- draft wiring.
--
-- `cerebro_registrar_envio` keeps its signature. In mode `off`/`sombra` it is the
-- 436 function: the model's plan is passed to `_cerebro_escribir_envio`, so the
-- behaviour (and the written rows) are identical to before. In mode `activo` it
-- reads the DRAFT (never the plan), materializes only when a deposit is verified,
-- is idempotent by the part fingerprint and reports `unchanged` / `waiting_deposit`
-- / `written`.
--
-- The single-writer marker (`cerebro.escritor_borrador`, transaction-local) is set
-- around the writer call and cleared before returning (D-2). The draft stamping
-- (`operacion_id`, `beneficiario_block`, `huella`, `materializada_at`) happens after
-- the write, here, so the extracted 441b body stays the 436 body. The ingest wiring
-- (D-3) lives in 439d and is asserted in the WU5 assertion, not redefined here.

CREATE OR REPLACE FUNCTION public.cerebro_registrar_envio(p_conv uuid, p_plan jsonb, p_actor text DEFAULT 'agent:registrar_envio'::text, p_exec text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_modo          text;
  v_actor         text := coalesce(nullif(btrim(p_actor), ''), 'agent:registrar_envio');
  v_parte         jsonb;
  v_nuevas        jsonb := '[]'::jsonb;
  v_dep           jsonb;
  v_res           jsonb;
  v_partes        jsonb;
  v_plan_ign      boolean := false;
  v_todas         boolean := true;
  v_stored        text;
  v_op            uuid;
  v_block         int;
  v_serv          text;
  v_tarjeta       text;
  v_cel           text;
  v_zelle         text;
  v_resultado     text;
  v_cant          int := 0;
BEGIN
  IF p_conv IS NULL THEN
    RETURN jsonb_build_object('ok', false, 'motivo', 'sin_conversacion');
  END IF;

  v_modo := public._cerebro_borrador_modo(p_conv);

  -- `off` / `sombra`: exactly the 436 body, plan included.
  IF v_modo IS DISTINCT FROM 'activo' THEN
    RETURN public._cerebro_escribir_envio(p_conv, coalesce(p_plan -> 'partes', '[]'::jsonb), v_actor, p_exec);
  END IF;

  -- `activo`: the draft is the truth; a plan is logged and ignored.
  IF p_plan IS NOT NULL THEN
    v_plan_ign := true;
    INSERT INTO public.cerebro_borrador_evento
      (conversation_id, borrador_id, clave, tipo, actor, ejecucion, entrada)
    VALUES (p_conv, public._cerebro_borrador_abierto(p_conv, false),
            'plan_ignorado:' || md5(coalesce(p_exec, '') || p_plan::text),
            'signal', v_actor, p_exec,
            jsonb_build_object('plan_ignorado', true, 'plan', p_plan))
    ON CONFLICT (conversation_id, clave) DO NOTHING;
  END IF;

  v_dep := public._cerebro_borrador_tiene_deposito(p_conv);
  IF NOT coalesce((v_dep ->> 'verificado')::boolean, false) THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'waiting_deposit',
                              'plan_ignorado', v_plan_ign, 'deposito', v_dep,
                              'materializacion', jsonb_build_object('resultado', 'waiting_deposit'));
  END IF;

  v_partes := public._cerebro_borrador_partes_materializables(p_conv);
  IF jsonb_array_length(coalesce(v_partes, '[]'::jsonb)) = 0 THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'unchanged',
                              'plan_ignorado', v_plan_ign, 'deposito', v_dep,
                              'materializacion', jsonb_build_object('resultado', 'unchanged', 'detalle', 'sin partes materializables'));
  END IF;

  -- Idempotency by part fingerprint: already materialized parts with the same huella
  -- are not rewritten (and a card reparto keeps its first generation).
  FOR v_parte IN SELECT * FROM jsonb_array_elements(v_partes) LOOP
    SELECT p.huella INTO v_stored
      FROM public.cerebro_borrador_parte p
     WHERE p.id = (v_parte ->> 'parte_id')::uuid;
    IF v_stored IS NOT NULL AND v_stored = (v_parte ->> 'huella') THEN
      CONTINUE;
    END IF;
    v_todas := false;
    v_nuevas := v_nuevas || jsonb_build_array(v_parte);
  END LOOP;

  IF v_todas THEN
    RETURN jsonb_build_object('ok', true, 'resultado', 'unchanged',
                              'plan_ignorado', v_plan_ign, 'deposito', v_dep,
                              'materializacion', jsonb_build_object('resultado', 'unchanged'));
  END IF;

  -- D-2: the single-writer marker. Transaction-local; cleared before returning.
  PERFORM set_config('cerebro.escritor_borrador', p_conv::text, true);
  v_res := public._cerebro_escribir_envio(p_conv, v_nuevas, v_actor, p_exec);
  PERFORM set_config('cerebro.escritor_borrador', '', true);

  IF NOT coalesce((v_res ->> 'ok')::boolean, false) THEN
    RETURN v_res || jsonb_build_object('resultado', 'blocked', 'plan_ignorado', v_plan_ign,
                                       'deposito', v_dep,
                                       'materializacion', jsonb_build_object('resultado', 'blocked', 'detalle', v_res));
  END IF;

  -- Stamp each written part with its operation, generation and fingerprint.
  FOR v_parte IN SELECT * FROM jsonb_array_elements(v_nuevas) LOOP
    v_op := NULL; v_block := NULL;
    v_serv := lower(btrim(coalesce(v_parte ->> 'servicio', '')));
    v_tarjeta := nullif(regexp_replace(coalesce(v_parte ->> 'tarjeta', ''), '\D', '', 'g'), '');
    v_cel := nullif(regexp_replace(coalesce(v_parte ->> 'celular', ''), '\D', '', 'g'), '');
    v_zelle := nullif(btrim(coalesce(v_parte ->> 'zelle_cuenta', '')), '');

    IF v_tarjeta IS NOT NULL THEN
      SELECT o.id, b.block_index INTO v_op, v_block
        FROM public.remittance_beneficiaries b
        JOIN public.remittance_operations o ON o.id = b.operation_id
       WHERE o.conversation_id = p_conv AND b.status = 'vigente'
         AND b.card_number = v_tarjeta
       ORDER BY o.created_at DESC, o.id DESC, b.block_index DESC
       LIMIT 1;
    ELSIF v_zelle IS NOT NULL THEN
      SELECT o.id, b.block_index INTO v_op, v_block
        FROM public.remittance_beneficiaries b
        JOIN public.remittance_operations o ON o.id = b.operation_id
       WHERE o.conversation_id = p_conv AND b.status = 'vigente'
         AND b.zelle_account = v_zelle
       ORDER BY o.created_at DESC, o.id DESC, b.block_index DESC
       LIMIT 1;
    ELSIF v_serv IN ('recarga', 'saldo') THEN
      SELECT o.id, b.block_index INTO v_op, v_block
        FROM public.remittance_beneficiaries b
        JOIN public.remittance_operations o ON o.id = b.operation_id
       WHERE o.conversation_id = p_conv AND b.status = 'vigente'
         AND b.beneficiary_type = 'recarga'
         AND EXISTS (
               SELECT 1 FROM jsonb_array_elements_text(coalesce(v_parte -> 'numeros_recarga', '[]'::jsonb)) n
                WHERE (v_serv = 'saldo' AND right(regexp_replace(b.phone, '\D', '', 'g'), 8)
                                             = right(regexp_replace(n, '\D', '', 'g'), 8))
                   OR (v_serv = 'recarga' AND b.phone = regexp_replace(n, '\D', '', 'g')))
       ORDER BY o.created_at DESC, o.id DESC, b.block_index DESC
       LIMIT 1;
    ELSIF v_cel IS NOT NULL THEN
      SELECT o.id, b.block_index INTO v_op, v_block
        FROM public.remittance_beneficiaries b
        JOIN public.remittance_operations o ON o.id = b.operation_id
       WHERE o.conversation_id = p_conv AND b.status = 'vigente'
         AND b.phone = v_cel
       ORDER BY o.created_at DESC, o.id DESC, b.block_index DESC
       LIMIT 1;
    END IF;

    IF v_op IS NULL THEN
      v_op := (v_dep ->> 'holder_op')::uuid;
    END IF;

    UPDATE public.cerebro_borrador_parte
       SET operacion_id = coalesce(v_op, operacion_id),
           beneficiario_block = coalesce(v_block, beneficiario_block),
           huella = v_parte ->> 'huella',
           materializada_at = coalesce(materializada_at, now()),
           actualizada_at = now()
     WHERE id = (v_parte ->> 'parte_id')::uuid;
    v_cant := v_cant + 1;
  END LOOP;

  RETURN v_res || jsonb_build_object(
    'resultado', CASE WHEN (v_res ->> 'unchanged') = 'true' THEN 'unchanged' ELSE 'written' END,
    'plan_ignorado', v_plan_ign,
    'deposito', v_dep,
    'materializacion', jsonb_build_object(
      'resultado', CASE WHEN (v_res ->> 'unchanged') = 'true' THEN 'unchanged' ELSE 'written' END,
      'detalle', jsonb_build_object('partes', v_cant)));
END $function$;
