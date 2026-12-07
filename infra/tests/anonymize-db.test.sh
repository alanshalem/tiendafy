#!/usr/bin/env bash
# El anonimizador contra una base DE VERDAD: un Postgres descartable con el
# esquema de producción (`pg_dump --schema-only`), dos filas por tabla —una con
# todo lleno de datos "reales" y otra con lo opcional vacío (el cliente sin
# email ni teléfono)— y después:
#   - el chequeo de restos (infra/sql/anonymize-leftovers.sql) ve datos reales
#     en CADA tabla de infra/tests/anonymize-pii.list antes de anonimizar;
#   - sin la confirmación explícita el SQL falla y no cambia nada;
#   - con ella, termina, y el chequeo de restos da 0 en todas las tablas;
#   - no queda ningún valor sembrado en las columnas de la lista, las tablas a
#     borrar quedan vacías y no se pierde ninguna fila de cliente.
#
#   ANONYMIZE_SCHEMA_SQL=schema.sql bash infra/tests/anonymize-db.test.sh
#
# El esquema sale de la base de producción, solo lectura (ver
# docs/go-live-build-once.md → "Datos de staging (el anonimizador)"):
#   docker exec tiendafy-stack-bslykm-postgres-1 pg_dump -U tiendafy -d tiendafy \
#     --schema-only --no-owner --no-privileges > schema.sql
# Sin ANONYMIZE_SCHEMA_SQL se saltea (CI no tiene el esquema de producción; la
# guarda estática anonymize-pii.test.sh corre siempre).
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
sql_dir="$here/../sql"
list="$here/anonymize-pii.list"

if [ -z "${ANONYMIZE_SCHEMA_SQL:-}" ]; then
  echo "SALTEADA: sin ANONYMIZE_SCHEMA_SQL (el pg_dump --schema-only de producción)"
  exit 0
fi
[ -f "$ANONYMIZE_SCHEMA_SQL" ] || { echo "FALLA no existe $ANONYMIZE_SCHEMA_SQL"; exit 1; }
command -v docker > /dev/null 2>&1 || { echo "FALLA hace falta docker"; exit 1; }

failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }
ok() { echo "ok    $1"; }

