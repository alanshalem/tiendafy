#!/usr/bin/env bash
# Guarda de .github/workflows/deploy.yml corriendo sus pasos DE VERDAD (el
# bash de cada `run:`), con un `curl` falso que hace de API de Dokploy y de
# sitio público:
#   - environment.update MERGEA el env del ambiente: conserva cada línea (los
#     secretos de producción viven ahí) y cambia solo IMAGE_TAG y
#     PREDEPLOY_BACKUP. Nunca manda un IMAGE_TAG suelto, ni el env a la salida
#     ni a la línea de comandos de curl o de jq (va por stdin);
#   - el rollback vuelve el IMAGE_TAG Y el branch anteriores, con
#     PREDEPLOY_BACKUP=skip, y no toca nada si el deploy no llegó a cambiar el
#     env o si no hay imagen anterior;
#   - el health check pasa el basic auth de staging (STAGING_BASIC_AUTH) sin
#     ponerlo en la línea de comandos, exige 200 en /health, que /version
#     diga el commit desplegado, y mira la tienda y el panel en los dos
#     ambientes.
#
#   bash infra/tests/deploy-workflow.test.sh
#
# Los pasos usan jq (está en los runners de GitHub). Sin jq local, la guarda
# se vuelve a correr sola en un contenedor alpine con bash y jq.
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015,SC2181
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
workflow="$repo/.github/workflows/deploy.yml"

if ! command -v jq > /dev/null 2>&1; then
  if [ "${DEPLOY_WORKFLOW_TEST_IN_DOCKER:-}" = 1 ]; then
    echo "FALLA no hay jq ni en el contenedor"
    exit 1
  fi
  command -v docker > /dev/null 2>&1 || { echo "FALLA hace falta jq (o docker para correr la guarda en un contenedor)"; exit 1; }
  echo "(sin jq local: la guarda corre en un contenedor alpine)"
  mount="$repo"
  command -v cygpath > /dev/null 2>&1 && mount="$(cygpath -m "$repo")"
  MSYS_NO_PATHCONV=1 exec docker run --rm -e DEPLOY_WORKFLOW_TEST_IN_DOCKER=1 -v "$mount:/repo:ro" -w /repo alpine:3.22 \
    sh -c 'apk add --no-cache bash jq coreutils > /dev/null && bash infra/tests/deploy-workflow.test.sh'
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

# El bash del `run: |` de un paso, por su nombre exacto.
step_script() {
  awk -v name="$1" '
    $0 == "      - name: " name { f = 1; next }
    f && /^      - name: / { exit }
    f && /^        run: \|/ { r = 1; next }
    r {
      if ($0 ~ /^          / || $0 ~ /^[[:space:]]*$/) { sub(/^          /, ""); print } else exit
    }
  ' "$workflow"
}
step_script 'Deploy on Dokploy' > "$work/deploy.sh"
step_script 'Health check' > "$work/health.sh"
step_script 'Roll back to the previous image (on failure)' > "$work/rollback.sh"
for f in deploy health rollback; do
  [ -s "$work/$f.sh" ] || fail "no encontré el paso $f en deploy.yml"
done

# --- El curl falso -------------------------------------------------------------
mkdir -p "$work/bin"
cat > "$work/bin/sleep" << 'EOF'
#!/bin/sh
exit 0
EOF
cat > "$work/bin/curl" << 'EOF'
#!/usr/bin/env bash
# El config (la API key o el basic auth) llega por un archivo o por stdin
# (--config -); el cuerpo de un POST, por stdin (--data-binary @-) o en la
# línea de comandos (--data, lo que NO tiene que pasar con el env).
printf '%s\n' "$*" >> "$FAKE/argv"
config="" method=GET data="" url="${!#}" prev=""
for a in "$@"; do
  case "$prev" in
    --config) if [ "$a" = - ]; then config="$(cat)"; else config="$(cat "$a")"; fi ;;
    --request) method="$a" ;;
    --data | --data-binary) if [ "$a" = @- ]; then data="$(cat)"; else data="$a"; fi ;;
  esac
  prev="$a"
