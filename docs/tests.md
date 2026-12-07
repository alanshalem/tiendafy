# Tests y CI

Qué se prueba, con qué, cómo se corre y qué exige CI. La idea rectora: probar
contra la cosa real (Postgres de verdad, respuestas reales de la API, un
navegador donde hace falta) y tener un solo lugar para cada pieza compartida.

## El mapa

| Tipo | Qué cubre | Dónde | Cómo se corre | En CI |
| --- | --- | --- | --- | --- |
| Unitarios (backend) | Dominio, reglas, value objects, handlers; arquitectura (fronteras entre módulos, filtro de tienda en cada entidad) | `backend/tests/UnitTests` (`Architecture/` para lo segundo) | `dotnet test tests/UnitTests` desde `backend/` | Backend CI |
| Integración (backend) | Cada flujo por HTTP contra la API real y Postgres: checkout, pagos (MP, Payway, transferencia), envíos (Correo, Andreani, Zipnova), ARCA, Mercado Libre, campañas, finanzas, permisos, aislamiento entre tiendas | `backend/tests/IntegrationTests` | `dotnet test tests/IntegrationTests` | Backend CI |
| Contrato | Forma de lo que la API le devuelve a la tienda y a los listados | `StorefrontContractTests`, `ListContractTests` | (integración) | Backend CI |
| Smoke de la API | Todas las rutas GET (dueño, anónimo, con y sin tienda, con ids reales): ninguna da 5xx | `ApiSmokeTests` | (integración) | Backend CI |
| Performance | Ningún listado hace una consulta por fila; el catálogo público aguanta 20 pedidos concurrentes con p95 < 1 s | `PerformanceTests` | (integración) | Backend CI |
| Componentes (panel) | Todas las pantallas con datos reales y los flujos de cada una | `admin/src/__tests__` | `pnpm --filter ./admin exec vitest run` | Frontend CI, con piso de cobertura |
| Componentes (tienda) | Las páginas como las sirve Next (Server Components resueltos): checkout, cuenta, ficha, catálogo, editor en vivo | `storefront/src/__tests__` | `pnpm --filter ./storefront exec vitest run` | Frontend CI, con piso de cobertura |
| Exploratorios | En cada pantalla: aprieta cada botón, completa cada formulario y abre cada diálogo; nada puede romperse | `interactions.test.tsx` (panel y tienda) | (vitest) | Frontend CI |
| Accesibilidad (jsdom) | axe-core (WCAG 2.1 A/AA sin layout) en cada pantalla, cada página y cada diálogo que abre el explorador | `a11y.test.tsx` + `interactions.test.tsx` | (vitest) | Frontend CI |
| E2E | Camino que factura (tienda → producto → checkout → pedido por transferencia → pago registrado en el panel), 404 y buscador, filtros en el celular, tienda en construcción, token de vista previa, pantallas críticas del panel | `e2e/tests/*.spec.ts` | `pnpm test:e2e` | Workflow E2E |
| Smoke e2e | Un despliegue está vivo: API, tienda por host, catálogo, sitemap/robots, login | `e2e/tests/smoke.spec.ts` (`@smoke`) | `pnpm test:smoke` | (dentro del E2E) |
| Accesibilidad (navegador) | axe en Chromium, contraste de color incluido | `e2e/tests/accesibilidad.spec.ts` | (e2e) | (dentro del E2E) |
| Carga y protección | Usuarios virtuales recorriendo la tienda (p50/p95/p99); el rate limit corta el abuso con 429 | `scripts/load-test.mjs` | `pnpm test:load` / `pnpm test:load -- --mode protection` | No |
| Scripts de deploy | Los frenos de `deploy.sh`: que staging no use los buckets de producción (comillas, CRLF, comentarios, variable del shell) y que no quede ningún valor de relleno del `.env` de ejemplo | `infra/tests/*.test.sh` | `bash infra/tests/deploy-buckets.test.sh`, `bash infra/tests/deploy-placeholders.test.sh` | No |
| Deploy build-once | El compose de Dokploy resuelto, la copia previa, los pasos de `deploy.yml` (merge del env, rollback, health check), `deploy.sh`, `refresh-staging.sh` y el anonimizador contra el esquema | `infra/tests/*.test.sh` | `pnpm test:infra` (y `ANONYMIZE_SCHEMA_SQL=schema.sql bash infra/tests/anonymize-db.test.sh` con el esquema de producción) | Sí (job `guards`) |

