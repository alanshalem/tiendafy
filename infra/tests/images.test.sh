#!/usr/bin/env bash
# Guarda de las imágenes de runtime (api, admin y storefront): el escaneo de Trivy del
# CI frena la publicación con cualquier CRITICAL/HIGH con arreglo, así que la
# etapa final de cada Dockerfile tiene que:
#   - tomar los parches de seguridad del sistema al construirse (apk upgrade en
#     Alpine, apt-get upgrade en la api, que es Ubuntu): las imágenes base salen
#     con paquetes atrasados (busybox, OpenSSL, curl, musl…);
#   - volver a correr sin privilegios después de actualizar;
#   - en el storefront, no llevar npm, npx, corepack ni yarn: el runtime solo
#     corre `node storefront/server.js`, y el npm que trae la imagen de node
#     arrastra node-tar con sus CVE.
#
#   bash infra/tests/images.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
fails=0
ok() { echo "  ok   $1"; }
fail() { echo "  FALLA $1"; fails=$((fails + 1)); }

# La etapa final: desde el último FROM hasta el fin del archivo.
final_stage() { awk '/^FROM /{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$1"; }

admin="$(final_stage "$repo/admin/Dockerfile")"
storefront="$(final_stage "$repo/storefront/Dockerfile")"
api="$(final_stage "$repo/backend/Dockerfile")"

grep -q 'apt-get upgrade -y' <<<"$api" \
  && ok 'api: la etapa final toma los parches de Ubuntu' || fail 'api: falta apt-get upgrade en la etapa final'
# El upgrade corre como root (el USER de la base) y la etapa termina en el usuario app.
awk '/apt-get upgrade/{u=NR} /^USER /{s=NR} END{exit !(u && s > u)}' <<<"$api" \
  && ok 'api: actualiza antes de pasar al usuario sin privilegios' || fail 'api: el apt-get upgrade tiene que ir antes del USER'
grep -q '^USER \$APP_UID' <<<"$api" \
  && ok 'api: sigue corriendo como el usuario app (APP_UID)' || fail 'api: la etapa final no termina en USER $APP_UID'

grep -q 'apk upgrade --no-cache' <<<"$admin" \
  && ok 'admin: la etapa final toma los parches de Alpine' || fail 'admin: falta apk upgrade en la etapa final'
# nginx-unprivileged corre como 101: el upgrade necesita root y después vuelve a 101.
grep -q '^USER 101' <<<"$admin" \
  && ok 'admin: vuelve a correr como el usuario sin privilegios (101)' || fail 'admin: la etapa final no vuelve a USER 101'

grep -q 'apk upgrade --no-cache' <<<"$storefront" \
  && ok 'storefront: la etapa final toma los parches de Alpine' || fail 'storefront: falta apk upgrade en la etapa final'
for tool in /usr/local/lib/node_modules/npm /usr/local/lib/node_modules/corepack /usr/local/bin/npx /usr/local/bin/yarn; do
  grep -q -- "$tool" <<<"$storefront" \
    && ok "storefront: saca $tool" || fail "storefront: no saca $tool del runtime"
done
grep -q '^USER node' <<<"$storefront" \
  && ok 'storefront: sigue corriendo como node' || fail 'storefront: la etapa final no termina en USER node'

[ "$fails" -eq 0 ] && echo 'imágenes: todo bien' || { echo "imágenes: $fails falla(s)"; exit 1; }
