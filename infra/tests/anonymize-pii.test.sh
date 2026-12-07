#!/usr/bin/env bash
# Guarda estática del anonimizador (infra/sql/anonymize-staging.sql) contra el
# ESQUEMA: por defecto el que describen los model snapshots de EF Core (con las
# tablas de los owned y complex types); con ANONYMIZE_SCHEMA_SQL=<archivo>, el
# de un `pg_dump --schema-only` de la base de verdad. Lee la clasificación de
# infra/tests/anonymize-pii.list y se rompe si:
#
#   1. una columna del esquema que parece personal no está clasificada
#      (update / delete / keep): un campo nuevo no se puede olvidar;
#   2. el SQL deja de reemplazar una columna de la lista (o la "reemplaza" por
#      sí misma), le pone un WHERE al UPDATE (filas que quedan sin tocar, como
#      el cliente sin email ni teléfono), o deja de borrar una tabla;
#   3. una columna o tabla de la lista, o del SQL, ya no existe (la renombraron);
#   4. el freno de la confirmación explícita deja de ir antes del BEGIN.
#
# Todo se mira sobre el SQL SIN comentarios (-- y /* */): comentar una línea es
# sacarla.
#
#   bash infra/tests/anonymize-pii.test.sh
#   ANONYMIZE_SCHEMA_SQL=schema.sql bash infra/tests/anonymize-pii.test.sh
# Los programas de awk van entre comillas simples a propósito (no se expanden
# $1, $2… ni las expresiones regulares).
# shellcheck disable=SC2016
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
sql="$here/../sql/anonymize-staging.sql"
list="$here/anonymize-pii.list"
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
# match(…, m) y delete de arrays enteros son de GNU awk (en Ubuntu el awk por
# defecto es mawk).
AWK="$(command -v gawk 2> /dev/null || true)"
[ -n "$AWK" ] || { echo "FALLA hace falta gawk"; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# --- El esquema: "tabla: col col…" por línea -----------------------------------
if [ -n "${ANONYMIZE_SCHEMA_SQL:-}" ]; then
  echo "(esquema: $ANONYMIZE_SCHEMA_SQL)"
  "$AWK" '
    /^CREATE TABLE / { t = $3; sub(/^public\./, "", t); gsub(/"/, "", t); line = t ":"; in_table = 1; next }
    in_table && /^\);/ { print line; in_table = 0; next }
    in_table {
      l = $0; sub(/^[ \t]+/, "", l)
      if (l ~ /^CONSTRAINT /) next
      split(l, a, " "); c = a[1]; gsub(/"/, "", c); line = line " " c
    }
  ' "$ANONYMIZE_SCHEMA_SQL" > "$work/schema"
else
  "$AWK" '
    # Las columnas se juntan por builder (b, b1, b2…): las de un owned con
    # ToTable van a su tabla; las de un owned sin tabla propia o de un complex
    # type, a la de su dueño.
    function resolve(v,   p) {
      p = v
      while (!(p in btable) && (p in bparent)) p = bparent[p]
      if (p in btable) return btable[p]
      return (p == "b") ? entity_table[entity] : ""
    }
    function flush(v,   t, n, i, c) {
      t = resolve(v)
      if (t != "") {
        tables[t] = 1
        n = split(bcols[v], c, " ")
        for (i = 1; i <= n; i++) if (!((t, c[i]) in seen)) { seen[t, c[i]] = 1; cols[t] = cols[t] " " c[i] }
      }
      delete bcols[v]; delete btable[v]
    }
    function end_entity(   v) {
      for (v in bcols) if (v != "b") flush(v)
      if ("b" in bcols) flush("b")
      delete bparent
    }
    /^[[:space:]]*modelBuilder\.Entity\("/ { end_entity(); match($0, /Entity\("([^"]+)"/, m); entity = m[1]; cur = "b"; next }
    /\.(Owns(One|Many)|ComplexProperty)\(/ && match($0, /(b[0-9]*)\.(OwnsOne|OwnsMany|ComplexProperty)\(.*(b[0-9]+) =>/, m) {
      if ((m[3] in bcols) || (m[3] in btable)) flush(m[3])
      bparent[m[3]] = m[1]
    }
    /^[[:space:]]*b[0-9]*\.Property/ { match($0, /(b[0-9]*)\.Property/, m); cur = m[1] }
    /\.HasColumnName\("/ { match($0, /HasColumnName\("([^"]+)"/, m); bcols[cur] = bcols[cur] " " m[1] }
    /^[[:space:]]*b[0-9]*\.ToTable\("/ {
      match($0, /(b[0-9]*)\.ToTable\("([^"]+)"/, m)
      btable[m[1]] = m[2]
      if (m[1] == "b") entity_table[entity] = m[2]
    }
    END { end_entity(); for (t in tables) print t ":" cols[t] }
  ' "$here"/../../backend/src/Modules/*/*Infrastructure/Migrations/*ModelSnapshot.cs > "$work/schema"
fi
[ "$(wc -l < "$work/schema")" -gt 50 ] || { echo "FALLA no pude leer el esquema ($(wc -l < "$work/schema") tablas)"; exit 1; }
"$AWK" -F': ' '{ n = split($2, c, " "); for (i = 1; i <= n; i++) print $1 "." c[i] }' "$work/schema" | sort -u > "$work/columns"
has_table() { grep -q "^$1\." "$work/columns"; }
has_column() { grep -qxF "$1.$2" "$work/columns"; }

# --- El SQL sin comentarios ----------------------------------------------------
perl -0pe 's{/\*.*?\*/}{}gs; s{--[^\n]*}{}g' "$sql" > "$work/sql"
# El UPDATE de una tabla, hasta su ";".
update_block() {
  "$AWK" -v t="$1" '
    $0 ~ "^[[:space:]]*UPDATE[[:space:]]+" t "([[:space:]]|$)" { f = 1 }
    f { print }
    f && /;[[:space:]]*$/ { exit }
  ' "$work/sql"
}

# --- La lista ------------------------------------------------------------------
grep -E '^update ' "$list" | sed 's/^update //' > "$work/update"
grep -E '^delete ' "$list" | awk '{print $2}' > "$work/delete"
grep -E '^keep ' "$list" | awk '{print $2}' > "$work/keep"
[ -s "$work/update" ] && [ -s "$work/delete" ] || { echo "FALLA anonymize-pii.list está vacía"; exit 1; }

before=$failures
# 2 y 3. Cada UPDATE de la lista: la tabla y las columnas existen, sin WHERE,
# y cada columna asignada a algo que no es ella misma.
while IFS= read -r line; do
  table="${line%%:*}"
  cols="${line#*: }"
  has_table "$table" || { fail "la tabla $table (update) no está en el esquema (¿la renombraron?)"; continue; }
  block="$(update_block "$table")"
  [ -n "$block" ] || { fail "el SQL no tiene un UPDATE de $table"; continue; }
  if grep -qiE '(^|[[:space:]])WHERE([[:space:]]|$)' <<< "$block"; then
    fail "el UPDATE de $table tiene WHERE: las filas que no entran quedan con datos reales"
  fi
  for col in $cols; do
    has_column "$table" "$col" || fail "la columna $table.$col ya no existe en el esquema (¿la renombraron?)"
    assignment="$(grep -E "^[[:space:]]*(SET[[:space:]]+)?${col}[[:space:]]*=" <<< "$block" | head -n 1)"
    if [ -z "$assignment" ]; then
      fail "el SQL no asigna $table.$col (falta \"$col = …\" en el UPDATE)"
    elif grep -qE "^[[:space:]]*(SET[[:space:]]+)?${col}[[:space:]]*=[[:space:]]*${col}[[:space:]]*,?[[:space:]]*;?[[:space:]]*$" <<< "$assignment"; then
      fail "el SQL asigna $table.$col a sí misma (no cambia nada)"
    fi
  done
done < "$work/update"
[ "$failures" = "$before" ] && echo "ok    las columnas de la lista existen y el SQL las reemplaza en todas las filas"

before=$failures
while IFS= read -r table; do
  has_table "$table" || fail "la tabla $table (delete) no está en el esquema"
  grep -qE "^[[:space:]]*DELETE FROM ${table};[[:space:]]*$" "$work/sql" || fail "el SQL no borra $table entera (falta \"DELETE FROM $table;\")"
done < "$work/delete"
[ "$failures" = "$before" ] && echo "ok    las tablas de credenciales, sesiones y colas se borran enteras"

while IFS= read -r table; do
  has_table "$table" || fail "el SQL toca una tabla que ya no existe: $table"
done <<< "$(grep -oE '^[[:space:]]*(UPDATE|DELETE FROM)[[:space:]]+[a-z_]+' "$work/sql" | awk '{print $NF}' | sort -u)"
echo "ok    el SQL no toca tablas inexistentes"

# 1. Toda columna que parece personal está clasificada.
pattern='(name|email|phone|address|street|apartment|city|province|postal|doc|tax_id|cuit|nick|card_|tracking|note|body|title|password|subject|payload|token|secret|key|content|_ip|user_agent|buyer|customer|holder|cbu|alias|message|comment|description|label|reason|text)'
"$AWK" -v pat="^[a-z0-9_]*${pattern}[a-z0-9_]*\$" '
  FILENAME == ARGV[1] { t = $0; sub(/:.*/, "", t); n = split($0, w, " "); for (i = 2; i <= n; i++) upd[t "." w[i]] = 1; next }
  FILENAME == ARGV[2] { del[$0] = 1; next }
  FILENAME == ARGV[3] { keep[$0] = 1; next }
  {
    split($0, p, "."); t = p[1]; col = p[2]
    if (t ~ /^__EF/ || col !~ pat) next
    if (($0 in upd) || (t in del) || ($0 in keep) || ((t ".*") in keep)) next
    print $0
  }
' "$work/update" "$work/delete" "$work/keep" "$work/columns" > "$work/unclassified" ||
  fail "no pude clasificar las columnas del esquema"
if [ -s "$work/unclassified" ]; then
  fail "columnas que parecen personales y no están clasificadas en anonymize-pii.list: $(tr '\n' ' ' < "$work/unclassified")"
else
  echo "ok    toda columna que parece personal está clasificada"
fi

# 4. El freno de la confirmación: un DO con RAISE EXCEPTION, antes del BEGIN.
guard_line="$(grep -n "current_setting('tiendafy.allow_anonymize', true) IS DISTINCT FROM 'yes'" "$work/sql" | head -n 1 | cut -d: -f1)"
raise_line="$(grep -n 'RAISE EXCEPTION' "$work/sql" | head -n 1 | cut -d: -f1)"
begin_line="$(grep -nE '^[[:space:]]*BEGIN;' "$work/sql" | head -n 1 | cut -d: -f1)"
if [ -n "$guard_line" ] && [ -n "$raise_line" ] && [ -n "$begin_line" ] \
  && [ "$guard_line" -lt "$raise_line" ] && [ "$raise_line" -lt "$begin_line" ] \
  && grep -qx '\\set ON_ERROR_STOP on' "$work/sql"; then
  echo "ok    el SQL se niega a correr sin confirmación explícita (antes del BEGIN, con ON_ERROR_STOP)"
else
  fail "el SQL perdió el freno de confirmación (tiendafy.allow_anonymize + RAISE EXCEPTION antes del BEGIN, ON_ERROR_STOP)"
fi

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
