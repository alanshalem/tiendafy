#!/usr/bin/env bash
# Deploy a mano de un ambiente, EN EL SERVIDOR (como root o un usuario del
# grupo docker que pueda leer la API key de Dokploy).
#
#   ./infra/deploy.sh staging sha-a1b2c3d
#   ./infra/deploy.sh prod    sha-a1b2c3d
#
# El tag es el mismo que se probó en staging: promover es volver a desplegar
# ESE tag, no volver a construir. CI publica cada commit de main como
# sha-<commit> y sha-<7 caracteres> (ver .github/workflows/ci.yml); en
# producción el tag es obligatorio y no puede ser "latest".
#
# Hay dos caminos, según cómo esté el compose en Dokploy (lo mira solo):
#
# - Build-once (después de docs/go-live-build-once.md → "El corte de producción"):
#   el compose es git con infra/compose.dokploy.yml y el deploy normal es
#   .github/workflows/deploy.yml. Esto es su plan B (Actions caído, o un
#   rollback que no conviene esperar): fija IMAGE_TAG en el env del
#   ambiente de Dokploy MERGEADO (ese env tiene los secretos: nunca se manda un
#   IMAGE_TAG suelto ni se imprime), vuelve PREDEPLOY_BACKUP a run, llama
#   compose.deploy y espera a que la API corra la imagen nueva y responda
#   /health. La copia previa, las migraciones y el recambio los hace el compose
#   (pre-deploy-backup → migrate → api). No toca el branch del compose.
#   Si lo que falló es la copia previa, el rollback a mano la saltea:
#     PREDEPLOY_BACKUP=skip ./infra/deploy.sh prod <tag anterior>
#   (queda skip en el env hasta el próximo deploy, que la vuelve a run).
#
# - Antes del corte (compose "raw" de Dokploy, hoy): el de siempre. Primero se
#   traen las imágenes, después se copia la base, corren las migraciones con la
#   imagen NUEVA y recién ahí se recambian los contenedores (compose.update
#   cambia solo el tag de las imágenes de la app y compose.deploy despliega).
#   Al revés, la app nueva arranca contra un esquema viejo y falla en
#   producción en el peor momento posible. El docker-compose.stack.yml local
#   sigue siendo la fuente de los valores (tag, registro, major de Postgres).
#
# Cualquier otro estado del compose (git, pero con otro archivo) frena.
set -Eeuo pipefail

ENVIRONMENT="${1:-}"
TAG_ARG="${2:-}"

case "$ENVIRONMENT" in
  prod | staging) ;;
  *)
    echo "uso: $0 <prod|staging> [tag]" >&2
    exit 1
    ;;
esac

# --- Dokploy ---
# El stack vive en Dokploy. El deploy pasa por la API con una API key
# (x-api-key) guardada en un archivo 600 de root, que llega a curl como config
# por un descriptor (nunca en la línea de comandos, que ve cualquier usuario
# con ps). Lo mismo los cuerpos de los POST, que pueden llevar el env con
# secretos. Los contenedores se llaman <appName>-<servicio>-1.
DOKPLOY_URL="${DOKPLOY_URL:-http://127.0.0.1:3000}"
DOKPLOY_API_KEY_FILE="${DOKPLOY_API_KEY_FILE:-/root/course-secrets/dokploy-api-key}"
DOKPLOY_COMPOSE_ID="${DOKPLOY_COMPOSE_ID:-1_ZnTgxPKmFZuTuLZDuv9}"
DOKPLOY_APP_NAME="${DOKPLOY_APP_NAME:-tiendafy-stack-bslykm}"

