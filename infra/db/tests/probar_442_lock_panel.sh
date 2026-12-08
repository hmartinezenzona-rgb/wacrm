#!/usr/bin/env bash
# Two-session check for migration 442a: crm_verificar_deposito (and
# crm_forzar_verificacion) take the per-conversation advisory lock BEFORE any
# row lock, so a panel verification and a bot writer on the same conversation
# serialise instead of deadlocking on the operation row.
#
#   probar_442_lock_panel.sh                  # GREEN run: loads 442a in the
#                                             # panel session (must wait)
#   probar_442_lock_panel.sh --sin-migracion  # RED run: live bodies, must not wait
#
# Needs .env.staging (real staging) and holds the shared staging flock for the
# whole run, so it serialises with every other staging command while its own
# two sessions run at the same time. Test 1 runs entirely in transactions that
# ROLLBACK. Test 2 commits a synthetic fixture only so the second session can
# see it, and deletes it (and restores the config keys) in the cleanup step.
# Never touches production.
set -uo pipefail

RAIZ="$(cd "$(dirname "$0")/../../.." && pwd)"
# shellcheck source=../lib-migracion.sh
source "$RAIZ/infra/db/lib-migracion.sh"

MIG="$RAIZ/supabase/migrations/442a_pedido_borrador_panel_lock.sql"
CON_MIGRACION=1
[[ "${1:-}" == "--sin-migracion" ]] && CON_MIGRACION=0

# Serialise with every other staging command; keep our own two sessions inside.
if [[ "${WACRM_442_LOCKED:-}" != 1 ]]; then
    export WACRM_442_LOCKED=1
    exec flock "$HOME/.cache/wacrm-staging.lock" "$0" "$@"
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/probar-442-XXXXXX")
trap 'rm -rf "$TMP"' EXIT
[[ -f "$RAIZ/.env.staging" ]] || die "falta $RAIZ/.env.staging"
[[ -f "$MIG" ]] || die "no existe la migracion: $MIG"

CONV1='00000000-0000-4000-8000-000000044200'
CONV2='00000000-0000-4000-8000-000000044201'
CONV3='00000000-0000-4000-8000-000000044202'

# The harness changes two global config keys; capture and restore them.
CONFIG_ANTES=$(printf "SELECT clave || '|' || coalesce(valor, '') FROM cerebro_config WHERE clave IN ('pedido_borrador_modo','pedido_borrador_canario') ORDER BY clave;" | psql_staging)
MODO_PREVIO=$(sed -n 's/^pedido_borrador_modo|//p' <<<"$CONFIG_ANTES")
CANARIO_PREVIO=$(sed -n 's/^pedido_borrador_canario|//p' <<<"$CONFIG_ANTES")
MODO_EXISTE=$(grep -c '^pedido_borrador_modo|' <<<"$CONFIG_ANTES")
CANARIO_EXISTE=$(grep -c '^pedido_borrador_canario|' <<<"$CONFIG_ANTES")

fallos=0
fallo() { printf 'FAIL  %s\n' "$1"; fallos=$((fallos + 1)); }
ok()    { printf 'OK    %s\n' "$1"; }

# The session files carry their own BEGIN/COMMIT/ROLLBACK: never strip them here.
psql_file() { psql_staging < "$1"; }