done
if [[ $url == */api/* ]]; then
  proc="${url#*/api/}"
  proc="${proc%%\?*}"
  grep -q 'x-api-key: fake-key' <<< "$config" || { printf 'unauthorized\n401'; exit 0; }
  echo "$method $proc" >> "$FAKE/calls"
  n="$(wc -l < "$FAKE/calls" | tr -d ' ')"
  [ "$method" = POST ] && printf '%s' "$data" > "$FAKE/post-$n-$proc.json"
  # FAKE_FAIL_PROC: ese procedimiento contesta 500 (un POST no se reintenta).
  [ "${FAKE_FAIL_PROC:-}" = "$proc" ] && { printf 'boom\n500'; exit 0; }
  deploys="$(grep -c 'POST compose.deploy' "$FAKE/calls")"
  case "$proc" in
    compose.one) body="$(cat "$FAKE/compose.json")" ;;
    environment.one) body="$(cat "$FAKE/environment.json")" ;;
    environment.update) jq '{env: .env}' <<< "$data" > "$FAKE/environment.json"; body='{}' ;;
    deployment.allByCompose)
      body='[{"deploymentId":"d0","status":"done","createdAt":"2026-01-01T00:00:00Z"}'
      for ((i = 1; i <= deploys; i++)); do
        status_var="FAKE_DEPLOY_STATUS_$i"
        body="$body,{\"deploymentId\":\"d$i\",\"status\":\"${!status_var:-done}\",\"createdAt\":\"2026-01-0$((i + 1))T00:00:00Z\"}"
      done
      body="$body]"
      ;;
    *) body='{}' ;;
  esac
  printf '%s\n200' "$body"
  exit 0
fi
# El sitio público: el código por host, 401 si staging no recibe el basic auth.
# /version contesta el sha horneado en la imagen de la API (FAKE_VERSION_SHA,
# por defecto el del deploy); con --fail, un 401 es exit 22 y sin cuerpo.
echo "GET $url" >> "$FAKE/site"
host="${url#*://}"
host="${host%%/*}"
code=""
if [[ $host == *staging* ]] && ! grep -q "user = \"$FAKE_BASIC_AUTH\"" <<< "$config"; then
  code=401
fi
if [[ $url == */version ]]; then
  [ -z "$code" ] || exit 22
  printf '{"sha":"%s","environment":"Production"}' "${FAKE_VERSION_SHA:-$SHA}"
  exit 0
fi
code_var="FAKE_CODE_$(printf '%s' "$host" | tr -c 'a-zA-Z0-9' '_')"
printf '%s' "${code:-${!code_var:-200}}"
EOF
# jq de verdad, pero anotando su línea de comandos (ahí tampoco va el env).
real_jq="$(command -v jq)"
cat > "$work/bin/jq" << EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "\$FAKE/jq-argv"
exec "$real_jq" "\$@"
EOF
chmod +x "$work/bin/"*

secret_line='MP_CLIENT_SECRET=secreto-de-produccion-NO-imprimir'
reset_fake() { # reset_fake <env inicial> <branch inicial>
  rm -rf "$work/fake"
  mkdir -p "$work/fake"
  : > "$work/fake/calls"
  : > "$work/fake/argv"
  : > "$work/fake/jq-argv"
  : > "$work/fake/site"
  jq -n --arg env "$1" '{env: $env}' > "$work/fake/environment.json"
  jq -n --arg branch "$2" '{appName: "tiendafy-stack-bslykm", branch: $branch, composeStatus: "done"}' > "$work/fake/compose.json"
  : > "$work/github_env"
}
run_step() { # run_step <script> [VAR=valor…] → exit del paso; salida en $work/out
  local script="$1"
  shift
  env -i PATH="$work/bin:$PATH" HOME="$work" FAKE="$work/fake" FAKE_BASIC_AUTH='staging-user:staging-pass' \
    DOKPLOY_URL=https://dokploy.example.com ENVIRONMENT=production VERSION=v1.0.0 \
    SHA=0123456789abcdef0123456789abcdef01234567 BRANCH=v1.0.0 SERVICES='api storefront admin' \
    DOKPLOY_COMPOSE_ID_PRODUCTION=compose-prod DOKPLOY_ENVIRONMENT_ID_PRODUCTION=env-prod \
    DOKPLOY_API_KEY_PRODUCTION=fake-key DOKPLOY_COMPOSE_ID_STAGING=compose-stg \
    DOKPLOY_ENVIRONMENT_ID_STAGING=env-stg DOKPLOY_API_KEY_STAGING=fake-key \
    SITE_URL_PRODUCTION=https://api.puenteoriente.com.ar SITE_URL_STAGING=https://api.staging.puenteoriente.com.ar \
    GITHUB_ENV="$work/github_env" GITHUB_SERVER_URL=https://github.com GITHUB_REPOSITORY=alanshalem/tiendafy \
    GITHUB_RUN_ID=1 "$@" bash "$script" > "$work/out" 2>&1
}
post_body() { # post_body <procedure> [n-ésimo] → el JSON del POST
  local files
  files="$(find "$work/fake" -name "post-*-$1.json" | sort -t- -k2 -n)"
  sed -n "${2:-1}p" <<< "$files" | xargs -r cat
}
posted_env() { post_body environment.update "${1:-1}" | jq -r '.env'; }
no_secret_in_output() {
  if grep -q 'secreto-de-produccion' "$work/out"; then fail "$1: el env (con secretos) salió en el log"; else ok "$1: el env no sale en el log"; fi
}
no_key_in_argv() {
  if grep -q 'fake-key\|staging-pass' "$work/fake/argv"; then fail "$1: una credencial quedó en la línea de comandos de curl"; else ok "$1: ninguna credencial en la línea de comandos"; fi
}
# El env mergeado (con los secretos) va por stdin: ni en la línea de comandos
# de curl ni en la de jq, que ve cualquiera con ps en el runner.
no_env_in_argv() {
  local where
  where="$(grep -l 'secreto-de-produccion' "$work/fake/argv" "$work/fake/jq-argv" | xargs -r -n1 basename | tr '\n' ' ')"
  if [ -n "$where" ]; then fail "$1: el env (con secretos) quedó en la línea de comandos ($where)"; else ok "$1: el env no pasa por la línea de comandos de curl ni de jq"; fi
}