[ -r "$DOKPLOY_API_KEY_FILE" ] || {
  echo "No puedo leer $DOKPLOY_API_KEY_FILE (la API key de Dokploy)." >&2
  exit 1
}
dokploy_key_config() { printf 'header = "x-api-key: %s"\n' "$(cat "$DOKPLOY_API_KEY_FILE")"; }
dokploy_get() { # dokploy_get <procedure> [curl --get args...]
  local procedure="$1"
  shift
  curl -fsS --config <(dokploy_key_config) --get "$@" "$DOKPLOY_URL/api/$procedure" < /dev/null
}
dokploy_post_stdin() { # dokploy_post_stdin <procedure> < json-payload
  curl -fsS --config <(dokploy_key_config) -H 'Content-Type: application/json' --data-binary @- "$DOKPLOY_URL/api/$1"
}
dokploy_post() { # dokploy_post <procedure> <json-payload>
  printf '%s' "$2" | dokploy_post_stdin "$1"
}
# set_env_line KEY VALUE: el env por stdin, con KEY=VALUE en lugar de su línea
# (o al final). El resto pasa intacto: environment.update REEMPLAZA el campo
# entero (lo mismo hace .github/workflows/deploy.yml).
set_env_line() {
  awk -v key="$1" -v value="$2" '
    index($0, key "=") == 1 { if (!done) print key "=" value; done = 1; next }
    { print }
    END { if (!done) print key "=" value }
  '
}

deploy_build_once() { # deploy_build_once <compose.one JSON>
  local compose="$1" app_name env_id environment want_env env_name existing_env previous_tag merged_env image addr backup_mode
  [ -n "$TAG_ARG" ] || { echo "Falta el tag de la imagen (sha-<commit>)." >&2; exit 1; }
  # La copia previa corre siempre, salvo que se pida skip a mano (el rollback
  # cuando lo que falló es la copia). Otro valor es un error de tipeo.
  backup_mode="${PREDEPLOY_BACKUP:-run}"
  case "$backup_mode" in
    run | skip) ;;
    *)
      echo "PREDEPLOY_BACKUP vale \"$backup_mode\": va run (o nada) o skip." >&2
      exit 1
      ;;
  esac
  if [ "$TAG_ARG" = latest ] || ! [[ $TAG_ARG =~ ^[A-Za-z0-9._-]+$ ]]; then
    echo "Va un tag concreto, el que se probó: ./infra/deploy.sh $ENVIRONMENT sha-<commit> (no \"$TAG_ARG\")." >&2
    exit 1
  fi
  app_name="$(jq -r '.appName // ""' <<< "$compose")"
  env_id="$(jq -r '.environmentId // ""' <<< "$compose")"
  [[ $app_name =~ ^[a-zA-Z0-9._-]+$ ]] && [ -n "$env_id" ] || {
    echo "compose.one no devolvió appName/environmentId usables." >&2
    exit 1
  }
  environment="$(dokploy_get environment.one --data-urlencode "environmentId=$env_id")"
  want_env=production
  [ "$ENVIRONMENT" = staging ] && want_env=staging
  env_name="$(jq -r '.name // ""' <<< "$environment")"
  [ "$env_name" = "$want_env" ] || {
    echo "El compose $DOKPLOY_COMPOSE_ID está en el ambiente \"$env_name\" de Dokploy, no en \"$want_env\". Revisá DOKPLOY_COMPOSE_ID." >&2
    exit 1
  }
  # El env tiene secretos: no se imprime. Vacío es una lectura rota.
  existing_env="$(jq -r '.env // ""' <<< "$environment")"
  [ -n "$existing_env" ] || {
    echo "El env del ambiente $env_name volvió vacío: no escribo nada." >&2
    exit 1
  }
  previous_tag="$(printf '%s\n' "$existing_env" | sed -n 's/^IMAGE_TAG=//p' | head -n 1)"
  merged_env="$(printf '%s\n' "$existing_env" | set_env_line IMAGE_TAG "$TAG_ARG" | set_env_line PREDEPLOY_BACKUP "$backup_mode")"

  echo "==> $ENVIRONMENT (build-once): IMAGE_TAG ${previous_tag:-(ninguno)} → $TAG_ARG ($app_name)"
  [ "$backup_mode" = run ] ||
    echo "AVISO: PREDEPLOY_BACKUP=skip: este deploy NO copia la base antes de migrar (el próximo deploy la vuelve a run)." >&2
  printf '%s' "$merged_env" | jq -Rs --arg id "$env_id" '{environmentId: $id, env: .}' |
    dokploy_post_stdin environment.update > /dev/null
  jq -cn --arg id "$DOKPLOY_COMPOSE_ID" --arg title "$TAG_ARG (infra/deploy.sh)" '{composeId: $id, title: $title}' |
    dokploy_post_stdin compose.deploy > /dev/null

  echo -n "==> esperando que la API corra $TAG_ARG y responda "
  for _ in $(seq 1 120); do
    image="$(docker inspect -f '{{.Config.Image}}' "$app_name-api-1" 2> /dev/null || true)"
    if [[ $image == *":$TAG_ARG" ]]; then
      addr="$(docker port "$app_name-api-1" 5080 2> /dev/null | head -n 1)"
      if [ -n "$addr" ] && curl -fsS -o /dev/null "http://$addr/health" 2> /dev/null; then
        echo "OK"
        [ -z "$previous_tag" ] || echo "Si algo no anda: ./infra/deploy.sh $ENVIRONMENT $previous_tag"
        return 0
      fi
    fi
    echo -n "."
    sleep 5
  done
  echo " FALLÓ"
  echo "La API no levantó $TAG_ARG en 10 minutos: Dokploy → el servicio → Deployments." >&2
  if [ -n "$previous_tag" ]; then
    echo "Para volver a lo que corría antes:  ./infra/deploy.sh $ENVIRONMENT $previous_tag" >&2
    echo "Si lo que falló es la copia previa (pre-deploy-backup), volvé sin ella:" >&2
    echo "  PREDEPLOY_BACKUP=skip ./infra/deploy.sh $ENVIRONMENT $previous_tag" >&2
    echo "(ver docs/go-live-build-once.md → \"Si un deploy falla\")." >&2
  fi
  exit 1
}

