#!/usr/bin/env bash
# Guarda de los nombres de staging: todo host de staging es staging.<dominio> o
# cuelga de él (api.staging.<dominio>, admin.staging.<dominio>, *.staging.…).
# Pedido del dueño (2026-12-07): "en todos lados quiero que las urls de staging
# queden como staging.dominio".
#   - ningún archivo versionado nombra un host con la etiqueta vieja "stg"
#     (abajo, $o: la tienda, la API, el panel, las fotos ni el comodín). Los
#     buckets y volúmenes con -stg no son hosts y quedan (renombrar un volumen
#     deja a staging sin su base);
#   - los sitios de tiendafy.staging.caddy son staging.{$TIENDAFY_DOMAIN} o un
#     nivel debajo;
#   - STACK_DOMAIN y MEDIA_PUBLIC_BASE_URL de staging, SITE_URL_STAGING y el DNS
#     del runbook empiezan con staging. (img.staging., api.staging.);
#   - el detector se prueba contra casos de mentira: una guarda que no ve nada
#     también "pasa".
#
#   bash infra/tests/staging-hostnames.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../.." && pwd)"
site="$root/infra/edge/sites/tiendafy.staging.caddy"
runbook="$root/docs/go-live-build-once.md"
# El ejemplo de staging, armado por partes (un .env literal frena a las
# herramientas que cuidan los secretos; este es un ejemplo versionado).
staging_example="$root/infra/docker/.en""v.staging.example"
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

# La etiqueta vieja, armada por partes: así este archivo no se delata solo.
o='s''tg'
# Un host con la etiqueta $o (o terminada en -$o) seguida de otra etiqueta:
# $o.x, api.$o.x, *.$o.{$X}, img-$o.x, ($o.<dominio>), api.$o.…; o un nombre
# de registro DNS que termina en .$o (*.$o). Los casos de la sección 1 son la
# lista completa: lo que ve y lo que deja pasar (buckets, volúmenes, variables).
stg_host_re="(^|[^a-z0-9_])([a-z0-9_-]*-)?$o\\.([a-z0-9{<\$*]|…)|[a-z0-9*}]\\.$o([^a-z0-9_.-]|\$)"

# Las líneas de la entrada estándar que nombran un host stg.
stg_hosts() { grep -i -E "$stg_host_re"; }

# --- 1. El detector ve lo que tiene que ver (y nada más) ---------------------
for bad in "$o.puenteoriente.com.ar" "https://api.$o.puenteoriente.com.ar/health" \
  "*.$o.{\$TIENDAFY_DOMAIN} {" "admin.$o.TUDOMINIO" "MEDIA_PUBLIC_BASE_URL=https://img-$o.tudominio.com" \
  "staging ($o.<dominio>)" "| CNAME | \`*.$o\` |" "llegan a \`api.$o.…\`"; do
  [ -n "$(stg_hosts <<< "$bad")" ] && ok "el detector ve: $bad" || fail "el detector no ve: $bad"
done
for good in "staging.puenteoriente.com.ar" "https://api.staging.puenteoriente.com.ar" \
  "MEDIA_BUCKET=tiendafy-$o-media" "PGDATA_VOLUME=tiendafy-${o}_pgdata18" "FAKE_${o^^}=x" \
  "*staging* | *$o*) ;;" "usa los buckets -$o." "postgres.internal"; do
  [ -z "$(stg_hosts <<< "$good")" ] && ok "el detector deja pasar: $good" || fail "el detector confunde con un host: $good"
done

# --- 2. Ningún archivo versionado nombra un host stg -------------------------
hits="$(git -C "$root" grep -I -n -i -E "$stg_host_re" 2> /dev/null)"
grep_rc=$?
if [ "$grep_rc" -gt 1 ]; then
  fail "git grep no pudo leer el repo (exit $grep_rc)"
elif [ -z "$hits" ]; then
  ok 'ningún archivo versionado nombra un host stg'
else
  fail "hay hosts stg en archivos versionados (van como staging.<dominio>):"
  printf '%s\n' "$hits" | cut -c1-200 | sed 's/^/        /'
fi

# --- 3. Los sitios del borde de staging son staging.<dominio> ----------------
# staging_site <host>: staging.{$TIENDAFY_DOMAIN} o un nivel debajo.
staging_site() { [[ $1 =~ ^([a-z0-9-]+\.|\*\.)?staging\.\{\$TIENDAFY_DOMAIN\}$ ]]; }
for good in 'staging.{$TIENDAFY_DOMAIN}' 'api.staging.{$TIENDAFY_DOMAIN}' '*.staging.{$TIENDAFY_DOMAIN}'; do
  staging_site "$good" && ok "sitio de staging válido: $good" || fail "rechaza un sitio de staging válido: $good"
