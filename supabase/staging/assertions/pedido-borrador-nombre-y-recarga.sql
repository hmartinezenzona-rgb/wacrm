\set ON_ERROR_STOP on
-- =====================================================================
-- Assertion for 452: defer the Zelle holder name and create the recarga/saldo
-- part from a word plus a phone.
--
-- Self-reverting: BEGIN ... ROLLBACK is in this file and the final marker
-- RAISEs, so a run leaves nothing behind. Synthetic data only.
--
-- Success line: "ALL PASS (rolled back on purpose)".
-- =====================================================================
BEGIN;

CREATE FUNCTION pg_temp.t452_conv(p_user uuid, p_acc uuid, p_phone text) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_ct uuid; v_conv uuid;
BEGIN
  INSERT INTO contacts (user_id, account_id, phone, name)
  VALUES (p_user, p_acc, p_phone, 'test452') RETURNING id INTO v_ct;
  INSERT INTO conversations (user_id, account_id, contact_id)
  VALUES (p_user, p_acc, v_ct) RETURNING id INTO v_conv;
  RETURN v_conv;
END $f$;

CREATE FUNCTION pg_temp.t452_event(p_conv uuid, p_contenido text, p_wamid text) RETURNS bigint
LANGUAGE plpgsql AS $f$
DECLARE v_id bigint;
BEGIN
  INSERT INTO session_events (conversation_id, contact_phone, tipo, contenido, whatsapp_message_id, creado_at)
  VALUES (p_conv, 'test452', 'text', p_contenido, p_wamid, now()) RETURNING id INTO v_id;
  RETURN v_id;
END $f$;

CREATE FUNCTION pg_temp.t452_item(p_ev bigint, p_wamid text, p_orden int, p_tipo text,
                                  p_valor text, p_moneda text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT jsonb_build_object('evento_id', p_ev, 'wamid', p_wamid, 'ts', now(), 'orden', p_orden,
                            'origen', 'text', 'tipo', p_tipo, 'valor', p_valor, 'moneda', p_moneda);
$f$;

CREATE FUNCTION pg_temp.t452_ingest(p_conv uuid, p_items jsonb, p_exec text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT public.cerebro_borrador_ingerir(p_conv, p_items, p_exec);
$f$;

CREATE FUNCTION pg_temp.t452_op(p_conv uuid, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql AS $f$
DECLARE v_acc uuid; v_contact uuid; v_op uuid;
BEGIN
  SELECT account_id, contact_id INTO v_acc, v_contact FROM conversations WHERE id = p_conv;
  INSERT INTO remittance_operations (account_id, conversation_id, contact_id, status, service_type,
                                     delivery_method, source_currency, quoted_source_amount)
  VALUES (v_acc, p_conv, v_contact, 'collecting_information', 'remesa', 'cuban_card', 'GYD', p_amount)
  RETURNING id INTO v_op;
  RETURN v_op;
END $f$;

CREATE FUNCTION pg_temp.t452_dep(p_op uuid, p_amount numeric, p_tag text) RETURNS void
LANGUAGE plpgsql AS $f$
BEGIN
  INSERT INTO depositos_mmg (trans_id, monto, moneda, asunto, recibido_en, operation_id, consumido_en)
  VALUES ('T452-' || p_tag, p_amount, 'GYD', 'test', now(), p_op, now());
END $f$;

-- ── §1: name then account in one message ─────────────────────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_nombre text; v_parte uuid; v_pareo text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520001');
  v_ev := pg_temp.t452_event(v_conv, 'Nombre Uno cuenta cliente452a@example.com', 'wamid.452.1');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.1', 0, 'zelle_nombre', 'Nombre Uno'),
    pg_temp.t452_item(v_ev, 'wamid.452.1', 1, 'zelle_cuenta', 'cliente452a@example.com')), 'exec452-1');

  SELECT p.id INTO v_p FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'zelle_cuenta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente452a@example.com' AND d.reemplazado_en IS NULL;
  IF v_p IS NULL THEN RAISE EXCEPTION '1: the Zelle part must exist'; END IF;
  SELECT d.valor, d.parte_id, d.pareo INTO v_nombre, v_parte, v_pareo
    FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  IF v_nombre IS DISTINCT FROM 'Nombre Uno' OR v_parte IS DISTINCT FROM v_p THEN
    RAISE EXCEPTION '1: a name written before the account must attach to it, got % on part %', v_nombre, v_parte;
  END IF;
  IF v_pareo IS DISTINCT FROM 'same_message' THEN
    RAISE EXCEPTION '1: the name must record pareo same_message, got %', v_pareo;
  END IF;
END $$;

-- ── §2: account then name (existing behaviour preserved) ─────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_nombre text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520002');
  v_ev := pg_temp.t452_event(v_conv, 'cuenta cliente452b@example.com Nombre Dos', 'wamid.452.2');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.2', 0, 'zelle_cuenta', 'cliente452b@example.com'),
    pg_temp.t452_item(v_ev, 'wamid.452.2', 1, 'zelle_nombre', 'Nombre Dos')), 'exec452-2');
  SELECT p.id INTO v_p FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'zelle_cuenta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente452b@example.com' AND d.reemplazado_en IS NULL;
  SELECT d.valor INTO v_nombre FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  IF v_nombre IS DISTINCT FROM 'Nombre Dos' THEN
    RAISE EXCEPTION '2: account-then-name must attach, got %', v_nombre;
  END IF;