compose_json="$(dokploy_get compose.one --data-urlencode "composeId=$DOKPLOY_COMPOSE_ID")"
source_type="$(jq -r '.sourceType // ""' <<< "$compose_json")"
compose_path="$(jq -r '.composePath // ""' <<< "$compose_json")"
if [ "$source_type" != raw ]; then
  if [ "${compose_path#./}" = infra/compose.dokploy.yml ]; then
    deploy_build_once "$compose_json"
    exit 0
  fi
  echo "El compose $DOKPLOY_COMPOSE_ID es $source_type con \"$compose_path\": no es ni el raw de antes del corte ni" >&2
  echo "infra/compose.dokploy.yml. Terminá el corte (docs/go-live-build-once.md → \"El corte de producción\")." >&2
  exit 1
fi

# --- Antes del corte: el compose raw de siempre ---------------------------------
cd "$(dirname "$0")/docker"

ENV_FILE=".env.$ENVIRONMENT"
[ -f "$ENV_FILE" ] || {
  echo "Falta $ENV_FILE (copiar de $ENV_FILE.example y completar)." >&2
  exit 1
}

# El tag del argumento pisa al del archivo: en el shell gana el entorno.
[ -n "$TAG_ARG" ] && export TAG="$TAG_ARG"

compose() { docker compose -f docker-compose.stack.yml --env-file "$ENV_FILE" "$@"; }
APP_ENV="$(sed -n 's/^APP_ENV=//p' "$ENV_FILE" | tail -1)"

PG_CONTAINER="${DOKPLOY_APP_NAME}-postgres-1"
API_CONTAINER="${DOKPLOY_APP_NAME}-api-1"