# ─── fixtures ───────────────────────────────────────────────────────────────
# $1 = conversation uuid, $2 = card last digit, $3 = phone/number suffix
fixtures() {
    cat <<SQL
DO \$\$
DECLARE
  v_owner uuid := gen_random_uuid();
  v_agent uuid := gen_random_uuid();
  v_acc uuid; v_contact uuid; v_op uuid; v_borr uuid; v_parte uuid; v_ref text;
BEGIN
  INSERT INTO auth.users (id, instance_id, aud, role, email, encrypted_password, email_confirmed_at, created_at, updated_at, raw_app_meta_data, raw_user_meta_data, is_sso_user, is_anonymous)
  VALUES (v_owner,'00000000-0000-0000-0000-000000000000','authenticated','authenticated','p442lock-owner-'||v_owner||'@test.invalid','\$2a\$10\$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK',now(),now(),now(),'{}'::jsonb,'{}'::jsonb,false,false),
         (v_agent,'00000000-0000-0000-0000-000000000000','authenticated','authenticated','p442lock-agent-'||v_agent||'@test.invalid','\$2a\$10\$abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJK',now(),now(),now(),'{}'::jsonb,'{}'::jsonb,false,false);
  INSERT INTO accounts (id, name, owner_user_id) VALUES (gen_random_uuid(), 'PRUEBA p442 lock ${1}', v_owner) RETURNING id INTO v_acc;
  INSERT INTO profiles (id, user_id, full_name, email, account_id, account_role) VALUES
    (gen_random_uuid(), v_owner, 'p442 lock owner', 'p442lock-owner-'||v_owner||'@test.invalid', v_acc, 'owner'),
    (gen_random_uuid(), v_agent, 'p442 lock agent', 'p442lock-agent-'||v_agent||'@test.invalid', v_acc, 'agent');
  INSERT INTO contacts (id, user_id, phone, name, account_id)
    VALUES (gen_random_uuid(), v_owner, '1555004420${3}', 'PRUEBA p442 lock ${1}', v_acc) RETURNING id INTO v_contact;
  INSERT INTO conversations (id, user_id, contact_id, account_id)
    VALUES ('${1}', v_owner, v_contact, v_acc);
  INSERT INTO cerebro_config (clave, valor) VALUES ('pedido_borrador_modo', 'sombra')
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
  UPDATE cerebro_config SET valor = btrim(coalesce(valor, '') || ',' || '${1}', ',')
    WHERE clave = 'pedido_borrador_canario';
  -- Test 2 calls the panel from another session: leave it the acting user.
  INSERT INTO cerebro_config (clave, valor) VALUES ('p442lock_agent', v_agent::text)
    ON CONFLICT (clave) DO UPDATE SET valor = EXCLUDED.valor;
  v_op := cerebro_crear_operacion('${1}', 5000, 'GYD', '3cf01654-cd27-47c1-ac92-62abf5435751');
  SELECT (coalesce(max(trans_id::numeric), 20000000000000) + 1)::text INTO v_ref
    FROM depositos_mmg WHERE trans_id ~ '^[0-9]+\$';
  INSERT INTO depositos_mmg (trans_id, monto, moneda, recibido_en, titular, asunto)
    VALUES (v_ref, 5000, 'GYD', now(), 'PRUEBA p442 lock titular', 'p442lock');
  INSERT INTO cerebro_borrador (conversation_id) VALUES ('${1}') RETURNING id INTO v_borr;
  INSERT INTO cerebro_borrador_parte (borrador_id, posicion, servicio, monto_gyd)
    VALUES (v_borr, 1, 'cuban_card', 5000) RETURNING id INTO v_parte;
  INSERT INTO cerebro_borrador_dato (borrador_id, parte_id, campo, valor, estado, origen) VALUES
    (v_borr, v_parte, 'tarjeta', '920000000000000${2}', 'given', 'vision'),
    (v_borr, v_parte, 'celular', '5990000${3}', 'given', 'text');
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  PERFORM set_config('p442.op', v_op::text, false);
  PERFORM set_config('p442.ref', v_ref, false);
END \$\$;
SQL
}

limpiar() {
    local set_modo set_canario
    if [[ "$MODO_EXISTE" == 1 ]]; then
        set_modo="UPDATE cerebro_config SET valor = '${MODO_PREVIO}' WHERE clave = 'pedido_borrador_modo';"
    else
        set_modo="DELETE FROM cerebro_config WHERE clave = 'pedido_borrador_modo';"
    fi
    if [[ "$CANARIO_EXISTE" == 1 ]]; then
        set_canario="UPDATE cerebro_config SET valor = '${CANARIO_PREVIO}' WHERE clave = 'pedido_borrador_canario';"
    else
        set_canario="DELETE FROM cerebro_config WHERE clave = 'pedido_borrador_canario';"
    fi
    cat <<SQL
DO \$\$
DECLARE v_acc uuid;
BEGIN
  SELECT account_id INTO v_acc FROM conversations WHERE id IN ('${CONV1}','${CONV2}');
  DELETE FROM cerebro_borrador WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM depositos_mmg WHERE asunto = 'p442lock';
  DELETE FROM remittance_admin_audit WHERE row_id IN (SELECT id FROM remittance_operations WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}'));
  DELETE FROM remittance_beneficiaries WHERE operation_id IN (SELECT id FROM remittance_operations WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}'));
  DELETE FROM remittance_operations WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM cerebro_objetivo_envio WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM cerebro_beneficiario_parcial WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM tool_execution_log WHERE conversation_id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM conversations WHERE id IN ('${CONV1}','${CONV2}','${CONV3}');
  DELETE FROM contacts WHERE account_id = v_acc;
  DELETE FROM profiles WHERE account_id = v_acc;
  DELETE FROM accounts WHERE id = v_acc;
  DELETE FROM auth.users WHERE email LIKE 'p442lock-%@test.invalid';
  DELETE FROM cerebro_config WHERE clave = 'p442lock_agent';
  ${set_modo}
  ${set_canario}
END \$\$;
SQL
}