END $$;

-- ── §3: two names and two accounts pair in written order ─────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p1 uuid; v_p2 uuid; v_n1 text; v_n2 text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520003');
  v_ev := pg_temp.t452_event(v_conv,
            'Nombre Uno cliente452c@example.com Nombre Dos cliente452d@example.com', 'wamid.452.3');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.3', 0, 'zelle_nombre', 'Nombre Uno'),
    pg_temp.t452_item(v_ev, 'wamid.452.3', 1, 'zelle_cuenta', 'cliente452c@example.com'),
    pg_temp.t452_item(v_ev, 'wamid.452.3', 2, 'zelle_nombre', 'Nombre Dos'),
    pg_temp.t452_item(v_ev, 'wamid.452.3', 3, 'zelle_cuenta', 'cliente452d@example.com')), 'exec452-3');

  SELECT p.id INTO v_p1 FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'zelle_cuenta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente452c@example.com' AND d.reemplazado_en IS NULL;
  SELECT p.id INTO v_p2 FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'zelle_cuenta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente452d@example.com' AND d.reemplazado_en IS NULL;
  SELECT d.valor INTO v_n1 FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p1 AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  SELECT d.valor INTO v_n2 FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p2 AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  IF v_n1 IS DISTINCT FROM 'Nombre Uno' OR v_n2 IS DISTINCT FROM 'Nombre Dos' THEN
    RAISE EXCEPTION '3: names must pair in order, got % / %', v_n1, v_n2;
  END IF;
END $$;

-- ── §4: name in an earlier burst, account in a later one ─────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_nombre text; v_pending uuid; v_duda text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520004');
  v_ev := pg_temp.t452_event(v_conv, 'Nombre Tercero', 'wamid.452.4a');
  PERFORM pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.4a', 0, 'zelle_nombre', 'Nombre Tercero')), 'exec452-4a');
  SELECT d.parte_id, d.duda_motivo INTO v_pending, v_duda FROM cerebro_borrador_dato d
    JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  IF v_pending IS NOT NULL OR v_duda IS DISTINCT FROM 'zelle_nombre_pending' THEN
    RAISE EXCEPTION '4: a name with no account must stay pending, got parte % motivo %', v_pending, v_duda;
  END IF;

  v_ev := pg_temp.t452_event(v_conv, 'cuenta cliente452e@example.com', 'wamid.452.4b');
  PERFORM pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.4b', 0, 'zelle_cuenta', 'cliente452e@example.com')), 'exec452-4b');
  SELECT p.id INTO v_p FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'zelle_cuenta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = 'cliente452e@example.com' AND d.reemplazado_en IS NULL;
  SELECT d.valor INTO v_nombre FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'nombre' AND d.reemplazado_en IS NULL;
  IF v_nombre IS DISTINCT FROM 'Nombre Tercero' THEN
    RAISE EXCEPTION '4: the later account must take the pending name, got %', v_nombre;
  END IF;
