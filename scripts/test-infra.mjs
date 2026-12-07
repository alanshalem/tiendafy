#!/usr/bin/env node
/**
 * Corre cada guarda de infra/tests/*.test.sh bajo bash, con fail-fast: la
 * primera que falla corta y devuelve su código. A diferencia de un `for` en el
 * shell (que en cmd de Windows ni siquiera se interpreta y encima solo deja el
 * exit code de la última), esto corre igual en Windows y en Linux y frena en
 * el primer rojo.
 *
 *   node scripts/test-infra.mjs          # las guardas del repo
 *   node scripts/test-infra.mjs <dir>    # unas puntuales (para probar el runner)
 *
 * En Windows usa el bash de Git for Windows: el `bash` que encuentra cmd puede
 * ser el de WSL (C:\Windows\System32\bash.exe), que no ve las rutas de Windows.
 * TIENDAFY_BASH=<ruta> lo pisa.
 */
import { execFileSync, spawnSync } from 'node:child_process';
import { existsSync, readdirSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const dir = process.argv[2] ? resolve(process.argv[2]) : join(root, 'infra', 'tests');

function findBash() {
  if (process.env.TIENDAFY_BASH) return process.env.TIENDAFY_BASH;
  if (process.platform !== 'win32') return 'bash';
  const candidates = [];
  try {
    // <Git>/mingw64/libexec/git-core → <Git>/bin/bash.exe
    const execPath = execFileSync('git', ['--exec-path'], { encoding: 'utf8' }).trim();
    candidates.push(join(execPath, '..', '..', '..', 'bin', 'bash.exe'));
  } catch {
    // sin git en el PATH: quedan las rutas de siempre
  }
  candidates.push('C:\\Program Files\\Git\\bin\\bash.exe', 'C:\\Program Files (x86)\\Git\\bin\\bash.exe');
  const found = candidates.find((candidate) => existsSync(candidate));
  if (!found) {
    console.error(
      'No encontré el bash de Git for Windows. Instalalo o definí TIENDAFY_BASH=<ruta a bash.exe>.',
    );
    process.exit(1);
  }
  return found;
}

const files = readdirSync(dir)
  .filter((name) => name.endsWith('.test.sh'))
  .sort();

if (files.length === 0) {
  console.error(`No hay guardas (*.test.sh) en ${dir}`);
  process.exit(1);
}

const bash = findBash();
for (const file of files) {
  console.log(`==> ${file}`);
  const result = spawnSync(bash, [join(dir, file)], { stdio: 'inherit' });
  if (result.status !== 0) {
    console.error(
      `✗ ${file} falló (exit ${result.status ?? `señal ${result.signal}`}${result.error ? `: ${result.error.message}` : ''})`,
    );
    process.exit(result.status || 1);
  }
}
console.log(`${files.length} guardas en verde.`);
