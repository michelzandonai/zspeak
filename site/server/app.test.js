import assert from 'node:assert/strict';
import { randomBytes, randomUUID } from 'node:crypto';
import { existsSync } from 'node:fs';
import { mkdtemp, mkdir, readFile, rm, symlink, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { tmpdir } from 'node:os';
import { afterEach, beforeEach, test } from 'node:test';
import { createCloudApp } from '../../cloud/src/app.js';
import { createApp } from './app.js';
import { createConcurrencyLimiter, getScryptConcurrencyStats, hashPassword, verifyPassword } from './password.js';
import { FixedWindowRateLimiter } from './rate-limiter.js';
import { JsonStore, hashSessionToken, normalizeEmail } from './store.js';

let baseUrl;
let origin;
let server;
let temporaryDirectory;

function createInMemoryCloudRepo() {
  const users = [];
  const sessions = new Map();

  return {
    async ping() {},
    async createUser({ email, name, passwordHash, entitlements = ['zspeak-desktop', 'zspeak-mobile'] }) {
      const normalized = normalizeEmail(email);
      if (users.some((u) => u.email === normalized)) return null;
      const user = {
        id: randomUUID(),
        email: normalized,
        name: name.trim(),
        password_hash: passwordHash,
        entitlements,
        created_at: new Date(),
      };
      users.push(user);
      return {
        id: user.id,
        email: user.email,
        name: user.name,
        entitlements: user.entitlements,
        createdAt: user.created_at.toISOString(),
      };
    },
    async findUserByEmail(email) {
      const normalized = normalizeEmail(email);
      return users.find((u) => u.email === normalized) ?? null;
    },
    async findUserById(id) {
      return users.find((u) => u.id === id) ?? null;
    },
    async createSession({ userId, ttlMs, deviceName = null, devicePlatform = 'web', appVersion = null }) {
      const token = randomBytes(32).toString('base64url');
      const tokenHash = hashSessionToken(token);
      const now = new Date();
      const session = {
        id: randomUUID(),
        userId,
        deviceName,
        devicePlatform,
        appVersion,
        lastSeenAt: now.toISOString(),
        expiresAt: new Date(Date.now() + ttlMs).toISOString(),
        createdAt: now.toISOString(),
        revoked: false,
      };
      sessions.set(tokenHash, session);
      return { token, session };
    },
    async authenticateToken(token) {
      const session = sessions.get(hashSessionToken(token));
      if (!session || session.revoked || Date.parse(session.expiresAt) <= Date.now()) return null;
      const user = users.find((u) => u.id === session.userId);
      if (!user) return null;
      return {
        user: {
          id: user.id,
          email: user.email,
          name: user.name,
          entitlements: user.entitlements,
          createdAt: user.created_at.toISOString(),
        },
        session,
      };
    },
    async revokeSessionByToken(token) {
      const session = sessions.get(hashSessionToken(token));
      if (!session || session.revoked) return false;
      session.revoked = true;
      return true;
    },
  };
}

beforeEach(async () => {
  temporaryDirectory = await mkdtemp(path.join(tmpdir(), 'zspeak-api-'));
  const downloadDirectory = path.join(temporaryDirectory, 'downloads');
  await mkdir(downloadDirectory);
  await writeFile(path.join(downloadDirectory, 'zspeak.dmg'), 'artefato de teste');
  server = await createApp({
    dataFile: path.join(temporaryDirectory, 'data.json'),
    downloadDirectory,
    allowPublicRegistration: true,
    rateLimit: { limit: 3, windowMs: 60_000 },
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  baseUrl = `http://127.0.0.1:${address.port}`;
  origin = baseUrl;
});

afterEach(async () => {
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  await rm(temporaryDirectory, { recursive: true, force: true });
});

function jsonRequest(pathname, body, options = {}) {
  return fetch(`${options.baseUrl ?? baseUrl}${pathname}`, {
    method: options.method ?? 'POST',
    headers: {
      Origin: options.origin ?? options.baseUrl ?? origin,
      'Content-Type': 'application/json',
      ...(options.cookie ? { Cookie: options.cookie } : {}),
    },
    body: JSON.stringify(body ?? {}),
  });
}

function cookieFrom(response) {
  return response.headers.getSetCookie()[0].split(';', 1)[0];
}

async function register(overrides = {}, options = {}) {
  return jsonRequest('/api/auth/register', {
    name: 'Michel Zandonai',
    email: 'michel@example.com',
    password: 'SenhaLocal123',
    ...overrides,
  }, options);
}

test('health é público e cadastro cria sessão HttpOnly sem expor token no JSON', async () => {
  const health = await fetch(`${baseUrl}/api/health`);
  assert.equal(health.status, 200);
  assert.deepEqual(await health.json(), { status: 'ok' });

  const response = await register();
  assert.equal(response.status, 201);
  const payload = await response.json();
  assert.equal(payload.user.email, 'michel@example.com');
  assert.equal('passwordHash' in payload.user, false);
  assert.equal('token' in payload, false);
  assert.match(response.headers.get('set-cookie'), /HttpOnly; SameSite=Strict/);

  const me = await fetch(`${baseUrl}/api/auth/me`, { headers: { Cookie: cookieFrom(response) } });
  assert.equal(me.status, 200);
  assert.equal((await me.json()).user.name, 'Michel Zandonai');

  const persisted = await readFile(path.join(temporaryDirectory, 'data.json'), 'utf8');
  assert.doesNotMatch(persisted, /SenhaLocal123/);
  assert.doesNotMatch(persisted, new RegExp(cookieFrom(response).split('=')[1]));
  assert.match(persisted, /scrypt\$32768\$8\$1\$/);
});

test('cookie de produção usa prefixo __Host e flag Secure', async () => {
  const productionServer = await createApp({
    dataFile: path.join(temporaryDirectory, 'production-data.json'),
    production: true,
    allowPublicRegistration: true,
  });
  await new Promise((resolve) => productionServer.listen(0, '127.0.0.1', resolve));
  const address = productionServer.address();
  const productionBaseUrl = `http://127.0.0.1:${address.port}`;

  try {
    const response = await fetch(`${productionBaseUrl}/api/auth/register`, {
      method: 'POST',
      headers: { Origin: productionBaseUrl, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        name: 'Pessoa Produção',
        email: 'production@example.com',
        password: 'SenhaLocal123',
      }),
    });
    assert.equal(response.status, 201);
    assert.match(response.headers.get('set-cookie'), /^__Host-zspeak_session=/);
    assert.match(response.headers.get('set-cookie'), /; Secure$/);
  } finally {
    await new Promise((resolve, reject) => productionServer.close((error) => error ? reject(error) : resolve()));
  }
});

test('política de senha unificada (>=8 chars com letra e número) e e-mail duplicado', async () => {
  const tooShort = await register({ password: 'abc123' });
  assert.equal(tooShort.status, 422);

  // Senha de 8 caracteres com letra + número (mesma política do cloud/) é aceita
  const valid8 = await register({ password: 'senha123' });
  assert.equal(valid8.status, 201);

  const duplicate = await register({ email: 'MICHEL@example.com', password: 'senha123' });
  assert.equal(duplicate.status, 409);
});

test('senha sem números ou sem letras é rejeitada pela política unificada', async () => {
  const noDigits = await register({ email: 'nodigits@example.com', password: 'apenasletrassemnumero' });
  assert.equal(noDigits.status, 422);

  const noLetters = await register({ email: 'noletters@example.com', password: '1234567890' });
  assert.equal(noLetters.status, 422);
});

test('cadastro fechado por padrão e modo convite no site local', async () => {
  const closedServer = await createApp({
    dataFile: path.join(temporaryDirectory, 'closed-data.json'),
    allowPublicRegistration: false,
    registerInviteCode: null,
  });
  await new Promise((resolve) => closedServer.listen(0, '127.0.0.1', resolve));
  const closedUrl = `http://127.0.0.1:${closedServer.address().port}`;
  try {
    const cfg = await (await fetch(`${closedUrl}/api/auth/config`)).json();
    assert.equal(cfg.registrationMode, 'closed');

    const res = await register({}, { baseUrl: closedUrl, origin: closedUrl });
    assert.equal(res.status, 403);
    assert.equal((await res.json()).code, 'REGISTRATION_CLOSED');
  } finally {
    await new Promise((resolve) => closedServer.close(resolve));
  }

  const inviteServer = await createApp({
    dataFile: path.join(temporaryDirectory, 'invite-data.json'),
    allowPublicRegistration: false,
    registerInviteCode: 'CONVITE-SITE-123',
  });
  await new Promise((resolve) => inviteServer.listen(0, '127.0.0.1', resolve));
  const inviteUrl = `http://127.0.0.1:${inviteServer.address().port}`;
  try {
    const cfg = await (await fetch(`${inviteUrl}/api/auth/config`)).json();
    assert.equal(cfg.registrationMode, 'invite_only');

    const missing = await register({}, { baseUrl: inviteUrl, origin: inviteUrl });
    assert.equal(missing.status, 403);
    assert.equal((await missing.json()).code, 'INVALID_INVITE_CODE');

    const ok = await register({ inviteCode: 'CONVITE-SITE-123' }, { baseUrl: inviteUrl, origin: inviteUrl });
    assert.equal(ok.status, 201);
  } finally {
    await new Promise((resolve) => inviteServer.close(resolve));
  }
});

test('autenticação unificada via CLOUD_API_URL delega para cloud/ sem criar JSON paralelo', async () => {
  const cloudRepo = createInMemoryCloudRepo();
  const cloudServer = await createCloudApp({
    repo: cloudRepo,
    production: false,
    allowPublicRegistration: false,
    registerInviteCode: 'CLOUD-INVITE-2026',
    rateLimiter: new FixedWindowRateLimiter({ limit: 50, windowMs: 60_000 }),
  });
  await new Promise((resolve) => cloudServer.listen(0, '127.0.0.1', resolve));
  const cloudUrl = `http://127.0.0.1:${cloudServer.address().port}`;

  const unusedJsonPath = path.join(temporaryDirectory, 'must-not-exist.json');
  const downloadDirectory = path.join(temporaryDirectory, 'downloads');
  const unifiedSite = await createApp({
    cloudApiUrl: cloudUrl,
    dataFile: unusedJsonPath,
    downloadDirectory,
    production: false,
  });
  await new Promise((resolve) => unifiedSite.listen(0, '127.0.0.1', resolve));
  const siteUrl = `http://127.0.0.1:${unifiedSite.address().port}`;

  try {
    const health = await fetch(`${siteUrl}/api/health`);
    assert.equal(health.status, 200);
    const healthPayload = await health.json();
    assert.equal(healthPayload.authBackend, 'cloud-http');

    const config = await (await fetch(`${siteUrl}/api/auth/config`)).json();
    assert.equal(config.registrationMode, 'invite_only');
    assert.equal(config.passwordPolicy.minLength, 8);

    // Sem convite -> 403 vindo do backend cloud/
    const blocked = await register(
      { email: 'unificado@example.com', password: 'senha123' },
      { baseUrl: siteUrl, origin: siteUrl },
    );
    assert.equal(blocked.status, 403);
    assert.equal((await blocked.json()).code, 'INVALID_INVITE_CODE');

    // Com convite válido -> 201 + cookie HttpOnly, sem token no JSON e sem criar JSON paralelo
    const reg = await register(
      { email: 'unificado@example.com', password: 'senha123', inviteCode: 'CLOUD-INVITE-2026' },
      { baseUrl: siteUrl, origin: siteUrl },
    );
    assert.equal(reg.status, 201);
    const regPayload = await reg.json();
    assert.equal(regPayload.user.email, 'unificado@example.com');
    assert.equal('token' in regPayload, false);
    assert.equal(existsSync(unusedJsonPath), false, 'Modo cloud não deve criar banco JSON paralelo');

    const cookie = cookieFrom(reg);
    const me = await fetch(`${siteUrl}/api/auth/me`, { headers: { Cookie: cookie } });
    assert.equal(me.status, 200);
    assert.equal((await me.json()).user.email, 'unificado@example.com');

    const downloads = await fetch(`${siteUrl}/api/downloads`, { headers: { Cookie: cookie } });
    assert.equal(downloads.status, 200);
    const dmg = await fetch(`${siteUrl}/api/downloads/zspeak.dmg`, { headers: { Cookie: cookie } });
    assert.equal(dmg.status, 200);
    assert.equal(await dmg.text(), 'artefato de teste');

    // Logout revoga sessão no backend cloud/
    const logout = await jsonRequest('/api/auth/logout', {}, { baseUrl: siteUrl, origin: siteUrl, cookie });
    assert.equal(logout.status, 200);
    assert.equal((await fetch(`${siteUrl}/api/auth/me`, { headers: { Cookie: cookie } })).status, 401);

    // Login novamente contra o mesmo usuário no backend cloud/
    const login = await jsonRequest(
      '/api/auth/login',
      { email: 'unificado@example.com', password: 'senha123' },
      { baseUrl: siteUrl, origin: siteUrl },
    );
    assert.equal(login.status, 200);
    const loginPayload = await login.json();
    assert.equal('token' in loginPayload, false);
    assert.equal(loginPayload.user.email, 'unificado@example.com');
  } finally {
    await new Promise((resolve) => unifiedSite.close(resolve));
    await new Promise((resolve) => cloudServer.close(resolve));
  }
});

test('proxy para cloud/ retorna 503 quando backend está indisponível ou dá timeout', async () => {
  const { createServer } = await import('node:http');

  // 1. Porta fechada (erro de conexão imediato)
  const closedDummy = createServer();
  await new Promise((resolve) => closedDummy.listen(0, '127.0.0.1', resolve));
  const deadPort = closedDummy.address().port;
  await new Promise((resolve) => closedDummy.close(resolve));

  const siteOffline = await createApp({
    cloudApiUrl: `http://127.0.0.1:${deadPort}`,
    downloadDirectory: path.join(temporaryDirectory, 'downloads'),
    cloudTimeoutMs: 250,
  });
  await new Promise((resolve) => siteOffline.listen(0, '127.0.0.1', resolve));
  const offlineUrl = `http://127.0.0.1:${siteOffline.address().port}`;

  // 2. Servidor que nunca responde (timeout do proxy)
  const hangingCloud = createServer(() => {
    // Propositalmente não envia resposta.
  });
  await new Promise((resolve) => hangingCloud.listen(0, '127.0.0.1', resolve));
  const hangingPort = hangingCloud.address().port;

  const siteTimeout = await createApp({
    cloudApiUrl: `http://127.0.0.1:${hangingPort}`,
    downloadDirectory: path.join(temporaryDirectory, 'downloads'),
    cloudTimeoutMs: 120,
  });
  await new Promise((resolve) => siteTimeout.listen(0, '127.0.0.1', resolve));
  const timeoutUrl = `http://127.0.0.1:${siteTimeout.address().port}`;

  try {
    const endpoints = [
      () => fetch(`${offlineUrl}/api/health`),
      () => fetch(`${offlineUrl}/api/auth/config`),
      () => fetch(`${offlineUrl}/api/auth/me`, { headers: { Cookie: 'zspeak_session=tok123' } }),
      () => fetch(`${offlineUrl}/api/entitlements`, { headers: { Cookie: 'zspeak_session=tok123' } }),
      () => fetch(`${offlineUrl}/api/downloads`, { headers: { Cookie: 'zspeak_session=tok123' } }),
      () => jsonRequest('/api/auth/login', { email: 'a@b.com', password: 'Password123' }, { baseUrl: offlineUrl, origin: offlineUrl }),
      () => jsonRequest('/api/auth/register', { name: 'A', email: 'a@b.com', password: 'Password123' }, { baseUrl: offlineUrl, origin: offlineUrl }),
    ];
    for (const invoke of endpoints) {
      const res = await invoke();
      assert.equal(res.status, 503);
      const body = await res.json();
      assert.equal(body.code, 'CLOUD_UNAVAILABLE');
    }

    const timedOutLogin = await jsonRequest(
      '/api/auth/login',
      { email: 'a@b.com', password: 'Password123' },
      { baseUrl: timeoutUrl, origin: timeoutUrl },
    );
    assert.equal(timedOutLogin.status, 503);
    assert.equal((await timedOutLogin.json()).code, 'CLOUD_UNAVAILABLE');

    const timedOutMe = await fetch(`${timeoutUrl}/api/auth/me`, {
      headers: { Cookie: 'zspeak_session=tok123' },
    });
    assert.equal(timedOutMe.status, 503);
    assert.equal((await timedOutMe.json()).code, 'CLOUD_UNAVAILABLE');
  } finally {
    await new Promise((resolve) => siteOffline.close(resolve));
    await new Promise((resolve) => siteTimeout.close(resolve));
    hangingCloud.closeAllConnections?.();
    await new Promise((resolve) => hangingCloud.close(resolve));
  }
});

test('login rejeita credenciais inválidas e aceita senha correta', async () => {
  await register();
  const invalid = await jsonRequest('/api/auth/login', {
    email: 'michel@example.com',
    password: 'SenhaErrada1234',
  });
  assert.equal(invalid.status, 401);
  assert.deepEqual(await invalid.json(), {
    error: 'E-mail ou senha inválidos',
    message: 'E-mail ou senha inválidos',
  });

  const valid = await jsonRequest('/api/auth/login', {
    email: 'michel@example.com',
    password: 'SenhaLocal123',
  });
  assert.equal(valid.status, 200);
  assert.match(valid.headers.get('set-cookie'), /^zspeak_session=/);
});

test('entitlements e downloads exigem sessão válida', async () => {
  assert.equal((await fetch(`${baseUrl}/api/entitlements`)).status, 401);
  assert.equal((await fetch(`${baseUrl}/api/downloads`)).status, 401);
  assert.equal((await fetch(`${baseUrl}/api/downloads/zspeak.dmg`)).status, 401);

  const registration = await register();
  const cookie = cookieFrom(registration);
  const entitlements = await fetch(`${baseUrl}/api/entitlements`, { headers: { Cookie: cookie } });
  assert.deepEqual(await entitlements.json(), { entitlements: ['zspeak-desktop', 'zspeak-mobile'] });

  const platforms = await fetch(`${baseUrl}/api/downloads`, { headers: { Cookie: cookie } });
  assert.deepEqual(await platforms.json(), {
    platforms: [
      { id: 'macos', name: 'macOS', statusLabel: 'Publicação em preparação', url: null },
      { id: 'windows', name: 'Windows', statusLabel: 'Publicação em preparação', url: null },
    ],
  });

  const download = await fetch(`${baseUrl}/api/downloads/zspeak.dmg`, { headers: { Cookie: cookie } });
  assert.equal(download.status, 200);
  assert.equal(await download.text(), 'artefato de teste');
  assert.match(download.headers.get('content-disposition'), /attachment/);
});

test('logout revoga a sessão persistida', async () => {
  const registration = await register();
  const cookie = cookieFrom(registration);
  const logout = await jsonRequest('/api/auth/logout', {}, { cookie });
  assert.equal(logout.status, 200);
  assert.match(logout.headers.get('set-cookie'), /Max-Age=0/);
  assert.equal((await fetch(`${baseUrl}/api/auth/me`, { headers: { Cookie: cookie } })).status, 401);
});

test('origem cruzada e POST sem Origin falham por CORS/CSRF', async () => {
  const crossOrigin = await register({ email: 'cross@example.com' }, { origin: 'https://evil.example' });
  assert.equal(crossOrigin.status, 403);

  const missingOrigin = await fetch(`${baseUrl}/api/auth/login`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify({ email: 'michel@example.com', password: 'SenhaLocal123' }),
  });
  assert.equal(missingOrigin.status, 403);
});

test('rate limit bloqueia a quarta tentativa de login por origem e e-mail', async () => {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const response = await jsonRequest('/api/auth/login', {
      email: 'nobody@example.com',
      password: 'SenhaErrada1234',
    });
    assert.equal(response.status, 401);
  }

  const blocked = await jsonRequest('/api/auth/login', {
    email: 'nobody@example.com',
    password: 'SenhaErrada1234',
  });
  assert.equal(blocked.status, 429);
  assert.ok(Number(blocked.headers.get('retry-after')) >= 1);
});

