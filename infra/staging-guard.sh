# shellcheck shell=bash
# Los frenos de todo script que escribe en la base de STAGING
# (refresh-staging.sh, staging-admin-password.sh). No se corre solo: se carga
# con `. infra/staging-guard.sh` y se llama `staging_guard`.
#
# Con STAGING_APP_NAME (el App Name de staging en Dokploy) se NIEGA, antes de
# tocar nada, si el target:
#   - es, o contiene el nombre de, la app de producción (fijo acá: ninguna
#     variable lo puede cambiar; PROD_APP_NAME solo suma otro nombre a evitar);
#   - no lleva "staging" o "stg" en el nombre;
#   - es el mismo contenedor que el Postgres de producción;
#   - no tiene la etiqueta de Dokploy dokploy.environment=staging;
#   - monta un volumen de datos de producción (tiendafy-prod_*).
#
# Deja definidos PROD_PG y STAGING_PG (<appName>-postgres-1).

LIVE_PROD_APP_NAME=tiendafy-stack-bslykm
PROD_APP_NAME="${PROD_APP_NAME:-$LIVE_PROD_APP_NAME}"
STAGING_APP_NAME="${STAGING_APP_NAME:-}"

stop() {
  echo "PARÁ: $1 No sigo." >&2
  exit 1
}

# staging_guard <uso>: <uso> es la línea de ejemplo que se muestra si falta
# STAGING_APP_NAME.
staging_guard() {
  [ -n "$STAGING_APP_NAME" ] || {
    echo "Falta STAGING_APP_NAME (el App Name de la app de staging en Dokploy)." >&2
    echo "  $1" >&2
    exit 1
  }

  # Primero el nombre, sin preguntarle nada a docker.
  local prod
  for prod in "$LIVE_PROD_APP_NAME" "$PROD_APP_NAME"; do
    case "$STAGING_APP_NAME" in
      *"$prod"*) stop "STAGING_APP_NAME ($STAGING_APP_NAME) es o contiene la app de producción ($prod)." ;;
    esac
  done
  case "$STAGING_APP_NAME" in
    *staging* | *stg*) ;;
    *) stop "STAGING_APP_NAME ($STAGING_APP_NAME) no lleva un marcador de staging (staging o stg)." ;;
  esac

  PROD_PG="${PROD_APP_NAME}-postgres-1"
  STAGING_PG="${STAGING_APP_NAME}-postgres-1"

  local c
  for c in "$PROD_PG" "$STAGING_PG"; do
    docker inspect "$c" > /dev/null 2>&1 || {
      echo "No encuentro el contenedor $c (¿está corriendo el stack?)." >&2
      exit 1
    }
  done
  [ "$(docker inspect -f '{{.Id}}' "$PROD_PG")" != "$(docker inspect -f '{{.Id}}' "$STAGING_PG")" ] ||
    stop "STAGING_APP_NAME apunta al MISMO contenedor que producción."
  # El marcador lo pone Dokploy en cada contenedor del ambiente.
  local label mounts
  label="$(docker inspect -f '{{index .Config.Labels "dokploy.environment"}}' "$STAGING_PG")"
  [ "$label" = staging ] || stop "$STAGING_PG tiene dokploy.environment=\"$label\", no \"staging\"."
  mounts="$(docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' "$STAGING_PG")"
  case " $mounts" in
    *" tiendafy-prod_"*) stop "$STAGING_PG monta un volumen de producción ($mounts)." ;;
  esac
}
