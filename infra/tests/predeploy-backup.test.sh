#!/usr/bin/env bash
# Guarda de infra/docker/predeploy-backup.sh (el one-shot pre-deploy-backup del
# compose de Dokploy), corriéndolo de verdad con pg_dump, pg_restore y psql
# falsos en el PATH:
#   - un dump que falla, o que no se puede leer entero, sale != 0 y no deja
#     nada con nombre de dump bueno (ni el .tmp);
#   - con un keyring vacío o una base sin migraciones (un volumen equivocado o
#     nuevo) frena ANTES de copiar: migrate y la API no llegan a arrancar
#     contra datos vacíos. ALLOW_EMPTY_DATA=true lo permite (primer staging).
#     Una base que no contesta frena con un error de conexión, no con "sin
#     migraciones";
#   - PREDEPLOY_BACKUP=skip (lo usa el rollback) saltea la copia, pero no el
#     freno de datos vacíos.
#
#   bash infra/tests/predeploy-backup.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../docker/predeploy-backup.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }

mkdir -p "$work/bin"
# pg_dump falso: escribe un "dump" en el -f, o falla (FAKE_DUMP=fail).
cat > "$work/bin/pg_dump" << 'EOF'
#!/bin/sh
echo "pg_dump $*" >> "$FAKE_LOG"
[ "${FAKE_DUMP:-ok}" = ok ] || { echo "pg_dump: error de conexión" >&2; exit 1; }
while [ $# -gt 0 ]; do
  [ "$1" = -f ] && { printf 'PGDMP falso\n' > "$2" || exit 1; exit 0; }
  shift
done
exit 1
EOF
# pg_restore -l falso: lee el dump entero, o no (FAKE_LIST=fail: dump cortado).
cat > "$work/bin/pg_restore" << 'EOF'
#!/bin/sh
echo "pg_restore $*" >> "$FAKE_LOG"
[ "${FAKE_LIST:-ok}" = ok ] || { echo "pg_restore: archivo cortado" >&2; exit 1; }
exit 0
EOF
# psql falso: cuántas migraciones tiene la base (FAKE_MIGRATIONS=missing: sin la
# tabla; unreachable: la base no contesta, y psql sale 2 como el de verdad).
cat > "$work/bin/psql" << 'EOF'
#!/bin/sh
echo "psql $*" >> "$FAKE_LOG"
case "${FAKE_MIGRATIONS:-131}" in
  missing) echo 'ERROR:  relation "__EFMigrationsHistory" does not exist' >&2; exit 1 ;;
  unreachable) echo 'psql: error: connection to server at "postgres" (172.18.0.2), port 5432 failed: Connection refused' >&2; exit 2 ;;
  *) echo "${FAKE_MIGRATIONS:-131}" ;;
esac
EOF
chmod +x "$work/bin/"*

# caso <nombre> <exit esperado: 0|no0> <dump esperado: si|no> <pg_dump corre: si|no> [VAR=valor…]
caso() {
  local name="$1" want_exit="$2" want_dump="$3" want_pgdump="$4"
  shift 4
  rm -rf "$work/backups" "$work/keys"
  mkdir -p "$work/backups" "$work/keys"
  : > "$work/log"
  printf '<key/>' > "$work/keys/key-11111111-2222-3333-4444-555555555555.xml"
  local var
  for var in "$@"; do
    [ "$var" = KEYS=empty ] && rm -f "$work/keys/"*
  done
  (
    for var in "$@"; do [ "$var" = KEYS=empty ] || export "${var?}"; done
    PATH="$work/bin:$PATH" FAKE_LOG="$work/log" BACKUP_ROOT="$work/backups" KEYS_DIR="$work/keys" \
      sh "$script"
  ) > "$work/out" 2>&1
  local got=$?
  local dumps tmps
  dumps="$(find "$work/backups" -name 'tiendafy-predeploy-*.dump' | wc -l | tr -d ' ')"
  tmps="$(find "$work/backups" -name '*.tmp' | wc -l | tr -d ' ')"
  local problem=""
  if [ "$want_exit" = 0 ] && [ "$got" != 0 ]; then problem="salió $got, esperaba 0"; fi
  if [ "$want_exit" = no0 ] && [ "$got" = 0 ]; then problem="salió 0, esperaba != 0"; fi
  if [ "$want_dump" = si ] && [ "$dumps" != 1 ]; then problem="$problem; esperaba un dump y hay $dumps"; fi
  if [ "$want_dump" = no ] && [ "$dumps" != 0 ]; then problem="$problem; no esperaba dump y hay $dumps"; fi
  [ "$tmps" = 0 ] || problem="$problem; quedó un .tmp"
  if [ "$want_pgdump" = no ] && grep -q '^pg_dump' "$work/log"; then problem="$problem; corrió pg_dump"; fi
  if [ "$want_pgdump" = si ] && ! grep -q '^pg_dump' "$work/log"; then problem="$problem; no corrió pg_dump"; fi
  # El dump es del dueño de los backups y solo suyo (en Windows los permisos no se ven).
  if [ "$want_dump" = si ] && [ "$dumps" = 1 ] && [ "$(uname -s)" = Linux ]; then
    local mode
    mode="$(stat -c %a "$(find "$work/backups" -name 'tiendafy-predeploy-*.dump')")"
    [ "$mode" = 600 ] || problem="$problem; el dump quedó $mode (esperaba 600)"
  fi
  if [ -n "$problem" ]; then
    fail "$name: ${problem#; } — salida: $(tr '\n' ' ' < "$work/out" | head -c 300)"
  else
    echo "ok    $name"
  fi
}

caso 'copia buena' 0 si si
caso 'pg_dump falla → != 0 y sin dump' no0 no si FAKE_DUMP=fail
caso 'dump que no se lee entero → != 0 y sin dump' no0 no si FAKE_LIST=fail
caso 'keyring vacío → frena antes de copiar' no0 no no KEYS=empty
caso 'base sin migraciones (volumen nuevo) → frena' no0 no no FAKE_MIGRATIONS=missing
caso 'base con 0 migraciones → frena' no0 no no FAKE_MIGRATIONS=0
grep -q 'la base no tiene migraciones' "$work/out" && echo 'ok    sin migraciones, lo dice' \
  || fail "sin migraciones no dice que la base está vacía: $(tr '\n' ' ' < "$work/out")"
# La base que no contesta no es una base vacía: el mensaje dice cuál de las dos es.
caso 'la base no contesta → frena' no0 no no FAKE_MIGRATIONS=unreachable
if grep -q 'no me pude conectar a la base' "$work/out" && ! grep -q 'no tiene migraciones' "$work/out"; then
  echo 'ok    la base que no contesta da un error de conexión, no "sin migraciones"'
else
  fail "la base que no contesta dio: $(tr '\n' ' ' < "$work/out")"
fi
caso 'ALLOW_EMPTY_DATA=true deja pasar datos vacíos' 0 si si KEYS=empty FAKE_MIGRATIONS=missing ALLOW_EMPTY_DATA=true
caso 'PREDEPLOY_BACKUP=skip saltea la copia' 0 no no PREDEPLOY_BACKUP=skip
caso 'PREDEPLOY_BACKUP=skip no saltea el freno de datos vacíos' no0 no no PREDEPLOY_BACKUP=skip FAKE_MIGRATIONS=missing

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
