#!/usr/bin/env bash
# Guarda de infra/deploy.sh, el plan B a mano en la VPS, con `curl` y `docker`
# falsos (la API de Dokploy y los contenedores):
#   - con el compose ya en build-once (git + infra/compose.dokploy.yml) fija
#     IMAGE_TAG MERGEANDO el env del ambiente (los secretos de producción viven
#     ahí), pone PREDEPLOY_BACKUP=run (o skip, si se pide a mano para volver
#     cuando lo que falló es la copia previa), redespliega y espera a la API nueva;
#   - no manda el env ni la API key por la línea de comandos ni a la salida;
#   - en producción no acepta "latest", ni un compose que no es de producción;
#   - con el compose raw de hoy (antes del corte) sigue por el camino de
#     siempre y no toca el env de Dokploy;
#   - un compose en un estado intermedio (git pero con otro compose) frena.
#
#   bash infra/tests/deploy-sh.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015,SC2181,SC2001
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"

if ! command -v jq > /dev/null 2>&1; then
  if [ "${DEPLOY_SH_TEST_IN_DOCKER:-}" = 1 ]; then echo "FALLA no hay jq ni en el contenedor"; exit 1; fi
  command -v docker > /dev/null 2>&1 || { echo "FALLA hace falta jq (o docker para correr la guarda en un contenedor)"; exit 1; }
  echo "(sin jq local: la guarda corre en un contenedor alpine)"
  mount="$repo"
  command -v cygpath > /dev/null 2>&1 && mount="$(cygpath -m "$repo")"
  MSYS_NO_PATHCONV=1 exec docker run --rm -e DEPLOY_SH_TEST_IN_DOCKER=1 -v "$mount:/repo:ro" -w /repo alpine:3.22 \
    sh -c 'apk add --no-cache bash jq coreutils > /dev/null && bash infra/tests/deploy-sh.test.sh'
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

mkdir -p "$work/bin"
printf 'fake-key\n' > "$work/api-key"
cat > "$work/bin/sleep" << 'EOF'
#!/bin/sh
exit 0
EOF
cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FAKE/argv"
config="" data="" query="" url="" prev=""
for a in "$@"; do
  case "$prev" in
    --config) config="$(cat "$a")" ;;
    --data-urlencode) query="$a" ;;
    --data-binary) [ "$a" = @- ] && data="$(cat)" ;;
    -d | --data) data="$a" ;;
  esac
  prev="$a"
  url="$a"
done
if [[ $url == */health ]]; then
  [ "${FAKE_HEALTH:-200}" = 200 ] && exit 0
  exit 22
fi
grep -q 'x-api-key: fake-key' <<< "$config" || { echo 'sin api key' >&2; exit 22; }
proc="${url##*/api/}"
method=GET
[ -n "$data" ] && method=POST
echo "$method $proc" >> "$FAKE/calls"
case "$proc" in
  compose.one) cat "$FAKE/compose.json" ;;
  environment.one) cat "$FAKE/environment.json" ;;
  environment.update) printf '%s' "$data" > "$FAKE/env-update.json"; jq '{name: "production"} + {env: .env}' <<< "$data" > /dev/null; echo '{}' ;;
  compose.deploy) printf '%s' "$data" > "$FAKE/deploy.json"; touch "$FAKE/deployed"; echo '{}' ;;
  *) printf '%s' "$data" > "$FAKE/post-$proc.json"; echo '{}' ;;
esac
EOF
cat > "$work/bin/docker" << 'EOF'
#!/usr/bin/env bash
printf 'docker %s\n' "$*" >> "$FAKE/calls"
case "$1 $2" in
  'inspect -f')
    if [ -f "$FAKE/deployed" ]; then echo "ghcr.io/alanshalem/tiendafy-api:${FAKE_NEW_TAG:-sha-nueva}"; else echo 'ghcr.io/alanshalem/tiendafy-api:sha-anterior'; fi ;;
  'port '*) echo '172.17.0.1:5080' ;;
esac
exit 0
EOF
chmod +x "$work/bin/"*