# El captcha (Cloudflare Turnstile) de los formularios públicos: login,
# registro, contacto, newsletter, reseñas y "avisame cuando ingrese". Sin las
# dos claves la API deja pasar todo (para no cortar las ventas) y lo grita en
# su log al arrancar; acá se avisa antes de levantar, sin frenar el deploy.
env_value() { sed -n "s/^$1=//p" "$ENV_FILE" | tail -1 | tr -d "\"' \r"; }
for key in TURNSTILE_SECRET TURNSTILE_SITE_KEY; do
  if [ -z "$(env_value "$key")" ]; then
    echo "AVISO: $ENV_FILE no tiene $key: los formularios públicos quedan sin captcha (anti-bots)." >&2
  fi
done

# Los backups: la carpeta es del usuario que corre esto (deploy), con 0700, y
# los archivos 0600 también suyos (pg-backup se los devuelve, ver backup.sh):
# el dump y el keyring juntos abren todos los secretos de las tiendas. Los
# contenedores de backup reciben su uid/gid por BACKUP_UID/BACKUP_GID.
export BACKUP_UID="$(id -u)" BACKUP_GID="$(id -g)"
backups_writable() {
  local dir="backups/$APP_ENV"
  mkdir -p "$dir" 2> /dev/null || true
  if [ ! -w "$dir" ] || [ -n "$(find "$dir" -maxdepth 1 ! -user "$(id -u)" -print -quit 2> /dev/null)" ]; then
    # Backups viejos, de cuando pg-backup corría como root: se los devuelve con
    # un contenedor efímero que monta la carpeta (estar en el grupo docker
    # alcanza, no hace falta sudo).
    echo "==> $dir tiene archivos de root: pasan a $(id -un)"
    docker run --rm --user 0 --cap-add CHOWN --cap-add DAC_OVERRIDE --cap-add FOWNER \
      -v "$(pwd)/$dir:/backups" --entrypoint chown postgres:18-alpine \
      -R "$(id -u):$(id -g)" /backups
    [ -w "$dir" ] || {
      echo "No pude dejar $dir escribible para $(id -un)." >&2
      return 1
    }
  fi
  chmod 700 "$dir"
  find "$dir" -maxdepth 1 -type f -exec chmod 600 {} +
}
# Valor de una variable en el archivo de un ambiente (la última definición),
# como lo lee compose: sin `export `, sin \r (archivo con CRLF), sin espacios
# alrededor, sin un comentario al final (` # …`) y sin comillas que lo
# envuelvan. Comparar el texto crudo dejaba pasar MEDIA_BUCKET="tiendafy-media"
# o MEDIA_BUCKET=tiendafy-media # prod, que compose resuelve al de producción.
env_file_value() {
  sed -n "s/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}$2[[:space:]]*=//p" "$1" | tail -1 |
    tr -d '\r' |
    sed -e 's/[[:space:]]#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' \
      -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}
# Staging con los buckets de producción es staging borrando fotos de producción:
# el compose cae a los nombres por defecto cuando falta MEDIA_BUCKET, que son
# los de producción. Acá se exige que staging defina los suyos y que no sean
# los de prod (ni los por defecto ni los que declare .env.prod). Recibe el
# archivo de staging y el de producción; corta con exit 1.
staging_buckets_guard() {
  local stg_file="$1" prod_file="$2" pair var prod_default stg_value prod_value
  for pair in MEDIA_BUCKET:tiendafy-media MEDIA_PRIVATE_BUCKET:tiendafy-private; do
    var="${pair%%:*}"
    prod_default="${pair##*:}"
    # Una variable del shell le gana al archivo, aunque esté vacía (así lo
    # resuelve compose; vacía, cae al nombre por defecto: el de producción).
    if [ -n "${!var+x}" ]; then
      stg_value="${!var}"
    else
      stg_value="$(env_file_value "$stg_file" "$var")"
    fi
    prod_value=""
    [ -f "$prod_file" ] && prod_value="$(env_file_value "$prod_file" "$var")"
    if [ -z "$stg_value" ] || [ "$stg_value" = "$prod_default" ] || [ "$stg_value" = "${prod_value:-$prod_default}" ]; then
      echo "Staging tiene que usar sus propios buckets: definí $var en $stg_file con un nombre distinto del de producción (hoy: \"${stg_value:-sin definir}\")." >&2
      exit 1
    fi
  done
}
if [ "$ENVIRONMENT" = staging ]; then
  staging_buckets_guard "$ENV_FILE" .env.prod
