#!/usr/bin/env bash
# Publica un artifact en NEW_STAGING de forma atomica, con vuelta atras.
#
#   ./infra/deployment/deploy-wacrm-staging.sh <sha>
#
# El corte es un symlink: la release nueva se sube entera y se verifica ANTES
# de que `current` la apunte. Si el smoke test falla despues del restart, se
# vuelve sola a la anterior.

source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-comun.sh"

SHA="${1:-}"
[[ -n "$SHA" ]] || fatal "uso: $0 <sha>   (el que imprimio build-wacrm.sh)"

RAIZ="$(verificar_repo)"
DIST="$RAIZ/dist"
TAR="$DIST/wacrm-$SHA.tar.gz"
[[ -f "$TAR" ]] || fatal "no encuentro $TAR; compila primero"
BUILD_ID="$(cat "$DIST/wacrm-$SHA.buildid")"

paso "Artifact"
verde "  commit   $SHA"
verde "  BUILD_ID $BUILD_ID"
( cd "$DIST" && sha256sum -c "wacrm-$SHA.tar.gz.sha256" ) \
    || fatal "el artifact no cuadra con su sha256"

# Y que sea de ESTE entorno, no del otro.
verificar_entorno_del_artifact "$DIST/wacrm-$SHA.manifest.json" \
    "${WACRM_ENTORNO_DESTINO:-staging}"

paso "Estado actual en $HOST_STAGING"
ANTERIOR="$(ssh $SSH_OPTS "$HOST_STAGING" "readlink -f $RELEASES/current 2>/dev/null || true")"
BUILD_ANTERIOR="$(build_id_activo)"
verde "  release activa   ${ANTERIOR:-(ninguna)}"
verde "  BUILD_ID activo  ${BUILD_ANTERIOR:-(ninguno)}"

# La configuracion vive FUERA de la release. Sin esto el proceso arranca sin
# credenciales y el fallo aparece tarde, en la primera peticion que use la base.
ssh $SSH_OPTS "$HOST_STAGING" "test -r $ENV_EXTERNO" \
    || fatal "falta $ENV_EXTERNO en el host (ver infra/deployment/wacrm.env.example)"

paso "Subiendo la release"
ssh $SSH_OPTS "$HOST_STAGING" "mkdir -p $RELEASES/$SHA.parcial"
scp $SSH_OPTS -q "$TAR" "$HOST_STAGING:/tmp/wacrm-$SHA.tar.gz"
ssh $SSH_OPTS "$HOST_STAGING" "
    set -euo pipefail
    tar xzf /tmp/wacrm-$SHA.tar.gz -C $RELEASES/$SHA.parcial
    rm -f /tmp/wacrm-$SHA.tar.gz
"

paso "Verificando la release antes de activarla"
# Se comprueba en el destino, no en origen: lo que importa es lo que llego.
ssh $SSH_OPTS "$HOST_STAGING" "
    set -euo pipefail
    d=$RELEASES/$SHA.parcial
    test -f \$d/server.js            || { echo 'falta server.js'; exit 1; }
    test -d \$d/node_modules         || { echo 'falta node_modules'; exit 1; }
    test -d \$d/.next/static         || { echo 'faltan los estaticos'; exit 1; }
    test -f \$d/.next/BUILD_ID       || { echo 'falta BUILD_ID'; exit 1; }
    leido=\$(cat \$d/.next/BUILD_ID)
    test \"\$leido\" = '$BUILD_ID'    || { echo \"BUILD_ID \$leido != $BUILD_ID\"; exit 1; }
    # Solo cuando esta completa deja de llamarse .parcial. Un corte a mitad de
    # subida no deja una release a medias con nombre bueno.
    rm -rf $RELEASES/$SHA
    mv $RELEASES/$SHA.parcial $RELEASES/$SHA
" || fatal "la release subida no esta completa; NO se ha tocado current"
verde "  release completa y verificada"

paso "Activando"
# `anterior` se apunta ANTES de mover `current`: es lo que hace que la vuelta
# atras sea deterministica. No se deduce de fechas —el tar es reproducible y
# todas las releases se extraen con la misma mtime de 1970— ni se busca en un
# listado, donde el propio symlink `current` aparecia como si fuera una release.
ssh $SSH_OPTS "$HOST_STAGING" "
    set -euo pipefail
    if [ -e $RELEASES/current ]; then
        ln -sfn \$(readlink -f $RELEASES/current) $RELEASES/anterior.nuevo
        mv -Tf $RELEASES/anterior.nuevo $RELEASES/anterior
    fi
    ln -sfn $RELEASES/$SHA $RELEASES/current.nuevo
    mv -Tf $RELEASES/current.nuevo $RELEASES/current
"
ssh $SSH_OPTS "$HOST_STAGING" "pm2 restart $PM2_APP --update-env >/dev/null 2>&1"
sleep 6

paso "Smoke test"
if smoke "$BUILD_ID"; then
    verde "
  Desplegado: $SHA"
    if [[ -n "$ANTERIOR" && "$ANTERIOR" != "$RELEASES/$SHA" ]]; then
        echo "  Anterior conservada: $ANTERIOR"
        echo "  Volver atras:  ./infra/deployment/rollback-wacrm-staging.sh"
    fi
    # Se conservan la actual y la anterior; el resto, fuera. Se comparan rutas
    # reales: `find -type d` no sigue los symlinks, asi que `current` y
    # `anterior` no pueden acabar en la lista de candidatos a borrar.
    ssh $SSH_OPTS "$HOST_STAGING" "
        set -euo pipefail
        cd $RELEASES 2>/dev/null || exit 0
        activa=\$(readlink -f current || true)
        previa=\$(readlink -f anterior || true)
        find . -maxdepth 1 -mindepth 1 -type d -print | while read -r d; do
            real=\$(readlink -f \"\$d\")
            [ \"\$real\" = \"\$activa\" ] && continue
            [ \"\$real\" = \"\$previa\" ] && continue
            rm -rf \"\$real\"
        done
    " || true
else
    # Antes de dar por mala la release: ¿se llega a la maquina? Si no, el
    # smoke test no ha medido la release, ha medido mi conexion.
    if ! se_llega_al_host; then
        rojo "
  El smoke test fallo, pero NO se llega a $HOST_STAGING."
        rojo "  Eso no dice nada de la release: dice que se corto la conexion."
        rojo "  NO se toca nada. Cuando vuelva la red, comprueba con:"
        rojo "    ./infra/deployment/rollback-wacrm-staging.sh   (para ver el estado)"
        exit 3
    fi
    rojo "
  El smoke test ha fallado."
    if [[ -n "$ANTERIOR" && -n "$BUILD_ANTERIOR" ]]; then
        rojo "  Volviendo a $ANTERIOR"
        ssh $SSH_OPTS "$HOST_STAGING" "
            ln -sfn $ANTERIOR $RELEASES/current.nuevo
            mv -Tf $RELEASES/current.nuevo $RELEASES/current
            ln -sfn $RELEASES/$SHA $RELEASES/anterior.nuevo
            mv -Tf $RELEASES/anterior.nuevo $RELEASES/anterior
            pm2 restart $PM2_APP --update-env >/dev/null 2>&1
        "
        sleep 6
        if smoke "$BUILD_ANTERIOR"; then
            fatal "se volvio a la release anterior, que responde bien. La nueva NO sirve."
        fi
        fatal "se volvio atras y la anterior TAMPOCO responde. Mirar a mano YA."
    fi
    fatal "no habia release anterior a la que volver. El sitio esta caido."
fi
