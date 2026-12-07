#!/usr/bin/env bash
# Guarda de infra/refresh-staging.sh con un `docker` falso en el PATH que
# registra cada llamada y hace de los contenedores de producción y de staging:
#   - con los nombres SWAPEADOS (el target es producción), con un target sin
#     marcador de staging, con la etiqueta de Dokploy de producción, o con el
#     volumen de datos de producción, frena con != 0 sin correr NINGÚN
#     pg_restore; el nombre de producción frena solo, aunque la etiqueta y el
#     volumen sean de staging;
#   - el camino bueno restaura SOLO en staging, migra antes de anonimizar,
#     verifica los restos y recién ahí levanta la app;
#   - con restos sin anonimizar no levanta la app;
#   - el dump vive en una carpeta del $HOME, nunca en /tmp; no queda al
#     terminar, y mientras existe es 0600 en una carpeta 0700 (los permisos se
#     miran en Linux).
#
#   bash infra/tests/refresh-staging.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
refresh="$here/../refresh-staging.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }

mkdir -p "$work/bin"
# Contenedores: <app>-<servicio>-1. FAKE_PROD / FAKE_STG son los App Name de
# verdad; FAKE_LABEL_<app> y FAKE_VOLUME_<app> pisan la etiqueta y el volumen.
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE_LOG"
app_of() { local c="${1%-*-1}"; printf '%s' "$c"; }
known() { case "$(app_of "$1")" in "$FAKE_PROD" | "$FAKE_STG") return 0 ;; esac; return 1; }
var() { local v="$1_$(printf '%s' "$2" | tr -c 'a-zA-Z0-9' '_')"; printf '%s' "${!v:-}"; }
case "$1" in
  inspect)
    if [ "$2" = -f ]; then
      fmt="$3" c="$4"
      known "$c" || exit 1
      app="$(app_of "$c")"
      case "$fmt" in
        *'.Id'*) printf 'id-%s\n' "$c" ;;
        *dokploy.environment*)
          label="$(var FAKE_LABEL "$app")"
          [ -n "$label" ] || { [ "$app" = "$FAKE_PROD" ] && label=production || label=staging; }
          printf '%s\n' "$label" ;;
        *Mounts*)
          vol="$(var FAKE_VOLUME "$app")"
          [ -n "$vol" ] || { [ "$app" = "$FAKE_PROD" ] && vol=tiendafy-prod_pgdata18 || vol=tiendafy-stg_pgdata18; }
          printf '%s \n' "$vol" ;;
      esac
      exit 0
    fi
    known "$2" || exit 1
    exit 0 ;;
  exec)
    shift
    [ "$1" = -i ] && shift
    c="$1"
    shift
    case "$*" in
      *pg_dump*) printf 'PGDMP falso\n' ;;
      *'pg_restore -l'*)
        cat > /dev/null
        # Dónde está el dump mientras existe: en una carpeta del $HOME.
        for f in "$HOME"/.tiendafy-staging.*/prod.dump.tmp; do
          [ -f "$f" ] && echo "dump-en-home" >> "$FAKE_LOG"
        done
        # Los permisos del dump mientras existe (solo se pueden ver en Linux).
        for d in "$HOME"/.tiendafy-staging.*; do
          [ -d "$d" ] && echo "perm dir=$(stat -c %a "$d") dump=$(stat -c %a "$d"/prod.dump.tmp 2> /dev/null)" >> "$FAKE_LOG"
        done ;;
      *pg_restore*) cat > /dev/null ;;
      *__EFMigrationsHistory*) echo 131 ;;
      *anonymize-leftovers* | *'-F |'*)
        cat > /dev/null
        echo "customers|${FAKE_LEFTOVERS:-0}"
        echo "orders|0" ;;
      *psql*) cat > /dev/null ;;
    esac
    exit 0 ;;
  ps) printf 'id-%s\n' "${*##*name=^}" ;;
  start | stop) exit 0 ;;
esac
exit 0
EOF
chmod +x "$work/bin/docker"

stray_tmp() { find /tmp -maxdepth 1 -name 'tiendafy-staging*' 2> /dev/null | wc -l | tr -d ' '; }