fi
# Los valores de relleno del ejemplo (cambiar-por-uno-fuerte, <ACCOUNT_ID>…) los
# acepta el `:?` de compose, que solo mira que la variable no esté vacía: la base
# quedaría con la contraseña que dice el ejemplo y la API con un endpoint
# inválido. Se cortan antes de tocar nada. Recibe el archivo del ambiente.
placeholder_guard() {
  local file="$1" var value found=""
  for var in $(sed -n 's/^[[:space:]]*\(export[[:space:]][[:space:]]*\)\{0,1\}\([A-Za-z_][A-Za-z0-9_]*\)[[:space:]]*=.*/\2/p' "$file" | sort -u); do
    value="$(env_file_value "$file" "$var")"
    if printf '%s' "$value" | grep -Eiq '^cambiar([-_]|$)|<[A-Za-z_]+>'; then
      found="$found $var"
    fi
  done
  if [ -n "$found" ]; then
    echo "$file todavía tiene valores de relleno del ejemplo en:$found. Completalos con los reales (una contraseña fuerte, el ID de tu cuenta de R2…)." >&2
    exit 1
  fi
}
placeholder_guard "$ENV_FILE"
# Tag de una imagen "registro/nombre:tag" (lo que va después de los últimos dos puntos).
tag_of() { echo "${1##*:}"; }

NEW_TAG="$(tag_of "$(compose config --images | awk '/-api:/ && !found { print; found = 1 }')")"
if [ "$ENVIRONMENT" = prod ] && { [ -z "$NEW_TAG" ] || [ "$NEW_TAG" = latest ]; }; then
  echo "En producción va un tag concreto, el que se probó: ./infra/deploy.sh prod sha-XXXXXXX" >&2
  echo "(\"latest\" es lo último de main y no deja saber a qué volver)." >&2
  exit 1
fi

# Cambio de major de Postgres: los datos de una major no arrancan con otra.
# Seguir de largo recrearía el contenedor con la imagen nueva y la base
# quedaría caída; la migración es un paso aparte, con su copia y su control.
PG_ID="$(docker ps -q -f "name=^${PG_CONTAINER}$")"
if [ -n "$PG_ID" ]; then
  RUNNING_MAJOR="$(docker exec "$PG_ID" psql -U tiendafy -d tiendafy -tAc 'SHOW server_version_num' | cut -c1-2)"
  # awk lee toda la lista: un `head -1` puede matar a `compose config` de SIGPIPE.
  WANTED_MAJOR="$(compose config --images | awk -F: '/^postgres:/ && !seen++ { split($2, v, "-"); print v[1] }')"
  if [ "$RUNNING_MAJOR" != "$WANTED_MAJOR" ]; then
    echo "Corre Postgres $RUNNING_MAJOR y el compose pide la $WANTED_MAJOR. Primero:" >&2
    echo "  ./infra/pg-upgrade.sh $ENVIRONMENT" >&2
    exit 1
  fi
fi