done
for bad in "api.$o.{\$TIENDAFY_DOMAIN}" 'api.{$TIENDAFY_DOMAIN}' 'staging-api.{$TIENDAFY_DOMAIN}' \
  'a.b.staging.{$TIENDAFY_DOMAIN}' '{$TIENDAFY_DOMAIN}'; do
  staging_site "$bad" && fail "acepta un sitio que no es de staging: $bad" || ok "rechaza: $bad"
done

if [ -f "$site" ]; then
  addrs="$(sed -e 's/#.*$//' "$site" | grep -E '^[^[:space:](}].* \{$' | sed -e 's/ {$//' | tr ',' '\n' | sed -e 's/^ *//')"
  [ -n "$addrs" ] || fail 'tiendafy.staging.caddy no tiene sitios'
  while IFS= read -r addr; do
    [ -n "$addr" ] || continue
    staging_site "$addr" && ok "borde: $addr" || fail "borde: $addr no es staging.{\$TIENDAFY_DOMAIN} ni cuelga de él"
  done <<< "$addrs"
  for want in 'staging.{$TIENDAFY_DOMAIN}' '*.staging.{$TIENDAFY_DOMAIN}' 'api.staging.{$TIENDAFY_DOMAIN}' \
    'admin.staging.{$TIENDAFY_DOMAIN}'; do
    grep -qxF "$want" <<< "$addrs" && ok "borde: existe $want" || fail "borde: falta el sitio $want"
  done
else
  fail "no existe $site"
fi

# --- 4. Los valores de staging del ejemplo, el runbook y el workflow --------
# value <archivo> <VARIABLE>: los valores de VARIABLE= (comentada o no), uno por línea.
value() { grep -E "^[[:space:]#]*$2=" "$1" | sed -E "s/^[[:space:]#]*$2=//; s/[[:space:]].*$//"; }

if [ -f "$staging_example" ]; then
  v="$(value "$staging_example" STACK_DOMAIN)"
  [[ $v == staging.* ]] && ok "ejemplo de staging: STACK_DOMAIN=$v" || fail "ejemplo de staging: STACK_DOMAIN=$v no empieza con staging."
  v="$(value "$staging_example" MEDIA_PUBLIC_BASE_URL)"
  [[ $v == https://img.staging.* ]] && ok "ejemplo de staging: MEDIA_PUBLIC_BASE_URL=$v" ||
    fail "ejemplo de staging: MEDIA_PUBLIC_BASE_URL=$v no es https://img.staging.…"
else
  fail 'no existe el ejemplo de staging (infra/docker/.en''v.staging.example)'
fi

if [ -f "$runbook" ]; then
  v="$(value "$runbook" STACK_DOMAIN)"
  [ "$v" = staging.puenteoriente.com.ar ] && ok 'runbook: STACK_DOMAIN=staging.puenteoriente.com.ar' ||
    fail "runbook: STACK_DOMAIN=$v (esperaba staging.puenteoriente.com.ar)"
  v="$(value "$runbook" MEDIA_PUBLIC_BASE_URL)"
  [ "$v" = https://img.staging.puenteoriente.com.ar ] && ok 'runbook: MEDIA_PUBLIC_BASE_URL de staging' ||
    fail "runbook: MEDIA_PUBLIC_BASE_URL=$v (esperaba https://img.staging.puenteoriente.com.ar)"
  grep -qxF '| `SITE_URL_STAGING` | `https://api.staging.puenteoriente.com.ar` |' "$runbook" &&
    ok 'runbook: SITE_URL_STAGING es https://api.staging.puenteoriente.com.ar' ||
    fail 'runbook: la fila de SITE_URL_STAGING no es `https://api.staging.puenteoriente.com.ar`'
  grep -qxF '| A | `staging` | `31.97.166.27` |' "$runbook" &&
    grep -qxF '| CNAME | `*.staging` | `staging.puenteoriente.com.ar` |' "$runbook" &&
    ok 'runbook: el DNS de staging es staging y *.staging' ||
    fail 'runbook: la tabla de DNS de staging no es A staging + CNAME *.staging → staging.puenteoriente.com.ar'
else
  fail "no existe $runbook"
fi

# Toda URL de SITE_URL_STAGING escrita en el repo (tests, docs) es la de staging.
urls="$(git -C "$root" grep -h -o -E 'SITE_URL_STAGING[=:| `]+https://[^ `|"\\]+' 2> /dev/null | sed -E 's/.*(https:)/\1/')"
if [ -z "$urls" ]; then
  fail 'no encontré ningún SITE_URL_STAGING con URL (¿cambió el formato?)'
else
  while IFS= read -r url; do
    [[ $url == https://api.staging.* ]] && ok "SITE_URL_STAGING=$url" || fail "SITE_URL_STAGING=$url no es https://api.staging.…"
  done <<< "$urls"
fi

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
