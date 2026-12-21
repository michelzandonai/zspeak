import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { describe, test } from 'node:test';
import { createCloudApp, resolveAllowedHosts } from '../src/app.js';
import { resolvePoolConfig } from '../src/db.js';
import { createConcurrencyLimiter, getScryptConcurrencyStats, hashPassword, verifyPassword } from '../src/password.js';
import { FixedWindowRateLimiter } from '../src/rate-limiter.js';
import { CloudRepository, SYNC_LIMITS, validateSyncPushPayload } from '../src/repository.js';

async function startTempServer(options) {
  const srv = await createCloudApp(options);
  await new Promise((resolve) => srv.listen(0, '127.0.0.1', resolve));
  const addr = srv.address();
  return {
    server: srv,
    baseUrl: `http://127.0.0.1:${addr.port}`,
    close: () => new Promise((resolve) => srv.close(resolve)),
  };
}

async function jsonRequest(baseUrl, pathname, { method = 'GET', token = null, body = null, headers = {} } = {}) {
  const reqHeaders = { ...headers };
  if (token) reqHeaders.Authorization = `Bearer ${token}`;
  if (body !== null) reqHeaders['Content-Type'] = 'application/json';

  const response = await fetch(`${baseUrl}${pathname}`, {
    method,
    headers: reqHeaders,
    body: body !== null ? JSON.stringify(body) : undefined,
  });
  const payload = await response.json().catch(() => ({}));
  return { status: response.status, payload, headers: response.headers };
}

function rawHttpRequest(baseUrl, { path: reqPath = '/api/health', method = 'GET', headers = {} } = {}) {
  const parsed = new URL(baseUrl);
  return new Promise((resolve, reject) => {
    const req = http.request({
      hostname: parsed.hostname,
      port: parsed.port,
      path: reqPath,
      method,
      headers,
    }, (res) => {
      const chunks = [];
      res.on('data', (chunk) => chunks.push(chunk));
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let payload = {};
        try {
          payload = JSON.parse(text);
        } catch {
          payload = {};
        }
        resolve({ status: res.statusCode, payload, headers: res.headers });
      });
    });
    req.on('error', reject);
    req.end();
  });
}

function createStubRepo() {
  return {
    async ping() {},
    async findUserByEmail() {
      return null;
    },
    async authenticateToken(token) {
      if (token !== 'valid-token') return null;
      return {
        user: {
          id: '00000000-0000-4000-8000-000000000001',
          email: 'user@example.com',
          name: 'User',
          entitlements: ['zspeak-desktop'],
          createdAt: new Date().toISOString(),
        },
        session: {
          id: '00000000-0000-4000-8000-000000000002',
          devicePlatform: 'macos',
          expiresAt: new Date(Date.now() + 60_000).toISOString(),
        },
      };
    },
    async pushSync(_userId, payload) {
      validateSyncPushPayload(payload);
      return {
        serverTime: new Date().toISOString(),
        applied: { vocabulary: 0, transcriptions: 0, correctionPrompts: 0, preferences: false, skippedCrossTenant: 0 },
        rekeyedVocabularyIds: {},
      };
    },
  };
}

describe('FixedWindowRateLimiter (LRU sem lockout global)', () => {
  test('faz evicção LRU quando atinge maxEntries em vez de bloquear novas chaves', () => {
    const limiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000, maxEntries: 2 });

    assert.equal(limiter.consume('ip-a').allowed, true);
    assert.equal(limiter.consume('ip-b').allowed, true);
    // Toca ip-a para torná-la mais recente (MRU); ip-b passa a ser LRU.
    assert.equal(limiter.consume('ip-a').allowed, true);

    // Nova chave não sofre bloqueio global e evicta apenas ip-b (LRU).
    assert.equal(limiter.consume('ip-c').allowed, true);
    // ip-a continua rastreada e já atingiu o limite (2).
    assert.equal(limiter.consume('ip-a').allowed, false);
    // ip-b foi evictada e volta com janela zerada.
    assert.equal(limiter.consume('ip-b').allowed, true);
  });

  test('descarta entradas expiradas antes de evictar entradas ativas', async () => {
    const limiter = new FixedWindowRateLimiter({ limit: 1, windowMs: 30, maxEntries: 2 });
    assert.equal(limiter.consume('expira').allowed, true);
    await new Promise((resolve) => setTimeout(resolve, 45));
    assert.equal(limiter.consume('ativa').allowed, true);
    assert.equal(limiter.consume('nova').allowed, true);
    // 'ativa' não deveria ter sido evictada porque 'expira' já tinha vencido.
    assert.equal(limiter.consume('ativa').allowed, false);
  });

  test('isola Maps LRU de login-ip e login-email contra evicção cruzada', () => {
    const limiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000, maxEntries: 2 });

    // Atinge limite da conta vítima e do IP atacante.
    assert.equal(limiter.consume('login-email:vitima@example.com').allowed, true);
    assert.equal(limiter.consume('login-email:vitima@example.com').allowed, true);
    assert.equal(limiter.consume('login-ip:198.51.100.1').allowed, true);
    assert.equal(limiter.consume('login-ip:198.51.100.1').allowed, true);

    // Rajada de novos IPs não pode evictar throttle da conta vítima.
    for (let i = 2; i <= 10; i += 1) {
      assert.equal(limiter.consume(`login-ip:198.51.100.${i}`).allowed, true);
    }
    assert.equal(limiter.consume('login-email:vitima@example.com').allowed, false);

    // Rajada de novos e-mails não pode evictar throttle do IP atacante.
    assert.equal(limiter.consume('login-ip:203.0.113.1').allowed, true);
    assert.equal(limiter.consume('login-ip:203.0.113.1').allowed, true);
    for (let i = 1; i <= 10; i += 1) {
      assert.equal(limiter.consume(`login-email:user${i}@example.com`).allowed, true);
    }
    assert.equal(limiter.consume('login-ip:203.0.113.1').allowed, false);
  });
});