test('rate limit por IP não é contornado alternando e-mails', async () => {
  for (let attempt = 0; attempt < 3; attempt += 1) {
    const response = await jsonRequest('/api/auth/login', {
      email: `nobody-${attempt}@example.com`,
      password: 'SenhaErrada1234',
    });
    assert.equal(response.status, 401);
  }

  const blocked = await jsonRequest('/api/auth/login', {
    email: 'another-account@example.com',
    password: 'SenhaErrada1234',
  });
  assert.equal(blocked.status, 429);
});

test('rate limit por email bloqueia mesmo com IPs rotativos (X-Forwarded-For)', async () => {
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  server = await createApp({
    dataFile: path.join(temporaryDirectory, 'data-email-limit.json'),
    allowPublicRegistration: true,
    trustProxy: true,
    rateLimit: { limit: 3, windowMs: 60_000 },
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  baseUrl = `http://127.0.0.1:${server.address().port}`;
  origin = baseUrl;

  for (let attempt = 1; attempt <= 3; attempt += 1) {
    const response = await fetch(`${baseUrl}/api/auth/login`, {
      method: 'POST',
      headers: {
        Origin: origin,
        'Content-Type': 'application/json',
        'X-Forwarded-For': `203.0.113.${attempt}`,
      },
      body: JSON.stringify({ email: 'alvo@example.com', password: 'SenhaErrada1234' }),
    });
    assert.equal(response.status, 401);
  }

  const blocked = await fetch(`${baseUrl}/api/auth/login`, {
    method: 'POST',
    headers: {
      Origin: origin,
      'Content-Type': 'application/json',
      'X-Forwarded-For': '203.0.113.99',
    },
    body: JSON.stringify({ email: 'ALVO@example.com', password: 'SenhaErrada1234' }),
  });
  assert.equal(blocked.status, 429);
  assert.ok(Number(blocked.headers.get('retry-after')) >= 1);
});

test('rate limiter limita memória com evicção LRU sem lockout global', () => {
  const limiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000, maxEntries: 2 });
  assert.equal(limiter.consume('primeira').allowed, true);
  assert.equal(limiter.consume('segunda').allowed, true);
  assert.equal(limiter.consume('primeira').allowed, true);
  assert.equal(limiter.consume('terceira').allowed, true);
  assert.equal(limiter.consume('primeira').allowed, false);
  assert.equal(limiter.consume('segunda').allowed, true);
});