END $$;

-- ── §5: a name with no Zelle part is pending, never attached to a card ───────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_pcard uuid; v_loose bigint; v_duda text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520005');
  v_ev := pg_temp.t452_event(v_conv, 'tarjeta 9200000000004521 Nombre Cuarto', 'wamid.452.5');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.5', 0, 'tarjeta', '9200000000004521'),
    pg_temp.t452_item(v_ev, 'wamid.452.5', 1, 'zelle_nombre', 'Nombre Cuarto')), 'exec452-5');
  SELECT p.id INTO v_pcard FROM cerebro_borrador_parte p JOIN cerebro_borrador_dato d ON d.parte_id = p.id
    AND d.campo = 'tarjeta' JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND d.valor = '9200000000004521' AND d.reemplazado_en IS NULL;
  IF EXISTS (SELECT 1 FROM cerebro_borrador_dato WHERE parte_id = v_pcard AND campo = 'nombre' AND reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '5: a Zelle name must never attach to a card';
  END IF;
  SELECT d.id INTO v_loose FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
   WHERE b.conversation_id = v_conv AND d.campo = 'nombre' AND d.parte_id IS NULL
     AND d.reemplazado_en IS NULL AND d.duda_motivo = 'zelle_nombre_pending';
  IF v_loose IS NULL THEN
    RAISE EXCEPTION '5: the Zelle name must stay as a pending datum';
  END IF;
END $$;

-- ── §6: recarga word plus a phone creates the part with its number ───────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_serv text; v_num text; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520006');
  v_ev := pg_temp.t452_event(v_conv, 'recarga 59904521', 'wamid.452.6');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.6', 0, 'palabra', 'recarga'),
    pg_temp.t452_item(v_ev, 'wamid.452.6', 1, 'celular', '59904521')), 'exec452-6');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 1 THEN RAISE EXCEPTION '6: want one recarga part, got %', v_n; END IF;
  SELECT p.id, p.servicio INTO v_p, v_serv FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'recarga' THEN RAISE EXCEPTION '6: the part must be recarga, got %', v_serv; END IF;
  SELECT d.valor INTO v_num FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL;
  IF v_num IS DISTINCT FROM '59904521' THEN
    RAISE EXCEPTION '6: the recarga part must carry the number, got %', v_num;
  END IF;
END $$;

-- ── §7: saldo word plus a phone creates the part with its number ─────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_serv text; v_num text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520007');
  v_ev := pg_temp.t452_event(v_conv, 'saldo 59904522', 'wamid.452.7');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.7', 0, 'palabra', 'saldo'),
    pg_temp.t452_item(v_ev, 'wamid.452.7', 1, 'celular', '59904522')), 'exec452-7');
  SELECT p.id, p.servicio INTO v_p, v_serv FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_serv IS DISTINCT FROM 'saldo' THEN RAISE EXCEPTION '7: the part must be saldo, got %', v_serv; END IF;
  SELECT d.valor INTO v_num FROM cerebro_borrador_dato d
   WHERE d.parte_id = v_p AND d.campo = 'numero_recarga' AND d.reemplazado_en IS NULL;
  IF v_num IS DISTINCT FROM '59904522' THEN
    RAISE EXCEPTION '7: the saldo part must carry the number, got %', v_num;
  END IF;
END $$;