describe('createCloudApp rate limits (SC-2)', () => {
  test('bloqueia IP antes de criar chaves login-account/login-email e ignora email inválido', async () => {
    const consumedKeys = [];
    const baseLimiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000, maxEntries: 100 });
    const spyLimiter = {
      consume(key) {
        consumedKeys.push(key);
        return baseLimiter.consume(key);
      },
    };

    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      trustProxy: true,
      rateLimiter: spyLimiter,
    });
    try {
      // 1ª tentativa com email inválido: consome apenas login-ip, não cria login-email/login-account.
      const invalid = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '198.51.100.10' },
        body: { email: 'nao-e-email', password: '' },
      });
      assert.equal(invalid.status, 401);
      assert.deepEqual(consumedKeys, ['login-ip:198.51.100.10']);

      // 2ª tentativa válida (ainda no limite de IP).
      const validFail = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '198.51.100.10' },
        body: { email: 'alvo@example.com', password: 'WrongPassword1' },
      });
      assert.equal(validFail.status, 401);
      assert.ok(consumedKeys.includes('login-email:alvo@example.com'));
      assert.ok(consumedKeys.includes('login-account:198.51.100.10:alvo@example.com'));

      // 3ª tentativa do mesmo IP com outro email: deve barrar no login-ip sem criar novas chaves de conta/email.
      consumedKeys.length = 0;
      const blocked = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '198.51.100.10' },
        body: { email: 'outro@example.com', password: 'WrongPassword1' },
      });
      assert.equal(blocked.status, 429);
      assert.ok(Number(blocked.headers.get('retry-after')) >= 1);
      assert.deepEqual(consumedKeys, ['login-ip:198.51.100.10']);
    } finally {
      await app.close();
    }
  });

  test('aplica limite por email mesmo com IPs rotativos', async () => {
    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      trustProxy: true,
      rateLimiter: new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000 }),
    });
    try {
      for (let i = 1; i <= 2; i += 1) {
        const res = await jsonRequest(app.baseUrl, '/api/auth/login', {
          method: 'POST',
          headers: { 'X-Forwarded-For': `203.0.113.${i}` },
          body: { email: 'vitima@example.com', password: 'WrongPassword1' },
        });
        assert.equal(res.status, 401);
      }

      const blocked = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '203.0.113.99' },
        body: { email: 'VITIMA@example.com', password: 'WrongPassword1' },
      });
      assert.equal(blocked.status, 429);
      assert.ok(Number(blocked.headers.get('retry-after')) >= 1);

      // Outro email de outro IP continua funcionando (sem lockout global).
      const other = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '203.0.113.100' },
        body: { email: 'legit@example.com', password: 'WrongPassword1' },
      });
      assert.equal(other.status, 401);
    } finally {
      await app.close();
    }
  });

  test('rajadas de IPs não expulsam throttle de login-email e vice-versa (Maps separados)', async () => {
    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      trustProxy: true,
      loginIpRateLimit: { limit: 10, windowMs: 60_000, maxEntries: 2 },
      loginEmailRateLimit: { limit: 2, windowMs: 60_000, maxEntries: 2 },
      rateLimit: { limit: 100, windowMs: 60_000, maxEntries: 2 },
    });
    try {
      for (let i = 1; i <= 2; i += 1) {
        const res = await jsonRequest(app.baseUrl, '/api/auth/login', {
          method: 'POST',
          headers: { 'X-Forwarded-For': `198.51.100.${i}` },
          body: { email: 'vitima@example.com', password: 'WrongPassword1' },
        });
        assert.equal(res.status, 401);
      }

      // Rajada de vários IPs no mesmo e-mail de ruído preenche e evicta login-ip sem tocar em vitima@example.com.
      for (let i = 10; i <= 16; i += 1) {
        const res = await jsonRequest(app.baseUrl, '/api/auth/login', {
          method: 'POST',
          headers: { 'X-Forwarded-For': `192.0.2.${i}` },
          body: { email: 'noise@example.com', password: 'WrongPassword1' },
        });
        assert.ok(res.status === 401 || res.status === 429);
      }

      // Mesmo após saturação de IPs, vitima@example.com continua em 429.
      const stillBlockedEmail = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '203.0.113.250' },
        body: { email: 'vitima@example.com', password: 'WrongPassword1' },
      });
      assert.equal(stillBlockedEmail.status, 429);

      // Agora satura IP atacante (limit=10) e dispara rajada de e-mails de um único outro IP (sem evictar login-ip).
      for (let i = 1; i <= 10; i += 1) {
        const res = await jsonRequest(app.baseUrl, '/api/auth/login', {
          method: 'POST',
          headers: { 'X-Forwarded-For': '203.0.113.77' },
          body: { email: `ip-hit-${i}@example.com`, password: 'WrongPassword1' },
        });
        assert.equal(res.status, 401);
      }
      for (let i = 1; i <= 6; i += 1) {
        const res = await jsonRequest(app.baseUrl, '/api/auth/login', {
          method: 'POST',
          headers: { 'X-Forwarded-For': '198.51.100.50' },
          body: { email: `flood-${i}@example.com`, password: 'WrongPassword1' },
        });
        assert.equal(res.status, 401);
      }

      const stillBlockedIp = await jsonRequest(app.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Forwarded-For': '203.0.113.77' },
        body: { email: 'fresh@example.com', password: 'WrongPassword1' },
      });
      assert.equal(stillBlockedIp.status, 429);
    } finally {
      await app.close();
    }
  });

  test('aplica rate limit em POST /api/sync/push e retorna 400 para payload abusivo', async () => {
    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      syncPushRateLimiter: new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000 }),
    });
    try {
      const first = await jsonRequest(app.baseUrl, '/api/sync/push', {
        method: 'POST',
        token: 'valid-token',
        body: { vocabulary: [] },
      });
      assert.equal(first.status, 200);

      const abusive = await jsonRequest(app.baseUrl, '/api/sync/push', {
        method: 'POST',
        token: 'valid-token',
        body: {
          vocabulary: [{ id: randomUUID(), term: 'x'.repeat(SYNC_LIMITS.maxTermLength + 1) }],
        },
      });
      assert.equal(abusive.status, 400);

      const limited = await jsonRequest(app.baseUrl, '/api/sync/push', {
        method: 'POST',
        token: 'valid-token',
        body: { vocabulary: [] },
      });
      assert.equal(limited.status, 429);
      assert.ok(Number(limited.headers.get('retry-after')) >= 1);
    } finally {
      await app.close();
    }
  });
});

