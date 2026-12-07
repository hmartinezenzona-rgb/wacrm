\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 478: the writer adopts the operation the deposit opened
-- (real case d9e9f333 replay, 2026-12-06).
--
-- Shape: the deposit path opened an operation with the verified deposit and
-- NO delivery method (a vision receipt before the draft declared its service).
-- The draft then materializes one recarga part of the same 6,200. The writer
-- must write onto that operation, not open a second one.
--
-- Self-reverting: BEGIN ... ROLLBACK and the final marker RAISEs.
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t478_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (p_user,p_acc,p_phone,'test478') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id) VALUES (p_user,p_acc,v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid; v_p uuid;
  v_n int; v_del text; v_ben int; v_res jsonb;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  -- Adoption belongs to the active mode (the draft is the single writer); the
  -- transaction rolls this config change back with everything else.
  UPDATE cerebro_config SET valor='activo' WHERE clave='pedido_borrador_modo';
  v_conv := pg_temp.t478_conv(v_user,v_acc,'59902536661');

  -- The operation the deposit path opened: verified 6,200, no delivery, no recipients.
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  SELECT c.account_id, c.id, c.contact_id, 'ready_to_transfer', 'remesa', NULL, 'GYD', 6200
    FROM conversations c WHERE c.id = v_conv
  RETURNING id INTO v_op;
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T478-1', 6200, 'GYD', 'x', now(), v_op, now());

  -- The draft: one complete recarga part of the same amount.
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd, monto_origen)
  VALUES (v_d, 1, 'recarga', 6200, 'total') RETURNING id INTO v_p;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen)
  VALUES (v_d, v_p, 'numero_recarga', '58185473', 'given', 'text');

  v_res := public.cerebro_registrar_envio(v_conv, NULL, 'test478', 'exec478');

  SELECT count(*) INTO v_n FROM remittance_operations o
   WHERE o.conversation_id = v_conv AND o.status NOT IN ('cancelled');
  IF v_n <> 1 THEN
    RAISE EXCEPTION '1: one deposit, one part, one operation; got % operations (res %)', v_n, v_res;
  END IF;
  SELECT delivery_method INTO v_del FROM remittance_operations o
   WHERE o.conversation_id = v_conv AND o.status NOT IN ('cancelled');
  IF v_del IS DISTINCT FROM 'recarga' THEN
    RAISE EXCEPTION '1: the adopted operation must take the part service, got %', v_del;
  END IF;
  SELECT count(*) INTO v_ben FROM remittance_beneficiaries b
   JOIN remittance_operations o ON o.id = b.operation_id
   WHERE o.conversation_id = v_conv AND b.replaced_at IS NULL;
  IF v_ben <> 1 THEN
    RAISE EXCEPTION '1: the recipient must land on the adopted operation, got % recipients', v_ben;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
