#!/usr/bin/env bash
# Guarda del runner (scripts/test-infra.mjs), contra guardas de mentira en una
# carpeta temporal:
#   - una guarda rota hace que el runner salga != 0, con el código de ella;
#   - fail-fast: después de la rota no corre ninguna más;
#   - con todas verdes, sale 0 y las corrió todas.
#
#   bash infra/tests/test-infra.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
runner="$here/../../scripts/test-infra.mjs"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }

[ -f "$runner" ] || { echo "FALLA no existe scripts/test-infra.mjs"; exit 1; }
dir="$work/guards"
mkdir -p "$dir"
node_dir="$dir"
command -v cygpath > /dev/null 2>&1 && node_dir="$(cygpath -m "$dir")"

# a: verde; b: rota (exit 3); c: verde, que no tiene que llegar a correr.
printf '#!/usr/bin/env bash\ntouch "%s/ran-a"\nexit 0\n' "$work" > "$dir/a.test.sh"
printf '#!/usr/bin/env bash\ntouch "%s/ran-b"\nexit 3\n' "$work" > "$dir/b.test.sh"
printf '#!/usr/bin/env bash\ntouch "%s/ran-c"\nexit 0\n' "$work" > "$dir/c.test.sh"
node "$runner" "$node_dir" > "$work/out" 2>&1
got=$?
[ "$got" = 3 ] && echo 'ok    una guarda rota hace fallar al runner con su código' || fail "el runner salió $got con una guarda rota (esperaba 3)"
[ -f "$work/ran-a" ] && [ -f "$work/ran-b" ] && echo 'ok    corrió las guardas hasta la rota' || fail 'no corrió las guardas anteriores a la rota'
[ ! -f "$work/ran-c" ] && echo 'ok    fail-fast: después de la rota no corre ninguna' || fail 'siguió corriendo guardas después de la rota'

rm -f "$dir/b.test.sh" "$work"/ran-*
node "$runner" "$node_dir" > "$work/out" 2>&1
got=$?
[ "$got" = 0 ] && [ -f "$work/ran-a" ] && [ -f "$work/ran-c" ] && echo 'ok    con todas verdes pasa y las corre todas' \
  || fail "con guardas verdes salió $got"

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