# ─── test 1: the panel waits for the held advisory lock ─────────────────────
{
    cat <<SQL
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('cerebro_servicio:${CONV1}', 0));
SELECT pg_sleep(4);
ROLLBACK;
SQL
} > "$TMP/sesion-a.sql"

{
    echo 'BEGIN;'
    [[ $CON_MIGRACION -eq 1 ]] && cat "$MIG"
    fixtures "$CONV1" 1 1
    cat <<'SQL'
DO $$
DECLARE v_t0 timestamptz; v_t1 timestamptz; v_res jsonb; v_op uuid; v_ref text;
BEGIN
  SELECT current_setting('p442.op')::uuid, current_setting('p442.ref') INTO v_op, v_ref;
  v_t0 := clock_timestamp();
  SELECT crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000))) INTO v_res;
  v_t1 := clock_timestamp();
  RAISE NOTICE 'ELAPSED %', round(extract(epoch FROM (v_t1 - v_t0)) * 1000);
  RAISE NOTICE 'RESULT %', v_res ->> 'resultado';
END $$;
SQL
    echo 'ROLLBACK;'
} > "$TMP/sesion-b.sql"

psql_file "$TMP/sesion-a.sql" > "$TMP/a.out" 2>&1 &
PID_A=$!
sleep 1
psql_file "$TMP/sesion-b.sql" > "$TMP/b.out" 2>&1
B_RC=$?
wait "$PID_A"; A_RC=$?

if [[ $B_RC -ne 0 ]] || grep -q 'ERROR' "$TMP/b.out"; then
    fallo "test 1: the panel session failed: $(grep -m1 -oE 'ERROR: .*' "$TMP/b.out")"
else
    ELAPSED=$(grep -oE 'ELAPSED [0-9]+' "$TMP/b.out" | grep -oE '[0-9]+' | tail -1)
    RESULT=$(grep -oE 'RESULT .*' "$TMP/b.out" | head -1 | cut -d' ' -f2)
    [[ "$RESULT" == "verificado" ]] || fallo "test 1: the panel did not verify the deposit (result ${RESULT:-none})"
    if [[ $CON_MIGRACION -eq 1 ]]; then
        [[ ${ELAPSED:-0} -ge 1500 ]] \
            && ok "test 1: the panel waited ${ELAPSED} ms for the held advisory lock" \
            || fallo "test 1: the panel did not wait for the advisory lock (${ELAPSED:-?} ms)"
    else
        [[ ${ELAPSED:-99999} -lt 1500 ]] \
            && ok "test 1 (RED): live bodies do not take the advisory lock (${ELAPSED} ms)" \
            || fallo "test 1 (RED): an un-migrated body unexpectedly waited ${ELAPSED:-?} ms"
    fi
fi
[[ $A_RC -eq 0 ]] || fallo "test 1: the lock-holding session failed"

# ─── test 2: panel verification and a bot writer, no deadlock ───────────────
{
    echo 'BEGIN;'
    fixtures "$CONV2" 2 2
    echo 'COMMIT;'
} > "$TMP/setup2.sql"
psql_file "$TMP/setup2.sql" > "$TMP/setup2.out" 2>&1
if grep -q 'ERROR' "$TMP/setup2.out"; then
    fallo "test 2: fixture setup failed: $(grep -m1 -oE 'ERROR: .*' "$TMP/setup2.out")"
fi

{
    echo 'BEGIN;'
    cat <<SQL
DO \$\$
DECLARE v_op uuid; v_ref text; v_agent uuid;
BEGIN
  SELECT valor::uuid INTO v_agent FROM cerebro_config WHERE clave = 'p442lock_agent';
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_agent, 'role', 'authenticated')::text, true);
  SELECT o.id INTO v_op FROM remittance_operations o
   WHERE o.conversation_id = '${CONV2}' AND o.status = 'deposit_verification'
   ORDER BY o.created_at DESC LIMIT 1;
  SELECT trans_id INTO v_ref FROM depositos_mmg
   WHERE asunto = 'p442lock' AND consumido_en IS NULL
   ORDER BY recibido_en DESC LIMIT 1;
  PERFORM crm_verificar_deposito(v_op, jsonb_build_array(jsonb_build_object('ref', v_ref, 'amount', 5000)));
END \$\$;
ROLLBACK;
SQL
} > "$TMP/sesion-c.sql"

{
    echo 'BEGIN;'
    cat <<SQL
DO \$\$
DECLARE v_res jsonb;
BEGIN
  PERFORM pg_sleep(1);
  SELECT cerebro_registrar_envio('${CONV2}', NULL, 'agent:prueba', 'EX-P442-LOCK') INTO v_res;
  RAISE NOTICE 'RESULT %', coalesce(v_res ->> 'resultado', v_res ->> 'motivo');
END \$\$;
ROLLBACK;
SQL
} > "$TMP/sesion-d.sql"

