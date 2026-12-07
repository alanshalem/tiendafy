# Go-live: build-once (GHCR + Dokploy)

El paso a paso, en la VPS y en GitHub, para pasar Tiendafy del deploy de hoy
(`infra/deploy.sh` en la VPS recambia los contenedores del compose raw de
Dokploy) al modelo **build-once** de los repos personales:

- CI (`.github/workflows/ci.yml`) construye las imágenes UNA vez, las escanea
  (Trivy) y las publica en GHCR como
  `ghcr.io/alanshalem/tiendafy-{api,storefront,admin}:sha-<commit>` (y
  `sha-<7>` y `latest`, que usan `deploy.sh` y la documentación).
- **Staging se despliega solo** con cada `main` verde.
- **Producción se despliega** con un tag `v*` cuyo commit tuvo CI verde.
- Los dos pasan por la **API de Dokploy** desde
  `.github/workflows/deploy.yml`: nada se recompila en la VPS. Si el health
  check falla, el workflow vuelve solo a la imagen y al branch anteriores.

El repo es público, así que los paquetes de GHCR son públicos y Dokploy los
baja sin token. Nada de esto se hace sin el OK del dueño: toca producción.
Antes, leé [despliegue.md](./despliegue.md) (backups, volver atrás) y
[publicar-en-la-vps.md](./publicar-en-la-vps.md) (el servidor).

## 0. Lo que corre hoy

Verificado en la VPS (solo lectura) el 07-dic-2026. Volvé a mirarlo antes del
corte: `docker volume ls`, `docker inspect`, el panel de Dokploy.

| Qué | Valor |
| --- | --- |
| Compose de producción en Dokploy | **raw**, App Name `tiendafy-stack-bslykm`, composeId `1_ZnTgxPKmFZuTuLZDuv9`, command `compose -p tiendafy-stack-bslykm --env-file .env -f docker-compose.yml up -d --remove-orphans --wait` |
| Ambiente de Dokploy | `production`, environmentId `NkH9mLs9Wsmt2iL-GGTYS`. Su env (3.599 caracteres) **tiene los secretos**: `environment.update` lo reemplaza entero, por eso todo lo que escribe IMAGE_TAG mergea |
| Contenedores | `tiendafy-stack-bslykm-{postgres,pg-backup,api,storefront,admin}-1` |
| Imágenes | `ghcr.io/alanshalem/tiendafy-{api,storefront,admin}:latest`, `pull_policy: never`. Las de api y tienda no traen el label de revisión: no hay un `sha-…` en GHCR que se sepa igual a lo que corre |
| Volumen de la base | **externo** `tiendafy-prod_pgdata18` (montado en `/var/lib/postgresql` de postgres) |
| Volumen del keyring | **externo** `tiendafy-prod_dpkeys` (`/keys` de la API; 1 llave) |
| Volumen anónimo `f1024ec2…` | es el `/var/lib/postgresql` que la imagen de Postgres declara en **pg-backup**, NO la base. No sirve para nada y no se toca |
| Backups | `/srv/tiendafy/infra/docker/backups/prod`, de `ubuntu` (1000:1000), 0700; `BACKUP_UID=1000`. Ahí los lee `check-backup.sh` y la copia offsite |
| Puertos (en `172.17.0.1`) | api `5080`, tienda `3900`, panel `8090` |
| Volúmenes viejos | `tiendafy-prod_pgdata` (Postgres 16, de antes de pg-upgrade): no se usa ni se toca |

## 1. Paquetes públicos en GHCR

1. GitHub → el repo → **Packages**: `tiendafy-api`, `tiendafy-storefront` y
   `tiendafy-admin` (aparecen con el primer push a `main` que publique).
2. Cada uno: **Package settings** → **Danger Zone** → *Change visibility* →
   **Public**.
3. Verificá sin loguearte en Docker: `docker pull ghcr.io/alanshalem/tiendafy-api:sha-<commit de main>`.
   *manifest unknown* = CI todavía no publicó ese commit; *denied* = el
   paquete sigue privado.

