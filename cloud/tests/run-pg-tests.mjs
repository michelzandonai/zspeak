import assert from 'node:assert/strict';
import { spawn, spawnSync } from 'node:child_process';
import { randomBytes } from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const TESTS_DIR = path.dirname(fileURLToPath(import.meta.url));
const CLOUD_DIR = path.resolve(TESTS_DIR, '..');

function resolvePgBinary(name) {
  const candidates = [
    `/opt/homebrew/opt/postgresql@16/bin/${name}`,
    `/usr/local/opt/postgresql@16/bin/${name}`,
    `/opt/homebrew/bin/${name}`,
    name,
  ];
  for (const candidate of candidates) {
    if (!candidate.includes('/') || fs.existsSync(candidate)) {
      return candidate;
    }
  }
  throw new Error(`Binário ${name} não encontrado`);
}

function getFreePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const address = server.address();
      const port = typeof address === 'object' && address ? address.port : 0;
      server.close(() => resolve(port));
    });
  });
}

function isPidAlive(pid) {
  if (!Number.isInteger(pid) || pid <= 0) return false;
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
}

async function waitForPortReady(pgIsReady, port, tmpDir, timeoutMs = 15_000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const res = spawnSync(pgIsReady, ['-h', '127.0.0.1', '-p', String(port), '-U', 'zspeak'], {
      stdio: 'ignore',
    });
    if (res.status === 0) return;
    await new Promise((r) => setTimeout(r, 150));
  }
  const logFile = path.join(tmpDir, 'pg.log');
  const tail = fs.existsSync(logFile) ? fs.readFileSync(logFile, 'utf8') : '';
  throw new Error(`PostgreSQL temporário não respondeu na porta ${port}.\n${tail}`);
}

const initdb = resolvePgBinary('initdb');
const pgCtl = resolvePgBinary('pg_ctl');
const createdb = resolvePgBinary('createdb');
const pgIsReady = resolvePgBinary('pg_isready');

const nonce = `${process.pid}-${randomBytes(4).toString('hex')}`;
const tmpDir = path.join('/tmp', `zspeak-cloud-pgtest-${nonce}`);
const dataDir = path.join(tmpDir, 'data');
const logFile = path.join(tmpDir, 'pg.log');
const ownerFile = path.join(tmpDir, 'owner.pid');

let pgPid = null;
let cleaned = false;

function cleanupCluster() {
  if (cleaned) return;
  cleaned = true;

  if (!tmpDir.startsWith('/tmp/zspeak-cloud-pgtest-')) {
    throw new Error(`Recusando limpeza fora do prefixo esperado: ${tmpDir}`);
  }

  const pidFile = path.join(dataDir, 'postmaster.pid');
  if (fs.existsSync(pidFile)) {
    const firstLine = fs.readFileSync(pidFile, 'utf8').split('\n')[0]?.trim();
    const parsed = Number(firstLine);
    if (Number.isInteger(parsed) && parsed > 0) pgPid = parsed;
  }

  if (fs.existsSync(dataDir)) {
    spawnSync(pgCtl, ['-D', dataDir, '-m', 'immediate', 'stop'], { stdio: 'ignore' });
  }

  if (pgPid && isPidAlive(pgPid)) {
    try {
      process.kill(pgPid, 'SIGKILL');
    } catch {
      // ignora se já encerrou
    }
  }

  const stopDeadline = Date.now() + 5_000;
  while (pgPid && isPidAlive(pgPid) && Date.now() < stopDeadline) {
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
  }

  if (pgPid && isPidAlive(pgPid)) {
    throw new Error(`Processo PostgreSQL de teste (PID ${pgPid}) não encerrou; diretório preservado.`);
  }

  fs.rmSync(tmpDir, { recursive: true, force: true });
}

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => {
    try {
      cleanupCluster();
    } finally {
      process.exit(130);
    }
  });
}

let exitCode = 1;
try {
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  fs.writeFileSync(ownerFile, `${process.pid}\n`, 'utf8');

  const initRes = spawnSync(
    initdb,
    ['-D', dataDir, '-U', 'zspeak', '-A', 'trust', '--encoding=UTF8', '--locale=C'],
    { encoding: 'utf8' },
  );
  if (initRes.status !== 0) {
    throw new Error(`initdb falhou: ${initRes.stderr || initRes.stdout}`);
  }

  const port = await getFreePort();
  const startRes = spawnSync(
    pgCtl,
    [
      '-D',
      dataDir,
      '-l',
      logFile,
      '-o',
      `-F -k ${tmpDir} -p ${port} -h 127.0.0.1`,
      'start',
    ],
    { encoding: 'utf8' },
  );
  if (startRes.status !== 0) {
    throw new Error(`pg_ctl start falhou: ${startRes.stderr || startRes.stdout}`);
  }

  await waitForPortReady(pgIsReady, port, tmpDir);

  const pidFile = path.join(dataDir, 'postmaster.pid');
  if (fs.existsSync(pidFile)) {
    pgPid = Number(fs.readFileSync(pidFile, 'utf8').split('\n')[0]?.trim()) || null;
  }

  const createRes = spawnSync(createdb, ['-h', '127.0.0.1', '-p', String(port), '-U', 'zspeak', 'zspeak_test'], {
    encoding: 'utf8',
  });
  if (createRes.status !== 0) {
    throw new Error(`createdb falhou: ${createRes.stderr || createRes.stdout}`);
  }

  const testDbUrl = `postgres://zspeak@127.0.0.1:${port}/zspeak_test`;
  exitCode = await new Promise((resolve) => {
    const child = spawn(process.execPath, ['--test', 'tests/api.test.mjs'], {
      cwd: CLOUD_DIR,
      env: { ...process.env, TEST_DATABASE_URL: testDbUrl },
      stdio: 'inherit',
    });
    child.on('exit', (code) => resolve(code ?? 1));
  });
} finally {
  cleanupCluster();
}

assert.equal(fs.existsSync(tmpDir), false, `Diretório temporário residual encontrado: ${tmpDir}`);
if (pgPid) {
  assert.equal(isPidAlive(pgPid), false, `Processo Postgres residual encontrado: ${pgPid}`);
}
console.log(`PG_HARNESS_CLEANUP_VERIFIED (${tmpDir} removido, processo encerrado)`);
process.exit(exitCode);
