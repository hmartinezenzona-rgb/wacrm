\set ON_ERROR_STOP on
BEGIN;
-- =====================================================================
-- Assertion for 443a_pedido_borrador_escritor_unico.sql (WU14 single-writer
-- guard, part a). Self-reverting: BEGIN ... ROLLBACK; the DO block ends in
-- RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'.
-- Synthetic fixtures only: contacts 'PRUEBA escritor N', phones 5991444xxxx,
-- fake cards 99990000000000nn.
-- Cases:
--   0  helper: false on sombra/off; true on activo without the marker; false
--      with the marker for that conversation; the marker does not leak to
--      another conversation
--   1  table trigger: the single-slot upsert writes on sombra and on activo
--      with the draft-writer marker, and is skipped silently on activo
--   2  activo: cerebro_guardar_beneficiario_auto, cerebro_guardar_reparto and
--      cerebro_guardar_beneficiario_mexico return legacy_skipped_order_draft,
--      log leg:<function>:<exec> and leave every hash unchanged
--   3  sombra: the same three writers write as before
--   4  off: a writer writes as before
--   5  marker: the draft writer passes through the guard
--   6  sombra observes only: ingestion writes draft rows and events, no
--      operation and no recipient
-- Section C (443b, appended with the second slice): activo no-op/sombra write
--   for cerebro_guardar_beneficiario, cerebro_guardar_zelle,
--   cerebro_guardar_zelle_auto and cerebro_capturar_en_silencio; the marker
--   passes through and admin_locked_fields stays respected.
-- =====================================================================

CREATE FUNCTION pg_temp.e_conv(p_n int) RETURNS TABLE(acc uuid, usr uuid, contact uuid, conv uuid)
LANGUAGE plpgsql AS $f$
DECLARE v_user uuid; v_acc uuid; v_ct uuid; v_cv uuid;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_user, '5991444' || lpad(p_n::text, 4, '0'), 'PRUEBA escritor ' || p_n, v_acc)
    RETURNING id INTO v_ct;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES (gen_random_uuid(), v_user, v_ct, v_acc) RETURNING id INTO v_cv;
  RETURN QUERY SELECT v_acc, v_user, v_ct, v_cv;
END $f$;

