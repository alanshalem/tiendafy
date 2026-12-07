#!/usr/bin/env bash
# Le pone una contraseña nueva a un usuario del panel en la base de STAGING.
#
#   STAGING_APP_NAME=<appName> ./infra/staging-admin-password.sh <email> < archivo-con-la-contraseña
#   STAGING_APP_NAME=<appName> ./infra/staging-admin-password.sh <email>   # y la escribís (no se ve)
#
# Para qué: refresh-staging.sh deja a los usuarios del panel SIN contraseña
# (la de producción no puede servir en staging) y staging no manda mails (no
# tiene RESEND_API_KEY), así que "Olvidé mi contraseña" no llega a ningún lado:
# el mail solo se anota en el log, sin el link. Con esto, quien prueba staging
# elige una contraseña para SU usuario y entra.
#
# La contraseña entra por stdin (nunca como argumento: se vería en `ps`), con
# 12 caracteres como mínimo. El hash es el de ASP.NET Core Identity (formato
# V3: PBKDF2-HMAC-SHA512, 100.000 iteraciones, sal de 16 bytes), el mismo que
# arma la API; lo calcula python3 del host. También cambia el security_stamp
# (cierra las sesiones de ese usuario) y le saca el bloqueo por intentos.
#
# Los frenos son los de infra/staging-guard.sh (los de refresh-staging.sh): se
# niega con producción, sin el marcador de staging, sin la etiqueta de Dokploy
# dokploy.environment=staging o con un volumen tiendafy-prod_*.
set -euo pipefail

INFRA_DIR="$(cd "$(dirname "$0")" && pwd)"
PG_USER="${PG_USER:-tiendafy}"
PG_DB="${PG_DB:-tiendafy}"
usage='STAGING_APP_NAME=<appName> ./infra/staging-admin-password.sh <email>   # la contraseña, por stdin'

# shellcheck source=infra/staging-guard.sh
. "$INFRA_DIR/staging-guard.sh"
staging_guard "$usage"

email="${1:-}"
[[ $email =~ ^[^[:space:]\'\"\\]+@[^[:space:]\'\"\\]+$ ]] || {
  echo "Falta el email del usuario del panel (o no es un email)." >&2
  echo "  $usage" >&2
  exit 1
}
command -v python3 > /dev/null 2>&1 || stop "hace falta python3 para calcular el hash."

if [ -t 0 ]; then
  printf 'Contraseña nueva para %s (no se ve): ' "$email" >&2
  IFS= read -rs password
  echo >&2
else
  IFS= read -r password || true
fi
[ "${#password}" -ge 12 ] || stop "la contraseña tiene que tener 12 caracteres o más."

# El hash, por stdin y stdout: ni la contraseña ni el hash pasan por un argumento.
hash="$(printf '%s' "$password" | python3 -c '
import base64, hashlib, os, struct, sys
password = sys.stdin.buffer.read()
salt = os.urandom(16)
subkey = hashlib.pbkdf2_hmac("sha512", password, salt, 100000, 32)
# Formato V3 de ASP.NET Core Identity: 0x01, PRF (2 = HMACSHA512), iteraciones
# y largo de la sal en big endian, la sal y la subclave.
sys.stdout.write(base64.b64encode(b"\x01" + struct.pack(">III", 2, 100000, 16) + salt + subkey).decode())
')"
unset password
[[ $hash =~ ^[A-Za-z0-9+/=]+$ ]] || stop "no pude calcular el hash."

updated="$(printf "UPDATE users SET password_hash = '%s', security_stamp = gen_random_uuid()::text,
    access_failed_count = 0, lockout_end = NULL
  WHERE normalized_email = upper('%s') RETURNING id;\n" "$hash" "$email" |
  docker exec -i "$STAGING_PG" psql -q -U "$PG_USER" -d "$PG_DB" -v ON_ERROR_STOP=1 -tA -f -)"
unset hash
case "$(printf '%s\n' "$updated" | grep -c .)" in
  1) echo "Listo: $email ya puede entrar al panel de staging con esa contraseña." ;;
  0) stop "no hay un usuario del panel con el email $email en staging." ;;
  *) stop "más de un usuario con el email $email (no debería pasar)." ;;
esac