secret='MP_CLIENT_SECRET=secreto-de-produccion-NO-imprimir'
reset_fake() { # reset_fake <sourceType> <composePath> <nombre del ambiente> <env>
  rm -rf "$work/fake"
  mkdir -p "$work/fake"
  : > "$work/fake/calls"
  : > "$work/fake/argv"
  jq -n --arg st "$1" --arg path "$2" \
    '{appName: "tiendafy-stack-bslykm", sourceType: $st, composePath: $path, environmentId: "env-prod", branch: "v1.0.0"}' \
    > "$work/fake/compose.json"
  jq -n --arg name "$3" --arg env "$4" '{name: $name, env: $env}' > "$work/fake/environment.json"
}
run() { # run <args…> → exit; salida en $work/out
  (cd "$work" && env PATH="$work/bin:$PATH" FAKE="$work/fake" DOKPLOY_URL=http://127.0.0.1:3000 \
    DOKPLOY_API_KEY_FILE="$work/api-key" DOKPLOY_COMPOSE_ID=compose-prod bash "$repo/infra/deploy.sh" "$@") > "$work/out" 2>&1
}
prod_env="$(printf '%s\n' 'APP_ENV=prod' "$secret" 'IMAGE_TAG=sha-anterior' 'PREDEPLOY_BACKUP=skip' 'POSTGRES_PASSWORD=otro')"

# --- build-once: mergea y redespliega -------------------------------------------
reset_fake github ./infra/compose.dokploy.yml production "$prod_env"
run prod sha-nueva
got=$?
want="$(printf '%s\n' 'APP_ENV=prod' "$secret" 'IMAGE_TAG=sha-nueva' 'PREDEPLOY_BACKUP=run' 'POSTGRES_PASSWORD=otro')"
[ "$got" = 0 ] && ok 'build-once: termina bien' || fail "build-once: salió $got: $(tail -3 "$work/out")"
posted="$(jq -r '.env' "$work/fake/env-update.json" 2> /dev/null)"
if [ "$posted" = "$want" ] && [ "$(jq -r '.environmentId' "$work/fake/env-update.json")" = env-prod ]; then
  ok 'build-once: environment.update conserva cada línea y cambia IMAGE_TAG y PREDEPLOY_BACKUP'
else
  fail "build-once: environment.update mandó $(sed 's/secreto-de-produccion-NO-imprimir/***/' <<< "$posted" | tr '\n' '|')"
fi
grep -q 'POST compose.deploy' "$work/fake/calls" && ok 'build-once: redespliega' || fail 'build-once: no llamó compose.deploy'
grep -q 'compose.update' "$work/fake/calls" && fail 'build-once: tocó compose.update (el branch y el command los maneja el workflow)' \
  || ok 'build-once: no cambia el branch ni el command del compose'
grep -q 'secreto-de-produccion' "$work/out" && fail 'build-once: el env salió en la salida' || ok 'build-once: el env no sale en la salida'
grep -q 'fake-key\|secreto-de-produccion' "$work/fake/argv" && fail 'build-once: la API key o el env quedaron en la línea de comandos de curl' \
  || ok 'build-once: ni la API key ni el env en la línea de comandos'
grep -q 'sha-anterior' "$work/out" && ok 'build-once: dice a qué tag volver' || fail 'build-once: no dice cuál era el tag anterior'

# La API nunca llega a la imagen nueva: falla y dice cómo volver.
reset_fake github ./infra/compose.dokploy.yml production "$prod_env"
(cd "$work" && env PATH="$work/bin:$PATH" FAKE="$work/fake" FAKE_NEW_TAG=sha-otra DOKPLOY_URL=http://127.0.0.1:3000 \
  DOKPLOY_API_KEY_FILE="$work/api-key" DOKPLOY_COMPOSE_ID=compose-prod bash "$repo/infra/deploy.sh" prod sha-nueva) > "$work/out" 2>&1
got=$?
[ "$got" != 0 ] && grep -q './infra/deploy.sh prod sha-anterior' "$work/out" && ok 'build-once: si la API no levanta la imagen nueva, falla y dice cómo volver' \
  || fail "build-once: con la API vieja salió $got: $(tail -2 "$work/out")"
