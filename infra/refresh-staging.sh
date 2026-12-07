#!/usr/bin/env bash
# Rehace la base de STAGING con una copia ANONIMIZADA de producción.
#
#   STAGING_APP_NAME=<appName> ./infra/refresh-staging.sh               # pg_dump de producción ahora
#   STAGING_APP_NAME=<appName> ./infra/refresh-staging.sh ruta/al.dump  # un dump que ya existe
#
# Para qué: probar contra volumen y formas de datos reales — una migración que
# tarda dos minutos con diez pedidos puede tardar media hora con cincuenta mil.
#
# La copia NO se usa tal cual. Restaurar producción en staging sin anonimizar
# es la forma más común de mandarle un email a un cliente real desde un
# ambiente de prueba, y de tener claves de cobro donde no corresponde.
#
# Staging y producción son dos composes de Dokploy: acá se trabaja con los
# contenedores por nombre (<appName>-<servicio>-1). Producción es
# tiendafy-stack-bslykm; el App Name de staging sale del panel de Dokploy
# (docs/go-live-build-once.md → "El compose de staging en Dokploy").
#
# Destruye lo que haya en staging, así que antes de tocar nada se NIEGA si el
# target:
#   - es, o contiene el nombre de, la app de producción (fijo en el script:
#     ninguna variable lo puede cambiar);
#   - no lleva "staging" o "stg" en el nombre;
#   - no tiene la etiqueta de Dokploy dokploy.environment=staging;
#   - monta un volumen de datos de producción (tiendafy-prod_*).
#
# Orden: dump de producción → restaurar en staging → migrar con la imagen de
# staging (el dump puede ser de una versión anterior) → anonimizar → verificar
# que no quede nada real (infra/sql/anonymize-leftovers.sql) → levantar.
set -euo pipefail

LIVE_PROD_APP_NAME=tiendafy-stack-bslykm
PROD_APP_NAME="${PROD_APP_NAME:-$LIVE_PROD_APP_NAME}"
STAGING_APP_NAME="${STAGING_APP_NAME:-}"
PG_USER="${PG_USER:-tiendafy}"
PG_DB="${PG_DB:-tiendafy}"
SQL_DIR="$(cd "$(dirname "$0")" && pwd)/sql"

stop() {
  echo "PARÁ: $1 No sigo." >&2
  exit 1
}

[ -n "$STAGING_APP_NAME" ] || {
  echo "Falta STAGING_APP_NAME (el App Name de la app de staging en Dokploy)." >&2
  echo "  STAGING_APP_NAME=<appName> ./infra/refresh-staging.sh" >&2
  exit 1
}

# --- Frenos DUROS, antes de tocar nada -------------------------------------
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

for c in "$PROD_PG" "$STAGING_PG"; do
  docker inspect "$c" > /dev/null 2>&1 || {
    echo "No encuentro el contenedor $c (¿está corriendo el stack?)." >&2
    exit 1
  }
done
[ "$(docker inspect -f '{{.Id}}' "$PROD_PG")" != "$(docker inspect -f '{{.Id}}' "$STAGING_PG")" ] ||
  stop "STAGING_APP_NAME apunta al MISMO contenedor que producción."
# El marcador lo pone Dokploy en cada contenedor del ambiente.
label="$(docker inspect -f '{{index .Config.Labels "dokploy.environment"}}' "$STAGING_PG")"
[ "$label" = staging ] || stop "$STAGING_PG tiene dokploy.environment=\"$label\", no \"staging\"."
mounts="$(docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' "$STAGING_PG")"
case " $mounts" in
  *" tiendafy-prod_"*) stop "$STAGING_PG monta un volumen de producción ($mounts)." ;;
esac

# --- El dump, sin dejarlo legible por nadie más ni fuera de la carpeta -------
# El dump de producción equivale a todos los secretos: va a una carpeta 0700
# del usuario que corre esto (no a /tmp), con umask 077, y se borra al salir,
# pase lo que pase.
umask 077
WORK="$(mktemp -d "${HOME:?}/.tiendafy-staging.XXXXXX")"
chmod 700 "$WORK"
trap 'rm -rf "$WORK"' EXIT
trap 'exit 130' INT TERM

DUMP="${1:-}"
if [ -z "$DUMP" ]; then
  DUMP="$WORK/prod.dump"
  echo "==> pg_dump de producción ($PROD_PG)…"
  # A un .tmp y recién después al nombre final, y solo si se puede leer entero.
  docker exec "$PROD_PG" pg_dump -U "$PG_USER" -d "$PG_DB" -Fc > "$DUMP.tmp"
  docker exec -i "$PROD_PG" pg_restore -l < "$DUMP.tmp" > /dev/null
  mv "$DUMP.tmp" "$DUMP"
  echo "==> dump listo ($(du -h "$DUMP" | cut -f1))"
fi
[ -f "$DUMP" ] || { echo "No encontré el dump $DUMP." >&2; exit 1; }

echo "==> ESTO BORRA LA BASE DE STAGING (${STAGING_PG}). Ctrl+C para cancelar."
sleep "${REFRESH_CONFIRM_SECONDS:-5}"

# --- Frenar la app de staging (la base queda arriba) -----------------------
for svc in api storefront admin; do
  id="$(docker ps -q -f "name=^${STAGING_APP_NAME}-${svc}-1$" 2> /dev/null || true)"
  [ -z "$id" ] || docker stop "$id" > /dev/null
done

# --- Restaurar --------------------------------------------------------------
echo "==> restaurando en ${STAGING_PG}"
# --clean --if-exists deja la base como el dump, sin arrastrar tablas que ya
# no existan. pg_restore devuelve != 0 por avisos sin importancia; lo que
# decide si salió bien es que la base tenga sus migraciones.
docker exec -i "$STAGING_PG" pg_restore -U "$PG_USER" -d "$PG_DB" --clean --if-exists --no-owner < "$DUMP" || true
migrations="$(docker exec "$STAGING_PG" psql -U "$PG_USER" -d "$PG_DB" -tAc 'SELECT count(*) FROM "__EFMigrationsHistory"' | tr -d '[:space:]')"
case "$migrations" in
  '' | 0 | *[!0-9]*) stop "la restauración no dejó una base con migraciones ($migrations)." ;;
esac

# --- Migrar con la imagen de staging (el one-shot migrate del compose) --------
echo "==> migraciones (el dump puede venir de una versión anterior)"
docker start -a "${STAGING_APP_NAME}-migrate-1"

# --- Anonimizar -------------------------------------------------------------
echo "==> anonimizando"
docker exec -i "$STAGING_PG" psql -q -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 \
  -c "SET tiendafy.allow_anonymize = 'yes'" -f - < "$SQL_DIR/anonymize-staging.sql"

# --- Verificar que no haya quedado nada real ---------------------------------
echo "==> verificando que no haya quedado nada real"
leftovers="$(docker exec -i "$STAGING_PG" psql -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -tA -F '|' -f - \
  < "$SQL_DIR/anonymize-leftovers.sql")"
dirty="$(awk -F'|' 'NF == 2 && $2 != 0 { printf "%s(%s) ", $1, $2 }' <<< "$leftovers")"
[ -n "$leftovers" ] || stop "el chequeo de restos no devolvió nada."
[ -z "$dirty" ] || stop "quedaron datos reales sin anonimizar en: $dirty. No levanto staging."

# --- Levantar ------------------------------------------------------------------
echo "==> levantando la app de staging"
for svc in api storefront admin; do
  docker start "${STAGING_APP_NAME}-${svc}-1" > /dev/null
done

echo "Listo. Staging tiene los datos de producción, sin los datos de nadie."
