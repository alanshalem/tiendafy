#!/usr/bin/env bash
# Guarda del compose de Dokploy (infra/compose.dokploy.yml), sobre lo que
# compose RESUELVE (`docker compose config --format json`), no sobre el texto:
# un anchor que se pierde o un valor pisado en un solo servicio se ven acá.
#
# Fija, con las variables de producción (proyecto tiendafy-stack-bslykm):
#   - los volúmenes de datos son EXTERNOS y se llaman como los de hoy
#     (tiendafy-prod_pgdata18 / tiendafy-prod_dpkeys): nunca uno nuevo vacío;
#   - los backups van al path absoluto del host (/srv/tiendafy/infra/docker/
#     backups/prod), no al checkout que Dokploy borra en cada deploy;
#   - pre-deploy-backup corre como BACKUP_UID (no root) y sin capabilities;
#   - el endurecimiento servicio por servicio y el orden
#     pre-deploy-backup → migrate → api/tienda/panel;
#   - sin las variables de los volúmenes o de los backups, compose no arranca.
#
#   bash infra/tests/compose-dokploy.test.sh
# `cond && ok … || fail …`: ok y echo no fallan, así que es un if-else.
# shellcheck disable=SC2015,SC2181
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
compose="$here/../compose.dokploy.yml"
failures=0
fail() { echo "FALLA $1"; failures=$((failures + 1)); }

if ! command -v docker > /dev/null 2>&1 || ! docker compose version > /dev/null 2>&1; then
  echo "FALLA hace falta docker compose para resolver infra/compose.dokploy.yml"
  exit 1