-- ── §8: a loose phone with no word/role creates nothing ──────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb; v_n int;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520008');
  v_ev := pg_temp.t452_event(v_conv, '59904523', 'wamid.452.8');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.8', 0, 'celular', '59904523')), 'exec452-8');
  SELECT count(*) INTO v_n FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active';
  IF v_n <> 0 THEN RAISE EXCEPTION '8: a phone alone must not create a part, got %', v_n; END IF;
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_dato d JOIN cerebro_borrador b ON b.id = d.borrador_id
                  WHERE b.conversation_id = v_conv AND d.campo = 'celular' AND d.valor = '59904523'
                    AND d.reemplazado_en IS NULL) THEN
    RAISE EXCEPTION '8: the loose phone must be registered as a datum';
  END IF;
END $$;

-- ── §9: a recarga part with an adjacent amount binds it ──────────────────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_res jsonb;
  v_p uuid; v_price numeric; v_monto numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_price := public._cerebro_minimo_servicio('recarga');
  IF v_price IS NULL THEN RAISE EXCEPTION '9: fixture needs the recarga price'; END IF;
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520009');
  v_ev := pg_temp.t452_event(v_conv, 'recarga 59904524 ' || v_price::text, 'wamid.452.9');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.9', 0, 'palabra', 'recarga'),
    pg_temp.t452_item(v_ev, 'wamid.452.9', 1, 'celular', '59904524'),
    pg_temp.t452_item(v_ev, 'wamid.452.9', 2, 'monto', v_price::text, 'GYD')), 'exec452-9');
  SELECT p.id, p.monto_gyd, p.monto_origen INTO v_p, v_monto, v_origen
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'recarga';
  IF v_monto IS DISTINCT FROM v_price OR v_origen IS DISTINCT FROM 'customer' THEN
    RAISE EXCEPTION '9: the adjacent amount must bind to the recarga part, got monto % origen %', v_monto, v_origen;
  END IF;
END $$;

-- ── §10: a recarga part with no amount takes the remaining deposit ───────────
DO $$
DECLARE
  v_user uuid; v_acc uuid; v_conv uuid; v_ev bigint; v_op uuid; v_res jsonb;
  v_p uuid; v_price numeric; v_monto numeric; v_origen text;
BEGIN
  SELECT p.user_id, p.account_id INTO v_user, v_acc
    FROM whatsapp_config w JOIN profiles p ON p.account_id = w.account_id
   ORDER BY (p.account_role = 'owner') DESC LIMIT 1;
  v_price := public._cerebro_minimo_servicio('recarga');
  v_conv := pg_temp.t452_conv(v_user, v_acc, '59904520010');
  v_op := pg_temp.t452_op(v_conv, v_price);
  PERFORM pg_temp.t452_dep(v_op, v_price, '10');
  v_ev := pg_temp.t452_event(v_conv, 'recarga 59904525', 'wamid.452.10');
  v_res := pg_temp.t452_ingest(v_conv, jsonb_build_array(
    pg_temp.t452_item(v_ev, 'wamid.452.10', 0, 'palabra', 'recarga'),
    pg_temp.t452_item(v_ev, 'wamid.452.10', 1, 'celular', '59904525')), 'exec452-10');
  SELECT p.id, p.monto_gyd, p.monto_origen INTO v_p, v_monto, v_origen
    FROM cerebro_borrador_parte p JOIN cerebro_borrador b ON b.id = p.borrador_id
   WHERE b.conversation_id = v_conv AND p.estado = 'active' AND p.servicio = 'recarga';
  IF v_p IS NULL THEN RAISE EXCEPTION '10: the recarga part must exist'; END IF;
  IF v_monto IS DISTINCT FROM v_price OR v_origen IS DISTINCT FROM 'total' THEN
    RAISE EXCEPTION '10: the only pending recarga part must take the deposit, got monto % origen %', v_monto, v_origen;
  END IF;
END $$;

DO $$ BEGIN RAISE EXCEPTION 'ALL PASS (rolled back on purpose)'; END $$;
ROLLBACK;