## Qué necesita cada suite

- **Unitarios y componentes**: nada.
- **Integración**: el Postgres de dev en `localhost:5432` (`docker compose -f
  infra/docker/docker-compose.dev.yml up -d postgres`). Usan su propia base,
  `tiendafy_itests`, que migran al arrancar; `TIENDAFY_TEST_DB` la cambia por
  otra cadena de conexión. Todo el HTTP saliente pasa por `FakeHttp`.
- **E2E, smoke y carga**: el stack levantado (`.\dev-up.ps1`). Contra dev, el
  smoke y la accesibilidad miran la tienda `canicari`; si no la tenés, usá
  `E2E_STORE=<subdominio>`. Otro stack: `E2E_API_URL`, `E2E_ADMIN_URL`,
  `E2E_STORE_DOMAIN` y `E2E_STORE`. Con `E2E_SEED=1`, `e2e/tests/seed.setup.ts`
  arma la tienda de la corrida desde una base vacía (así corre en CI). Ningún
  e2e toca una pasarela de pago: el camino crítico paga por transferencia.

En desarrollo el navegador, la tienda (SSR), el panel y el e2e llegan todos
desde 127.0.0.1, por eso `appsettings.Development.json` sube el techo global a
5000 pedidos/min. Con el de producción (300) una corrida del e2e lo agota.

## Verificar todo en local: `pnpm verify`

`scripts/verify.mjs` corre lo mismo que CI (menos el e2e) en fases, con el
paralelismo que aguanta la máquina, y deja un log por paso en `.verify/`:

1. Prettier, ESLint y tipos de todos los paquetes, en paralelo.
2. Las suites del panel y de la tienda: juntas si hay 8 GB libres o más (cada
   una con workers para el 25 % de los núcleos); si no, de a una con el tope
   normal.
3. Builds (`next build`, `vite build` y el backend en Release con
   `-warnaserror --no-incremental`), en paralelo si hay 7 GB libres o más.
4. Backend: `dotnet format --verify-no-changes` y unitarios juntos; después
   integración, sola (necesita el Postgres de dev).

| Opción | Qué hace |
| --- | --- |
| `--front` | Solo panel, tienda y paquetes compartidos |
| `--back` | Solo backend |
| `--coverage` | Los tests del front con cobertura, como CI |
| `--seq` | Todo de a uno (máquina cargada) |

Al final muestra una tabla con tiempos, la RAM libre mínima y la cola del log
de lo que falló.

Las suites del front nunca corren al lado de un build: miden tiempos
(`findBy`, debounces) y con la CPU compartida fallan sin que el código tenga
nada. Si una falla por timeout con la máquina ocupada, corréla sola antes
de investigar.

**Workers de vitest.** Los dos `vitest.config.ts` usan
`test-fixtures/workers.ts`: en local, el 30 % de los núcleos y no más de uno
cada 1,5 GB libres (mínimo 2); en CI, el default de vitest.
`VITEST_MAX_WORKERS` (un número o un porcentaje) o `--maxWorkers` lo pisan.
Cada worker carga el panel o la tienda enteros en jsdom: con el default
(núcleos menos uno) una máquina de 20 hilos se queda sin RAM.

## Cobertura

| Alcance | Piso | Dónde se exige |
| --- | --- | --- |
| Backend total (unit + integración, unidos por archivo y línea) | 93 % | `ci.yml` → `python tools/coverage.py test-results --min 93` |
| Backend, dominio (`*.Core` + SharedKernel, solo unit) | 60 % | `ci.yml` |
| Panel (`admin/src` + `shared/types` + `shared/ui`) | 92 % de líneas | `admin/vitest.config.ts` |
| Tienda (`storefront/src`) | 96 % de líneas | `storefront/vitest.config.ts` |

Los pisos son un *ratchet*: cuando la cobertura sube, se sube el piso; nunca se
baja. Para ver qué falta en el backend:

```bash
cd backend
dotnet test tests/UnitTests --collect:"XPlat Code Coverage" --results-directory ./coverage/unit
dotnet test tests/IntegrationTests --collect:"XPlat Code Coverage" --results-directory ./coverage/integration
python tools/coverage.py coverage --top 30            # por proyecto + los archivos con más líneas sin cubrir
python tools/coverage.py coverage --scope 'Payments'  # un alcance (regex sobre el proyecto)
```

En los frontends, `vitest run --coverage` deja `coverage/lcov-report/index.html`.

## Piezas compartidas