fi
command -v node > /dev/null 2>&1 || { echo "FALLA hace falta node"; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# Las variables de producción (valores de relleno; los nombres y paths, reales).
prod_env() {
  cat << 'EOF'
POSTGRES_PASSWORD=dummy
STACK_DOMAIN=puenteoriente.com.ar
APP_ENV=prod
MEDIA_ENDPOINT=https://cuenta.r2.cloudflarestorage.com
MEDIA_PUBLIC_BASE_URL=https://img.puenteoriente.com.ar
MEDIA_ACCESS_KEY=dummy
MEDIA_SECRET_KEY=dummy
IMAGE_TAG=sha-0123456789abcdef0123456789abcdef01234567
PGDATA_VOLUME=tiendafy-prod_pgdata18
DPKEYS_VOLUME=tiendafy-prod_dpkeys
BACKUP_DIR=/srv/tiendafy/infra/docker/backups/prod
BIND_IP=172.17.0.1
API_PORT=5080
WEB_PORT=3900
ADMIN_PORT=8090
EOF
}
prod_env > "$work/prod.env"

config() { # config <env-file> → JSON en stdout
  docker compose -p tiendafy-stack-bslykm --env-file "$1" -f "$compose" config --format json 2> "$work/config.err"
}

if ! config "$work/prod.env" > "$work/prod.json"; then
  fail "docker compose config no resuelve el compose con las variables de producción: $(head -c 400 "$work/config.err")"
  echo "$failures caso(s) fallaron"
  exit "$failures"
fi
echo "ok    docker compose config resuelve el compose (proyecto tiendafy-stack-bslykm)"

# Sin cada una de estas, compose tiene que frenar (no caer a un default).
for var in PGDATA_VOLUME DPKEYS_VOLUME BACKUP_DIR IMAGE_TAG POSTGRES_PASSWORD; do
  grep -v "^$var=" "$work/prod.env" > "$work/missing.env"
  if config "$work/missing.env" > /dev/null; then
    fail "sin $var compose igual resuelve: tiene que ser obligatoria (\${$var:?…})"
  elif ! grep -q "$var" "$work/config.err"; then
    fail "sin $var compose frena, pero el error no la nombra: $(head -c 200 "$work/config.err")"
  else
    echo "ok    sin $var compose frena y lo dice"
  fi
done

# Lo que compose resolvió, servicio por servicio.
node - "$work/prod.json" << 'JS'
const fs = require('node:fs');
const cfg = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const s = cfg.services || {};
let failures = 0;
const check = (ok, name) => {
  console.log(`${ok ? 'ok   ' : 'FALLA'} ${name}`);
  if (!ok) failures++;
};
const eq = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const posix = (p) => String(p || '').replace(/\\/g, '/');
const dependsOn = (svc, dep, condition) =>
  !!(s[svc] && s[svc].depends_on && s[svc].depends_on[dep] && s[svc].depends_on[dep].condition === condition);
const mount = (svc, target) => ((s[svc] && s[svc].volumes) || []).find((v) => v.target === target);

// Volúmenes de datos: externos y con el nombre de los que YA existen.
const vols = cfg.volumes || {};
for (const [key, name] of [['pgdata18', 'tiendafy-prod_pgdata18'], ['dpkeys', 'tiendafy-prod_dpkeys']]) {
  const v = vols[key] || {};
  check(v.external === true && v.name === name, `volumen ${key} externo y llamado ${name} (es ${JSON.stringify(v)})`);
}
check(mount('postgres', '/var/lib/postgresql')?.source === 'pgdata18', 'postgres monta pgdata18 en /var/lib/postgresql');
for (const svc of ['api', 'migrate']) {
  check(mount(svc, '/keys')?.source === 'dpkeys', `${svc} monta dpkeys en /keys`);
}

// Nada se construye en la VPS: las imágenes publicadas, con el IMAGE_TAG.
const tag = 'sha-0123456789abcdef0123456789abcdef01234567';
for (const svc of Object.keys(s)) check(!s[svc].build, `${svc} no tiene build:`);
for (const [svc, image] of [['api', 'api'], ['migrate', 'api'], ['storefront', 'storefront'], ['admin', 'admin']]) {
  check(s[svc]?.image === `ghcr.io/alanshalem/tiendafy-${image}:${tag}`, `${svc} corre ghcr.io/alanshalem/tiendafy-${image}:<IMAGE_TAG>`);
}

// Endurecimiento, servicio por servicio (read_only: las excepciones documentadas).
const hardened = {
  api: false, storefront: false, migrate: false,
  admin: true, 'pg-backup': true, 'backup-offsite': true, 'pre-deploy-backup': true,
};
for (const [svc, readOnly] of Object.entries(hardened)) {
  const c = s[svc] || {};
  check((c.security_opt || []).includes('no-new-privileges:true'), `${svc}: no-new-privileges`);
  check(eq(c.cap_drop, ['ALL']), `${svc}: cap_drop ALL`);
  check(Number(c.pids_limit) > 0, `${svc}: pids_limit`);
  check(!!c.read_only === readOnly, `${svc}: read_only ${readOnly}`);
  check(c.logging?.options?.['max-size'] === '10m', `${svc}: logs con tope`);
}
check((s.postgres?.security_opt || []).includes('no-new-privileges:true'), 'postgres: no-new-privileges');
check(String(s.postgres?.healthcheck?.test || '').includes('pg_isready -U tiendafy -d tiendafy'), 'postgres con healthcheck');
for (const svc of ['postgres', 'api', 'migrate', 'storefront', 'admin']) check(!!s[svc]?.mem_limit, `${svc}: mem_limit`);
// Solo pg-backup recupera dos capabilities (chown del dump al dueño de los backups).
check(eq([...(s['pg-backup']?.cap_add || [])].sort(), ['CHOWN', 'DAC_OVERRIDE']), 'pg-backup: cap_add solo CHOWN y DAC_OVERRIDE');
check(!(s['pre-deploy-backup']?.cap_add || []).length, 'pre-deploy-backup: sin cap_add');

// Los backups: path absoluto del host, como BACKUP_UID (la carpeta es 0700 suya).
const backupDir = '/srv/tiendafy/infra/docker/backups/prod';
for (const [svc, ro] of [['pg-backup', false], ['pre-deploy-backup', false], ['backup-offsite', true]]) {
  const m = mount(svc, '/backups');
  check(m && m.type === 'bind' && posix(m.source).endsWith(backupDir) && !posix(m.source).includes('/infra/infra/') && !!m.read_only === ro,
    `${svc}: /backups es ${backupDir}${ro ? ' (solo lectura)' : ''} (es ${m && m.source})`);
}
check(s['pre-deploy-backup']?.user === '1000:1000', `pre-deploy-backup corre como BACKUP_UID:BACKUP_GID (es ${s['pre-deploy-backup']?.user})`);
check(s['backup-offsite']?.user === '1000:1000', 'backup-offsite corre como BACKUP_UID:BACKUP_GID');
const keys = mount('pre-deploy-backup', '/keys');
check(keys && keys.source === 'dpkeys' && keys.read_only === true, 'pre-deploy-backup ve dpkeys (solo lectura) para frenar con un keyring vacío');
const pdEnv = s['pre-deploy-backup']?.environment || {};
check(pdEnv.ALLOW_EMPTY_DATA === 'false', 'pre-deploy-backup: ALLOW_EMPTY_DATA es false por defecto');
check(pdEnv.PREDEPLOY_BACKUP === 'run', 'pre-deploy-backup: PREDEPLOY_BACKUP es run por defecto');

// El orden del deploy.
check(s['pre-deploy-backup']?.restart === 'no' && s.migrate?.restart === 'no', 'pre-deploy-backup y migrate son one-shot');
check(dependsOn('pre-deploy-backup', 'postgres', 'service_healthy'), 'pre-deploy-backup espera a postgres sano');
check(dependsOn('migrate', 'pre-deploy-backup', 'service_completed_successfully'), 'migrate depende de pre-deploy-backup (completed_successfully)');
for (const svc of ['api', 'storefront', 'admin']) {
  check(dependsOn(svc, 'migrate', 'service_completed_successfully'), `${svc} depende de migrate (completed_successfully)`);
}
check(eq(s.migrate?.command, ['dotnet', 'Api.dll', 'migrate']), 'migrate corre dotnet Api.dll migrate');

// Los puertos, solo en BIND_IP (el borde los alcanza por el bridge de Docker).
for (const [svc, port] of [['api', '5080'], ['storefront', '3900'], ['admin', '8090']]) {
  const p = (s[svc]?.ports || [])[0] || {};
  check(p.host_ip === '172.17.0.1' && String(p.published) === port, `${svc}: publicado en 172.17.0.1:${port}`);
}

console.log(failures ? `${failures} caso(s) del compose resuelto fallaron` : 'ok    compose resuelto');
process.exit(failures ? 1 : 0);
JS
[ $? -eq 0 ] || failures=$((failures + 1))

[ "$failures" -eq 0 ] && echo "todo bien" || echo "$failures caso(s) fallaron"
exit "$failures"
