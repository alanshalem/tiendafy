#!/usr/bin/env bash
# Guarda de los workflows (lo estático; lo que hacen los pasos de deploy.yml lo
# corre infra/tests/deploy-workflow.test.sh). Fija el contrato de deploy.yml
# (staging en un main verde, producción en un tag v*, el skip limpio hasta que
# existan las variables, el rollback solo ante una falla) y de ci.yml
# (packages: write SOLO en el job de imágenes, actions fijadas por SHA,
# persist-credentials: false en CADA checkout, las imágenes después de tests y
# guardas, la caché de GHA y los tags que usan deploy.sh y la documentación).
# También que cada sección del runbook que nombran exista.
#
#   bash infra/tests/workflows.test.sh
# Los patrones de abajo van entre comillas simples a propósito: se busca el
# texto literal de los workflows (${VAR}, ${{ … }}), no su expansión.
# shellcheck disable=SC2016
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
repo="$here/../.."
deploy="$repo/.github/workflows/deploy.yml"
ci="$repo/.github/workflows/ci.yml"
runbook="$repo/docs/go-live-build-once.md"
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

for f in "$deploy" "$ci" "$runbook"; do
  [ -f "$f" ] || { echo "FALLA no existe $f"; exit 1; }
done

# has <archivo> <nombre> <texto>: el texto, tal cual y entero (aunque tenga
# varias líneas), está en el archivo. grep -F con un patrón de varias líneas
# busca CUALQUIERA de ellas: por eso se compara contra el contenido completo.
has() {
  local content
  content="$(cat "$1")"
  if [[ $content == *"$3"* ]]; then ok "$2"; else fail "$2: falta en $(basename "$1"): $3"; fi
}
lacks() {
  local content
  content="$(cat "$1")"
  if [[ $content != *"$3"* ]]; then ok "$2"; else fail "$2: no debería estar en $(basename "$1"): $3"; fi
}
# El bloque de un job de un workflow (de "  <job>:" hasta el job siguiente).
job_block() {
  awk -v job="$2" '
    /^jobs:/ { in_jobs = 1; next }
    in_jobs && /^  [a-zA-Z0-9_-]+:[[:space:]]*$/ { f = ($0 == "  " job ":") }
    in_jobs && /^[^[:space:]#]/ { f = 0 }
    f { print }
  ' "$1"
}
jobs_of() { awk '/^jobs:/{j=1;next} j && /^  [a-zA-Z0-9_-]+:[[:space:]]*$/ { sub(/:.*/, ""); sub(/^  /, ""); print } j && /^[^[:space:]#]/ { j = 0 }' "$1"; }

# --- deploy.yml: disparadores ------------------------------------------------
has "$deploy" 'staging tras CI verde en main' '  workflow_run:
    workflows: [CI]
    types: [completed]
    branches: [main]'
has "$deploy" 'producción en tag v*' "  push:
    tags: ['v*']"
has "$deploy" 'el plan solo cuenta CI verde de un push' "github.event.workflow_run.conclusion == 'success' && github.event.workflow_run.event == 'push' &&"

# --- deploy.yml: skip limpio hasta que existan las variables -----------------
has "$deploy" 'avisa que Dokploy no está configurado' 'Dokploy is not configured yet for the $environment environment (missing:$missing)'
has "$deploy" 'el skip sale limpio, sin desplegar' '            echo "deploy=false" >>"$GITHUB_OUTPUT"
            exit 0'
has "$deploy" 'ids y keys por ambiente' 'DOKPLOY_COMPOSE_ID_STAGING: ${{ vars.DOKPLOY_COMPOSE_ID_STAGING }}'
has "$deploy" 'key de producción es secreto' 'DOKPLOY_API_KEY_PRODUCTION: ${{ secrets.DOKPLOY_API_KEY_PRODUCTION }}'
has "$deploy" 'staging exige STAGING_BASIC_AUTH (secreto)' 'STAGING_BASIC_AUTH: ${{ secrets.STAGING_BASIC_AUTH }}'
has "$deploy" 'sin STAGING_BASIC_AUTH staging hace skip' '[ -n "${STAGING_BASIC_AUTH:-}" ] || missing="$missing STAGING_BASIC_AUTH"'

# --- deploy.yml: el rollback corre SOLO si algo falló -------------------------
has "$deploy" 'el rollback corre solo ante una falla (if: failure())' '      - name: Roll back to the previous image (on failure)
        if: failure()
'
has "$deploy" 'el rollback recibe el tag, el branch y si el deploy empezó' '          PREVIOUS_TAG: ${{ env.PREVIOUS_TAG }}
          PREVIOUS_BRANCH: ${{ env.PREVIOUS_BRANCH }}
          DEPLOY_STARTED: ${{ env.DEPLOY_STARTED }}'
has "$deploy" 'el resumen del deploy va al step summary' '>>"$GITHUB_STEP_SUMMARY"'

# --- deploy.yml: las imágenes son privadas ------------------------------------
# Los paquetes de GHCR son privados (y quedan así): el plan las lee con el token
# del workflow, nunca anónimas, y nunca pide hacerlas públicas.
plan="$(job_block "$deploy" plan)"
if printf '%s\n' "$plan" | grep -qE '^[[:space:]]+packages:[[:space:]]*read[[:space:]]*$'; then
  ok 'el plan lee GHCR (packages: read)'
else
  fail 'el job plan no tiene packages: read (las imágenes son privadas)'
fi
has "$deploy" 'el plan se loguea en GHCR con el token por stdin' \
  'printf '"'%s'"' "$GH_TOKEN" | docker login ghcr.io --username "$GITHUB_ACTOR" --password-stdin >/dev/null'
has "$deploy" 'y se desloguea al terminar el paso' "trap 'docker logout ghcr.io >/dev/null 2>&1' EXIT"
lacks "$deploy" 'deploy.yml no pide hacer público un paquete' 'package public'
lacks "$deploy" 'deploy.yml no lee las imágenes anónimas' 'cannot be read anonymously'
lacks "$runbook" 'el runbook no pide hacer públicos los paquetes' 'Change visibility'
has "$runbook" 'el runbook explica la credencial de GHCR de Dokploy' '## 1. La credencial de GHCR en Dokploy'

# --- deploy.yml: permisos y ninguna action de terceros ------------------------
lacks "$deploy" 'deploy.yml no usa actions (solo gh/docker/curl/jq)' 'uses: '
has "$deploy" 'el job deploy no tiene permisos de GitHub' '    permissions: {}'
has "$deploy" 'un deploy por ambiente, sin cancelar a medias' '      group: deploy-${{ needs.plan.outputs.environment }}
      cancel-in-progress: false'

# --- ci.yml: imágenes ----------------------------------------------------------
images="$(job_block "$ci" images)"
[ -n "$images" ] || fail 'ci.yml no tiene el job images'
in_images() { # in_images <nombre> <texto>
  if [[ $images == *"$2"* ]]; then ok "$1"; else fail "$1: falta en el job images: $2"; fi
}
in_images 'las imágenes esperan a tests, e2e y guardas' 'needs: [backend, frontend, e2e, guards]'
in_images 'publica sha-<commit>, sha-<7> y latest (deploy.sh y la documentación)' 'for tag in "sha-$GITHUB_SHA" "sha-${GITHUB_SHA::7}" latest; do'
in_images 'publica solo en un push a main' "if: github.event_name == 'push' && github.ref == 'refs/heads/main'"
in_images 'un tag publicado no se pisa' '$image ya publicado, no se pisa'
in_images 'Trivy CRITICAL/HIGH con fix' 'severity: CRITICAL,HIGH'
in_images 'Trivy ignora solo lo que no tiene fix' 'ignore-unfixed: true'
in_images 'la caché de GHA se lee' 'cache-from: type=gha,scope=${{ matrix.name }}'
in_images 'la caché de GHA se guarda' 'cache-to: type=gha,mode=max,scope=${{ matrix.name }}'
guards="$(job_block "$ci" guards)"
[[ $guards == *'run: node scripts/test-infra.mjs'* ]] && ok 'el job guards corre las guardas de infra' \
  || fail 'el job guards no corre node scripts/test-infra.mjs'

# packages: write SOLO en el job images (como línea YAML real, no en un comentario).
has "$ci" 'el workflow arranca solo lectura' 'permissions:
  contents: read

'
while IFS= read -r job; do
  block="$(job_block "$ci" "$job")"
  if printf '%s\n' "$block" | grep -qE '^[[:space:]]+packages:[[:space:]]*write[[:space:]]*$'; then
    [ "$job" = images ] || fail "packages: write en el job $job (solo images publica)"
  elif [ "$job" = images ]; then
    fail 'el job images no tiene packages: write'
  fi
done <<< "$(jobs_of "$ci")"
if grep -vE '^[[:space:]]*#' "$ci" | awk '/^jobs:/{exit} {print}' | grep -qE 'packages:[[:space:]]*write'; then
  fail 'packages: write a nivel del workflow'
fi
ok 'packages: write solo en el job images'

# Cada action, de cada workflow, fijada por SHA (40 hex) con la versión al lado.
for wf in "$ci" "$deploy"; do
  bad="$(grep -nE '^[[:space:]]*(- )?uses:[[:space:]]' "$wf" | grep -vE 'uses: [^@[:space:]]+@[0-9a-f]{40} # v[0-9][0-9.]*$' || true)"
  [ -z "$bad" ] && ok "$(basename "$wf"): cada action fijada por SHA" || fail "$(basename "$wf"): actions sin SHA: $bad"
done
[ "$(grep -cE '^[[:space:]]*(- )?uses:[[:space:]]' "$ci")" -gt 0 ] || fail 'ci.yml no usa ninguna action (¿se rompió la búsqueda?)'

# persist-credentials: false en CADA checkout, dentro de su propio paso.
bad="$(awk '
  function close_step() { if (open && !persist) printf "línea %d; ", line; open = 0 }
  /^[[:space:]]*- / { close_step() }
  /^[[:space:]]*(- )?uses: actions\/checkout@/ { open = 1; persist = 0; line = NR }
  open && /^[[:space:]]+persist-credentials: false[[:space:]]*$/ { persist = 1 }
  /^  [a-zA-Z0-9_-]+:[[:space:]]*$/ { close_step() }
  END { close_step() }
' "$ci")"
checkouts="$(grep -cE '^[[:space:]]*(- )?uses: actions/checkout@' "$ci")"
if [ "$checkouts" -gt 0 ] && [ -z "$bad" ]; then
  ok "persist-credentials: false en cada checkout ($checkouts)"
else
  fail "checkout sin persist-credentials: false ($checkouts checkouts): $bad"
fi

# Una sola corrida por PR (cancelada por una nueva); la de main nunca se cancela.
has "$ci" 'concurrency del PR cancelable, main no' 'cancel-in-progress: ${{ github.event_name == '"'pull_request'"' }}'

# --- Las secciones del runbook que se nombran existen -----------------------------
# Formato de las referencias: docs/go-live-build-once.md → "<título de la sección>".
headings="$(sed -n 's/^##* \([0-9][0-9]*\. \)\{0,1\}//p' "$runbook")"
refs="$(grep -rhoE --exclude-dir=tests 'go-live-build-once\.md → \\?"[^"\\]+' "$repo/.github/workflows" "$repo/infra" "$repo/docs" "$repo/scripts" 2> /dev/null |
  sed -E 's/.*→ \\?"//' | sort -u)"
[ -n "$refs" ] || fail 'no encontré ninguna referencia a secciones del runbook (¿cambió el formato?)'
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  if grep -qxF -- "$ref" <<< "$headings"; then ok "el runbook tiene la sección \"$ref\""; else fail "el runbook no tiene la sección \"$ref\""; fi
done <<< "$refs"
# compose.update manda el branch en los dos campos (GitHub app: branch; URL git: customGitBranch).
if grep -E 'branch: \$branch' "$deploy" | grep -vq 'customGitBranch: \$branch'; then
  fail 'un compose.update de deploy.yml manda branch sin customGitBranch'
elif ! grep -q 'customGitBranch: \$branch' "$deploy"; then
  fail 'deploy.yml no manda customGitBranch en compose.update'
else
  ok 'compose.update manda branch y customGitBranch'
fi

# Y nada las nombra en el formato viejo, en inglés (secciones que no existen).
if grep -rqE --exclude-dir=tests "go-live-build-once\.md, '" "$repo/.github/workflows" "$repo/infra" 2> /dev/null; then
  fail "queda una referencia al runbook con el formato viejo (go-live-build-once.md, '…')"
fi

# Lo mismo con despliegue.md → "<sección>": el título de una sección de verdad
# (o su comienzo: "Restaurar un backup" es "Restaurar un backup (ensayado …)").
despliegue="$repo/docs/despliegue.md"
dheadings="$(sed -n 's/^##* //p' "$despliegue")"
drefs="$(grep -rhoE --exclude-dir=tests 'despliegue\.md\)? → \\?"[^"\\]+' "$repo/.github/workflows" "$repo/infra" "$repo/docs" "$repo/scripts" 2> /dev/null |
  sed -E 's/.*→ \\?"//' | sort -u)"
while IFS= read -r ref; do
  [ -n "$ref" ] || continue
  if awk -v ref="$ref" 'index($0, ref) == 1 { found = 1 } END { exit !found }' <<< "$dheadings"; then
    ok "despliegue.md tiene la sección \"$ref\""
  else
    fail "despliegue.md no tiene la sección \"$ref\""
  fi
done <<< "$drefs"

# --- El runbook pide lo que Dokploy puede mostrar ---------------------------------
grep -q 'Preview Compose.*tiene que mostrar' "$here/../../docs/go-live-build-once.md" \
  && fail 'el runbook espera valores resueltos en Preview Compose (Dokploy no interpola)' || ok 'el runbook no pide valores resueltos al Preview Compose'
# El corte fija las imágenes que CORREN (su ID), no lo que hoy diga :latest.
lacks "$runbook" 'el corte etiqueta la imagen del contenedor, no :latest' 'docker tag "ghcr.io/alanshalem/tiendafy-$app:latest"'
has "$runbook" 'el corte etiqueta el ID de la imagen que corre' "docker inspect -f '{{.Image}}' \"tiendafy-stack-bslykm-\$app-1\""
has "$runbook" 'el runbook avisa que un Deploy del panel después de un rollback sigue con skip' 'Deploy desde el panel después de un rollback'
lacks "$runbook" 'el largo del env de producción es el medido (3.599)' '4.883 caracteres'
has "$runbook" 'el runbook dice el comando de rollback a mano sin la copia previa' 'PREDEPLOY_BACKUP=skip ./infra/deploy.sh prod'

# --- despliegue.md no describe el refresh de antes ----------------------------------
lacks "$despliegue" 'refresh-staging ya no toma el último backup' 'toma el último backup de prod'
has "$despliegue" 'refresh-staging pide STAGING_APP_NAME' 'STAGING_APP_NAME=<appName de staging> ./infra/refresh-staging.sh'
# El mail de "Olvidé mi contraseña" sin Resend solo anota destinatario y asunto:
# el link no está en el log. Se entra con staging-admin-password.sh.
lacks "$despliegue" 'despliegue.md no promete el link de reset en el log' 'el link con el token queda en'
has "$despliegue" 'despliegue.md dice cómo elegir una contraseña en staging' './infra/staging-admin-password.sh'
has "$runbook" 'el runbook dice cómo elegir una contraseña en staging' './infra/staging-admin-password.sh <email del panel>'
# El refresh corre desde una copia, no desde el checkout de producción.
lacks "$runbook" 'el refresh no corre desde el checkout de producción' 'desde el checkout de `/srv/tiendafy` actualizado'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
