\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for migration 411: one write of the confirmed plan.
-- Self-reverting: the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)' and the file closes with
-- ROLLBACK.
-- Synthetic fixtures only: contacts 'PRUEBA registrar envio N', phones 5990266xxxx.
-- Cases:
--   a  a complete mixed plan writes it whole: two operations with their amounts,
--      one recarga number, one card recipient, nothing else
--   b  the same plan with the card's phone as a recarga number: rejected,
--      faltantes names it, zero writes
--   c  an incomplete plan (no recarga number): rejected, faltantes, zero writes
-- =====================================================================

CREATE FUNCTION pg_temp.a_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5990266' || lpad(p_n::text, 4, '0'), 'PRUEBA registrar envio ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.a_estado(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT (SELECT count(*) FROM remittance_operations o WHERE o.conversation_id = p_conv) || '/' ||
         (SELECT count(*) FROM remittance_beneficiaries b JOIN remittance_operations o ON o.id = b.operation_id
           WHERE o.conversation_id = p_conv) || '/' ||
         (SELECT coalesce(string_agg(cerebro_riel_op(o.id) || ':' || coalesce(o.quoted_source_amount::int::text, '-'),
                                     ',' ORDER BY cerebro_riel_op(o.id)), '-')
            FROM remittance_operations o WHERE o.conversation_id = p_conv);
$f$;

DO $$
DECLARE
  c      record;
  v_r    jsonb;
  v_plan jsonb;
BEGIN
  INSERT INTO promo_etecsa (min_cup, max_cup, multiplicador, vigente_desde, vigente_hasta, titulo, url, texto_crudo, huella, estado)
  VALUES (600, 1250, 5, (now() AT TIME ZONE 'America/Guyana')::date - 1, (now() AT TIME ZONE 'America/Guyana')::date + 2,
          'ASSERT VIGENTE 411', 'https://assert.invalid/v411', 'assert', md5('assert-vigente-411'), 'confirmada');

  v_plan := '{"partes":[
      {"servicio":"recarga","monto_gyd":6200,"numeros_recarga":["55501234"]},
      {"servicio":"clasica","monto_gyd":22400,"tarjeta":"9234123412344321","celular":"53821203","nombre":"PRUEBA Ana"}
    ],"total_gyd":28600}'::jsonb;

  -- a: the whole plan is written once.
  SELECT * INTO c FROM pg_temp.a_conv(1201);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert411-a');
  IF coalesce((v_r ->> 'ok')::boolean, false) IS NOT TRUE THEN
    RAISE EXCEPTION 'case a: the plan was not written: %', v_r;
  END IF;
  IF pg_temp.a_estado(c.conv) NOT LIKE '2/2/clasica:22400,recarga:6200' THEN
    RAISE EXCEPTION 'case a: wrong result: %', pg_temp.a_estado(c.conv);
  END IF;

  -- b: the card's phone as a recarga number is refused, nothing written.
  SELECT * INTO c FROM pg_temp.a_conv(1202);
  v_plan := jsonb_set(v_plan, '{partes,0,numeros_recarga}', '["53821203"]'::jsonb);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert411-b');
  IF coalesce((v_r ->> 'ok')::boolean, true) IS NOT FALSE
     OR v_r ->> 'motivo' IS DISTINCT FROM 'plan_incompleto' THEN
    RAISE EXCEPTION 'case b: the card phone was accepted: %', v_r;
  END IF;
  IF pg_temp.a_estado(c.conv) <> '0/0/-' THEN
    RAISE EXCEPTION 'case b: the refused plan wrote rows: %', pg_temp.a_estado(c.conv);
  END IF;

  -- c: an incomplete plan is refused with faltantes and writes nothing.
  SELECT * INTO c FROM pg_temp.a_conv(1203);
  v_plan := jsonb_set(v_plan, '{partes,0,numeros_recarga}', '[]'::jsonb);
  v_r := public.cerebro_registrar_envio(c.conv, v_plan, 'agent:test', 'assert411-c');
  IF coalesce((v_r ->> 'ok')::boolean, true) IS NOT FALSE THEN
    RAISE EXCEPTION 'case c: the incomplete plan was accepted: %', v_r;
  END IF;
  IF (v_r -> 'faltantes')::text NOT LIKE '%recarga%' THEN
    RAISE EXCEPTION 'case c: faltantes does not name the recarga number: %', v_r;
  END IF;
  IF pg_temp.a_estado(c.conv) <> '0/0/-' THEN
    RAISE EXCEPTION 'case c: the incomplete plan wrote rows: %', pg_temp.a_estado(c.conv);
  END IF;

  RAISE EXCEPTION 'ALL PASS (rolled back on purpose)';
END $$;
ROLLBACK;
