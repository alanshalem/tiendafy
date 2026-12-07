#!/bin/sh
# Copia de la base justo antes de migrar, como paso del deploy (lo corre el
# servicio one-shot `pre-deploy-backup` de infra/compose.dokploy.yml). Igual
# que el backup diario de backup.sh, pero corre UNA vez por deploy y el nombre
# lleva "predeploy" para distinguirlo; entra en la misma retención de 14 días
# (el patrón `tiendafy-*.dump` de backup.sh también lo alcanza).
#
# Por qué antes de migrar: volver una imagen no deshace una migración. Si este
# deploy aplicó una que la versión anterior no conoce (por ejemplo, las de
# oct-2026 que cifran el teléfono, el DNI y la dirección del comprador), la
# versión vieja sobre la base migrada no encuentra columnas o lee cifrado lo
# que muestra, factura y manda por mail: hay que restaurar esta copia.
#
# Antes de copiar, un freno: si el keyring (/keys) está vacío o la base no
# tiene ninguna migración aplicada, el volumen montado NO es el de los datos
# (un nombre equivocado, o uno nuevo y vacío). Seguir dejaría que migrate arme
# una base vacía y que la API genere un keyring nuevo: /health daría 200 sobre
# una tienda sin datos y sin poder descifrar nada. Sale != 0 y, como migrate y
# la API dependen de este servicio, no arrancan. ALLOW_EMPTY_DATA=true lo
# permite (solo el primer deploy de un staging nuevo).
#
# PREDEPLOY_BACKUP=skip saltea la copia (no el freno): lo pone el rollback de
# .github/workflows/deploy.yml, que vuelve a imágenes que ya corrieron sobre
# esta base; si la copia es lo que falló, el rollback no puede depender de ella.
#
# Corre como el usuario BACKUP_UID (no root, ver el compose): /backups ya es
# suya (0700), así que no hay chown que hacer; umask 077 deja el dump 0600.
# BACKUP_ROOT, KEYS_DIR y PGHOST existen para la guarda
# infra/tests/predeploy-backup.test.sh; en el compose valen los defaults.
set -u

umask 077
backups="${BACKUP_ROOT:-/backups}"
keys="${KEYS_DIR:-/keys}"
host="${PGHOST:-postgres}"

if [ "${ALLOW_EMPTY_DATA:-false}" != true ]; then
  if ! ls "$keys"/key-*.xml > /dev/null 2>&1; then
    echo "predeploy: PARÁ: el keyring de DataProtection ($keys) está vacío. ¿DPKEYS_VOLUME apunta al volumen de este ambiente? No sigo." >&2
    exit 1
  fi
  # psql sale 2 cuando no se pudo conectar (la base caída, otra contraseña) y 1
  # cuando la consulta falla (la tabla no existe: una base vacía). Son dos
  # problemas distintos y el mensaje dice cuál es.
  out="$(psql -h "$host" -U tiendafy -d tiendafy -tAc 'SELECT count(*) FROM "__EFMigrationsHistory"' 2>&1)"
  rc=$?
  if [ "$rc" = 2 ]; then
    echo "predeploy: PARÁ: no me pude conectar a la base ($host): $(printf '%s\n' "$out" | head -n 1). ¿Está arriba el servicio postgres y POSTGRES_PASSWORD es la de este volumen? No sigo." >&2
    exit 1
  fi
  migrations=""
  [ "$rc" = 0 ] && migrations="$(printf '%s' "$out" | tr -d '[:space:]')"
  case "$migrations" in
    '' | 0 | *[!0-9]*)
      echo "predeploy: PARÁ: la base no tiene migraciones aplicadas (está vacía). ¿PGDATA_VOLUME apunta al volumen de este ambiente? No sigo." >&2
      exit 1
      ;;
  esac
fi

if [ "${PREDEPLOY_BACKUP:-run}" = skip ]; then
  echo "predeploy: copia salteada (PREDEPLOY_BACKUP=skip, la pone el rollback)"
  exit 0
fi

stamp="$(date +%Y%m%d-%H%M%S)"
# A un .tmp y recién después al nombre final, y solo si el archivo se puede
# leer entero (pg_restore -l): un dump cortado nunca tiene que quedar con el
# nombre de uno bueno, que es el que agarra refresh-staging.sh / check-backup.sh.
tmp="$backups/.tiendafy-predeploy-$stamp.dump.tmp"
final="$backups/tiendafy-predeploy-$stamp.dump"
if pg_dump -h "$host" -U tiendafy -d tiendafy -Fc -f "$tmp" \
  && pg_restore -l "$tmp" > /dev/null \
  && mv "$tmp" "$final"; then
  echo "predeploy: copia en $final"
else
  echo "predeploy: falló la copia de la base; el deploy no sigue" >&2
  rm -f "$tmp"
  exit 1
fi