test('login-ip e login-email usam Maps LRU separados no site server', async () => {
  const limiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000, maxEntries: 2 });
  limiter.consume('login-email:vitima@example.com');
  limiter.consume('login-email:vitima@example.com');
  for (let i = 1; i <= 5; i += 1) limiter.consume(`login-ip:198.51.100.${i}`);
  assert.equal(limiter.consume('login-email:vitima@example.com').allowed, false);

  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  server = await createApp({
    dataFile: path.join(temporaryDirectory, 'data-split-lru.json'),
    allowPublicRegistration: true,
    trustProxy: true,
    loginIpRateLimit: { limit: 10, windowMs: 60_000, maxEntries: 2 },
    loginEmailRateLimit: { limit: 2, windowMs: 60_000, maxEntries: 2 },
    rateLimit: { limit: 100, windowMs: 60_000, maxEntries: 2 },
  });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  baseUrl = `http://127.0.0.1:${server.address().port}`;
  origin = baseUrl;

  for (let i = 1; i <= 2; i += 1) {
    const res = await fetch(`${baseUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': `198.51.100.${i}` },
      body: JSON.stringify({ email: 'vitima@example.com', password: 'WrongPassword1' }),
    });
    assert.equal(res.status, 401);
  }
  for (let i = 10; i <= 15; i += 1) {
    const res = await fetch(`${baseUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': `192.0.2.${i}` },
      body: JSON.stringify({ email: 'noise@example.com', password: 'WrongPassword1' }),
    });
    assert.ok(res.status === 401 || res.status === 429);
  }
  const blocked = await fetch(`${baseUrl}/api/auth/login`, {
    method: 'POST',
    headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': '203.0.113.99' },
    body: JSON.stringify({ email: 'vitima@example.com', password: 'WrongPassword1' }),
  });
  assert.equal(blocked.status, 429);

  // Satura IP atacante e inunda login-email a partir de um único outro IP sem evictar login-ip.
  for (let i = 1; i <= 10; i += 1) {
    const res = await fetch(`${baseUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': '203.0.113.77' },
      body: JSON.stringify({ email: `ip-hit-${i}@example.com`, password: 'WrongPassword1' }),
    });
    assert.equal(res.status, 401);
  }
  for (let i = 1; i <= 6; i += 1) {
    const res = await fetch(`${baseUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': '198.51.100.50' },
      body: JSON.stringify({ email: `flood-${i}@example.com`, password: 'WrongPassword1' }),
    });
    assert.equal(res.status, 401);
  }
  const blockedIp = await fetch(`${baseUrl}/api/auth/login`, {
    method: 'POST',
    headers: { Origin: origin, 'Content-Type': 'application/json', 'X-Forwarded-For': '203.0.113.77' },
    body: JSON.stringify({ email: 'fresh@example.com', password: 'WrongPassword1' }),
  });
  assert.equal(blockedIp.status, 429);
});