# Lo que corre ahora, para poder volver con un comando si algo sale mal.
API_ID="$(docker ps -q -f "name=^${API_CONTAINER}$")"
PREV_TAG=""
[ -n "$API_ID" ] && PREV_TAG="$(tag_of "$(docker inspect -f '{{.Config.Image}}' "$API_ID")")"
# Volver de imagen no deshace las migraciones. Si este deploy aplicó alguna que
# la versión anterior no conoce (por ejemplo, las de oct-2026 que cifran el
# teléfono, el DNI y la dirección del comprador y que renombran las columnas de
# tokens de sus sesiones), la versión vieja sobre la base migrada no encuentra
# columnas y lee cifrado lo que muestra, factura y manda por mail: hay que
# restaurar la copia de antes de migrar. Se pierde lo que se guardó después.
rollback_hint() {
  [ -n "$PREV_TAG" ] && [ "$PREV_TAG" != "$NEW_TAG" ] || return 0
  echo "Para volver a lo que corría antes:  ./infra/deploy.sh $ENVIRONMENT $PREV_TAG" >&2
  [ -n "${PREDEPLOY_DUMP:-}" ] || return 0
  cat >&2 << EOF
OJO: eso vuelve el código, no la base. Si $PREV_TAG es anterior a alguna
migración que aplicó este deploy (las del cifrado de datos del comprador y de
los tokens de sus sesiones, oct-2026, por ejemplo), la versión vieja NO anda
sobre la base migrada: antes de volver, restaurá la copia de antes de migrar
(se pierde lo que se guardó desde entonces). Desde infra/docker:
  docker exec -i $PG_CONTAINER pg_restore -U tiendafy -d tiendafy --clean --if-exists --single-transaction --exit-on-error < $PREDEPLOY_DUMP
  cd ../.. && ./infra/deploy.sh $ENVIRONMENT $PREV_TAG
EOF
  return 0
}
trap 'echo "DEPLOY FALLÓ." >&2; rollback_hint' ERR

echo "==> $ENVIRONMENT: ${PREV_TAG:-(nada corriendo)} → $NEW_TAG"
# Solo las imágenes de la app. Postgres usa un tag de major (postgres:18-alpine):
# traerlo acá metería un cambio de versión de la base en cualquier deploy, con
# reinicio incluido. Se actualiza a propósito (docs/despliegue.md).
compose pull api storefront admin

# Copia de la base justo antes de migrar: un rollback de imagen no deshace una
# migración, y el backup diario puede tener casi 24 h. Mismo nombre que los
# diarios (tiendafy-*.dump), así entra en la misma retención.
if [ -n "$PG_ID" ]; then
  backups_writable
  dump_file="backups/$APP_ENV/tiendafy-predeploy-$(date +%Y%m%d-%H%M)-$NEW_TAG.dump"
  echo "==> copia de la base antes de migrar ($dump_file)"
  (umask 077 && docker exec "$PG_ID" pg_dump -U tiendafy -d tiendafy -Fc > "$dump_file.tmp")
  mv "$dump_file.tmp" "$dump_file"
  # Recién ahora existe: el aviso de rollback no sugiere restaurar un archivo
  # que no se llegó a crear (si pg_dump falla, queda solo el .tmp).
  PREDEPLOY_DUMP="$dump_file"
fi

echo "==> migraciones"
# Migra con la imagen NUEVA antes de recambiar los contenedores (el mismo orden
# que antes: copia → migración → up). Corre en un contenedor efímero sobre la
# red del stack, con el entorno y las llaves del contenedor api actual; solo
# cambia la imagen.
migrate_env="$(mktemp)"
trap 'rm -f "$migrate_env"' EXIT
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$API_CONTAINER" > "$migrate_env"
docker run --rm \
  --network "$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}}{{end}}' "$API_CONTAINER")" \
  -v tiendafy-prod_dpkeys:/keys --env-file "$migrate_env" \
  "$(compose config --images | awk '/-api:/ && !found { print; found = 1 }')" dotnet Api.dll migrate