describe('scrypt semáforo de concorrência (SC-2)', () => {
  test('limita execução simultânea e rejeita fila cheia com 503', async () => {
    const limiter = createConcurrencyLimiter(1, 1);
    let running = 0;
    let maxRunning = 0;
    let releaseFirst;
    const firstGate = new Promise((resolve) => {
      releaseFirst = resolve;
    });

    const p1 = limiter.run(async () => {
      running += 1;
      maxRunning = Math.max(maxRunning, running);
      await firstGate;
      running -= 1;
      return 'first';
    });

    const p2 = limiter.run(async () => {
      running += 1;
      maxRunning = Math.max(maxRunning, running);
      running -= 1;
      return 'second';
    });

    await assert.rejects(
      () => limiter.run(async () => 'overflow'),
      (error) => error.status === 503,
    );

    releaseFirst();
    assert.deepEqual(await Promise.all([p1, p2]), ['first', 'second']);
    assert.equal(maxRunning, 1);
    assert.equal(limiter.stats().active, 0);
    assert.equal(limiter.stats().queued, 0);
  });

  test('hashPassword e verifyPassword serializam operações concorrentes', async () => {
    const hash = await hashPassword('SenhaForte123');
    const results = await Promise.all([
      verifyPassword('SenhaForte123', hash),
      verifyPassword('SenhaErrada123', hash),
      verifyPassword('SenhaForte123', hash),
    ]);
    assert.deepEqual(results, [true, false, true]);
    assert.ok(getScryptConcurrencyStats().peakActive <= 1);
  });
});