test('ipAttempt bloqueia antes de criar chaves login-email/login-account e scrypt é serializado', async () => {
  const consumedKeys = [];
  const baseLimiter = new FixedWindowRateLimiter({ limit: 2, windowMs: 60_000 });
  const spyServer = await createApp({
    dataFile: path.join(temporaryDirectory, 'data-spy.json'),
    allowPublicRegistration: true,
    trustProxy: true,
    rateLimiter: {
      consume(key) {
        consumedKeys.push(key);
        return baseLimiter.consume(key);
      },
    },
  });
  await new Promise((resolve) => spyServer.listen(0, '127.0.0.1', resolve));
  const spyUrl = `http://127.0.0.1:${spyServer.address().port}`;
  try {
    const invalid = await fetch(`${spyUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: spyUrl, 'Content-Type': 'application/json', 'X-Forwarded-For': '198.51.100.20' },
      body: JSON.stringify({ email: 'invalido', password: '' }),
    });
    assert.equal(invalid.status, 401);
    assert.deepEqual(consumedKeys, ['login-ip:198.51.100.20']);

    const fail2 = await fetch(`${spyUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: spyUrl, 'Content-Type': 'application/json', 'X-Forwarded-For': '198.51.100.20' },
      body: JSON.stringify({ email: 'user@example.com', password: 'WrongPassword1' }),
    });
    assert.equal(fail2.status, 401);

    consumedKeys.length = 0;
    const blocked = await fetch(`${spyUrl}/api/auth/login`, {
      method: 'POST',
      headers: { Origin: spyUrl, 'Content-Type': 'application/json', 'X-Forwarded-For': '198.51.100.20' },
      body: JSON.stringify({ email: 'other@example.com', password: 'WrongPassword1' }),
    });
    assert.equal(blocked.status, 429);
    assert.deepEqual(consumedKeys, ['login-ip:198.51.100.20']);
  } finally {
    await new Promise((resolve) => spyServer.close(resolve));
  }

  const gate = createConcurrencyLimiter(1, 0);
  let release;
  const hold = new Promise((resolve) => { release = resolve; });
  const pending = gate.run(() => hold);
  await assert.rejects(() => gate.run(async () => 'x'), (error) => error.status === 503);
  release();
  await pending;

  const hash = await hashPassword('SenhaLocal123');
  const results = await Promise.all([
    verifyPassword('SenhaLocal123', hash),
    verifyPassword('Errada1234', hash),
  ]);
  assert.deepEqual(results, [true, false]);
  assert.ok(getScryptConcurrencyStats().peakActive <= 1);
});