CREATE FUNCTION pg_temp.e_eq(p_label text, p_got text, p_exp text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  IF p_got IS DISTINCT FROM p_exp THEN
    RAISE EXCEPTION 'case %: expected [%], got [%]', p_label, p_exp, p_got;
  END IF;
END $f$;

-- One line that changes if ANY legacy writer wrote: operations, recipients and
-- the single-slot row of the conversation.
CREATE FUNCTION pg_temp.e_estado(p_conv uuid) RETURNS text
LANGUAGE sql AS $f$
  SELECT 'ops=' || (SELECT count(*) FROM remittance_operations WHERE conversation_id = p_conv)
       || '|' || coalesce((SELECT md5(string_agg(row_to_json(o)::text, '' ORDER BY o.id))
                             FROM remittance_operations o WHERE o.conversation_id = p_conv), '-')
       || '|rec=' || (SELECT count(*) FROM remittance_beneficiaries b
                        JOIN remittance_operations o ON o.id = b.operation_id
                       WHERE o.conversation_id = p_conv AND b.status = 'vigente')
       || '|' || coalesce((SELECT md5(string_agg(row_to_json(b)::text, '' ORDER BY b.id))
                             FROM remittance_beneficiaries b
                             JOIN remittance_operations o ON o.id = b.operation_id
                            WHERE o.conversation_id = p_conv), '-')
       || '|par=' || coalesce((SELECT md5(row_to_json(p)::text)
                                 FROM cerebro_beneficiario_parcial p
                                WHERE p.conversation_id = p_conv), '-');
$f$;

CREATE FUNCTION pg_temp.e_modo(p_modo text, p_canario text DEFAULT '') RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  UPDATE cerebro_config SET valor = p_modo, actualizado = now() WHERE clave = 'pedido_borrador_modo';
  UPDATE cerebro_config SET valor = p_canario, actualizado = now() WHERE clave = 'pedido_borrador_canario';
END $f$;

CREATE FUNCTION pg_temp.e_auto(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_beneficiario_auto(p_conv, '', '', '9999000000000008', '53821203', p_exec);
$f$;

CREATE FUNCTION pg_temp.e_reparto(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_reparto(p_conv, '9999000000000008', '53821203', '5000',
                                                   '9999000000000016', '53821204', '5000', '', '', '', p_exec);
$f$;

CREATE FUNCTION pg_temp.e_mexico_op(p_conv uuid, p_acc uuid, p_contact uuid) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, source_currency, quoted_source_amount, created_at)
  VALUES (gen_random_uuid(), p_acc, p_conv, p_contact, 'collecting_information', 'mexico', 'GYD', 13000, clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.e_mexico(p_conv uuid, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT cerebro_guardar_beneficiario_mexico(p_conv, 'mexico_cuenta', '722969069917903430',
                                            'Mercado Pago', 'PRUEBA Destino', '5215550000001', p_exec);
$f$;

DO $$
DECLARE
  c        record;
  c2       record;
  v_op     uuid;
  v_txt    text;
  v_j      jsonb;
  v_before text;
BEGIN
  -- 0: the helper is the single switch
  SELECT * INTO c FROM pg_temp.e_conv(1);
  PERFORM pg_temp.e_modo('sombra', '');
  IF public._cerebro_borrador_legacy_omitir(c.conv) THEN
    RAISE EXCEPTION 'case 0: sombra must not be omitted';
  END IF;
  PERFORM pg_temp.e_modo('off', '');
  IF public._cerebro_borrador_legacy_omitir(c.conv) THEN
    RAISE EXCEPTION 'case 0: off must not be omitted';
  END IF;
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  IF NOT public._cerebro_borrador_legacy_omitir(c.conv) THEN
    RAISE EXCEPTION 'case 0: activo without the marker must be omitted';
  END IF;
  PERFORM set_config('cerebro.escritor_borrador', c.conv::text, true);
  IF public._cerebro_borrador_legacy_omitir(c.conv) THEN
    RAISE EXCEPTION 'case 0: the draft-writer marker must let the writer through';
  END IF;
  PERFORM set_config('cerebro.escritor_borrador', gen_random_uuid()::text, true);
  IF NOT public._cerebro_borrador_legacy_omitir(c.conv) THEN
    RAISE EXCEPTION 'case 0: the marker must not leak to another conversation';
  END IF;
  PERFORM set_config('cerebro.escritor_borrador', '', true);

  -- 1: the single-slot table trigger
  SELECT * INTO c FROM pg_temp.e_conv(2);
  SELECT * INTO c2 FROM pg_temp.e_conv(3);
  PERFORM pg_temp.e_modo('sombra', '');
  INSERT INTO cerebro_beneficiario_parcial (conversation_id, tarjeta, celular)
  VALUES (c.conv, '9999000000000008', '53821203');
  PERFORM pg_temp.e_eq('1 sombra writes the slot',
    (SELECT count(*)::text FROM cerebro_beneficiario_parcial WHERE conversation_id = c.conv), '1');
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  UPDATE cerebro_beneficiario_parcial SET tarjeta = '9999000000000016' WHERE conversation_id = c.conv;
  PERFORM pg_temp.e_eq('1 activo skips the update',
    (SELECT tarjeta FROM cerebro_beneficiario_parcial WHERE conversation_id = c.conv), '9999000000000008');
  INSERT INTO cerebro_beneficiario_parcial (conversation_id, tarjeta, celular)
  VALUES (c2.conv, '9999000000000024', '53821205');
  PERFORM pg_temp.e_eq('1 activo only skips its own conversation',
    (SELECT count(*)::text FROM cerebro_beneficiario_parcial WHERE conversation_id = c2.conv), '1');
  PERFORM set_config('cerebro.escritor_borrador', c.conv::text, true);
  UPDATE cerebro_beneficiario_parcial SET tarjeta = '9999000000000024' WHERE conversation_id = c.conv;
  PERFORM pg_temp.e_eq('1 the draft writer writes through the trigger',
    (SELECT tarjeta FROM cerebro_beneficiario_parcial WHERE conversation_id = c.conv), '9999000000000024');
  PERFORM set_config('cerebro.escritor_borrador', '', true);

  -- 2: activo returns the no-op and writes nothing (443a writers)
  SELECT * INTO c FROM pg_temp.e_conv(4);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_auto(c.conv, 'assert443a:auto');
  PERFORM pg_temp.e_eq('2 auto skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('2 auto unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('2 auto signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_beneficiario_auto:assert443a:auto'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(5);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_reparto(c.conv, 'assert443a:reparto');
  PERFORM pg_temp.e_eq('2 reparto skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('2 reparto unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('2 reparto signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_reparto:assert443a:reparto'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(6);
  v_op := pg_temp.e_mexico_op(c.conv, c.acc, c.contact);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_j := pg_temp.e_mexico(c.conv, 'assert443a:mexico');
  PERFORM pg_temp.e_eq('2 mexico skip result', v_j ->> 'mensaje', 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('2 mexico unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('2 mexico signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_beneficiario_mexico:assert443a:mexico'), '1');

  -- 3: sombra writes as before
  SELECT * INTO c FROM pg_temp.e_conv(7);
  PERFORM pg_temp.e_modo('sombra', '');
  v_txt := pg_temp.e_auto(c.conv, 'assert443a:auto-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 3 auto: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('3 auto sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(8);
  v_txt := pg_temp.e_reparto(c.conv, 'assert443a:reparto-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 3 reparto: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('3 reparto sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '2');

  SELECT * INTO c FROM pg_temp.e_conv(9);
  v_op := pg_temp.e_mexico_op(c.conv, c.acc, c.contact);
  v_j := pg_temp.e_mexico(c.conv, 'assert443a:mexico-sombra');
  PERFORM pg_temp.e_eq('3 mexico sombra writes', v_j ->> 'ok', 'true');
  PERFORM pg_temp.e_eq('3 mexico sombra recipient',
    (SELECT count(*)::text FROM remittance_beneficiaries WHERE operation_id = v_op AND status = 'vigente'), '1');

  -- 4: off writes as before
  SELECT * INTO c FROM pg_temp.e_conv(10);
  PERFORM pg_temp.e_modo('off', '');
  v_txt := pg_temp.e_reparto(c.conv, 'assert443a:off');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 4: off was skipped';
  END IF;
  PERFORM pg_temp.e_eq('4 off writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '2');

  -- 5: the draft writer's marker passes through the guard
  SELECT * INTO c FROM pg_temp.e_conv(11);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  PERFORM set_config('cerebro.escritor_borrador', c.conv::text, true);
  v_txt := pg_temp.e_reparto(c.conv, 'assert443a:marker');
  PERFORM set_config('cerebro.escritor_borrador', '', true);
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 5: the draft-writer marker must pass through the guard';
  END IF;
  PERFORM pg_temp.e_eq('5 marker writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '2');

  -- 6: sombra observes only (WU14.4)
  SELECT * INTO c FROM pg_temp.e_conv(12);
  PERFORM pg_temp.e_modo('sombra', '');
  v_j := cerebro_borrador_ingerir(c.conv,
           jsonb_build_array(jsonb_build_object('orden', 0, 'origen', 'text',
                                                'tipo', 'tarjeta', 'valor', '9200000000000001')),
           'assert443a:sombra');
  PERFORM pg_temp.e_eq('6 sombra observes the draft',
    (SELECT count(*)::text FROM cerebro_borrador WHERE conversation_id = c.conv), '1');
  PERFORM pg_temp.e_eq('6 sombra logs the ingestion event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND clave LIKE 'ing:%'), '1');
  PERFORM pg_temp.e_eq('6 sombra writes no operation',
    (SELECT count(*)::text FROM remittance_operations WHERE conversation_id = c.conv), '0');
  PERFORM pg_temp.e_eq('6 sombra writes no recipient',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id WHERE o.conversation_id = c.conv), '0');
END $$;

-- =====================================================================
-- 443b: the other four legacy writers (cerebro_guardar_beneficiario,
-- cerebro_guardar_zelle, cerebro_guardar_zelle_auto, cerebro_capturar_en_silencio).
-- =====================================================================

CREATE FUNCTION pg_temp.e_ben(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_beneficiario(p_conv, '', '9999000000000024', '53821205', p_exec);
$f$;

CREATE FUNCTION pg_temp.e_ben_corr(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_beneficiario(p_conv, 'PRUEBA Nombre', NULL, NULL, p_exec,
                                                  NULL, 'gestionar_beneficiario', 1, 'tarjeta');
$f$;

CREATE FUNCTION pg_temp.e_zelle(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_zelle(p_conv, 'PRUEBA Titular', 'escritor@example.com', p_exec);
$f$;

CREATE FUNCTION pg_temp.e_zelle_auto(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_guardar_zelle_auto(p_conv, 'PRUEBA Titular', 'escritor@example.com', p_exec);
$f$;

CREATE FUNCTION pg_temp.e_capturar(p_conv uuid, p_exec text) RETURNS text
LANGUAGE sql AS $f$
  SELECT accion FROM cerebro_capturar_en_silencio(p_conv, 'bot pausado', 'PRUEBA Titular',
                                                  ARRAY['escritor@example.com'], false, p_exec);
$f$;

CREATE FUNCTION pg_temp.e_remesa_op(p_conv uuid, p_acc uuid, p_contact uuid, p_lock jsonb DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_op uuid;
BEGIN
  INSERT INTO remittance_operations
    (id, account_id, conversation_id, contact_id, status, service_type, delivery_method,
     source_currency, quoted_source_amount, admin_locked_fields, created_at)
  VALUES (gen_random_uuid(), p_acc, p_conv, p_contact, 'collecting_information', 'remesa', 'zelle',
          'GYD', 0, coalesce(p_lock, '{}'::jsonb), clock_timestamp())
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

DO $$
DECLARE
  c        record;
  v_op     uuid;
  v_txt    text;
  v_before text;
BEGIN
  -- The file is shared by Q16 (443a) and Q17 (443b): skip section C until the
  -- second slice is applied, exactly like the WU3/WU5 progressive assertions.
  IF NOT EXISTS (
    SELECT 1 FROM pg_proc
     WHERE proname = 'cerebro_guardar_beneficiario'
       AND pronamespace = 'public'::regnamespace
       AND prokind = 'f'
       AND pg_get_functiondef(oid) LIKE '%legacy_skipped_order_draft%'
  ) THEN
    RAISE NOTICE 'SKIP C: 443b not applied'; RETURN;
  END IF;

  -- 7: activo returns the no-op and writes nothing (443b writers)
  SELECT * INTO c FROM pg_temp.e_conv(13);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_ben(c.conv, 'assert443b:ben');
  PERFORM pg_temp.e_eq('7 ben skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('7 ben unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('7 ben signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_beneficiario:assert443b:ben'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(14);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_zelle(c.conv, 'assert443b:zelle');
  PERFORM pg_temp.e_eq('7 zelle skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('7 zelle unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('7 zelle signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_zelle:assert443b:zelle'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(15);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_zelle_auto(c.conv, 'assert443b:zelle-auto');
  PERFORM pg_temp.e_eq('7 zelle_auto skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('7 zelle_auto unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('7 zelle_auto signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_guardar_zelle_auto:assert443b:zelle-auto'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(16);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_before := pg_temp.e_estado(c.conv);
  v_txt := pg_temp.e_capturar(c.conv, 'assert443b:capturar');
  PERFORM pg_temp.e_eq('7 capturar skip result', v_txt, 'legacy_skipped_order_draft');
  PERFORM pg_temp.e_eq('7 capturar unchanged', pg_temp.e_estado(c.conv), v_before);
  PERFORM pg_temp.e_eq('7 capturar signal event',
    (SELECT count(*)::text FROM cerebro_borrador_evento
      WHERE conversation_id = c.conv AND tipo = 'signal'
        AND clave = 'leg:cerebro_capturar_en_silencio:assert443b:capturar'), '1');

  -- 8: sombra writes as before
  SELECT * INTO c FROM pg_temp.e_conv(17);
  PERFORM pg_temp.e_modo('sombra', '');
  v_txt := pg_temp.e_ben(c.conv, 'assert443b:ben-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 8 ben: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('8 ben sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(18);
  v_txt := pg_temp.e_zelle(c.conv, 'assert443b:zelle-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 8 zelle: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('8 zelle sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente' AND b.beneficiary_type = 'zelle'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(19);
  v_op := pg_temp.e_remesa_op(c.conv, c.acc, c.contact);
  v_txt := pg_temp.e_zelle_auto(c.conv, 'assert443b:zelle-auto-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 8 zelle_auto: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('8 zelle_auto sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries WHERE operation_id = v_op AND status = 'vigente'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(20);
  v_op := pg_temp.e_remesa_op(c.conv, c.acc, c.contact);
  v_txt := pg_temp.e_capturar(c.conv, 'assert443b:capturar-sombra');
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 8 capturar: sombra was skipped';
  END IF;
  PERFORM pg_temp.e_eq('8 capturar sombra writes',
    (SELECT count(*)::text FROM remittance_beneficiaries WHERE operation_id = v_op AND status = 'vigente'), '1');

  -- 9: the draft-writer marker passes through and the admin lock stays respected
  SELECT * INTO c FROM pg_temp.e_conv(21);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  PERFORM set_config('cerebro.escritor_borrador', c.conv::text, true);
  v_txt := pg_temp.e_ben(c.conv, 'assert443b:marker');
  PERFORM set_config('cerebro.escritor_borrador', '', true);
  IF v_txt = 'legacy_skipped_order_draft' THEN
    RAISE EXCEPTION 'case 9: the draft-writer marker must pass through the guard';
  END IF;
  PERFORM pg_temp.e_eq('9 marker writes',
    (SELECT count(*)::text FROM remittance_beneficiaries b
       JOIN remittance_operations o ON o.id = b.operation_id
      WHERE o.conversation_id = c.conv AND b.status = 'vigente'), '1');

  SELECT * INTO c FROM pg_temp.e_conv(22);
  PERFORM pg_temp.e_modo('sombra', c.conv::text);
  v_op := pg_temp.e_remesa_op(c.conv, c.acc, c.contact,
                              jsonb_build_object('beneficiaries', jsonb_build_object('by', 'admin', 'at', now())));
  INSERT INTO remittance_beneficiaries
    (operation_id, beneficiary_type, name, card_number, phone, position, block_index, source, status)
  VALUES (v_op, 'cuban_card', 'PRUEBA Uno', '9999000000000032', '53821206', 1, 1, 'test', 'vigente');
  PERFORM set_config('cerebro.escritor_borrador', c.conv::text, true);
  v_txt := pg_temp.e_ben_corr(c.conv, 'assert443b:admin-lock');
  PERFORM set_config('cerebro.escritor_borrador', '', true);
  PERFORM pg_temp.e_eq('9 admin lock respected', v_txt,
    'NO SE GUARDO NADA: los destinatarios de este envio los fijo una persona desde el panel; un companero lo revisa.');
  PERFORM pg_temp.e_eq('9 admin lock wrote nothing',
    (SELECT count(*)::text FROM remittance_beneficiaries WHERE operation_id = v_op), '1');
  PERFORM pg_temp.e_eq('9 admin lock kept the recipient',
    (SELECT name FROM remittance_beneficiaries WHERE operation_id = v_op AND status = 'vigente'), 'PRUEBA Uno');
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
