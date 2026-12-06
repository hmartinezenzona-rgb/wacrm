\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 477: one recarga intention is one part
-- (real case d9e9f333, Yilian, 2026-12-05).
--
-- The customer sent a loose mobile, then the word "recarga" together with
-- the same mobile. The word opens the waiting part; the mobile, seeing the
-- word in its own burst, opened a SECOND part with the same number, and the
-- deposit override later filled only one of them.
--
-- Rules:
--  1. word then mobile in the same burst -> exactly one recarga part with
--     the number, and the deposit fills it;
--  2. mobile then word in the same burst -> exactly one part as well;
--  3. a loose mobile from an earlier burst plus word+mobile later -> one part.
--
-- Self-reverting: BEGIN ... ROLLBACK and the final marker RAISEs.
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t477_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name) VALUES (p_user,p_acc,p_phone,'test477') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id) VALUES (p_user,p_acc,v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t477_ev(p_conv uuid, p_wamid text, p_text text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv,'test477','text',p_text,p_wamid,now()) RETURNING id INTO v;
  RETURN v;
END $f$;

CREATE FUNCTION pg_temp.t477_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text, p_valor text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id',p_ev,'wamid',p_wamid,'ts',now(),'orden',p_orden,'origen','text','tipo',p_tipo,'valor',p_valor,'moneda',null);
$f$;

CREATE FUNCTION pg_temp.t477_draft(p_conv uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v uuid;
BEGIN
  INSERT INTO cerebro_borrador (conversation_id) VALUES (p_conv) RETURNING id INTO v;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type, delivery_method, source_currency, quoted_source_amount)
  SELECT c.account_id,c.id,c.contact_id,'collecting_information','remesa','recarga','GYD',6200 FROM conversations c WHERE c.id=p_conv;
  INSERT INTO depositos_mmg (trans_id,monto,moneda,asunto,recibido_en,operation_id,consumido_en)
  SELECT 'T477-'||substr(gen_random_uuid()::text,1,8),6200,'GYD','x',now(),id,now() FROM remittance_operations WHERE conversation_id=p_conv;
  RETURN v;
END $f$;

-- ── §1: word then mobile in the same burst ──────────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_e bigint; v_n int; v_sum numeric;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv:=pg_temp.t477_conv(v_user,v_acc,'59902537771'); v_d:=pg_temp.t477_draft(v_conv);
  v_e:=pg_temp.t477_ev(v_conv,'wamid.477.1','recarga 5358185473');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e,'wamid.477.1',0,'palabra','recarga'),
    pg_temp.t477_item(v_e,'wamid.477.1',1,'celular','5358185473')), 'exec477-1');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p WHERE p.borrador_id=v_d AND p.estado='active';
  IF v_n <> 1 THEN RAISE EXCEPTION '1: one recarga intention must be one part, got %', v_n; END IF;
  SELECT count(*) INTO v_n FROM cerebro_borrador_dato d WHERE d.borrador_id=v_d AND d.campo='numero_recarga'
    AND d.reemplazado_en IS NULL AND d.estado <> 'doubtful';
  IF v_n <> 1 THEN RAISE EXCEPTION '1: the part must carry the number once, got %', v_n; END IF;
END $$;

-- ── §2: mobile then word in the same burst ─────────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_e bigint; v_n int;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv:=pg_temp.t477_conv(v_user,v_acc,'59902537772'); v_d:=pg_temp.t477_draft(v_conv);
  v_e:=pg_temp.t477_ev(v_conv,'wamid.477.2','5358185473 recarga');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e,'wamid.477.2',0,'celular','5358185473'),
    pg_temp.t477_item(v_e,'wamid.477.2',1,'palabra','recarga')), 'exec477-2');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p WHERE p.borrador_id=v_d AND p.estado='active';
  IF v_n <> 1 THEN RAISE EXCEPTION '2: the reversed order must also be one part, got %', v_n; END IF;
END $$;

-- ── §3: loose mobile first, then word+mobile ───────────────────────────────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_e1 bigint; v_e2 bigint; v_n int; v_monto numeric;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv:=pg_temp.t477_conv(v_user,v_acc,'59902537773'); v_d:=pg_temp.t477_draft(v_conv);
  v_e1:=pg_temp.t477_ev(v_conv,'wamid.477.3a','5358185473');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e1,'wamid.477.3a',0,'celular','5358185473')), 'exec477-3a');
  v_e2:=pg_temp.t477_ev(v_conv,'wamid.477.3b','recarga 5358185473');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e2,'wamid.477.3b',0,'palabra','recarga'),
    pg_temp.t477_item(v_e2,'wamid.477.3b',1,'celular','5358185473')), 'exec477-3b');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p WHERE p.borrador_id=v_d AND p.estado='active';
  IF v_n <> 1 THEN RAISE EXCEPTION '3: the loose mobile plus word+mobile must be one part, got %', v_n; END IF;
  SELECT p.monto_gyd INTO v_monto FROM cerebro_borrador_parte p WHERE p.borrador_id=v_d AND p.estado='active';
  IF v_monto IS DISTINCT FROM 6200 THEN
    RAISE EXCEPTION '3: the single part must take the verified deposit, got %', v_monto;
  END IF;
END $$;

-- ── §4: a word alone later reuses the pending part (no empty second) ───────
DO $$
DECLARE v_user uuid; v_acc uuid; v_conv uuid; v_d uuid; v_e1 bigint; v_e2 bigint; v_n int;
BEGIN
  SELECT p.user_id,p.account_id INTO v_user,v_acc FROM whatsapp_config w JOIN profiles p ON p.account_id=w.account_id ORDER BY (p.account_role='owner') DESC LIMIT 1;
  v_conv:=pg_temp.t477_conv(v_user,v_acc,'59902537774');
  -- No deposit here: the part stays pending its amount, which is the case
  -- where a repeated word must reuse it.
  INSERT INTO cerebro_borrador (conversation_id) VALUES (v_conv) RETURNING id INTO v_d;
  v_e1:=pg_temp.t477_ev(v_conv,'wamid.477.4a','recarga 5358185473');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e1,'wamid.477.4a',0,'palabra','recarga'),
    pg_temp.t477_item(v_e1,'wamid.477.4a',1,'celular','5358185473')), 'exec477-4a');
  v_e2:=pg_temp.t477_ev(v_conv,'wamid.477.4b','si, la recarga');
  PERFORM public.cerebro_borrador_ingerir(v_conv, jsonb_build_array(
    pg_temp.t477_item(v_e2,'wamid.477.4b',0,'palabra','recarga')), 'exec477-4b');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p WHERE p.borrador_id=v_d AND p.estado='active';
  IF v_n <> 1 THEN RAISE EXCEPTION '4: a word alone must reuse the pending recarga, got % parts', v_n; END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