Ninguna imagen lleva secretos: los `Dockerfile.dockerignore` excluyen `.env*`,
`.pem`/`.key` y `appsettings.*.json`, y la config entra al arrancar el
contenedor ([despliegue.md](./despliegue.md) → "La misma imagen en los dos
ambientes").

## 2. Las API keys de Dokploy (sin rate limit)

Una key por ambiente (`DOKPLOY_API_KEY_STAGING`, `DOKPLOY_API_KEY_PRODUCTION`).
**Las keys que se crean por la API nacen con rate limiting: 10 pedidos cada
24 h**, y un deploy hace más que eso: falla con `429`. Cada key de deploy va
con el rate limit apagado:

- Creándola por la API: mandá `rateLimitEnabled: false`.
- Si ya existe (o la creaste desde el panel), apagalo en la base de Dokploy:

  ```bash
  docker exec -i "$(docker ps -qf name=dokploy-postgres)" psql -U dokploy -d dokploy \
    -c "UPDATE apikey SET rate_limit_enabled = false WHERE name = '<nombre de la key>';"
  ```

Verificalo: `SELECT name, rate_limit_enabled FROM apikey;` → `f` en las de
deploy. La key va al secreto de GitHub y al archivo de contraseñas; nunca a un
log ni a un commit.

## 3. El compose de staging en Dokploy

Staging es un **segundo** compose, en el mismo proyecto (`tiendafy`), en un
ambiente `staging` de Dokploy.

1. Los volúmenes y la carpeta de backups de staging (externos: el compose
   nunca crea uno, y sin ellos `up` frena):

   ```bash
   docker volume create tiendafy-stg_pgdata18
   docker volume create tiendafy-stg_dpkeys
   sudo install -d -o 1000 -g 1000 -m 700 /srv/tiendafy/infra/docker/backups/staging
   ```

2. **Create Service** → **Compose** (tipo Docker Compose, no Stack). Anotá el
   **App Name** (ej. `tiendafy-staging-xxxx`): lleva `staging` en el nombre,
   y `refresh-staging.sh` lo exige.
3. **General → Provider**: el repo es público, así que sirve la app de GitHub
   o una URL git plana (`https://github.com/alanshalem/tiendafy.git`). Branch
   `main`. Compose Path `./infra/compose.dokploy.yml`. Guardá y recargá:
   confirmá que el path quedó (si no, el deploy termina en
   `Compose file not found`). El workflow manda el branch en `branch` y en
   `customGitBranch`, así que anda con cualquiera de las dos.
4. **Auto Deploy off**. Solo el workflow despliega.
5. **Advanced → Command** (una línea; `<appName>` = el App Name):

   ```text
   compose -p <appName> --env-file infra/.env -f infra/compose.dokploy.yml up -d --remove-orphans --wait
   ```

6. **Environment del ambiente `staging`** (el del proyecto, no el del
   servicio): `IMAGE_TAG=sha-<commit de main con CI verde>` y
   `PREDEPLOY_BACKUP=run`. El workflow los reescribe en cada deploy, sin tocar
   el resto.
7. **Environment del servicio** (lista completa en
   [`infra/env.example`](../infra/env.example)). Lo que hace que sea staging:

   ```bash
   APP_ENV=staging
   STACK_DOMAIN=stg.puenteoriente.com.ar
   PRIMARY_STORE_SUBDOMAIN=puenteoriente
   POSTGRES_PASSWORD=<nueva: openssl rand -base64 32>
   PGDATA_VOLUME=tiendafy-stg_pgdata18
   DPKEYS_VOLUME=tiendafy-stg_dpkeys
   BACKUP_DIR=/srv/tiendafy/infra/docker/backups/staging
   BACKUP_REPLICAS=0
   BACKUP_UID=1000
   BACKUP_GID=1000
   BIND_IP=172.17.0.1
   API_PORT=5081
   WEB_PORT=3901
   ADMIN_PORT=8091
   MEDIA_ENDPOINT=<R2 de staging>
   MEDIA_PUBLIC_BASE_URL=https://img.stg.puenteoriente.com.ar
   MEDIA_ACCESS_KEY=<token SOLO sobre los buckets -stg>
   MEDIA_SECRET_KEY=<…>
   MEDIA_BUCKET=tiendafy-stg-media
   MEDIA_PRIVATE_BUCKET=tiendafy-stg-private
   # Integraciones: vacías (apagadas) o de prueba. Ver "Integraciones en staging".
   # Solo para el primer deploy: la base y el keyring están vacíos.
   ALLOW_EMPTY_DATA=true
   IMAGE_TAG=${{environment.IMAGE_TAG}}
   PREDEPLOY_BACKUP=${{environment.PREDEPLOY_BACKUP}}
   ```

   Las dos últimas líneas van **exactamente así**: Dokploy las reemplaza por
   las variables del ambiente. Los puertos `5081`/`3901`/`8091` no chocan con
   producción ni con cking/ckinsight; si alguno está ocupado, elegí otros
   libres (nunca `5090`, `5173`, `4321` ni `5433`).
8. Anotá el **composeId** y el **environmentId** de staging (la barra de
   direcciones del panel: `…/environment/<environmentId>/services/compose/<composeId>`).
9. Después del primer deploy y de `refresh-staging.sh` (sección "Datos de
   staging (el anonimizador)"), sacá `ALLOW_EMPTY_DATA=true`: desde ahí, un
   volumen vacío frena el deploy en vez de levantar una tienda vacía.

## 4. DNS de staging

En la zona `puenteoriente.com.ar` (DNS-only, como producción):

| Tipo | Nombre | Contenido |
| --- | --- | --- |
| A | `stg` | `31.97.166.27` |
| CNAME | `*.stg` | `stg.puenteoriente.com.ar` |

Quedan `stg.…`, `api.stg.…`, `admin.stg.…` y cada tienda `*.stg.…`. El
certificado comodín sale por DNS-01 (Cloudflare), como producción.

## 5. El borde de staging (basic auth y noindex)

El borde es el Caddy de `infra/edge/` (uno para todo el servidor). Los bloques
de staging copian los de producción de
[`infra/edge/sites/tiendafy.caddy`](../infra/edge/sites/tiendafy.caddy), con
los puertos de staging, **basic auth** y **noindex**:

```caddy
api.stg.{$TIENDAFY_DOMAIN} {
	import security_headers
	import tiendafy_tls
	header X-Robots-Tag "noindex, nofollow"
	basic_auth {
		# el hash: docker run --rm caddy:2-alpine caddy hash-password
		<usuario> <hash-bcrypt>
	}
	reverse_proxy 172.17.0.1:5081
}

admin.stg.{$TIENDAFY_DOMAIN} {
	import security_headers
	import tiendafy_tls
	header X-Robots-Tag "noindex, nofollow"
	basic_auth { <usuario> <hash-bcrypt> }
	reverse_proxy 172.17.0.1:8091
}

stg.{$TIENDAFY_DOMAIN}, *.stg.{$TIENDAFY_DOMAIN} {
	import security_headers
	import block_internal
	import tiendafy_tls
	header X-Robots-Tag "noindex, nofollow"
	basic_auth { <usuario> <hash-bcrypt> }
	reverse_proxy 172.17.0.1:3901
}
```

El hash va en el Caddy; el usuario y la contraseña, en el archivo de
contraseñas y en el secreto `STAGING_BASIC_AUTH` de GitHub (`usuario:contraseña`).
Después de editar: `docker exec edge-caddy-1 caddy reload`.

Sin credenciales, staging responde `401` esté la app arriba o caída: por eso
el health check del workflow manda `STAGING_BASIC_AUTH` y exige `200`. Con un
`401` (credenciales viejas) el deploy falla y vuelve atrás.

## 6. Variables y secretos de GitHub

Todo a nivel **repositorio** (no GitHub Environments: mientras falte un
valor, el workflow hace skip limpio en vez de fallar rojo). GitHub → Settings
→ Secrets and variables → Actions.

| Variable (`gh variable set`) | Valor |
| --- | --- |
| `DOKPLOY_URL` | el panel de Dokploy con `https://`, sin barra final |
| `SITE_URL_STAGING` | `https://api.stg.puenteoriente.com.ar` |
| `SITE_URL_PRODUCTION` | `https://api.puenteoriente.com.ar` |
| `DOKPLOY_COMPOSE_ID_STAGING` | el composeId de staging |
| `DOKPLOY_COMPOSE_ID_PRODUCTION` | `1_ZnTgxPKmFZuTuLZDuv9` |
| `DOKPLOY_ENVIRONMENT_ID_STAGING` | el environmentId de staging |
| `DOKPLOY_ENVIRONMENT_ID_PRODUCTION` | `NkH9mLs9Wsmt2iL-GGTYS` |

| Secreto (`gh secret set`) | Valor |
| --- | --- |
| `DOKPLOY_API_KEY_STAGING` | la key de staging, sin rate limit (sección 2) |
| `DOKPLOY_API_KEY_PRODUCTION` | la key de producción, sin rate limit |
| `STAGING_BASIC_AUTH` | `usuario:contraseña` del basic auth de staging |

El `SITE_URL_*` es siempre la URL de la API (`https://api.<dominio>`): el
health check pide `/health` ahí y además la tienda (`https://<dominio>/`) y el
panel (`https://admin.<dominio>/`). Mientras falte cualquiera de los valores
de un ambiente, su deploy queda en *skipped* con un notice y no toca nada.

## 7. Datos de staging (el anonimizador)

En la VPS, desde el checkout de `/srv/tiendafy` actualizado, como root (o un
usuario del grupo docker):

```bash
STAGING_APP_NAME=<appName de staging> ./infra/refresh-staging.sh
```

Hace: `pg_dump` de producción (a una carpeta 0700 en el `$HOME` de quien lo
corre, nunca a `/tmp`, borrada al salir) → restaura en el Postgres de staging
→ corre el `migrate` de staging → `infra/sql/anonymize-staging.sql` →
`infra/sql/anonymize-leftovers.sql` (frena si queda algo real) → levanta la
app. Se **niega** si el target es o contiene `tiendafy-stack-bslykm`, si no
lleva `staging`/`stg` en el nombre, si su Postgres no tiene la etiqueta de
Dokploy `dokploy.environment=staging` o si monta un volumen `tiendafy-prod_*`.

Qué se anonimiza, columna por columna, está en
[`infra/tests/anonymize-pii.list`](../infra/tests/anonymize-pii.list), y dos
guardas lo sostienen:

- `anonymize-pii.test.sh` (siempre, en CI): toda columna del esquema que
  parece personal está clasificada, y el SQL la reemplaza en **todas** las
  filas (sin `WHERE`), o borra la tabla.
- `anonymize-db.test.sh`: corre el anonimizador en un Postgres descartable con
  el esquema real de producción. Antes de un refresh (o si cambió el esquema):

  ```bash
  ssh <vps> docker exec tiendafy-stack-bslykm-postgres-1 \
    pg_dump -U tiendafy -d tiendafy --schema-only --no-owner --no-privileges > schema.sql
  ANONYMIZE_SCHEMA_SQL=schema.sql bash infra/tests/anonymize-db.test.sh
  ```

## 8. El primer deploy de staging

Con todo lo anterior, un push a `main` con CI verde despliega staging. Para
probarlo sin tocar `main`:

```bash
sha=$(gh run list --workflow CI --branch main --status success --limit 1 --json headSha -q '.[0].headSha')
gh workflow run deploy.yml -f environment=staging -f ref="$sha"
```

El job `plan` verifica que las tres imágenes estén en GHCR (anónimas); el job
`deploy` mergea `IMAGE_TAG` en el env del ambiente, actualiza command y
branch, llama `compose.deploy`, espera y pide `/health` (200), la tienda y el
panel con el basic auth. Después, la sección "Datos de staging (el
anonimizador)" y sacar `ALLOW_EMPTY_DATA`.

## 9. El corte de producción

Una sola vez, a mano, con el dueño al tanto. El compose de producción se
cambia **en el lugar** (mismo composeId y mismo App Name, así que los mismos
contenedores) de raw a git. El primer deploy corre **las mismas imágenes que
hoy**, re-etiquetadas: el corte cambia el compose, no el código, y deja un
`IMAGE_TAG` anterior al que el rollback automático puede volver.

1. **Backup verificado** (como root):

   ```bash
   cd /srv/tiendafy/infra/docker/backups/prod
   stamp=$(date +%Y%m%d-%H%M)
   docker exec tiendafy-stack-bslykm-postgres-1 pg_dump -U tiendafy -d tiendafy -Fc > "tiendafy-precorte-$stamp.dump"
   docker exec -i tiendafy-stack-bslykm-postgres-1 pg_restore -l < "tiendafy-precorte-$stamp.dump" > /dev/null && echo dump-ok
   docker run --rm -v tiendafy-prod_dpkeys:/keys:ro -v "$PWD":/out postgres:18-alpine \
     tar czf "/out/dpkeys-precorte-$stamp.tgz" -C /keys .
   chown 1000:1000 ./*precorte-"$stamp"* && chmod 600 ./*precorte-"$stamp"*
   ```

   Y `./infra/check-backup.sh prod` (restaura el último dump en una base
   aparte). Sin `dump-ok` y sin check-backup verde, no se sigue.
2. **Fijar las imágenes de hoy** con un tag propio. Se etiqueta el **ID de
   la imagen que corre** cada contenedor, no `:latest`: ese tag cambia con
   cada push a `main` (y con cualquier `docker pull`), y puede no ser ya lo que
   corre.

   ```bash
   tag=precorte-$(date +%Y%m%d)
   for app in api storefront admin; do
     id=$(docker inspect -f '{{.Image}}' "tiendafy-stack-bslykm-$app-1")
     docker tag "$id" "ghcr.io/alanshalem/tiendafy-$app:$tag"
   done
   ```

   El compose nuevo usa `pull_policy: missing`: con la imagen local, no baja
   nada.
3. **Guardar el camino de vuelta**: el compose raw de hoy (solo trae
   `${VARIABLES}`, ningún secreto; el `.env` de al lado no se copia) y el
   command actual:

   ```bash
   install -d -m 700 /root/tiendafy-precorte
   cp /etc/dokploy/compose/tiendafy-stack-bslykm/code/docker-compose.yml /root/tiendafy-precorte/
   echo 'compose -p tiendafy-stack-bslykm --env-file .env -f docker-compose.yml up -d --remove-orphans --wait' \
     > /root/tiendafy-precorte/command.txt
   ```
4. **Environment del ambiente `production`**: agregá dos líneas, sin borrar
   ni cambiar ninguna otra: `IMAGE_TAG=<el tag del paso 2>` y
   `PREDEPLOY_BACKUP=run`.
5. **Environment del servicio** `tiendafy-stack-bslykm`: agregá, sin borrar
   nada:

   ```bash
   PGDATA_VOLUME=tiendafy-prod_pgdata18
   DPKEYS_VOLUME=tiendafy-prod_dpkeys
   BACKUP_DIR=/srv/tiendafy/infra/docker/backups/prod
   BACKUP_UID=1000
   BACKUP_GID=1000
   BIND_IP=172.17.0.1
   API_PORT=5080
   WEB_PORT=3900
   ADMIN_PORT=8090
   IMAGE_TAG=${{environment.IMAGE_TAG}}
   PREDEPLOY_BACKUP=${{environment.PREDEPLOY_BACKUP}}
   ```

   (Y confirmá que `APP_ENV=prod` ya está.) **Nunca** `ALLOW_EMPTY_DATA` en
   producción.
6. **General**: fuente git (app de GitHub o
   `https://github.com/alanshalem/tiendafy.git`), branch `main` (el commit que
   ya tiene `infra/compose.dokploy.yml`), Compose Path
   `./infra/compose.dokploy.yml`, **Auto Deploy off**. **Advanced → Command**:
   `compose -p tiendafy-stack-bslykm --env-file infra/.env -f infra/compose.dokploy.yml up -d --remove-orphans --wait`.
7. **Antes de desplegar**, revisá los valores clave por clave, por la API
   (como root; imprime solo esas líneas, nunca el env entero, que tiene los
   secretos). El *Preview Compose* del panel no sirve para esto: Dokploy
   0.31.8 lo arma sin reemplazar las variables, y con fuente git lee un
   checkout que antes del primer clone no existe.

   ```bash
   key=/root/course-secrets/dokploy-api-key
   dok() { curl -fsS --config <(printf 'header = "x-api-key: %s"\n' "$(cat "$key")") --get --data-urlencode "$2" "http://127.0.0.1:3000/api/$1"; }
   keys='^(APP_ENV|PGDATA_VOLUME|DPKEYS_VOLUME|BACKUP_DIR|BACKUP_UID|BACKUP_GID|BIND_IP|API_PORT|WEB_PORT|ADMIN_PORT|IMAGE_TAG|PREDEPLOY_BACKUP|ALLOW_EMPTY_DATA)='
   dok compose.one composeId=1_ZnTgxPKmFZuTuLZDuv9 |
     jq -r --arg keys "$keys" '"sourceType=\(.sourceType)", "composePath=\(.composePath)", "command=\(.command)", (.env | split("\n")[] | select(test($keys)))'
   dok environment.one environmentId=NkH9mLs9Wsmt2iL-GGTYS | jq -r '.env | split("\n")[] | select(test("^(IMAGE_TAG|PREDEPLOY_BACKUP)="))'
   docker volume inspect -f '{{.Name}}' tiendafy-prod_pgdata18 tiendafy-prod_dpkeys
   stat -c '%n %u:%g %a' /srv/tiendafy/infra/docker/backups/prod
   : "${tag:?definí tag=precorte-AAAAMMDD, el del paso 2}"
   for app in api storefront admin; do docker image inspect -f '{{.Id}}' "ghcr.io/alanshalem/tiendafy-$app:$tag"; done
   ```

   Lo que tiene que salir: `sourceType` `github` o `git`, `composePath=./infra/compose.dokploy.yml`,
   el `command` del paso 6, `APP_ENV=prod`, `PGDATA_VOLUME=tiendafy-prod_pgdata18`,
   `DPKEYS_VOLUME=tiendafy-prod_dpkeys`,
   `BACKUP_DIR=/srv/tiendafy/infra/docker/backups/prod`, `BACKUP_UID=1000`,
   `BACKUP_GID=1000`, `BIND_IP=172.17.0.1`, `API_PORT=5080`, `WEB_PORT=3900`,
   `ADMIN_PORT=8090` y, tal cual, `IMAGE_TAG=${{environment.IMAGE_TAG}}` y
   `PREDEPLOY_BACKUP=${{environment.PREDEPLOY_BACKUP}}`, sin
   `ALLOW_EMPTY_DATA`. Del ambiente: `IMAGE_TAG=<el tag del paso 2>` y
   `PREDEPLOY_BACKUP=run`. Los dos volúmenes existen, la carpeta es
   `1000:1000 700` y las tres imágenes del paso 2 están. Si algo difiere o
   falta, no se sigue.
8. **Deploy** desde el panel. Corre `pre-deploy-backup` (copia y freno de
   datos vacíos), `migrate` (sin cambios: es la misma imagen) y recrea la API,
   la tienda y el panel con las mismas imágenes: segundos de corte. Verificá:

   ```bash
   curl -fsS https://api.puenteoriente.com.ar/health
   curl -fsS -o /dev/null -w '%{http_code}\n' https://puenteoriente.com.ar/
   curl -fsS -o /dev/null -w '%{http_code}\n' https://admin.puenteoriente.com.ar/
   docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' tiendafy-stack-bslykm-postgres-1   # tiendafy-prod_pgdata18
   docker inspect -f '{{range .Mounts}}{{.Name}} {{end}}' tiendafy-stack-bslykm-api-1        # tiendafy-prod_dpkeys
   ls -l /srv/tiendafy/infra/docker/backups/prod | tail -3   # un tiendafy-predeploy-*.dump nuevo, de ubuntu, 0600
   docker volume ls | grep tiendafy-stack-bslykm             # vacío: ningún volumen nuevo
   ```

9. **Si algo falla**: el compose vuelve a raw (fuente Raw, pegando
   `/root/tiendafy-precorte/docker-compose.yml`) con el command de
   `command.txt`, y se despliega desde el panel; corre lo de antes, sobre los
   mismos volúmenes. Si
   la base quedó mal, se restaura el dump del paso 1
   ([despliegue.md](./despliegue.md) → "Restaurar un backup").
10. Recién con todo verde, las variables y secretos de producción de la
    sección "Variables y secretos de GitHub". Desde ahí, el primer tag `v*`
    despliega solo, y si falla vuelve al tag del paso 2.

## 10. Publicar en producción

Se taguea el último commit de `main` con CI verde (la versión, con la skill
`release-tagging`):

```bash
sha=$(gh run list --workflow CI --branch main --status success --limit 1 --json headSha -q '.[0].headSha')
git tag -a vX.Y.Z "$sha" -m vX.Y.Z && git push origin vX.Y.Z
```

El push dispara `Deploy vX.Y.Z to production`: las imágenes de ese commit
(las que ya corrió staging), `pre-deploy-backup`, `migrate`, la app, y el
health check de los tres hosts.

## 11. Volver atrás

- **A un tag anterior**: `gh workflow run deploy.yml -f environment=production -f ref=v<anterior>`
  (staging: `-f environment=staging -f ref=<sha de 40>`). Vuelve el
  `IMAGE_TAG` y el branch, y redespliega las imágenes viejas (siguen en GHCR).
- **Ojo con la base**: volver una imagen no deshace una migración. Si el
  deploy aplicó una que la versión anterior no conoce, restaurá el
  `tiendafy-predeploy-*.dump` de ese deploy (está en
  `/srv/tiendafy/infra/docker/backups/prod/`), como explica
  [despliegue.md](./despliegue.md) → "Restaurar un backup".
- **A mano, en la VPS** (Actions caído): `./infra/deploy.sh prod sha-<commit>`
  ve que el compose ya es build-once, mergea `IMAGE_TAG` en el env del
  ambiente, redespliega y espera la API (ver su encabezado). Siempre vuelve
  `PREDEPLOY_BACKUP` a `run`, salvo que lo que falló sea la copia previa:
  ahí se vuelve sin ella, con
  `PREDEPLOY_BACKUP=skip ./infra/deploy.sh prod <tag anterior>`.

## 12. Si un deploy falla

1. Actions → el run → el job `deploy` → el paso que falló. Si Dokploy llegó a
   cambiar algo, el paso *Roll back to the previous image* ya devolvió el
   `IMAGE_TAG` y el branch anteriores y redesplegó; el run queda rojo a
   propósito.
2. El log de Dokploy: el panel → el ambiente → el servicio → Deployments.
3. Lo que hay que saber:
   - **`up` recrea antes de arrancar.** Si `pre-deploy-backup` o `migrate`
     fallan, la API vieja ya se fue y la nueva queda en `created`: el sitio
     cae hasta el rollback. Compose no permite otra cosa; por eso el rollback
     redespliega con `PREDEPLOY_BACKUP=skip` (las imágenes viejas ya corrieron
     sobre esta base, y una copia rota no puede bloquear la vuelta). El freno
     de datos vacíos sigue activo. A mano, lo mismo:
     `PREDEPLOY_BACKUP=skip ./infra/deploy.sh prod <tag anterior>`.
   - **Después de un rollback, el ambiente queda con `PREDEPLOY_BACKUP=skip`.**
     El próximo deploy del workflow o de `deploy.sh` lo vuelve a `run`, pero
     un **Deploy desde el panel después de un rollback** lo deja como está y
     migra sin copia previa. Antes de ese Deploy, poné
     `PREDEPLOY_BACKUP=run` en el Environment del ambiente.
   - **`The API runs …, not <sha>`**: Dokploy terminó pero la API sigue con
     la imagen de antes. Falta la línea `IMAGE_TAG=${{environment.IMAGE_TAG}}`
     en el Environment del servicio (paso 7 de "El compose de staging en
     Dokploy"; en producción, paso 5 de "El corte de producción"); el
     rollback ya corrió.
   - **`predeploy: PARÁ: … vacío`**: `PGDATA_VOLUME` o `DPKEYS_VOLUME` apuntan
     a un volumen que no es el de los datos. No se arregla con un rollback:
     corregí la variable y redesplegá.
   - **`No previous IMAGE_TAG to roll back to`**: el ambiente no tenía
     `IMAGE_TAG` (se salteó el paso 4 de "El corte de producción"). El sitio
     puede estar caído: volvé el compose a raw (paso 9 del corte) o fijá
     `IMAGE_TAG` a mano y redesplegá.
   - **`the env … came back empty`**: el workflow no escribió nada. Revisá la
     key y el environmentId.
   - **`429`**: la API key tiene rate limit (sección 2).
4. Volver a una versión anterior: sección "Volver atrás".

## 13. Integraciones en staging

Regla: **staging nunca cobra de verdad ni manda mail a un cliente real.** Cada
integración queda apagada (variable vacía) o con credenciales de prueba, y el
anonimizador borra las que se guardan por tienda (cifradas) y las
sobreescrituras de `/plataforma` (`platform_settings`), para que mande el
Environment de staging.

| Integración | En producción | En staging |
| --- | --- | --- |
| Mercado Pago | `MP_CLIENT_ID/SECRET/WEBHOOK_SECRET` | vacío o app de prueba; `mp_connections` se borra |
| Payway | por tienda (cifradas) | `payway_connections` se borra |
| Mercado Libre | `MELI_CLIENT_ID/SECRET` | vacío; `meli_connections` se borra |
| Meta Ads | `META_APP_ID/SECRET` | vacío; `meta_ads_connections` se borra |
| Redes (Meta, X) | `SOCIAL_*` | vacío; `social_accounts` se borra |
| WhatsApp | por tienda | `whatsapp_connections` se borra |
| ARCA (facturación) | certificados por tienda | `fiscal_certificates` y `fiscal_access_tokens` se borran; `fiscal_documents` quedan a consumidor final |
| Correo Argentino / Andreani / Zipnova | por tienda | sus `*_configs` se borran; los seguimientos se reemplazan |
| Email (Resend) | `RESEND_API_KEY` | **vacío**: los mails solo van al log |
| Storage (R2) | `tiendafy-media` / `tiendafy-private` | buckets `-stg` con un token acotado a ellos |
| Turnstile, Google OAuth, Sentry | `TURNSTILE_*`, `GOOGLE_*`, `SENTRY_DSN_*` | vacío (o un DSN de staging) |
| IA | claves por tienda | `ai_provider_credentials` se borra; `AI_DISABLED=true` apaga todo |
| Analítica y ads (GA4, Google Ads, Pixel, Clarity) | `tracking_settings` por tienda | apagado y sin IDs |

Los webhooks de staging llegan a `api.stg.…`: no se cruzan con producción.

## 14. Qué fijan las guardas

`pnpm test:infra` (y el job `guards` de CI) corre `infra/tests/*.test.sh`,
cortando en la primera que falla:

| Guarda | Qué fija |
| --- | --- |
| `compose-dokploy.test.sh` | Sobre el compose resuelto: volúmenes externos `tiendafy-prod_*`, backups en `/srv/tiendafy/infra/docker/backups/prod`, `pre-deploy-backup` como `BACKUP_UID`, el endurecimiento servicio por servicio, el orden `pre-deploy-backup → migrate → api/tienda/panel`, y que sin esas variables compose no arranca |
| `predeploy-backup.test.sh` | La copia previa sale ≠ 0 si falla, frena con datos vacíos (y distingue una base que no contesta de una vacía) y respeta `PREDEPLOY_BACKUP=skip` |
| `deploy-workflow.test.sh` | Corre los pasos de `deploy.yml`: el merge del env (por stdin, nunca en la línea de comandos), el rollback (tag, branch y `customGitBranch`), el health check con el basic auth y que la API corra el commit desplegado (`/version`) |
| `workflows.test.sh` | Disparadores, permisos, actions por SHA, `persist-credentials` por checkout, los tags publicados, las secciones de este documento |
| `deploy-sh.test.sh`, `deploy-buckets.test.sh`, `deploy-placeholders.test.sh` | `infra/deploy.sh` en sus dos caminos (y el rollback a mano con `PREDEPLOY_BACKUP=skip`) |
| `refresh-staging.test.sh` | Los frenos de `refresh-staging.sh`, el orden y que el dump no quede tirado |
| `anonymize-pii.test.sh`, `anonymize-db.test.sh` | El anonimizador contra el esquema y contra una base de verdad |
| `test-infra.test.sh` | Que el runner corte en la primera guarda rota |