prod_env="$(printf '%s\n' 'APP_ENV=prod' "$secret_line" 'IMAGE_TAG=sha-anterior' 'PREDEPLOY_BACKUP=run' 'POSTGRES_PASSWORD=otro-secreto')"

# --- 1. El deploy mergea el env -------------------------------------------------
reset_fake "$prod_env" v0.9.0
run_step "$work/deploy.sh"
got=$?
want="$(printf '%s\n' 'APP_ENV=prod' "$secret_line" 'IMAGE_TAG=sha-0123456789abcdef0123456789abcdef01234567' 'PREDEPLOY_BACKUP=run' 'POSTGRES_PASSWORD=otro-secreto')"
[ "$got" = 0 ] && ok 'deploy: termina bien' || fail "deploy: salió $got: $(tail -5 "$work/out")"
if [ "$(posted_env)" = "$want" ]; then
  ok 'deploy: environment.update conserva cada línea y cambia solo IMAGE_TAG'
else
  fail "deploy: environment.update no mergeó el env. Mandó: $(posted_env | sed 's/secreto-de-produccion-NO-imprimir/***/' | tr '\n' '|')"
fi
grep -qx 'PREVIOUS_TAG=sha-anterior' "$work/github_env" && ok 'deploy: guarda el IMAGE_TAG anterior' || fail 'deploy: no guardó PREVIOUS_TAG=sha-anterior'
grep -qx 'PREVIOUS_BRANCH=v0.9.0' "$work/github_env" && ok 'deploy: guarda el branch anterior' || fail 'deploy: no guardó PREVIOUS_BRANCH=v0.9.0'
grep -qx 'DEPLOY_STARTED=true' "$work/github_env" && ok 'deploy: marca que cambió el env' || fail 'deploy: no marcó DEPLOY_STARTED=true'
if [ "$(post_body compose.update | jq -r '.branch')" = v1.0.0 ] \
  && [ "$(post_body compose.update | jq -r '.customGitBranch')" = v1.0.0 ] \
  && post_body compose.update | jq -e '.command | test("^compose -p tiendafy-stack-bslykm --env-file infra/.env -f infra/compose.dokploy.yml up -d --remove-orphans --wait$")' > /dev/null; then
  ok 'deploy: compose.update con el tag en branch Y customGitBranch (GitHub app o git URL) y el command del compose de Dokploy'
else
  fail "deploy: compose.update mandó $(post_body compose.update)"
fi
[ "$(grep -c 'POST compose.deploy' "$work/fake/calls")" = 1 ] && ok 'deploy: un solo compose.deploy' || fail 'deploy: compose.deploy no se llamó una vez'
no_secret_in_output deploy
no_key_in_argv deploy
no_env_in_argv deploy

# Fuente git (URL https): el branch vive en customGitBranch.
reset_fake "$prod_env" ignorado
jq '. + {sourceType: "git", customGitBranch: "v0.8.0"}' "$work/fake/compose.json" > "$work/c.json" && mv "$work/c.json" "$work/fake/compose.json"
run_step "$work/deploy.sh"
grep -qx 'PREVIOUS_BRANCH=v0.8.0' "$work/github_env" && ok 'deploy: con fuente git guarda customGitBranch como branch anterior' \
  || fail "deploy: con fuente git guardó $(grep PREVIOUS_BRANCH "$work/github_env")"