test('download com URI malformada responde 404 sem expor erro interno', async () => {
  const registration = await register();
  const response = await fetch(`${baseUrl}/api/downloads/%E0%A4%A`, {
    headers: { Cookie: cookieFrom(registration) },
  });
  assert.equal(response.status, 404);
  assert.deepEqual(await response.json(), {
    error: 'Download não encontrado',
    message: 'Download não encontrado',
  });
});

test('download recusa symlinks em downloadDirectory via lstat/O_NOFOLLOW', async () => {
  const secretOutside = path.join(temporaryDirectory, 'secret.txt');
  await writeFile(secretOutside, 'segredo fora de downloads');
  const downloadDirectory = path.join(temporaryDirectory, 'downloads');
  await symlink(secretOutside, path.join(downloadDirectory, 'leak-outside.dmg'));
  await symlink(path.join(downloadDirectory, 'zspeak.dmg'), path.join(downloadDirectory, 'leak-inside.dmg'));

  const registration = await register();
  const cookie = cookieFrom(registration);

  const outside = await fetch(`${baseUrl}/api/downloads/leak-outside.dmg`, { headers: { Cookie: cookie } });
  assert.equal(outside.status, 404);
  const inside = await fetch(`${baseUrl}/api/downloads/leak-inside.dmg`, { headers: { Cookie: cookie } });
  assert.equal(inside.status, 404);
  const regular = await fetch(`${baseUrl}/api/downloads/zspeak.dmg`, { headers: { Cookie: cookie } });
  assert.equal(regular.status, 200);
});