psql_file "$TMP/sesion-c.sql" > "$TMP/c.out" 2>&1 &
PID_C=$!
psql_file "$TMP/sesion-d.sql" > "$TMP/d.out" 2>&1
D_RC=$?
if wait "$PID_C"; then C_RC=0; else C_RC=$?; fi

if grep -qi 'deadlock' "$TMP/c.out" "$TMP/d.out"; then
    fallo "test 2: deadlock detected between the panel and the bot writer"
elif [[ $C_RC -ne 0 || $D_RC -ne 0 ]]; then
    fallo "test 2: a session failed ($(grep -m1 -hoE 'ERROR: .*' "$TMP/c.out" "$TMP/d.out" | head -1))"
else
    ok "test 2: panel verification and bot writer on one conversation both completed"
fi

# ─── test 3: a busy lock defers the late re-cross (442b only) ───────────────
if [[ $CON_MIGRACION -eq 1 ]]; then
    {
        cat <<SQL
BEGIN;
SELECT pg_advisory_xact_lock(hashtextextended('cerebro_servicio:${CONV3}', 0));
SELECT pg_sleep(3);
ROLLBACK;
SQL
    } > "$TMP/sesion-e.sql"

    {
        echo 'BEGIN;'
        cat "$MIG"
        cat "$RAIZ/supabase/migrations/442b_pedido_borrador_panel_hook.sql"
        fixtures "$CONV3" 3 3
        cat <<SQL
DO \$\$
DECLARE v_op uuid; v_ref text; v_acc uuid;
BEGIN
  SELECT current_setting('p442.op')::uuid, current_setting('p442.ref') INTO v_op, v_ref;
  UPDATE remittance_operations SET status = 'ready_to_transfer', delivery_method = 'cuban_card' WHERE id = v_op;
  UPDATE depositos_mmg SET operation_id = v_op, consumido_en = now() WHERE trans_id = v_ref;
  SELECT account_id INTO v_acc FROM remittance_operations WHERE id = v_op;
  INSERT INTO remittance_admin_audit (account_id, table_name, row_id, field_name, action, actor, reason, before, after)
  VALUES (v_acc, 'remittance_operations', v_op, 'status', 'automation_late_deposit_verification', NULL,
          'p442 lock test: busy lock', jsonb_build_object('status', 'deposit_verification'),
          jsonb_build_object('status', 'ready_to_transfer'));
  IF NOT EXISTS (SELECT 1 FROM cerebro_borrador_evento e
                  WHERE e.conversation_id = '${CONV3}' AND e.tipo = 'signal'
                    AND e.entrada ->> 'resultado' = 'pending_materialization') THEN
    RAISE EXCEPTION 'test 3: a busy lock did not log pending_materialization';
  END IF;
  IF EXISTS (SELECT 1 FROM remittance_beneficiaries b
               JOIN remittance_operations o ON o.id = b.operation_id
              WHERE o.conversation_id = '${CONV3}') THEN
    RAISE EXCEPTION 'test 3: the busy lock still materialized recipients';
  END IF;
END \$\$;
ROLLBACK;
SQL
    } > "$TMP/sesion-f.sql"

    psql_file "$TMP/sesion-e.sql" > "$TMP/e.out" 2>&1 &
    PID_E=$!
    sleep 0.8
    psql_file "$TMP/sesion-f.sql" > "$TMP/f.out" 2>&1
    F_RC=$?
    wait "$PID_E"; E_RC=$?
    if [[ $F_RC -eq 0 ]] && ! grep -q 'ERROR' "$TMP/f.out"; then
        ok "test 3: the late re-cross with a busy lock logged pending_materialization"
    else
        fallo "test 3: $(grep -m1 -oE 'ERROR: .*' "$TMP/f.out")"
    fi
    [[ $E_RC -eq 0 ]] || fallo "test 3: the lock-holding session failed"
fi

# ─── cleanup (committed fixture of test 2 and the config keys) ──────────────
psql_file <(limpiar) > "$TMP/limpieza.out" 2>&1
if grep -q 'ERROR' "$TMP/limpieza.out"; then
    fallo "cleanup failed: $(grep -m1 -oE 'ERROR: .*' "$TMP/limpieza.out")"
fi

if [[ $fallos -eq 0 ]]; then
    echo "ALL PASS (con migracion: $CON_MIGRACION)"
    exit 0
fi
echo "FAILED ($fallos)"
exit 1