# Sin IMAGE_TAG todavía: se agrega al final, sin perder nada.
reset_fake "$(printf '%s\n' 'APP_ENV=prod' "$secret_line")" v0.9.0
run_step "$work/deploy.sh"
want="$(printf '%s\n' 'APP_ENV=prod' "$secret_line" 'IMAGE_TAG=sha-0123456789abcdef0123456789abcdef01234567' 'PREDEPLOY_BACKUP=run')"
[ "$(posted_env)" = "$want" ] && ok 'deploy: sin IMAGE_TAG previo, lo agrega y conserva el resto' \
  || fail "deploy: sin IMAGE_TAG previo mandó $(posted_env | sed 's/secreto-de-produccion-NO-imprimir/***/' | tr '\n' '|')"

# Un env vacío es una lectura rota: no se escribe un env con un IMAGE_TAG suelto.
reset_fake '' v0.9.0
run_step "$work/deploy.sh"
got=$?
if [ "$got" != 0 ] && ! grep -q 'POST' "$work/fake/calls"; then
  ok 'deploy: con el env vacío frena sin escribir nada'
else
  fail "deploy: con el env vacío salió $got y llamó: $(grep POST "$work/fake/calls" | tr '\n' ' ')"
fi

# Dokploy termina en error: el paso falla (y el rollback sabe que el env cambió).
reset_fake "$prod_env" v0.9.0
run_step "$work/deploy.sh" FAKE_DEPLOY_STATUS_1=error
got=$?
[ "$got" != 0 ] && grep -qx 'DEPLOY_STARTED=true' "$work/github_env" && ok 'deploy: un deploy en error falla con DEPLOY_STARTED=true' \
  || fail "deploy: un deploy en error salió $got"

# --- 2. El rollback ---------------------------------------------------------------
after_deploy_env="$(printf '%s\n' 'APP_ENV=prod' "$secret_line" 'IMAGE_TAG=sha-nueva' 'PREDEPLOY_BACKUP=run')"
reset_fake "$after_deploy_env" v1.0.0
run_step "$work/rollback.sh" PREVIOUS_TAG=sha-anterior PREVIOUS_BRANCH=v0.9.0 DEPLOY_STARTED=true
got=$?
want="$(printf '%s\n' 'APP_ENV=prod' "$secret_line" 'IMAGE_TAG=sha-anterior' 'PREDEPLOY_BACKUP=skip')"
[ "$got" != 0 ] && ok 'rollback: el run sigue rojo' || fail 'rollback: salió 0 (el run tiene que quedar rojo)'
[ "$(posted_env)" = "$want" ] && ok 'rollback: vuelve IMAGE_TAG, PREDEPLOY_BACKUP=skip y conserva el resto' \
  || fail "rollback: environment.update mandó $(posted_env | sed 's/secreto-de-produccion-NO-imprimir/***/' | tr '\n' '|')"
[ "$(post_body compose.update | jq -r '.branch')" = v0.9.0 ] && [ "$(post_body compose.update | jq -r '.customGitBranch')" = v0.9.0 ] \
  && ok 'rollback: vuelve el branch anterior (branch y customGitBranch)' \
  || fail "rollback: compose.update mandó $(post_body compose.update | jq -c '{branch, customGitBranch}')"
[ "$(grep -c 'POST compose.deploy' "$work/fake/calls")" = 1 ] && ok 'rollback: redespliega' || fail 'rollback: no llamó compose.deploy'
no_secret_in_output rollback
no_key_in_argv rollback
no_env_in_argv rollback

# Si Dokploy rechaza el env del rollback, el paso frena ahí (no redespliega a medias).
reset_fake "$after_deploy_env" v1.0.0
run_step "$work/rollback.sh" PREVIOUS_TAG=sha-anterior PREVIOUS_BRANCH=v0.9.0 DEPLOY_STARTED=true FAKE_FAIL_PROC=environment.update
got=$?
[ "$got" != 0 ] && ! grep -q 'compose.deploy' "$work/fake/calls" && grep -q 'environment.update answered 500' "$work/out" \
  && ok 'rollback: si environment.update falla, frena sin redesplegar' \
  || fail "rollback: con environment.update en 500 salió $got y llamó $(grep POST "$work/fake/calls" | tr '\n' ' ')"