container="tiendafy-anon-test-$$"
work="$(mktemp -d)"
# shellcheck disable=SC2329 # la llama el trap
cleanup() {
  docker rm -f -v "$container" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
MSYS_NO_PATHCONV=1 timeout 120 docker run -d --rm --name "$container" \
  -e POSTGRES_USER=tiendafy -e POSTGRES_PASSWORD=tiendafy -e POSTGRES_DB=tiendafy postgres:18-alpine > /dev/null ||
  { echo "FALLA no pude arrancar el Postgres descartable"; exit 1; }
psql() { docker exec -i "$container" psql -X -q -U tiendafy -d tiendafy -v ON_ERROR_STOP=1 "$@"; }
for _ in $(seq 1 60); do
  docker exec "$container" pg_isready -U tiendafy -d tiendafy > /dev/null 2>&1 && break
  sleep 1
done
sleep 1
psql < "$ANONYMIZE_SCHEMA_SQL" > "$work/schema.log" 2>&1 ||
  { echo "FALLA no pude cargar el esquema: $(tail -3 "$work/schema.log")"; exit 1; }
ok "esquema cargado ($(psql -tAc "SELECT count(*) FROM information_schema.tables WHERE table_schema = 'public'") tablas)"

# --- Siembra: dos filas por tabla -------------------------------------------
psql > "$work/seed.log" 2>&1 << 'SQL' || { echo "FALLA la siembra: $(tail -5 "$work/seed.log")"; exit 1; }
SET session_replication_role = replica; -- sin FKs: cada tabla se siembra sola
CREATE FUNCTION pg_temp.fake(col text, data_type text, maxlen int, n int, as_null boolean) RETURNS text
LANGUAGE plpgsql AS $f$
DECLARE v text;
BEGIN
  IF as_null THEN RETURN 'NULL'; END IF;
  CASE
    WHEN data_type = 'uuid' THEN RETURN 'gen_random_uuid()';
    WHEN data_type IN ('text', 'character varying', 'character') THEN
      v := CASE WHEN col LIKE '%email%' THEN 'real' || n || '-' || col || '@cliente.com' ELSE 'REAL' || n || ' ' || col END;
      RETURN quote_literal(left(v, coalesce(maxlen, 200)));
    WHEN data_type IN ('integer', 'bigint', 'smallint', 'numeric', 'real', 'double precision') THEN RETURN n::text;
    WHEN data_type = 'boolean' THEN RETURN 'true';
    WHEN data_type LIKE 'timestamp%' OR data_type = 'date' THEN RETURN 'now()';
    WHEN data_type IN ('jsonb', 'json') THEN RETURN quote_literal('{}');
    WHEN data_type = 'ARRAY' THEN RETURN quote_literal('{}');
    WHEN data_type = 'bytea' THEN RETURN quote_literal('\x00') || '::bytea';
    WHEN data_type = 'interval' THEN RETURN quote_literal('1 day');
    ELSE RAISE EXCEPTION 'tipo sin valor de siembra: %', data_type;
  END CASE;
END $f$;
DO $$
DECLARE t record; c record; cols text; a text; b text;
BEGIN
  FOR t IN SELECT table_name FROM information_schema.tables
           WHERE table_schema = 'public' AND table_type = 'BASE TABLE' AND table_name NOT LIKE '\_\_EF%' LOOP
    cols := ''; a := ''; b := '';
    FOR c IN SELECT column_name, data_type, character_maximum_length AS maxlen, is_nullable, column_default,
                    is_identity, is_generated
             FROM information_schema.columns
             WHERE table_schema = 'public' AND table_name = t.table_name ORDER BY ordinal_position LOOP
      CONTINUE WHEN c.is_generated = 'ALWAYS' OR c.is_identity = 'YES' OR coalesce(c.column_default, '') LIKE 'nextval%';
      cols := cols || quote_ident(c.column_name) || ',';
      a := a || pg_temp.fake(c.column_name, c.data_type, c.maxlen, 1, false) || ',';
      b := b || pg_temp.fake(c.column_name, c.data_type, c.maxlen, 2, c.is_nullable = 'YES') || ',';
    END LOOP;
    EXECUTE format('INSERT INTO public.%I (%s) VALUES (%s), (%s)', t.table_name, rtrim(cols, ','), rtrim(a, ','), rtrim(b, ','));
  END LOOP;
END $$;
SQL
no_contact="$(psql -tAc "SELECT count(*) FROM customers WHERE email IS NULL AND phone IS NULL AND name LIKE 'REAL%'")"
[ "$no_contact" = 1 ] && ok 'sembrado un cliente sin email ni teléfono' || fail "no quedó sembrado el cliente sin email ni teléfono ($no_contact)"

# Tablas de la lista (las que se reemplazan y las que se borran).
tables="$( { grep -E '^update ' "$list" | sed -E 's/^update ([a-z_]+):.*/\1/'; grep -E '^delete ' "$list" | awk '{print $2}'; } | sort -u)"
leftovers() { psql -tA -F '|' < "$sql_dir/anonymize-leftovers.sql"; }

# --- El chequeo de restos ve los datos reales, tabla por tabla ----------------------
[ -f "$sql_dir/anonymize-leftovers.sql" ] || fail 'no existe infra/sql/anonymize-leftovers.sql'
leftovers > "$work/before" 2>&1 || fail "el chequeo de restos no corre: $(tail -2 "$work/before")"
while IFS= read -r table; do
  count="$(awk -F'|' -v t="$table" '$1 == t { print $2 }' "$work/before")"
  if [ -z "$count" ]; then
    fail "el chequeo de restos no mira $table"
  elif [ "$count" = 0 ]; then
    fail "el chequeo de restos no ve los datos reales de $table"
  fi
done <<< "$tables"
[ "$failures" = 0 ] && ok "el chequeo de restos ve datos reales en las $(wc -l <<< "$tables" | tr -d ' ') tablas de la lista"

# --- Sin la confirmación, falla y no toca nada --------------------------------------
before_customers="$(psql -tAc "SELECT count(*) FROM customers WHERE name LIKE 'REAL%'")"
if psql < "$sql_dir/anonymize-staging.sql" > "$work/noconfirm.log" 2>&1; then
  fail 'el anonimizador corrió sin la confirmación explícita'
elif [ "$(psql -tAc "SELECT count(*) FROM customers WHERE name LIKE 'REAL%'")" != "$before_customers" ]; then
  fail 'sin la confirmación el anonimizador igual cambió datos'
else
  ok 'sin la confirmación falla y no cambia nada'
fi

# --- Con la confirmación (como lo corre refresh-staging.sh) ---------------------------
if psql -c "SET tiendafy.allow_anonymize = 'yes'" -f - < "$sql_dir/anonymize-staging.sql" > "$work/run.log" 2>&1; then
  ok 'el anonimizador corre contra el esquema de producción'
else
  fail "el anonimizador falla contra el esquema de producción: $(grep -m1 ERROR "$work/run.log")"
fi
leftovers > "$work/after" 2>&1 || fail "el chequeo de restos no corre después: $(tail -2 "$work/after")"
dirty="$(awk -F'|' '$2 != 0 { printf "%s(%s) ", $1, $2 }' "$work/after")"
[ -z "$dirty" ] && ok 'después de anonimizar, el chequeo de restos da 0 en todas las tablas' || fail "quedaron restos en: $dirty"

# --- Ningún valor sembrado en las columnas de la lista ------------------------------
while IFS= read -r line; do
  table="${line%%:*}"
  for col in ${line#*: }; do
    n="$(psql -tAc "SELECT count(*) FROM $table WHERE $col::text LIKE 'REAL%' OR $col::text LIKE 'real%@cliente.com'" 2>&1)"
    [ "$n" = 0 ] || fail "$table.$col conserva datos sembrados ($n)"
  done
done <<< "$(grep -E '^update ' "$list" | sed 's/^update //')"
while IFS= read -r table; do
  n="$(psql -tAc "SELECT count(*) FROM $table")"
  [ "$n" = 0 ] || fail "$table no quedó vacía ($n filas)"
done <<< "$(grep -E '^delete ' "$list" | awk '{print $2}')"
[ "$(psql -tAc 'SELECT count(*) FROM customers')" = 2 ] || fail 'el anonimizador borró clientes'
[ "$failures" = 0 ] && ok 'ninguna columna de la lista conserva datos sembrados; las tablas a borrar quedaron vacías'

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