describe('resolvePoolConfig (SC-6)', () => {
  test('prioriza DATABASE_URL quando fornecida', () => {
    const cfg = resolvePoolConfig('postgres://user:pass@localhost:5432/db', {
      PGHOST: 'ignored-host',
      PGUSER: 'ignored-user',
      PGDATABASE: 'ignored-db',
    });
    assert.equal(cfg.connectionString, 'postgres://user:pass@localhost:5432/db');
    assert.equal(cfg.host, undefined);
  });

  test('aceita variáveis PG* separadas preservando caracteres especiais na senha', () => {
    const specialPassword = 'p@ss:w/rd?#%&+=';
    const cfg = resolvePoolConfig(undefined, {
      PGHOST: 'zspeak-db',
      PGPORT: '5432',
      PGUSER: 'zspeak',
      PGPASSWORD: specialPassword,
      PGDATABASE: 'zspeak',
    });
    assert.equal(cfg.connectionString, undefined);
    assert.equal(cfg.host, 'zspeak-db');
    assert.equal(cfg.port, 5432);
    assert.equal(cfg.user, 'zspeak');
    assert.equal(cfg.password, specialPassword);
    assert.equal(cfg.database, 'zspeak');
  });

  test('rejeita PGPORT inválida ou configuração ausente', () => {
    assert.throws(() => resolvePoolConfig(undefined, {
      PGHOST: 'zspeak-db',
      PGPORT: 'abc',
      PGUSER: 'zspeak',
      PGDATABASE: 'zspeak',
    }));
    assert.throws(() => resolvePoolConfig(undefined, {}));
  });
});

describe('validateSyncPushPayload / pushSync limits (SC-6)', () => {
  test('aceita payload realista e primeiro sync acima de 500 itens dentro dos limites', () => {
    assert.doesNotThrow(() => validateSyncPushPayload({
      vocabulary: Array.from({ length: 150 }, (_, i) => ({
        id: randomUUID(),
        term: `Kubernetes-${i}`,
        aliases: ['k8s', 'cubernetes'],
      })),
      transcriptions: Array.from({ length: 400 }, (_, i) => ({
        id: randomUUID(),
        text: `Olá mundo ${i}`,
        speakerNames: { 'SPEAKER_00': 'Michel' },
      })),
      correctionPrompts: [{
        id: randomUUID(),
        name: 'Padrão',
        systemPrompt: 'Corrija pontuação e capitalização.',
      }],
      preferences: {
        values: { pasteMode: 'instant', nested: { enabled: true } },
        updatedAt: new Date().toISOString(),
      },
    }));
  });

  test('rejeita com 400 antes de abrir conexão no pool', async () => {
    let connectCalled = false;
    const repo = new CloudRepository({
      async connect() {
        connectCalled = true;
        throw new Error('Não deveria conectar ao banco');
      },
    });

    const cases = [
      null,
      [],
      { vocabulary: 'invalido' },
      { vocabulary: Array.from({ length: SYNC_LIMITS.maxVocabularyItems + 1 }, () => ({ term: 'a' })) },
      {
        vocabulary: Array.from({ length: 3000 }, () => ({ term: 'a' })),
        transcriptions: Array.from({ length: 2001 }, () => ({ text: 'b' })),
      },
      { correctionPrompts: Array.from({ length: SYNC_LIMITS.maxPromptItems + 1 }, () => ({ name: 'p', systemPrompt: 's' })) },
      { vocabulary: [{ term: 'x'.repeat(SYNC_LIMITS.maxTermLength + 1) }] },
      { vocabulary: [{ term: 'ok', aliases: Array.from({ length: SYNC_LIMITS.maxAliasesPerItem + 1 }, () => 'dup') }] },
      { vocabulary: [{ term: 'ok', aliases: ['a'.repeat(SYNC_LIMITS.maxAliasLength + 1)] }] },
      { vocabulary: [{ term: 'ok', aliases: [123] }] },
      { transcriptions: [{ text: 't'.repeat(SYNC_LIMITS.maxTranscriptionTextLength + 1) }] },
      { transcriptions: [{ text: 'ok', speakerNames: ['SPEAKER_00'] }] },
      {
        transcriptions: [{
          text: 'ok',
          speakerNames: Object.fromEntries(Array.from({ length: SYNC_LIMITS.maxSpeakerNameEntries + 1 }, (_, i) => [`S${i}`, 'N'])),
        }],
      },
      { transcriptions: [{ text: 'ok', speakerNames: { ['k'.repeat(SYNC_LIMITS.maxSpeakerKeyLength + 1)]: 'N' } }] },
      { transcriptions: [{ text: 'ok', speakerNames: { S0: 'v'.repeat(SYNC_LIMITS.maxSpeakerValueLength + 1) } }] },
      { transcriptions: [{ text: 'ok', speakerNames: { S0: 123 } }] },
      { correctionPrompts: [{ name: 'n'.repeat(SYNC_LIMITS.maxPromptNameLength + 1), systemPrompt: 'ok' }] },
      { correctionPrompts: [{ name: 'ok', systemPrompt: 's'.repeat(SYNC_LIMITS.maxSystemPromptLength + 1) }] },
      { preferences: ['invalido'] },
      { preferences: { values: { a: { b: { c: { d: { e: 1 } } } } } } },
      {
        preferences: {
          values: Object.fromEntries(Array.from({ length: SYNC_LIMITS.maxPreferencesKeys + 1 }, (_, i) => [`k${i}`, i])),
        },
      },
      { preferences: { values: { blob: 'z'.repeat(SYNC_LIMITS.maxPreferencesBytes + 1) } } },
    ];

    for (const payload of cases) {
      await assert.rejects(
        () => repo.pushSync('00000000-0000-4000-8000-000000000001', payload),
        (error) => error.status === 400,
      );
    }
    assert.equal(connectCalled, false);
  });
});

