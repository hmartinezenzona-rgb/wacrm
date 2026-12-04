#!/usr/bin/env bash
# Vuelve NEW_STAGING a la release anterior.
#
#   ./infra/deployment/rollback-wacrm-staging.sh          # a la que marca `anterior`
#   ./infra/deployment/rollback-wacrm-staging.sh <sha>    # a una concreta
#
# Solo mueve un symlink y reinicia. No compila, no sube nada y no borra la
# release de la que se viene: si el rollback tampoco sirve, se puede volver.
#
# La anterior NO se adivina. Se lee del symlink `anterior`, que el despliegue
# deja puesto. Ordenar por fecha no vale —el tar es reproducible y todo se
# extrae con mtime de 1970— y listar directorios con `*/` metia el propio
# `current` en la lista, con lo que el rollback podia apuntarlo a si mismo.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-comun.sh"

DESTINO="${1:-}"

paso "Releases en $HOST_STAGING"
ssh $SSH_OPTS "$HOST_STAGING" "
    cd $RELEASES 2>/dev/null || { echo '  (no hay $RELEASES)'; exit 1; }
    activa=\$(readlink -f current 2>/dev/null || true)
    previa=\$(readlink -f anterior 2>/dev/null || true)
    find . -maxdepth 1 -mindepth 1 -type d -print | sort | while read -r d; do
        real=\$(readlink -f \"\$d\")
        marca='   '
        [ \"\$real\" = \"\$previa\" ] && marca=' ~ '
        [ \"\$real\" = \"\$activa\" ] && marca='-> '
        echo \"  \$marca \$(basename \$real)  (\$(cat \$real/.next/BUILD_ID 2>/dev/null || echo 'sin BUILD_ID'))\"
    done
    echo '   (-> activa,  ~ anterior)'
" || fatal "no puedo leer las releases"

ACTUAL="$(ssh $SSH_OPTS "$HOST_STAGING" "basename \$(readlink -f $RELEASES/current)" 2>/dev/null || true)"
[[ -n "$ACTUAL" ]] || fatal "no hay una release activa"

if [[ -z "$DESTINO" ]]; then
    DESTINO="$(ssh $SSH_OPTS "$HOST_STAGING" \
        "basename \$(readlink -f $RELEASES/anterior)" 2>/dev/null || true)"
    [[ -n "$DESTINO" ]] \
        || fatal "no hay symlink 'anterior'; indica el sha a mano: $0 <sha>"
fi

[[ "$DESTINO" != "$ACTUAL" ]] || fatal "$DESTINO ya es la release activa"
ssh $SSH_OPTS "$HOST_STAGING" "test -f $RELEASES/$DESTINO/server.js" \
    || fatal "la release $DESTINO no esta completa"

BUILD_DESTINO="$(ssh $SSH_OPTS "$HOST_STAGING" "cat $RELEASES/$DESTINO/.next/BUILD_ID" 2>/dev/null || true)"

paso "Volviendo"
verde "  de   $ACTUAL"
verde "  a    $DESTINO  ($BUILD_DESTINO)"
# Se intercambian: de la que salimos pasa a ser la 'anterior', para poder
# deshacer el rollback sin tener que buscar el sha.
ssh $SSH_OPTS "$HOST_STAGING" "
    set -euo pipefail
    ln -sfn $RELEASES/$ACTUAL $RELEASES/anterior.nuevo
    mv -Tf $RELEASES/anterior.nuevo $RELEASES/anterior
    ln -sfn $RELEASES/$DESTINO $RELEASES/current.nuevo
    mv -Tf $RELEASES/current.nuevo $RELEASES/current
    pm2 restart $PM2_APP --update-env >/dev/null 2>&1
"
sleep 6

paso "Smoke test"
if smoke "$BUILD_DESTINO"; then
    verde "
  De vuelta en $DESTINO"
    echo "  Deshacer este rollback:  $0 $ACTUAL"
else
    fatal "la release $DESTINO tampoco responde. Mirar a mano."
fi
