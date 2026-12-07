\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 479: the verified deposit backs the Zelle split
-- (real case 9e338224, Raul).
--
-- The tool registered account 1 with 200 USD (the whole destination) and
-- account 2 with 100; block 336 then set the destination to the sum (300)
-- against a 52,000 GYD deposit that covers 200 USD. The recipient write is
-- never blocked, but the money cannot exceed the deposit: the recipients are
-- re-split from the destination and the destination does not move.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t479_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id,account_id,phone,name) VALUES (p_user,p_acc,p_phone,'test479') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id,account_id,contact_id) VALUES (p_user,p_acc,v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_op uuid; v_r record;
  v_n int; v_sum numeric; v_dest numeric; v_two int;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv := pg_temp.t479_conv(v_user,v_acc,'59902535556');
  INSERT INTO remittance_operations (account_id,conversation_id,contact_id,status,service_type,delivery_method,
                                     source_currency,quoted_source_amount,destination_currency,quoted_destination_amount)
  SELECT c.account_id,c.id,c.contact_id,'ready_to_transfer','remesa','zelle','GYD',52000,'USD',200
    FROM conversations c WHERE c.id=v_conv RETURNING id INTO v_op;
  INSERT INTO depositos_mmg (trans_id,monto,moneda,asunto,recibido_en,operation_id,consumido_en)
  VALUES ('T479-1',52000,'GYD','x',now(),v_op,now());

  SELECT * INTO v_r FROM public.cerebro_guardar_zelle(v_conv,'Dabid','9413105654','t479-1',v_op,'registrar_beneficiario_zelle',NULL,false,200);
  SELECT * INTO v_r FROM public.cerebro_guardar_zelle(v_conv,'Yasmani','2812587656','t479-2',v_op,'registrar_beneficiario_zelle',NULL,true,100);

  SELECT count(*), coalesce(sum(amount),0) INTO v_n, v_sum
    FROM remittance_beneficiaries b
   WHERE b.operation_id=v_op AND b.status='vigente' AND b.beneficiary_type='zelle';
  IF v_n <> 2 THEN RAISE EXCEPTION '1: two accounts must be in force, got %', v_n; END IF;
  IF v_sum <> 200 THEN
    RAISE EXCEPTION '1: the two accounts must split the 200 USD the deposit covers, got %', v_sum;
  END IF;
  SELECT count(*) INTO v_two FROM remittance_beneficiaries b
   WHERE b.operation_id=v_op AND b.status='vigente' AND b.beneficiary_type='zelle' AND b.amount = 100;
  IF v_two <> 2 THEN RAISE EXCEPTION '1: the split must be 100 and 100, got % of them at 100', v_two; END IF;
  SELECT quoted_destination_amount INTO v_dest FROM remittance_operations WHERE id=v_op;
  IF v_dest <> 200 THEN RAISE EXCEPTION '1: the destination must stay at 200, got %', v_dest; END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