describe('SC-8 resiliência operacional (OTA corrompido e allowlist de Host)', () => {
  test('GET /api/ota/latest retorna 503 limpo quando JSON está corrompido ou inválido', async () => {
    const tmpDir = await mkdtemp(path.join(os.tmpdir(), 'zspeak-ota-corrupt-'));
    const otaFile = path.join(tmpDir, 'latest.json');
    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      otaLatestFile: otaFile,
    });
    try {
      await writeFile(otaFile, '{"version":"1.0.109",'); // arquivo parcial
      const partial = await jsonRequest(app.baseUrl, '/api/ota/latest', { token: 'valid-token' });
      assert.equal(partial.status, 503);
      assert.equal(partial.payload.code, 'OTA_METADATA_INVALID');

      await writeFile(otaFile, 'null'); // JSON primitivo inválido para metadados
      const primitive = await jsonRequest(app.baseUrl, '/api/ota/latest', { token: 'valid-token' });
      assert.equal(primitive.status, 503);
      assert.equal(primitive.payload.code, 'OTA_METADATA_INVALID');

      await writeFile(otaFile, JSON.stringify({ ok: true, version: '1.0.109' }));
      const valid = await jsonRequest(app.baseUrl, '/api/ota/latest', { token: 'valid-token' });
      assert.equal(valid.status, 200);
      assert.equal(valid.payload.version, '1.0.109');
    } finally {
      await app.close();
      await rm(tmpDir, { recursive: true, force: true });
    }
  });

  test('requestOrigin aplica allowlist de Host e bloqueia spoofing e URL protocol-relative', async () => {
    assert.equal(resolveAllowedHosts('   /invalid/host   ').length, 0);
    assert.equal(resolveAllowedHosts('::1, [::1]:4174').length, 2);

    const app = await startTempServer({
      repo: createStubRepo(),
      production: false,
      trustProxy: true,
      allowedHosts: ['zspeak.example.com:8444', '127.0.0.1'],
    });
    try {
      const okDefault = await rawHttpRequest(app.baseUrl, { path: '/api/health' });
      assert.equal(okDefault.status, 200);

      const okConfigured = await rawHttpRequest(app.baseUrl, {
        path: '/api/health',
        headers: {
          Host: 'zspeak.example.com:8444',
          'X-Forwarded-Proto': 'https',
          Origin: 'https://zspeak.example.com:8444',
        },
      });
      assert.equal(okConfigured.status, 200);

      const wrongPort = await rawHttpRequest(app.baseUrl, {
        path: '/api/health',
        headers: { Host: 'zspeak.example.com:9999' },
      });
      assert.equal(wrongPort.status, 400);

      const spoofed = await rawHttpRequest(app.baseUrl, {
        path: '/api/health',
        headers: {
          Host: 'evil.example',
          Origin: 'https://evil.example',
          'X-Forwarded-Proto': 'https',
        },
      });
      assert.equal(spoofed.status, 400);

      const protocolRelative = await rawHttpRequest(app.baseUrl, {
        path: '//evil.example/api/health',
      });
      assert.equal(protocolRelative.status, 400);
    } finally {
      await app.close();
    }
  });
});