# Lo mismo en el deploy: un environment.update en 500 no sigue a compose.deploy.
reset_fake "$prod_env" v0.9.0
run_step "$work/deploy.sh" FAKE_FAIL_PROC=environment.update
got=$?
[ "$got" != 0 ] && ! grep -q 'compose.deploy' "$work/fake/calls" && ok 'deploy: si environment.update falla, frena sin desplegar' \
  || fail "deploy: con environment.update en 500 salió $got y llamó $(grep POST "$work/fake/calls" | tr '\n' ' ')"

reset_fake "$after_deploy_env" v1.0.0
run_step "$work/rollback.sh" PREVIOUS_TAG=sha-anterior PREVIOUS_BRANCH=v0.9.0
got=$?
[ "$got" != 0 ] && ! grep -q POST "$work/fake/calls" && ok 'rollback: si el deploy no cambió el env, no toca nada' \
  || fail "rollback: sin DEPLOY_STARTED salió $got y llamó $(grep POST "$work/fake/calls" | tr '\n' ' ')"

reset_fake "$after_deploy_env" v1.0.0
run_step "$work/rollback.sh" PREVIOUS_TAG= PREVIOUS_BRANCH=v0.9.0 DEPLOY_STARTED=true
got=$?
[ "$got" != 0 ] && ! grep -q POST "$work/fake/calls" && grep -q 'Si un deploy falla' "$work/out" \
  && ok 'rollback: sin imagen anterior no toca nada y manda al runbook' \
  || fail "rollback: sin PREVIOUS_TAG salió $got: $(tail -2 "$work/out")"

# --- 3. El health check -------------------------------------------------------------
reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=staging STAGING_BASIC_AUTH=staging-user:staging-pass
got=$?
[ "$got" = 0 ] && ok 'health: staging con el basic auth da 200' || fail "health: staging salió $got: $(tail -3 "$work/out")"
for url in https://api.staging.puenteoriente.com.ar/health https://staging.puenteoriente.com.ar/ https://admin.staging.puenteoriente.com.ar/; do
  grep -qx "GET $url" "$work/fake/site" && ok "health: staging pide $url" || fail "health: staging no pidió $url"
done
no_key_in_argv health

reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=staging STAGING_BASIC_AUTH=otro:usuario
[ $? != 0 ] && ok 'health: un 401 de staging es un deploy roto' || fail 'health: staging con 401 pasó'

reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=staging STAGING_BASIC_AUTH=staging-user:staging-pass FAKE_CODE_api_staging_puenteoriente_com_ar=401
[ $? != 0 ] && ok 'health: /health en 401 con credenciales buenas es un deploy roto' || fail 'health: /health 401 pasó'

# Dokploy dice done pero la API sigue con la imagen de antes (el env del
# servicio sin IMAGE_TAG=${{environment.IMAGE_TAG}}): /version lo delata.
reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=production FAKE_VERSION_SHA=dev
got=$?
[ "$got" != 0 ] && grep -q 'IMAGE_TAG' "$work/out" && ok 'health: si la API no corre el commit desplegado (/version), falla y dice por qué' \
  || fail "health: con /version de otro commit salió $got: $(tail -2 "$work/out")"
grep -qx 'GET https://api.puenteoriente.com.ar/version' "$work/fake/site" && ok 'health: pide /version de la API' || fail 'health: no pidió /version'
reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=staging STAGING_BASIC_AUTH=staging-user:staging-pass
grep -qx 'GET https://api.staging.puenteoriente.com.ar/version' "$work/fake/site" && [ "$(grep -c /version "$work/fake/site")" = 1 ] \
  && ok 'health: staging lee /version con el basic auth (a la primera)' || fail "health: staging no leyó /version con el basic auth: $(tail -2 "$work/out")"

reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=production
got=$?
[ "$got" = 0 ] && ok 'health: producción da 200' || fail "health: producción salió $got"
for url in https://api.puenteoriente.com.ar/health https://puenteoriente.com.ar/ https://admin.puenteoriente.com.ar/; do
  grep -qx "GET $url" "$work/fake/site" && ok "health: producción pide $url" || fail "health: producción no pidió $url"
done

reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=production FAKE_CODE_api_puenteoriente_com_ar=204
[ $? != 0 ] && ok 'health: /health tiene que dar 200 (un 204 no alcanza)' || fail 'health: /health con 204 pasó'

reset_fake "$prod_env" v1.0.0
run_step "$work/health.sh" ENVIRONMENT=production FAKE_CODE_admin_puenteoriente_com_ar=502
[ $? != 0 ] && ok 'health: el panel en 502 es un deploy roto' || fail 'health: el panel en 502 pasó'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