test('catálogo expõe URL somente quando configurada explicitamente', async () => {
  const dataFile = path.join(temporaryDirectory, 'configured-data.json');
  const configuredServer = await createApp({
    dataFile,
    allowPublicRegistration: true,
    downloads: {
      macos: 'https://downloads.example.com/zspeak.dmg',
      windows: 'http://inseguro.example.com/zspeak.exe',
    },
  });
  await new Promise((resolve) => configuredServer.listen(0, '127.0.0.1', resolve));
  const address = configuredServer.address();
  const configuredBaseUrl = `http://127.0.0.1:${address.port}`;

  try {
    const status = await fetch(`${configuredBaseUrl}/api/releases/status`);
    assert.equal(status.status, 200);
    assert.deepEqual(await status.json(), {
      platforms: [
        { id: 'macos', statusLabel: 'Download disponível' },
        { id: 'windows', statusLabel: 'Publicação em preparação' },
      ],
    });
    assert.equal((await fetch(`${configuredBaseUrl}/api/downloads`)).status, 401);
    const registration = await fetch(`${configuredBaseUrl}/api/auth/register`, {
      method: 'POST',
      headers: { Origin: configuredBaseUrl, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        name: 'Pessoa Teste',
        email: 'configured@example.com',
        password: 'SenhaLocal123',
      }),
    });
    const cookie = cookieFrom(registration);
    const response = await fetch(`${configuredBaseUrl}/api/downloads`, { headers: { Cookie: cookie } });
    const payload = await response.json();
    assert.equal(payload.platforms[0].url, 'https://downloads.example.com/zspeak.dmg');
    assert.equal(payload.platforms[0].statusLabel, 'Download disponível');
    assert.equal(payload.platforms[1].url, null);
  } finally {
    await new Promise((resolve, reject) => configuredServer.close((error) => error ? reject(error) : resolve()));
  }
});