- **`test-fixtures/api.json`**: respuestas reales de la API sobre una tienda
  sembrada completa (`SeededStore`: catálogo, ventas, presupuestos, compras,
  campañas, chat, movimientos financieros), incluidas las del comprador
  logueado. Ver [Las fixtures de la API](#las-fixtures-de-la-api).
- **`test-fixtures/mock-api.ts`**: `fetch` simulado con esas respuestas (rutas
  normalizadas como el backend: GUID → `:id`). `api.on(método, ruta,
  respuesta, status)` pisa una ruta; `api.calls` registra método, ruta, body y
  headers de lo que viajó.
- **`test-fixtures/explore.ts`**: el explorador. Completa con valores
  plausibles por tipo de campo y avisa cada diálogo que abre.
- **`test-fixtures/a11y.ts`**: axe-core con las reglas que tienen sentido en
  jsdom, más el chequeo propio `label-sin-campo`. Una regla que no puede correr
  hace fallar el test.
- **`test-fixtures/dom-setup.ts`**: lo que jsdom no trae (`<dialog>` modal con
  Escape, observers, `elementFromPoint`, `Blob.text()`, rectángulos de
  `Range`).
- **Backend** (`backend/tests/IntegrationTests/Infrastructure/`): `ApiFactory`,
  `Merchant` (comercio con sesión y tienda), `Shopper` (comprador con su
  cookie), `SeededStore`, `FakeHttp` (todo HTTP saliente; lo no simulado
  responde 503), `Workers.RunOnceAsync<T>` (una pasada de un worker),
  `SqlCommands` (cuenta consultas de EF), `FakeArca` + `TestCa` +
  `merchant.ConfigureFiscalAsync()` y `merchant.ConnectMercadoPagoAsync(...)`.

## Las fixtures de la API

`test-fixtures/api.json` lo escribe `ApiFixturesExport` (tests de
integración): siembra la tienda (`SeededStore` + la demo de
`POST /dev/demo-seed`), le configura lo que tiene una tienda que vende —ARCA
lista para facturar, transferencia con 10 % y efectivo al retirar— y suma un
comprador con una compra, un favorito y un chat. Después pide cada ruta GET de
la API y guarda la respuesta. Mercado Pago y Payway quedan sin conectar a
propósito: los tests de medios de pago arrancan de "sin conectar" y los del
checkout dicen con qué pasarela cobran.

**Regenerar** (con el Postgres de dev levantado; la API de dev puede seguir
corriendo):

```bash
pnpm fixtures:api
```

Compila en Release (el Debug es el de la API de dev y con ella levantada los
DLL están tomados) y usa su propia base, `tiendafy_fixtures`, para no pisar
una corrida de integración; `TIENDAFY_TEST_DB` la cambia. Después corré las
dos suites del front, de a una: si algo se rompe, es un test que dependía de
un dato que no tenía por qué.

**Qué cambia entre dos regeneraciones y qué no.** La demo usa una semilla
fija y siembra en orden, así que las ventas, sus estados, montos, compradores
y números (#1042…) salen iguales cada vez. Cambian los ids (GUID nuevos), el
subdominio y el mail del dueño (`seedXXXXXXXX`), las fechas (relativas a hoy;
de un día para otro cambia cuántas ventas caen en fin de semana; las visitas
"en vivo" dependen del minuto) y todo orden que sale de un id o de un empate:
el listado de productos en modo cursor, las líneas de una venta, las
especificaciones de un producto, los gastos de una compra, las sugerencias de
reposición con la misma urgencia. Para comparar dos regeneraciones, mirá
qué rutas cambian además de ids y fechas: si aparece una venta con otro
estado u otro comprador, algo de la siembra volvió a depender del orden en
que Postgres devuelve las filas (la demo sortea por posición: cada consulta
que alimenta el sorteo lleva `OrderBy`). Por eso, en los tests:

- Lo que sale de las fixtures se lee de las fixtures (`fixture('/api/v1/orders')`,
  `orderLabel(venta)`), nunca se copia como literal: un `'#6E158C56'` o un
  `'Mancuerna hexagonal 10kg'` escrito a mano se rompe en la próxima
  regeneración.
- Un dato se busca por lo que lo define (`items.find((o) => o.status === 'PAID')`,
  por SKU, por slug), no por la posición en un listado ordenado por id.
- Un test que necesita otra tienda (Mercado Pago conectado, ARCA sin
  configurar, un inicio con newsletter, otra respuesta del repreciado) la pide
  con `api.on(...)` en su propio mock: el estado del que depende queda
  escrito en el test, no escondido en el archivo global.

## Convenciones

- **Nombres en castellano que digan el comportamiento**:
  `Los_listados_no_hacen_una_consulta_por_fila`, `'un 429 no cierra la sesión
  del comprador cacheado'`.
- **Se verifica lo que viaja a la API** (el body del POST), no solo lo que se
  ve: es lo que cobra, factura o despacha.
- **Buscar por rol y nombre accesible** (`getByRole('button', { name })`). Si
  un control no se encuentra así, tampoco lo encuentra un lector de pantalla:
  es un bug de la UI, no del test.
- **Nombres con paréntesis o puntos**: `rx(nombre)` de `admin/src/test/text.ts`.
- **Un bug encontrado = un test de regresión** que falla sin el arreglo.
- Antes de crear un archivo de test, buscá si ya hay uno del tema.

## CI (GitHub Actions)

| Workflow | Cuándo | Qué hace |
| --- | --- | --- |
| `ci.yml` (job `backend`) | Push a `main` y PR | Build Release con `-warnaserror`, `dotnet format --verify-no-changes`, unitarios e integración (Postgres 18 como servicio), pisos de cobertura |
| `ci.yml` (job `frontend`) | Push a `main` y PR | `pnpm format:check`, `pnpm -r run type-check`, ESLint de panel y tienda, builds de producción, vitest con cobertura |
| `ci.yml` (job `e2e`) | Push a `main` y PR | API en Development + builds de producción de tienda y panel sobre una base vacía (`E2E_SEED=1`, tienda `e2etienda`), Playwright |
| `ci.yml` (job `images`) | Push a `main` (publica) y PR (solo build + Trivy) | Imágenes de API, tienda y panel a GHCR `ghcr.io/alanshalem/tiendafy-{api,storefront,admin}:sha-<commit>` después de los tests y del escaneo Trivy |
| `ci.yml` (job `guards`) | Push a `main` y PR | Las guardas de `infra/tests/*.test.sh` con `node scripts/test-infra.mjs` (corta en la primera roja): compose de Dokploy resuelto, copia previa al deploy, pasos de `deploy.yml` y `deploy.sh` con una API de Dokploy falsa, `refresh-staging.sh`, anonimizador, runner. Detalle en [go-live-build-once.md](./go-live-build-once.md) → "Qué fijan las guardas" |
| `deploy.yml` | `workflow_run` de CI en `main` (staging) y tags `v*` (producción) | Despliega por la API de Dokploy las imágenes del commit; verifica `/health` con reintentos y, si falla, vuelve el `IMAGE_TAG` anterior |
| `codeql.yml` | Push a `main`, PR a `main` y los lunes | CodeQL JS/TS y C#. Los hallazgos se suben a la pestaña Security del repo y el SARIF se evalúa en el workflow: un hallazgo `error` rompe el build, un `warning` se anota |
| `gitleaks.yml` | Push a `main` y PR | Secretos en los commits del push o del PR. `.gitleaks.toml` usa las reglas por defecto y solo exime las claves de prueba `sk-test-…` y los purposes de DataProtection |

CodeQL y gitleaks se saltean en los PR de Dependabot (token de solo lectura) y
corren igual al mergear. Dependabot (`.github/dependabot.yml`) agrupa semanal
con 2 días de espera, para no proponer versiones que pnpm todavía rechaza por
recientes; los majors del stack de Vite/Vitest, TypeScript, ESLint,
`@types/node` y `react-router-dom` se hacen a mano. También vigila la imagen
de Caddy (`infra/edge`) y las de los compose de `infra/docker`, salvo el major
de Postgres, que se sube a mano con `infra/pg-upgrade.sh` (y junto con él el
`postgres:18-alpine` de los jobs `backend` y `e2e` de `ci.yml`, que Dependabot no ve).

## Números de referencia (carga)

Medido en dev (Windows + Docker) contra una tienda con 1.032 productos, 20
usuarios virtuales, 30 s: 631 pedidos/s, p95 88 ms, 0 errores; lo más pesado
es la búsqueda del catálogo (~100 ms de p95 por las facetas). En modo
protección (`--cap` = el cupo global: 5000/min en dev, 300 en producción), de
5.100 pedidos seguidos desde una IP se atienden 5.000 y el resto recibe 429
con `Retry-After`, sin 5xx.
