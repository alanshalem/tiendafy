#!/usr/bin/env bash
# Guarda de infra/staging-admin-password.sh con un `docker` falso en el PATH
# que registra cada llamada (y el SQL que recibe psql) y hace de los
# contenedores de producción y de staging:
#   - con producción como target (aunque sea por los nombres swapeados), sin
#     marcador de staging, con la etiqueta de Dokploy de producción o con el
#     volumen de datos de producción, frena con != 0 sin mandarle NADA a psql;
#   - sin email o con una contraseña de menos de 12 caracteres, tampoco;
#   - el camino bueno actualiza SOLO el Postgres de staging, con un hash V3 de
#     ASP.NET Core Identity que verifica contra la contraseña, sin que la
#     contraseña ni el hash pasen por un argumento ni salgan por pantalla;
#   - un email que no está en staging sale != 0.
#
#   bash infra/tests/staging-admin-password.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../staging-admin-password.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

command -v python3 > /dev/null 2>&1 || { echo "FALLA hace falta python3"; exit 1; }

mkdir -p "$work/bin"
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
      *psql*)
        printf -- '--- %s\n' "$c" >> "$FAKE_SQL"
        cat >> "$FAKE_SQL"
        [ "${FAKE_ROWS:-1}" = 0 ] || echo 0b7e1c4e-0000-0000-0000-000000000001 ;;
    esac
    exit 0 ;;
esac
exit 0
EOF
chmod +x "$work/bin/docker"

password='una-contraseña-de-staging-larga'
caso() { # caso <nombre> <exit: 0|no0> <psql: si|no> <STAGING_APP_NAME> <email> <contraseña> [VAR=valor…]
  local name="$1" want="$2" psql="$3" stg="$4" email="$5" pass="$6"
  shift 6
  : > "$work/log"
  : > "$work/sql"
  printf '%s\n' "$pass" | env PATH="$work/bin:$PATH" FAKE_LOG="$work/log" FAKE_SQL="$work/sql" \
    FAKE_PROD=tiendafy-stack-bslykm FAKE_STG=tiendafy-staging-x1y2z3 STAGING_APP_NAME="$stg" "$@" \
    bash "$script" ${email:+"$email"} > "$work/out" 2>&1
  local got=$? problem=""
  [ "$want" = 0 ] && [ "$got" != 0 ] && problem="salió $got, esperaba 0"
  [ "$want" = no0 ] && [ "$got" = 0 ] && problem="salió 0, esperaba != 0"
  if [ -s "$work/sql" ]; then
    [ "$psql" = no ] && problem="$problem; le mandó SQL a psql"
    grep '^--- ' "$work/sql" | grep -qvx -- '--- tiendafy-staging-x1y2z3-postgres-1' &&
      problem="$problem; le mandó SQL a un contenedor que no es el Postgres de staging"
  else
    [ "$psql" = si ] && problem="$problem; no le mandó nada a psql"
  fi
  # Ni la contraseña ni el hash en un argumento de docker ni en la pantalla.
  grep -qF -- "$pass" "$work/log" && problem="$problem; la contraseña pasó como argumento de docker"
  grep -qF -- "$pass" "$work/out" && problem="$problem; la contraseña salió por pantalla"
  if grep -qi 'password_hash' "$work/log"; then problem="$problem; el SQL pasó como argumento de docker"; fi
  if [ -n "$problem" ]; then
    fail "$name: ${problem#; } — $(tail -n 2 "$work/out" | tr '\n' ' ')"
  else
    ok "$name"
  fi
}

# Los frenos: ninguno llega a psql.
caso 'sin STAGING_APP_NAME' no0 no '' ana@example.com "$password"
caso 'nombres swapeados (target = la app de producción)' no0 no tiendafy-stack-bslykm ana@example.com "$password" \
  PROD_APP_NAME=tiendafy-staging-x1y2z3
caso 'target que contiene el nombre de producción' no0 no tiendafy-stack-bslykm-staging ana@example.com "$password" \
  FAKE_STG=tiendafy-stack-bslykm-staging FAKE_VOLUME_tiendafy_stack_bslykm_staging=tiendafy-stg_pgdata18
if grep -q 'contiene la app de producción' "$work/out" && [ ! -s "$work/log" ]; then
  ok 'frena por el nombre de producción, sin llamar a docker'
else
  fail "el target con el nombre de producción no frenó por el nombre: $(tail -n 2 "$work/out" | tr '\n' ' ')"
fi
caso 'target sin marcador de staging' no0 no tiendafy-prod ana@example.com "$password"
caso 'target etiquetado production en Dokploy' no0 no tiendafy-staging-x1y2z3 ana@example.com "$password" \
  FAKE_LABEL_tiendafy_staging_x1y2z3=production
caso 'target que monta el volumen de datos de producción' no0 no tiendafy-staging-x1y2z3 ana@example.com "$password" \
  FAKE_VOLUME_tiendafy_staging_x1y2z3=tiendafy-prod_pgdata18
caso 'sin email' no0 no tiendafy-staging-x1y2z3 '' "$password"
caso 'email con comillas (no es un email)' no0 no tiendafy-staging-x1y2z3 "ana'@example.com" "$password"
caso 'contraseña de menos de 12 caracteres' no0 no tiendafy-staging-x1y2z3 ana@example.com 'corta-11chr'

# El camino bueno: un UPDATE en staging, con un hash que la API acepta.
caso 'staging de verdad: actualiza el usuario en staging' 0 si tiendafy-staging-x1y2z3 Ana@Example.com "$password"
grep -q "Listo: Ana@Example.com ya puede entrar" "$work/out" && ok 'avisa que quedó lista' ||
  fail "no avisó que quedó lista: $(tr '\n' ' ' < "$work/out")"
grep -q "WHERE normalized_email = upper('Ana@Example.com')" "$work/sql" && ok 'busca al usuario por el email normalizado' ||
  fail "el UPDATE no busca por normalized_email: $(tr '\n' ' ' < "$work/sql")"
grep -q 'security_stamp = gen_random_uuid()::text' "$work/sql" && ok 'cierra las sesiones (security_stamp nuevo)' ||
  fail 'el UPDATE no cambia el security_stamp'
hash="$(sed -n "s/.*password_hash = '\([^']*\)'.*/\1/p" "$work/sql")"
if printf '%s' "$password" | python3 -c '
import base64, hashlib, struct, sys
raw = base64.b64decode(sys.argv[1])
marker, prf, iterations, salt_len = raw[0], *struct.unpack(">III", raw[1:13])
salt, subkey = raw[13:13 + salt_len], raw[13 + salt_len:]
ok = (marker == 1 and prf == 2 and iterations == 100000 and salt_len == 16 and len(subkey) == 32
      and hashlib.pbkdf2_hmac("sha512", sys.stdin.buffer.read(), salt, iterations, 32) == subkey)
sys.exit(0 if ok else 1)
' "$hash"; then
  ok 'el hash es V3 de Identity (PBKDF2-HMAC-SHA512, 100.000, sal de 16) y verifica contra la contraseña'
else
  fail "el hash no es un V3 de Identity que verifique contra la contraseña"
fi
grep -qF -- "$hash" "$work/out" && fail 'el hash salió por pantalla' || ok 'el hash no sale por pantalla'

caso 'un email que no está en staging' no0 si tiendafy-staging-x1y2z3 nadie@example.com "$password" FAKE_ROWS=0
grep -q 'no hay un usuario del panel' "$work/out" && ok 'avisa que el email no está' ||
  fail "no avisó que el email no está: $(tr '\n' ' ' < "$work/out")"

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