caso() { # caso <nombre> <exit: 0|no0> <restaura: si|no> <STAGING_APP_NAME> [VAR=valor…]
  local name="$1" want="$2" restore="$3" stg="$4"
  shift 4
  : > "$work/log"
  rm -rf "${work:?}/home"
  mkdir -p "$work/home"
  local before
  before="$(stray_tmp)"
  env PATH="$work/bin:$PATH" HOME="$work/home" FAKE_LOG="$work/log" FAKE_PROD=tiendafy-stack-bslykm \
    FAKE_STG=tiendafy-staging-x1y2z3 STAGING_APP_NAME="$stg" REFRESH_CONFIRM_SECONDS=0 "$@" \
    bash "$refresh" > "$work/out" 2>&1
  local got=$? problem=""
  [ "$want" = 0 ] && [ "$got" != 0 ] && problem="salió $got, esperaba 0"
  [ "$want" = no0 ] && [ "$got" = 0 ] && problem="salió 0, esperaba != 0"
  if grep -E '^exec' "$work/log" | grep -q 'pg_restore -U'; then
    [ "$restore" = no ] && problem="$problem; corrió un pg_restore"
    grep -E '^exec' "$work/log" | grep 'pg_restore -U' | grep -qv "tiendafy-staging-x1y2z3-postgres-1" &&
      problem="$problem; restauró en un contenedor que no es el de staging"
  else
    [ "$restore" = si ] && problem="$problem; no restauró"
  fi
  [ "$(stray_tmp)" = "$before" ] || problem="$problem; dejó algo en /tmp"
  [ -z "$(ls -A "$work/home")" ] || problem="$problem; dejó la carpeta de trabajo: $(ls -A "$work/home")"
  if [ "$(uname -s)" = Linux ] && [ "$restore" = si ]; then
    grep -q '^perm dir=700 dump=600$' "$work/log" || problem="$problem; el dump no era 0600 en una carpeta 0700 ($(grep '^perm' "$work/log"))"
  fi
  if [ -n "$problem" ]; then
    fail "$name: ${problem#; } — $(tail -n 2 "$work/out" | tr '\n' ' ')"
  else
    echo "ok    $name"
  fi
}

# Los frenos: ninguno llega a un pg_restore.
caso 'sin STAGING_APP_NAME' no0 no ''
caso 'nombres swapeados (target = la app de producción)' no0 no tiendafy-stack-bslykm PROD_APP_NAME=tiendafy-staging-x1y2z3
caso 'target que contiene el nombre de producción' no0 no tiendafy-stack-bslykm-staging
caso 'target sin marcador de staging' no0 no tiendafy-prod
caso 'target con marcador pero etiquetado production en Dokploy' no0 no tiendafy-staging-x1y2z3 FAKE_LABEL_tiendafy_staging_x1y2z3=production
caso 'target sin la etiqueta de staging de Dokploy' no0 no tiendafy-staging-x1y2z3 FAKE_LABEL_tiendafy_staging_x1y2z3=none
caso 'target que monta el volumen de datos de producción' no0 no tiendafy-staging-x1y2z3 FAKE_VOLUME_tiendafy_staging_x1y2z3=tiendafy-prod_pgdata18

# El freno por el NOMBRE de producción, solo: el contenedor existe, tiene la
# etiqueta de staging y un volumen tiendafy-stg_*, y aun así frena por el nombre
# (antes de preguntarle nada a docker).
caso 'target con el nombre de producción, aunque todo lo demás sea de staging' no0 no tiendafy-stack-bslykm-staging \
  FAKE_STG=tiendafy-stack-bslykm-staging FAKE_VOLUME_tiendafy_stack_bslykm_staging=tiendafy-stg_pgdata18
if grep -q 'contiene la app de producción' "$work/out" && [ ! -s "$work/log" ]; then
  echo 'ok    frena por el nombre de producción, sin llamar a docker'
else
  fail "el target con el nombre de producción no frenó por el nombre: $(tail -n 2 "$work/out" | tr '\n' ' '); docker: $(tr '\n' ' ' < "$work/log")"
fi

# El camino bueno, y el que encuentra restos.
caso 'staging de verdad: restaura, migra, anonimiza y levanta' 0 si tiendafy-staging-x1y2z3
order="$(grep -nE 'pg_restore -U|start -a tiendafy-staging-x1y2z3-migrate-1|anonymize_staging|-F \|' "$work/log" | cut -d: -f1 | tr '\n' ' ')"
restore_n="$(grep -n 'pg_restore -U' "$work/log" | head -n 1 | cut -d: -f1)"
migrate_n="$(grep -n 'start -a tiendafy-staging-x1y2z3-migrate-1' "$work/log" | head -n 1 | cut -d: -f1)"
anon_n="$(grep -n 'allow_anonymize' "$work/log" | head -n 1 | cut -d: -f1)"
api_n="$(grep -n '^start .*tiendafy-staging-x1y2z3-api-1' "$work/log" | head -n 1 | cut -d: -f1)"
if [ -n "$restore_n" ] && [ -n "$migrate_n" ] && [ -n "$anon_n" ] && [ -n "$api_n" ] \
  && [ "$restore_n" -lt "$migrate_n" ] && [ "$migrate_n" -lt "$anon_n" ] && [ "$anon_n" -lt "$api_n" ]; then
  echo 'ok    el orden es restaurar → migrar → anonimizar → levantar'
else
  fail "el orden no es restaurar → migrar → anonimizar → levantar (líneas: $order; api $api_n)"
fi
# El dump vive en el $HOME de quien corre el script (0700), nunca en /tmp.
caso 'el dump va a una carpeta del home' 0 si tiendafy-staging-x1y2z3
grep -qx 'dump-en-home' "$work/log" && echo 'ok    el dump estuvo en el home, no en /tmp' \
  || fail "el dump no estuvo en una carpeta .tiendafy-staging.* del \$HOME: $(grep -E 'perm|dump' "$work/log" | tr '\n' ' ')"

caso 'con restos sin anonimizar no levanta la app' no0 si tiendafy-staging-x1y2z3 FAKE_LEFTOVERS=3
grep -q '^start .*-api-1' "$work/log" && fail 'con restos igual levantó la API' || echo 'ok    con restos la API queda frenada'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