test('persistência local mantém usuários e sessões após reinício', async () => {
  const registration = await register();
  const cookie = cookieFrom(registration);
  const dataFile = path.join(temporaryDirectory, 'data.json');
  const downloadDirectory = path.join(temporaryDirectory, 'downloads');

  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  server = await createApp({ dataFile, downloadDirectory, allowPublicRegistration: true });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  const address = server.address();
  baseUrl = `http://127.0.0.1:${address.port}`;
  origin = baseUrl;

  const me = await fetch(`${baseUrl}/api/auth/me`, { headers: { Cookie: cookie } });
  assert.equal(me.status, 200);
  assert.equal((await me.json()).user.email, 'michel@example.com');
});

test('falha ao salvar sessão retorna HTTP 500 no cadastro e no login', async (context) => {
  await new Promise((resolve, reject) => server.close((error) => error ? reject(error) : resolve()));
  const store = await new JsonStore(path.join(temporaryDirectory, 'data.json')).init();
  context.mock.method(store, 'createSession', async () => {
    throw new Error('Falha de gravação simulada');
  });
  const loggedErrors = context.mock.method(console, 'error', () => {});
  server = await createApp({ store, allowPublicRegistration: true });
  await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
  baseUrl = `http://127.0.0.1:${server.address().port}`;
  origin = baseUrl;

  const registration = await register();
  assert.equal(registration.status, 500);
  assert.deepEqual(await registration.json(), { error: 'Erro interno', message: 'Erro interno' });
  assert.equal(registration.headers.get('set-cookie'), null);

  const login = await jsonRequest('/api/auth/login', {
    email: 'michel@example.com',
    password: 'SenhaLocal123',
  });
  assert.equal(login.status, 500);
  assert.equal(login.headers.get('set-cookie'), null);
  assert.equal(loggedErrors.mock.callCount(), 2);
  assert.equal((await fetch(`${baseUrl}/api/health`)).status, 200);
});
