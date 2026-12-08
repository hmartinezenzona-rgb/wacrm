\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 480: a service with several parts splits the deposit total
-- (real case 9e338224, Raul: 52,000 GYD in one Zelle part, the second account
-- left its part empty and the operation wrote 200+100).
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t480_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id,account_id,phone,name) VALUES (p_user,p_acc,p_phone,'test480') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id,account_id,contact_id) VALUES (p_user,p_acc,v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_op uuid; v_p1 uuid; v_e bigint; v_n int; v_sum numeric;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv := pg_temp.t480_conv(v_user,v_acc,'59902534444');
  INSERT INTO remittance_operations (account_id,conversation_id,contact_id,status,service_type,delivery_method,
                                     source_currency,quoted_source_amount,destination_currency,quoted_destination_amount)
  SELECT c.account_id,c.id,c.contact_id,'ready_to_transfer','remesa','zelle','GYD',52000,'USD',200
    FROM conversations c WHERE c.id=v_conv RETURNING id INTO v_op;
  INSERT INTO depositos_mmg (trans_id,monto,moneda,asunto,recibido_en,operation_id,consumido_en)
  VALUES ('T480-1',52000,'GYD','x',now(),v_op,now());
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  INSERT INTO cerebro_borrador_parte (borrador_id,posicion,servicio,monto_gyd,monto_origen)
  VALUES (v_d,1,'zelle',52000,'total') RETURNING id INTO v_p1;
  INSERT INTO cerebro_borrador_dato (borrador_id,parte_id,campo,valor,estado,origen)
  VALUES (v_d,v_p1,'zelle_cuenta','prueba480uno@example.com','given','text');

  -- The second account arrives: its part is created empty by the ingest.
  INSERT INTO session_events (conversation_id,contact_phone,tipo,contenido,whatsapp_message_id,creado_at)
  VALUES (v_conv,'test480','text','prueba480dos@example.com','wamid.480.1',now()) RETURNING id INTO v_e;
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    jsonb_build_object('evento_id',v_e,'wamid','wamid.480.1','ts',now(),'orden',0,'origen','text',
                       'tipo','zelle_cuenta','valor','prueba480dos@example.com','moneda',null)), 'exec480-1');

  SELECT count(*), coalesce(sum(p.monto_gyd),0) INTO v_n, v_sum
    FROM cerebro_borrador_parte p
   WHERE p.borrador_id=v_d AND p.estado='active' AND p.servicio='zelle';
  IF v_n <> 2 THEN RAISE EXCEPTION '1: two accounts must be two parts, got %', v_n; END IF;
  IF v_sum <> 52000 THEN
    RAISE EXCEPTION '1: the parts must split the 52,000 deposit, got %', v_sum;
  END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p
   WHERE p.borrador_id=v_d AND p.estado='active' AND p.servicio='zelle' AND p.monto_gyd = 26000 AND p.monto_origen='total';
  IF v_n <> 2 THEN RAISE EXCEPTION '1: each part must carry 26,000 of the deposit, got %', v_n; END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
