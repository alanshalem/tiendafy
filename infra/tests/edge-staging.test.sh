#!/usr/bin/env bash
# Guarda del borde de staging (infra/edge/sites/tiendafy.staging.caddy):
#   - cada sitio importa el guardia de staging, y el guardia tiene basic auth
#     (con el usuario en un archivo aparte, fuera de git) que deja pasar SOLO el
#     preflight OPTIONS, y el X-Robots-Tag noindex;
#   - los puertos son los de staging del runbook (API 5081, panel 8091, tienda
#     3901) y ninguno es de producción;
#   - ningún hash ni contraseña en el repo, y git ignora el archivo de usuarios;
#   - el archivo carga DESPUÉS de tiendafy.caddy (el snippet tiendafy_tls se
#     define ahí: importado antes, Caddy no lo encuentra);
#   - el runbook recarga el contenedor que existe (edge-caddy).
#
#   bash infra/tests/edge-staging.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
sites="$here/../edge/sites"
site="$sites/tiendafy.staging.caddy"
runbook="$here/../../docs/go-live-build-once.md"
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

[ -f "$site" ] || { echo "FALLA no existe $site"; exit 1; }
# Sin comentarios: lo que cuenta es la config.
config="$(sed -e 's/#.*$//' "$site")"

# block <dirección>: el bloque de un sitio, de su línea de apertura a la `}` de
# la columna 0 que lo cierra.
block() { awk -v head="$1 {" '$0 == head { f = 1 } f { print } f && /^}/ { exit }' <<< "$config"; }

guard="$(awk '/^\(tiendafy_staging_guard\) \{/ { f = 1 } f { print } f && /^}/ { exit }' <<< "$config")"
[ -n "$guard" ] || fail 'falta el snippet (tiendafy_staging_guard)'
grep -q 'X-Robots-Tag "noindex, nofollow"' <<< "$guard" && ok 'el guardia pone X-Robots-Tag noindex' ||
  fail 'el guardia no pone X-Robots-Tag "noindex, nofollow"'
grep -qE '^[[:space:]]*@tiendafy_staging_auth not method OPTIONS$' <<< "$guard" &&
  grep -qE '^[[:space:]]*basic_auth @tiendafy_staging_auth \{$' <<< "$guard" &&
  ok 'basic auth para todo menos el preflight OPTIONS' ||
  fail 'el basic auth no es "todo menos OPTIONS" (@tiendafy_staging_auth not method OPTIONS)'
grep -qE '^[[:space:]]*import tiendafy\.staging\.users$' <<< "$guard" && ok 'los usuarios salen de tiendafy.staging.users' ||
  fail 'el basic auth no importa tiendafy.staging.users'

for spec in 'api.staging.{$TIENDAFY_DOMAIN}|5081' 'admin.staging.{$TIENDAFY_DOMAIN}|8091' \
  'staging.{$TIENDAFY_DOMAIN}, *.staging.{$TIENDAFY_DOMAIN}|3901'; do
  addr="${spec%|*}" port="${spec#*|}"
  b="$(block "$addr")"
  if [ -z "$b" ]; then
    fail "no hay un sitio \"$addr\""
    continue
  fi
  grep -qE '^[[:space:]]*import tiendafy_staging_guard$' <<< "$b" && ok "$addr: basic auth y noindex" ||
    fail "$addr: no importa tiendafy_staging_guard"
  grep -qE '^[[:space:]]*import tiendafy_tls$' <<< "$b" && ok "$addr: certificado por DNS-01" ||
    fail "$addr: no importa tiendafy_tls"
  grep -qxE "[[:space:]]*reverse_proxy 172\.17\.0\.1:$port" <<< "$b" && ok "$addr: va al puerto de staging $port" ||
    fail "$addr: no va a 172.17.0.1:$port"
done
# Un sitio más, sin el guardia, quedaría abierto.
sites_n="$(grep -cE '^[^[:space:](}].* \{$' <<< "$config")"
guarded_n="$(grep -cE '^[[:space:]]*import tiendafy_staging_guard$' <<< "$config")"
[ "$sites_n" = "$guarded_n" ] && ok "los $sites_n sitios tienen el guardia" ||
  fail "hay $sites_n sitios y solo $guarded_n importan el guardia"
prod_hits=""
for prod_port in 5080 3900 8090 3000; do
  grep -qE "reverse_proxy [0-9.]+:$prod_port\$" <<< "$config" && prod_hits="$prod_hits $prod_port"
done
[ -z "$prod_hits" ] && ok 'ningún sitio va a un puerto de producción' ||
  fail "un sitio de staging va a un puerto de producción:$prod_hits"

grep -qE '\$2[aby]\$' "$site" && fail 'hay un hash bcrypt en el repo' || ok 'ningún hash en el repo'
grep -qxF '*.users' "$sites/.gitignore" 2> /dev/null && ok 'git ignora los archivos de usuarios' ||
  fail 'infra/edge/sites/.gitignore no ignora *.users'

# El orden en que `import sites/*.caddy` los carga (el de la glob, por bytes).
first="$(printf '%s\n' tiendafy.caddy tiendafy.staging.caddy | LC_ALL=C sort | head -n 1)"
[ "$first" = tiendafy.caddy ] && ok 'carga después de tiendafy.caddy (donde está tiendafy_tls)' ||
  fail 'tiendafy.staging.caddy cargaría antes que tiendafy.caddy'

# El runbook recarga el contenedor que existe en la VPS.
grep -q 'docker exec edge-caddy caddy reload' "$runbook" && ok 'el runbook recarga edge-caddy' ||
  fail 'el runbook no recarga con docker exec edge-caddy caddy reload'
grep -q 'edge-caddy-1' "$runbook" && fail 'el runbook nombra edge-caddy-1 (en la VPS es edge-caddy)' ||
  ok 'el runbook no nombra edge-caddy-1'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