echo "==> actualizando el compose en Dokploy (tag $NEW_TAG) y desplegando"
# compose.update con el composeFile actual (cambiando SOLO el tag de las tres
# imágenes de la app, sin tocar el env) y después compose.deploy.
current_compose="$(dokploy_get compose.one --data-urlencode "composeId=$DOKPLOY_COMPOSE_ID")"
new_compose_file="$(printf '%s' "$current_compose" | jq -r '.composeFile' | sed -E 's#(image: .*/tiendafy-(api|storefront|admin)):[^ ]*#\1:'"$NEW_TAG"'#g')"
update_payload="$(printf '%s' "$current_compose" | jq -c \
  --arg composeFile "$new_compose_file" \
  '{composeId: .composeId, name: .name, appName: .appName, sourceType: .sourceType, composeType: .composeType, composeFile: $composeFile, env: .env, command: .command, createEnvFile: true, pullImages: false, isolatedDeployment: false, isolatedDeploymentsVolume: false}')"
dokploy_post compose.update "$update_payload" > /dev/null
dokploy_post compose.deploy "{\"composeId\":\"$DOKPLOY_COMPOSE_ID\"}" > /dev/null

# Esperar a que la API responda antes de dar el deploy por bueno: si el
# contenedor arranca y se cae por config, el compose igual devuelve 0.
# Se pregunta desde el servidor, por el puerto publicado: la imagen de la API
# no trae wget ni curl.
API_ADDR="$(docker port "$API_CONTAINER" 5080 2> /dev/null || echo 127.0.0.1:5080)"
echo -n "==> esperando la API "
api_ok=false
for _ in $(seq 1 30); do
  if curl -fsS -o /dev/null "http://$API_ADDR/health" 2> /dev/null; then
    api_ok=true
    break
  fi
  echo -n "."
  sleep 3
done
if [ "$api_ok" != true ]; then
  echo " FALLÓ"
  echo "La API no respondió. Últimas líneas del log:" >&2
  docker logs --tail 40 "$API_CONTAINER" >&2
  rollback_hint
  exit 1
fi
echo "OK"

# La tienda y el panel: alcanza con que contesten algo que no sea un error del
# servidor (por IP, la tienda no sabe qué comercio es y contesta su 404).
for svc in storefront:3000 admin:8080; do
  addr="$(docker port "${DOKPLOY_APP_NAME}-${svc%%:*}-1" "${svc##*:}" 2> /dev/null || true)"
  [ -n "$addr" ] || continue
  code="000"
  for _ in $(seq 1 20); do
    code="$(curl -s -o /dev/null -w '%{http_code}' "http://$addr/" 2> /dev/null || true)"
    [ "$code" != "000" ] && [ "$code" -lt 500 ] && break
    sleep 2
  done
  if [ "$code" = "000" ] || [ "$code" -ge 500 ]; then
    echo "==> ${svc%%:*} no responde bien (HTTP $code). Log:" >&2
    docker logs --tail 40 "${DOKPLOY_APP_NAME}-${svc%%:*}-1" >&2
    rollback_hint
    exit 1
  fi
  echo "==> ${svc%%:*} OK (HTTP $code)"
done

# Re-sanear los SVG que ya estaban en el bucket público (idempotente): el
# sanitizador actual solo se aplica a lo que se sube desde ahora, y los .svg
# viejos pasaron por el anterior. Corre en cada deploy, con la API ya sana. Si
# falla, avisa y sigue: es mantenimiento, no puede tumbar un deploy que anda.
echo "==> re-saneando los SVG del bucket"
if ! docker exec "$API_CONTAINER" dotnet Api.dll resanitize-svg; then
  echo "AVISO: resanitize-svg falló; el deploy sigue. Corrélo a mano (docs/despliegue.md → SVG)." >&2
fi

docker ps --filter "name=${DOKPLOY_APP_NAME}" --format 'table {{.Names}}\t{{.Status}}'
if [ -n "$PREV_TAG" ] && [ "$PREV_TAG" != "$NEW_TAG" ]; then
  echo "Si algo no anda:" >&2
  rollback_hint
fi
exit 0