# Y si lo que falló es la copia previa, el aviso da el comando que la saltea (el
# mismo que respeta el caso de abajo).
grep -qF 'PREDEPLOY_BACKUP=skip ./infra/deploy.sh prod sha-anterior' "$work/out" \
  && ok 'build-once: el aviso de rollback da el comando con PREDEPLOY_BACKUP=skip' \
  || fail "build-once: el aviso no da el comando con PREDEPLOY_BACKUP=skip: $(tail -3 "$work/out")"

# --- Frenos ---------------------------------------------------------------------
reset_fake github ./infra/compose.dokploy.yml production "$prod_env"
run prod latest
[ $? != 0 ] && ! grep -q POST "$work/fake/calls" && ok 'producción no acepta latest' || fail 'producción aceptó latest'

reset_fake github ./infra/compose.dokploy.yml staging "$prod_env"
run prod sha-nueva
[ $? != 0 ] && ! grep -q 'POST' "$work/fake/calls" && ok 'prod contra un compose de staging frena sin escribir' \
  || fail 'prod contra un compose de staging siguió'

reset_fake github ./infra/compose.dokploy.yml production ''
run prod sha-nueva
[ $? != 0 ] && ! grep -q 'POST' "$work/fake/calls" && ok 'con el env vacío frena sin escribir' || fail 'con el env vacío escribió'

reset_fake github ./docker-compose.yml production "$prod_env"
run prod sha-nueva
[ $? != 0 ] && ! grep -q 'POST' "$work/fake/calls" && ok 'git pero con otro compose: frena' || fail 'git con otro compose siguió'

# --- Antes del corte (compose raw): el camino de siempre ------------------------------
reset_fake raw ./docker-compose.yml production "$prod_env"
run prod sha-0123456
got=$?
if grep -q 'environment' "$work/fake/calls"; then
  fail 'raw: tocó el env de Dokploy (antes del corte el deploy es el de siempre)'
elif grep -q 'Falta .env.prod' "$work/out"; then
  ok 'raw: sigue por el deploy de siempre (pide infra/docker/.env.prod)'
else
  fail "raw: no siguió por el deploy de siempre (salió $got): $(tail -2 "$work/out")"
fi

# Un rollback a mano con la copia previa rota: PREDEPLOY_BACKUP=skip explícito se respeta.
reset_fake github ./infra/compose.dokploy.yml production "$prod_env"
(cd "$work" && env PATH="$work/bin:$PATH" FAKE="$work/fake" PREDEPLOY_BACKUP=skip DOKPLOY_URL=http://127.0.0.1:3000 \
  DOKPLOY_API_KEY_FILE="$work/api-key" DOKPLOY_COMPOSE_ID=compose-prod bash "$repo/infra/deploy.sh" prod sha-nueva) > "$work/out" 2>&1
jq -r '.env' "$work/fake/env-update.json" | grep -qx 'PREDEPLOY_BACKUP=skip' \
  && ok 'build-once: PREDEPLOY_BACKUP=skip explícito llega al env (rollback a mano)' \
  || fail 'build-once: pisó PREDEPLOY_BACKUP=skip con run'

# Cualquier otro valor es un error de tipeo: frena sin escribir nada.
reset_fake github ./infra/compose.dokploy.yml production "$prod_env"
(cd "$work" && env PATH="$work/bin:$PATH" FAKE="$work/fake" PREDEPLOY_BACKUP=skipp DOKPLOY_URL=http://127.0.0.1:3000 \
  DOKPLOY_API_KEY_FILE="$work/api-key" DOKPLOY_COMPOSE_ID=compose-prod bash "$repo/infra/deploy.sh" prod sha-nueva) > "$work/out" 2>&1
[ $? != 0 ] && ! grep -q POST "$work/fake/calls" && ok 'build-once: un PREDEPLOY_BACKUP que no es run ni skip frena sin escribir' \
  || fail 'build-once: aceptó PREDEPLOY_BACKUP=skipp'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
