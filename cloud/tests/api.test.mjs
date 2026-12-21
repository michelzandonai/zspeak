import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { mkdtemp, rm, writeFile } from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { after, before, describe, test } from 'node:test';
import { createCloudApp } from '../src/app.js';
import { createPool, runMigrations } from '../src/db.js';
import { FixedWindowRateLimiter } from '../src/rate-limiter.js';
import { CloudRepository } from '../src/repository.js';

const TEST_DB_URL = process.env.TEST_DATABASE_URL;
assert.ok(TEST_DB_URL, 'TEST_DATABASE_URL precisa ser fornecida pelo harness run-pg-tests.mjs');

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

describe('zspeak Cloud API (PostgreSQL Multi-Tenant)', () => {
  let pool;
  let repo;
  let server;
  let baseUrl;
  let tmpOtaDir;
  let otaFile;

  before(async () => {
    pool = createPool(TEST_DB_URL);
    await runMigrations(pool);
    // Garante idempotência ao rodar duas vezes e ignora arquivos ocultos (._*.sql).
    await runMigrations(pool);
    const dummyMigrations = await mkdtemp(path.join(os.tmpdir(), 'zspeak-mig-test-'));
    try {
      await writeFile(path.join(dummyMigrations, '._001_initial_schema.sql'), Buffer.from([0x00, 0x05, 0x16, 0x07]));
      await runMigrations(pool, dummyMigrations);
    } finally {
      await rm(dummyMigrations, { recursive: true, force: true });
    }

    repo = new CloudRepository(pool);

    tmpOtaDir = await mkdtemp(path.join(os.tmpdir(), 'zspeak-ota-test-'));
    otaFile = path.join(tmpOtaDir, 'latest.json');
    await writeFile(otaFile, JSON.stringify({
      ok: true,
      version: '1.0.103',
      build: 203,
      ios: { version: '1.0.103', build: 203, manifestUrl: 'https://x/m.plist', installUrl: 'itms-services://?action=download-manifest&url=https://x/m.plist', pageUrl: 'https://x/' },
    }));

    server = await createCloudApp({
      pool,
      repo,
      production: false,
      allowPublicRegistration: true,
      otaLatestFile: otaFile,
      rateLimiter: new FixedWindowRateLimiter({ limit: 400, windowMs: 60_000 }),
    });

    await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
    const addr = server.address();
    baseUrl = `http://127.0.0.1:${addr.port}`;
  });

  after(async () => {
    await new Promise((resolve) => server?.close(resolve));
    await pool?.end();
    if (tmpOtaDir) await rm(tmpOtaDir, { recursive: true, force: true });
  });

  test('migrações criam tabelas, coluna server_synced_at e índices compostos', async () => {
    const res = await pool.query(`
      SELECT tablename FROM pg_tables WHERE schemaname = 'public' ORDER BY tablename
    `);
    const names = res.rows.map((r) => r.tablename);
    for (const expected of [
      'correction_prompts',
      'schema_migrations',
      'transcriptions',
      'user_preferences',
      'user_sessions',
      'users',
      'vocabulary_entries',
    ]) {
      assert.ok(names.includes(expected), `Tabela ausente: ${expected}`);
    }

    const colRes = await pool.query(`
      SELECT table_name
      FROM information_schema.columns
      WHERE table_schema = 'public' AND column_name = 'server_synced_at'
      ORDER BY table_name
    `);
    assert.deepEqual(
      colRes.rows.map((r) => r.table_name),
      ['correction_prompts', 'transcriptions', 'user_preferences', 'vocabulary_entries'],
    );
  });

  test('health, registro, login, sessões e change-password (400 sem derrubar sessão)', async () => {
    const health = await jsonRequest(baseUrl, '/api/health');
    assert.equal(health.status, 200);
    assert.equal(health.payload.db, 'ok');

    const weak = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Michel', email: 'weak@example.com', password: '123' },
    });
    assert.equal(weak.status, 422);

    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: {
        name: 'Michel',
        email: 'Michel@Example.com',
        password: 'Password123',
        deviceName: 'iPhone 18 Pro Max',
        devicePlatform: 'ios',
        appVersion: '1.0.103',
      },
    });
    assert.equal(reg.status, 201);
    assert.equal(reg.payload.user.email, 'michel@example.com');
    assert.ok(reg.payload.token);
    const token1 = reg.payload.token;

    const dup = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Outro', email: 'michel@example.com', password: 'Password123' },
    });
    assert.equal(dup.status, 409);

    const login2 = await jsonRequest(baseUrl, '/api/auth/login', {
      method: 'POST',
      body: {
        email: 'michel@example.com',
        password: 'Password123',
        deviceName: 'MacBook Pro',
        devicePlatform: 'macos',
      },
    });
    assert.equal(login2.status, 200);
    const token2 = login2.payload.token;

    const me = await jsonRequest(baseUrl, '/api/auth/me', { token: token2 });
    assert.equal(me.status, 200);
    assert.equal(me.payload.session.devicePlatform, 'macos');

    const sessions = await jsonRequest(baseUrl, '/api/auth/sessions', { token: token2 });
    assert.equal(sessions.status, 200);
    assert.equal(sessions.payload.sessions.length, 2);

    // Senha atual incorreta deve retornar 400 + INVALID_CURRENT_PASSWORD (e NÃO 401)
    const wrongCurrentPw = await jsonRequest(baseUrl, '/api/auth/change-password', {
      method: 'POST',
      token: token2,
      body: {
        currentPassword: 'SenhaErrada999',
        newPassword: 'NewPassword456',
        revokeOtherSessions: false,
      },
    });
    assert.equal(wrongCurrentPw.status, 400);
    assert.equal(wrongCurrentPw.payload.code, 'INVALID_CURRENT_PASSWORD');

    // Sessão continua válida após erro de senha atual
    const stillAuthed = await jsonRequest(baseUrl, '/api/auth/me', { token: token2 });
    assert.equal(stillAuthed.status, 200);

    // Sem autenticação continua retornando 401
    const unauthChangePw = await jsonRequest(baseUrl, '/api/auth/change-password', {
      method: 'POST',
      body: { currentPassword: 'Password123', newPassword: 'NewPassword456' },
    });
    assert.equal(unauthChangePw.status, 401);

    const changePw = await jsonRequest(baseUrl, '/api/auth/change-password', {
      method: 'POST',
      token: token2,
      body: {
        currentPassword: 'Password123',
        newPassword: 'NewPassword456',
        revokeOtherSessions: true,
      },
    });
    assert.equal(changePw.status, 200);

    // token1 deve ter sido revogado
    const meRevoked = await jsonRequest(baseUrl, '/api/auth/me', { token: token1 });
    assert.equal(meRevoked.status, 401);

    // novo login com senha nova funciona
    const loginNew = await jsonRequest(baseUrl, '/api/auth/login', {
      method: 'POST',
      body: { email: 'michel@example.com', password: 'NewPassword456' },
    });
    assert.equal(loginNew.status, 200);

    // logout revoga token
    const logout = await jsonRequest(baseUrl, '/api/auth/logout', { method: 'POST', token: token2 });
    assert.equal(logout.status, 200);
    const afterLogout = await jsonRequest(baseUrl, '/api/auth/me', { token: token2 });
    assert.equal(afterLogout.status, 401);
  });

  test('cadastro fechado por padrão (403), liberado com inviteCode e ocultação de token em cookie mode', async () => {
    // 1. Instância padrão (sem passar opções nem env vars) -> default fechado: 403 REGISTRATION_CLOSED
    const prevAllow = process.env.ZSPEAK_ALLOW_PUBLIC_REGISTRATION;
    const prevInvite = process.env.ZSPEAK_REGISTER_INVITE_CODE;
    delete process.env.ZSPEAK_ALLOW_PUBLIC_REGISTRATION;
    delete process.env.ZSPEAK_REGISTER_INVITE_CODE;

    const closedApp = await startTempServer({
      pool,
      repo,
      production: false,
      rateLimiter: new FixedWindowRateLimiter({ limit: 50, windowMs: 60_000 }),
    });
    if (prevAllow !== undefined) process.env.ZSPEAK_ALLOW_PUBLIC_REGISTRATION = prevAllow;
    if (prevInvite !== undefined) process.env.ZSPEAK_REGISTER_INVITE_CODE = prevInvite;
    try {
      const cfg = await jsonRequest(closedApp.baseUrl, '/api/auth/config');
      assert.equal(cfg.status, 200);
      assert.equal(cfg.payload.registrationMode, 'closed');

      const blocked = await jsonRequest(closedApp.baseUrl, '/api/auth/register', {
        method: 'POST',
        body: { name: 'Fechado', email: 'closed@example.com', password: 'Password123' },
      });
      assert.equal(blocked.status, 403);
      assert.equal(blocked.payload.code, 'REGISTRATION_CLOSED');
    } finally {
      await closedApp.close();
    }

    // 2. Instância com código de convite -> bloqueia sem/errado, permite válido
    const inviteApp = await startTempServer({
      pool,
      repo,
      production: false,
      allowPublicRegistration: false,
      registerInviteCode: 'ZSPEAK-VIP-2026',
      rateLimiter: new FixedWindowRateLimiter({ limit: 50, windowMs: 60_000 }),
    });
    try {
      const cfg = await jsonRequest(inviteApp.baseUrl, '/api/auth/config');
      assert.equal(cfg.status, 200);
      assert.equal(cfg.payload.registrationMode, 'invite_only');

      const missingInvite = await jsonRequest(inviteApp.baseUrl, '/api/auth/register', {
        method: 'POST',
        body: { name: 'Sem Convite', email: 'noinvite@example.com', password: 'Password123' },
      });
      assert.equal(missingInvite.status, 403);
      assert.equal(missingInvite.payload.code, 'INVALID_INVITE_CODE');

      const wrongInvite = await jsonRequest(inviteApp.baseUrl, '/api/auth/register', {
        method: 'POST',
        body: { name: 'Errado', email: 'wronginvite@example.com', password: 'Password123', inviteCode: 'errado' },
      });
      assert.equal(wrongInvite.status, 403);
      assert.equal(wrongInvite.payload.code, 'INVALID_INVITE_CODE');

      // Registro via cliente web (cookie mode) não retorna token no JSON e seta cookie HttpOnly
      const cookieReg = await jsonRequest(inviteApp.baseUrl, '/api/auth/register', {
        method: 'POST',
        headers: {
          Origin: inviteApp.baseUrl,
          'X-Auth-Mode': 'cookie',
        },
        body: {
          name: 'Convidado Web',
          email: 'web-invite@example.com',
          password: 'Password123',
          inviteCode: 'ZSPEAK-VIP-2026',
        },
      });
      assert.equal(cookieReg.status, 201);
      assert.equal('token' in cookieReg.payload, false, 'Não deve expor token no JSON em modo cookie');
      const setCookie = cookieReg.headers.get('set-cookie') ?? '';
      assert.match(setCookie, /zspeak_session=/);
      assert.match(setCookie, /HttpOnly; SameSite=Strict/);

      const cookiePair = setCookie.split(';', 1)[0];
      const meWithCookie = await jsonRequest(inviteApp.baseUrl, '/api/auth/me', {
        headers: { Cookie: cookiePair },
      });
      assert.equal(meWithCookie.status, 200);
      assert.equal(meWithCookie.payload.user.email, 'web-invite@example.com');

      // Login via X-Auth-Mode: cookie também omite token do JSON
      const cookieLogin = await jsonRequest(inviteApp.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: { 'X-Auth-Mode': 'cookie' },
        body: { email: 'web-invite@example.com', password: 'Password123' },
      });
      assert.equal(cookieLogin.status, 200);
      assert.equal('token' in cookieLogin.payload, false);
      assert.match(cookieLogin.headers.get('set-cookie') ?? '', /HttpOnly/);

      // Tentativa de bypass via Origin + X-Auth-Mode: bearer NÃO pode vazar token no JSON
      const bypassLogin = await jsonRequest(inviteApp.baseUrl, '/api/auth/login', {
        method: 'POST',
        headers: {
          Origin: inviteApp.baseUrl,
          'X-Auth-Mode': 'bearer',
        },
        body: { email: 'web-invite@example.com', password: 'Password123' },
      });
      assert.equal(bypassLogin.status, 200);
      assert.equal('token' in bypassLogin.payload, false, 'Origin deve forçar HttpOnly mesmo com X-Auth-Mode: bearer');
      assert.match(bypassLogin.headers.get('set-cookie') ?? '', /HttpOnly; SameSite=Strict/);

      const bypassReg = await jsonRequest(inviteApp.baseUrl, '/api/auth/register', {
        method: 'POST',
        headers: {
          Origin: inviteApp.baseUrl,
          'X-Auth-Mode': 'bearer',
        },
        body: {
          name: 'Bypass Attempt',
          email: 'bypass-attempt@example.com',
          password: 'Password123',
          inviteCode: 'ZSPEAK-VIP-2026',
        },
      });
      assert.equal(bypassReg.status, 201);
      assert.equal('token' in bypassReg.payload, false, 'Origin deve forçar HttpOnly no register mesmo com X-Auth-Mode: bearer');
      assert.match(bypassReg.headers.get('set-cookie') ?? '', /HttpOnly; SameSite=Strict/);

      // Login nativo (sem Origin nem X-Auth-Mode: cookie) retorna token Bearer no JSON
      const nativeLogin = await jsonRequest(inviteApp.baseUrl, '/api/auth/login', {
        method: 'POST',
        body: { email: 'web-invite@example.com', password: 'Password123', devicePlatform: 'macos' },
      });
      assert.equal(nativeLogin.status, 200);
      assert.ok(nativeLogin.payload.token);
      assert.equal(nativeLogin.headers.get('set-cookie'), null);
    } finally {
      await inviteApp.close();
    }
  });

  test('isolamento multi-tenant impede leitura, overwrite e revogação entre contas', async () => {
    const regA = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Usuario A', email: 'usera@example.com', password: 'PasswordA123' },
    });
    const regB = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Usuario B', email: 'userb@example.com', password: 'PasswordB123' },
    });
    const tokenA = regA.payload.token;
    const tokenB = regB.payload.token;
    const sessionIdA = regA.payload.session.id;

    const vocabIdA = randomUUID();
    const transIdA = randomUUID();
    const promptIdA = randomUUID();

    const pushA = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token: tokenA,
      body: {
        vocabulary: [{
          id: vocabIdA,
          term: 'zspeak',
          aliases: ['z peak'],
          weight: 12,
          context: 'global',
          isEnabled: true,
          updatedAt: '2026-11-30T10:00:00.000Z',
        }],
        transcriptions: [{
          id: transIdA,
          text: 'Segredo exclusivo do usuário A',
          recordedAt: '2026-11-30T10:01:00.000Z',
          modelName: 'Parakeet Ultra',
          durationSeconds: 3.4,
          origin: 'local',
          updatedAt: '2026-11-30T10:01:00.000Z',
        }],
        correctionPrompts: [{
          id: promptIdA,
          name: 'Prompt A',
          systemPrompt: 'Instrucao A',
          isActive: true,
          updatedAt: '2026-11-30T10:02:00.000Z',
        }],
        preferences: {
          values: { pasteMode: 'instant' },
          updatedAt: '2026-11-30T10:02:00.000Z',
        },
      },
    });
    assert.equal(pushA.status, 200);
    assert.equal(pushA.payload.applied.vocabulary, 1);

    // Usuário B não vê nada de A
    const pullB = await jsonRequest(baseUrl, '/api/sync', { token: tokenB });
    assert.equal(pullB.status, 200);
    assert.equal(pullB.payload.vocabulary.length, 0);
    assert.equal(pullB.payload.transcriptions.length, 0);
    assert.equal(pullB.payload.correctionPrompts.length, 0);
    assert.equal(pullB.payload.preferences, null);

    // Usuário B tenta sobrescrever e deletar usando os UUIDs exatos de A e vincular sourceRecordId de A
    const attackB = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token: tokenB,
      body: {
        vocabulary: [{
          id: vocabIdA,
          term: 'HACKEADO',
          aliases: [],
          isEnabled: false,
          updatedAt: '2026-12-31T00:00:00.000Z',
          deletedAt: '2026-12-31T00:00:00.000Z',
        }],
        transcriptions: [
          {
            id: transIdA,
            text: 'Alterado por B',
            recordedAt: '2026-12-31T00:00:00.000Z',
            modelName: 'Fake',
            updatedAt: '2026-12-31T00:00:00.000Z',
          },
          {
            id: randomUUID(),
            sourceRecordId: transIdA,
            text: 'Transcricao propria de B',
            recordedAt: '2026-11-30T11:00:00.000Z',
            modelName: 'Parakeet Ultra',
            updatedAt: '2026-11-30T11:00:00.000Z',
          },
        ],
        correctionPrompts: [{
          id: promptIdA,
          name: 'Prompt B fake',
          systemPrompt: 'hack',
          isActive: false,
          updatedAt: '2026-12-31T00:00:00.000Z',
        }],
      },
    });
    assert.equal(attackB.status, 200);
    assert.equal(attackB.payload.applied.skippedCrossTenant, 3);
    assert.deepEqual(attackB.payload.outcomes.vocabulary.crossTenant, [vocabIdA]);
    assert.deepEqual(attackB.payload.outcomes.transcriptions.crossTenant, [transIdA]);
    assert.deepEqual(attackB.payload.outcomes.correctionPrompts.crossTenant, [promptIdA]);

    // Usuário B tenta revogar sessão de A
    const revokeAttack = await jsonRequest(baseUrl, `/api/auth/sessions/${sessionIdA}`, {
      method: 'DELETE',
      token: tokenB,
    });
    assert.equal(revokeAttack.status, 404);

    // Usuário A continua intacto
    const pullA = await jsonRequest(baseUrl, '/api/sync', { token: tokenA });
    assert.equal(pullA.payload.vocabulary.length, 1);
    assert.equal(pullA.payload.vocabulary[0].term, 'zspeak');
    assert.equal(pullA.payload.vocabulary[0].deletedAt, null);
    assert.equal(pullA.payload.transcriptions.length, 1);
    assert.equal(pullA.payload.transcriptions[0].text, 'Segredo exclusivo do usuário A');
    assert.equal(pullA.payload.correctionPrompts[0].name, 'Prompt A');

    // Transcrição própria de B não herda sourceRecordId de A
    const pullBAfter = await jsonRequest(baseUrl, '/api/sync', { token: tokenB });
    assert.equal(pullBAfter.payload.transcriptions.length, 1);
    assert.equal(pullBAfter.payload.transcriptions[0].sourceRecordId, null);
  });

  test('server_synced_at captura ditado offline/clock skew e merge de aliases com updatedAt antigo', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Offline Skew User', email: 'offline-skew@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const k8sId = randomUUID();
    await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [{
          id: k8sId,
          term: 'Kubernetes',
          aliases: ['cubernetes'],
          weight: 12,
          context: 'dev',
          isEnabled: true,
          updatedAt: '2026-12-01T12:00:00.000Z',
        }],
      },
    });

    // Dispositivo A faz pull e guarda tanto serverTime (legado) quanto nextCursor (novo)
    const pullBefore = await jsonRequest(baseUrl, '/api/sync', { token });
    assert.equal(pullBefore.status, 200);
    assert.equal(pullBefore.payload.vocabulary.length, 1);
    assert.ok(pullBefore.payload.nextCursor);
    assert.equal(pullBefore.payload.hasMore, false);
    const legacySince = pullBefore.payload.serverTime;
    const cursorBefore = pullBefore.payload.nextCursor;

    // Dispositivo B estava offline com relógio atrasado (2025!) e envia ditado + prompt + preferência + merge de alias com updatedAt mais antigo
    const offlineTransId = randomUUID();
    const offlinePromptId = randomUUID();
    const collisionVocabId = randomUUID();
    const ancientDate = '2025-01-15T08:00:00.000Z';

    const offlinePush = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [{
          id: collisionVocabId,
          term: 'kubernetes',
          aliases: ['k8s', 'qubernetes'],
          weight: 5,
          context: 'global',
          isEnabled: false,
          updatedAt: ancientDate, // mais antigo que 2026-12-01!
        }],
        transcriptions: [{
          id: offlineTransId,
          text: 'Ditado feito offline em voo',
          recordedAt: ancientDate,
          modelName: 'Parakeet Ultra',
          origin: 'mobile',
          updatedAt: ancientDate,
        }],
        correctionPrompts: [{
          id: offlinePromptId,
          name: 'Prompt Offline',
          systemPrompt: 'Corrigir texto offline',
          isActive: false,
          updatedAt: ancientDate,
        }],
        preferences: {
          values: { offlineMode: true },
          updatedAt: ancientDate,
        },
      },
    });
    assert.equal(offlinePush.status, 200);
    assert.equal(offlinePush.payload.rekeyedVocabularyIds[collisionVocabId], k8sId);

    // 1) Pull por ?since=<legacySince> DEVE receber TODOS os 4 itens (filtrando por server_synced_at!)
    const deltaBySince = await jsonRequest(baseUrl, `/api/sync?since=${encodeURIComponent(legacySince)}`, { token });
    assert.equal(deltaBySince.status, 200);
    assert.equal(deltaBySince.payload.transcriptions.length, 1);
    assert.equal(deltaBySince.payload.transcriptions[0].id, offlineTransId);
    assert.equal(deltaBySince.payload.transcriptions[0].updatedAt, ancientDate); // preservou LWW!
    assert.equal(deltaBySince.payload.correctionPrompts.length, 1);
    assert.equal(deltaBySince.payload.correctionPrompts[0].id, offlinePromptId);
    assert.equal(deltaBySince.payload.preferences?.values?.offlineMode, true);
    assert.equal(deltaBySince.payload.vocabulary.length, 1);
    assert.equal(deltaBySince.payload.vocabulary[0].id, k8sId);
    assert.deepEqual(deltaBySince.payload.vocabulary[0].aliases.sort(), ['cubernetes', 'k8s', 'qubernetes']);
    // Metadados LWW do termo canônico (mais novo) foram preservados apesar do merge de aliases!
    assert.equal(deltaBySince.payload.vocabulary[0].term, 'Kubernetes');
    assert.equal(deltaBySince.payload.vocabulary[0].context, 'dev');
    assert.equal(deltaBySince.payload.vocabulary[0].isEnabled, true);
    assert.equal(deltaBySince.payload.vocabulary[0].updatedAt, '2026-12-01T12:00:00.000Z');

    // 2) Pull por ?cursor=<cursorBefore> também DEVE receber exatamente os mesmos 4 itens
    const deltaByCursor = await jsonRequest(baseUrl, `/api/sync?cursor=${encodeURIComponent(cursorBefore)}`, { token });
    assert.equal(deltaByCursor.status, 200);
    assert.equal(deltaByCursor.payload.vocabulary.length, 1);
    assert.equal(deltaByCursor.payload.transcriptions.length, 1);
    assert.equal(deltaByCursor.payload.correctionPrompts.length, 1);
    assert.equal(deltaByCursor.payload.preferences?.values?.offlineMode, true);

    // 3) Escrita obsoleta (mesmo UUID, updatedAt mais antigo) é rejeitada e não gera novo delta
    const stalePush = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [{
          id: k8sId,
          term: 'Kubernetes STALE',
          aliases: ['lixo'],
          isEnabled: false,
          updatedAt: '2026-11-01T00:00:00.000Z',
        }],
      },
    });
    assert.equal(stalePush.status, 200);
    assert.equal(stalePush.payload.applied.vocabulary, 0);
    assert.deepEqual(stalePush.payload.outcomes.vocabulary.stale, [k8sId]);
    assert.deepEqual(stalePush.payload.outcomes.vocabulary.applied, []);

    const deltaAfterStale = await jsonRequest(
      baseUrl,
      `/api/sync?cursor=${encodeURIComponent(deltaByCursor.payload.nextCursor)}`,
      { token },
    );
    assert.equal(deltaAfterStale.status, 200);
    assert.equal(deltaAfterStale.payload.vocabulary.length, 0);
    assert.equal(deltaAfterStale.payload.transcriptions.length, 0);
    assert.equal(deltaAfterStale.payload.correctionPrompts.length, 0);
    assert.equal(deltaAfterStale.payload.preferences, null);
  });

  test('SC-5: outcomes por ID (applied/stale/skipped) e soft-delete de existingById no rekey', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'SC5 User', email: 'sc5@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const alphaId = randomUUID();
    const betaId = randomUUID();
    const transId = randomUUID();
    const promptId = randomUUID();
    const emptyVocabId = randomUUID();
    const t1 = '2026-12-01T10:00:00.000Z';
    const t2 = '2026-12-01T11:00:00.000Z';
    const t0 = '2026-11-30T09:00:00.000Z';

    const seed = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [
          { id: alphaId, term: 'Alpha', aliases: ['alfa'], updatedAt: t1 },
          { id: betaId, term: 'Beta', aliases: ['b'], updatedAt: t1 },
        ],
        transcriptions: [
          { id: transId, text: 'Texto mais novo', recordedAt: t1, modelName: 'Parakeet Ultra', updatedAt: t1 },
        ],
        correctionPrompts: [
          { id: promptId, name: 'Prompt', systemPrompt: 'Novo', isActive: true, updatedAt: t1 },
        ],
        preferences: { values: { pasteMode: 'instant' }, updatedAt: t1 },
      },
    });
    assert.equal(seed.status, 200);
    assert.equal(seed.payload.applied.vocabulary, 2);
    assert.equal(seed.payload.applied.preferences, true);
    assert.deepEqual(seed.payload.outcomes.vocabulary.applied.sort(), [alphaId, betaId].sort());
    assert.deepEqual(seed.payload.outcomes.transcriptions.applied, [transId]);
    assert.deepEqual(seed.payload.outcomes.correctionPrompts.applied, [promptId]);
    assert.equal(seed.payload.outcomes.preferences, 'applied');

    const pullCursor = (await jsonRequest(baseUrl, '/api/sync', { token })).payload.nextCursor;

    // Rename alphaId -> "beta" colide com betaId: deve mesclar em betaId e dar soft-delete em alphaId.
    // No mesmo batch: stale em trans/prompt/prefs e skipped em vocab vazio sem deletedAt.
    const mixed = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [
          { id: alphaId, term: 'beta', aliases: ['betinha'], updatedAt: t2 },
          { id: emptyVocabId, term: '   ', updatedAt: t2 },
        ],
        transcriptions: [
          { id: transId, text: 'Texto stale', recordedAt: t0, modelName: 'Parakeet Ultra', updatedAt: t0 },
        ],
        correctionPrompts: [
          { id: promptId, name: 'Prompt', systemPrompt: 'Velho', isActive: false, updatedAt: t0 },
        ],
        preferences: { values: { pasteMode: 'clipboard' }, updatedAt: t0 },
      },
    });
    assert.equal(mixed.status, 200);
    assert.equal(mixed.payload.applied.vocabulary, 1);
    assert.equal(mixed.payload.applied.transcriptions, 0);
    assert.equal(mixed.payload.applied.correctionPrompts, 0);
    assert.equal(mixed.payload.applied.preferences, false);
    assert.equal(mixed.payload.rekeyedVocabularyIds[alphaId], betaId);
    assert.deepEqual(mixed.payload.outcomes.vocabulary.rekeyed, { [alphaId]: betaId });
    assert.deepEqual(mixed.payload.outcomes.vocabulary.applied, [alphaId]);
    assert.deepEqual(mixed.payload.outcomes.vocabulary.skipped, [emptyVocabId]);
    assert.deepEqual(mixed.payload.outcomes.transcriptions.stale, [transId]);
    assert.deepEqual(mixed.payload.outcomes.correctionPrompts.stale, [promptId]);
    assert.equal(mixed.payload.outcomes.preferences, 'stale');

    // Próximo pull traz betaId mesclado E tombstone de alphaId (zero duplicata ativa).
    const delta = await jsonRequest(baseUrl, `/api/sync?cursor=${encodeURIComponent(pullCursor)}`, { token });
    assert.equal(delta.status, 200);
    const betaRow = delta.payload.vocabulary.find((v) => v.id === betaId);
    const alphaRow = delta.payload.vocabulary.find((v) => v.id === alphaId);
    assert.ok(betaRow, 'betaId deveria aparecer no delta');
    assert.equal(betaRow.deletedAt, null);
    assert.deepEqual(betaRow.aliases.sort(), ['b', 'betinha']);
    assert.ok(alphaRow, 'alphaId tombstone deveria aparecer no delta');
    assert.ok(alphaRow.deletedAt, 'alphaId deveria receber soft-delete após rekey');

    // Rename stale de um terceiro termo NÃO deve dar soft-delete em registro mais novo.
    const gammaId = randomUUID();
    await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: { vocabulary: [{ id: gammaId, term: 'Gamma', aliases: ['g'], updatedAt: t2 }] },
    });
    const staleRekey = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: { vocabulary: [{ id: gammaId, term: 'beta', aliases: ['via-stale'], updatedAt: t0 }] },
    });
    assert.equal(staleRekey.status, 200);
    const gammaCheck = await pool.query(`SELECT deleted_at FROM vocabulary_entries WHERE id = $1`, [gammaId]);
    assert.equal(gammaCheck.rows[0].deleted_at, null);
  });

  test('paginação determinística em GET /api/sync com limit, nextCursor e hasMore', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Paging User', email: 'paging@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const vocabIds = [randomUUID(), randomUUID(), randomUUID()];
    const promptIds = [randomUUID(), randomUUID()];
    const transIds = Array.from({ length: 5 }, () => randomUUID());

    const push = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: vocabIds.map((id, i) => ({
          id,
          term: `Termo-${i}`,
          aliases: [`alias-${i}`],
          updatedAt: '2026-12-01T10:00:00.000Z',
        })),
        correctionPrompts: promptIds.map((id, i) => ({
          id,
          name: `Prompt-${i}`,
          systemPrompt: `Sistema ${i}`,
          updatedAt: '2026-12-01T10:00:00.000Z',
        })),
        transcriptions: transIds.map((id, i) => ({
          id,
          text: `Transcrição paginada ${i}`,
          recordedAt: `2026-12-01T10:0${i}:00.000Z`,
          modelName: 'Parakeet Ultra',
          updatedAt: `2026-12-01T10:0${i}:00.000Z`,
        })),
        preferences: {
          values: { theme: 'dark' },
          updatedAt: '2026-12-01T10:10:00.000Z',
        },
      },
    });
    assert.equal(push.status, 200);

    // Pagina com limit=3 (inclusive na fronteira exata de 3 vocabs -> deve sinalizar hasMore=true!)
    const collectedVocab = [];
    const collectedPrompts = [];
    const collectedTrans = [];
    let collectedPrefsCount = 0;
    let cursor = null;
    let pages = 0;

    while (true) {
      const qs = cursor ? `?cursor=${encodeURIComponent(cursor)}&limit=3` : '?limit=3';
      const page = await jsonRequest(baseUrl, `/api/sync${qs}`, { token });
      assert.equal(page.status, 200);
      pages += 1;
      assert.ok(pages <= 10, 'Loop infinito detectado na paginação');

      const pageItems = page.payload.vocabulary.length
        + page.payload.correctionPrompts.length
        + page.payload.transcriptions.length;
      assert.ok(pageItems <= 3, `Página retornou ${pageItems} > limit=3`);
      assert.ok(page.payload.nextCursor);

      collectedVocab.push(...page.payload.vocabulary.map((x) => x.id));
      collectedPrompts.push(...page.payload.correctionPrompts.map((x) => x.id));
      collectedTrans.push(...page.payload.transcriptions.map((x) => x.id));
      if (page.payload.preferences) collectedPrefsCount += 1;

      cursor = page.payload.nextCursor;
      if (!page.payload.hasMore) break;
    }

    assert.equal(pages, 4); // 3 + 3 + 3 + 1 = 10 itens
    assert.equal(collectedVocab.length, 3);
    assert.equal(new Set(collectedVocab).size, 3);
    assert.equal(collectedPrompts.length, 2);
    assert.equal(new Set(collectedPrompts).size, 2);
    assert.equal(collectedTrans.length, 5);
    assert.equal(new Set(collectedTrans).size, 5);
    assert.equal(collectedPrefsCount, 1);

    // Próximo pull usando o cursor final vem vazio e sem hasMore
    const emptyNext = await jsonRequest(baseUrl, `/api/sync?cursor=${encodeURIComponent(cursor)}&limit=3`, { token });
    assert.equal(emptyNext.status, 200);
    assert.equal(emptyNext.payload.hasMore, false);
    assert.equal(emptyNext.payload.vocabulary.length, 0);
    assert.equal(emptyNext.payload.correctionPrompts.length, 0);
    assert.equal(emptyNext.payload.transcriptions.length, 0);
    assert.equal(emptyNext.payload.preferences, null);

    // Exact-fit sem sobra (limit=10 para 10 itens) não deve gerar página extra vazia
    const singlePage = await jsonRequest(baseUrl, '/api/sync?limit=10', { token });
    assert.equal(singlePage.status, 200);
    assert.equal(singlePage.payload.hasMore, false);

    // Validação de parâmetros inválidos e clamp de limit > 500
    assert.equal((await jsonRequest(baseUrl, '/api/sync?limit=0', { token })).status, 422);
    assert.equal((await jsonRequest(baseUrl, '/api/sync?limit=abc', { token })).status, 422);
    assert.equal((await jsonRequest(baseUrl, '/api/sync?cursor=v1.invalido', { token })).status, 422);
    assert.equal((await jsonRequest(baseUrl, '/api/sync?since=data-invalida', { token })).status, 422);
    assert.equal((await jsonRequest(baseUrl, '/api/sync?limit=999', { token })).status, 200);
  });

  test('compactação de tombstones remove apenas deletados há mais de 30 dias', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Tombstone User', email: 'tombstones@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const oldVocabId = randomUUID();
    const recentVocabId = randomUUID();
    const activeVocabId = randomUUID();
    const oldTransParentId = randomUUID();
    const childTransId = randomUUID();
    const recentTransId = randomUUID();
    const oldPromptId = randomUUID();
    const recentPromptId = randomUUID();

    const nowIso = new Date().toISOString();
    const push = await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [
          { id: oldVocabId, term: 'OldDeleted', updatedAt: nowIso, deletedAt: nowIso },
          { id: recentVocabId, term: 'RecentDeleted', updatedAt: nowIso, deletedAt: nowIso },
          { id: activeVocabId, term: 'ActiveTerm', updatedAt: nowIso },
        ],
        transcriptions: [
          { id: oldTransParentId, text: 'Pai antigo', recordedAt: nowIso, modelName: 'Parakeet Ultra', updatedAt: nowIso, deletedAt: nowIso },
          { id: childTransId, sourceRecordId: oldTransParentId, text: 'Filho ativo', recordedAt: nowIso, modelName: 'Parakeet Ultra', updatedAt: nowIso },
          { id: recentTransId, text: 'Recente deletado', recordedAt: nowIso, modelName: 'Parakeet Ultra', updatedAt: nowIso, deletedAt: nowIso },
        ],
        correctionPrompts: [
          { id: oldPromptId, name: 'OldPrompt', systemPrompt: 'x', updatedAt: nowIso, deletedAt: nowIso },
          { id: recentPromptId, name: 'RecentPrompt', systemPrompt: 'y', updatedAt: nowIso, deletedAt: nowIso },
        ],
      },
    });
    assert.equal(push.status, 200);

    // Retroage deleted_at em 35 dias nos antigos e 5 dias nos recentes
    await pool.query(
      `UPDATE vocabulary_entries SET deleted_at = now() - interval '35 days' WHERE id = $1`,
      [oldVocabId],
    );
    await pool.query(
      `UPDATE vocabulary_entries SET deleted_at = now() - interval '5 days' WHERE id = $1`,
      [recentVocabId],
    );
    await pool.query(
      `UPDATE transcriptions SET deleted_at = now() - interval '35 days' WHERE id = $1`,
      [oldTransParentId],
    );
    await pool.query(
      `UPDATE transcriptions SET deleted_at = now() - interval '5 days' WHERE id = $1`,
      [recentTransId],
    );
    await pool.query(
      `UPDATE correction_prompts SET deleted_at = now() - interval '35 days' WHERE id = $1`,
      [oldPromptId],
    );
    await pool.query(
      `UPDATE correction_prompts SET deleted_at = now() - interval '5 days' WHERE id = $1`,
      [recentPromptId],
    );

    const compacted = await repo.compactDeletedTombstones({ olderThanDays: 30 });
    assert.equal(compacted.vocabulary, 1);
    assert.equal(compacted.transcriptions, 1);
    assert.equal(compacted.correctionPrompts, 1);
    assert.equal(compacted.total, 3);

    const pullAfter = await jsonRequest(baseUrl, '/api/sync', { token });
    assert.deepEqual(
      pullAfter.payload.vocabulary.map((v) => v.id).sort(),
      [activeVocabId, recentVocabId].sort(),
    );
    assert.deepEqual(
      pullAfter.payload.transcriptions.map((t) => t.id).sort(),
      [childTransId, recentTransId].sort(),
    );
    // FK ON DELETE SET NULL preservou o filho ativo desvinculando o pai purgado
    const child = pullAfter.payload.transcriptions.find((t) => t.id === childTransId);
    assert.equal(child.sourceRecordId, null);
    assert.deepEqual(
      pullAfter.payload.correctionPrompts.map((p) => p.id),
      [recentPromptId],
    );
  });

  test('sync incremental com tombstone e OTA autenticado', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Sync User', email: 'sync@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const id1 = randomUUID();
    await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [{
          id: id1,
          term: 'Docker',
          aliases: ['doquer'],
          weight: 12,
          context: 'dev',
          isEnabled: true,
          updatedAt: '2026-11-30T10:00:00.000Z',
        }],
      },
    });

    const pull1 = await jsonRequest(baseUrl, '/api/sync', { token });
    const sinceCursor = pull1.payload.nextCursor;

    await jsonRequest(baseUrl, '/api/sync/push', {
      method: 'POST',
      token,
      body: {
        vocabulary: [{
          id: id1,
          term: 'Docker',
          aliases: ['doquer'],
          isEnabled: true,
          updatedAt: '2026-11-30T10:05:00.000Z',
          deletedAt: '2026-11-30T10:05:00.000Z',
        }],
      },
    });

    const pullDelta = await jsonRequest(baseUrl, `/api/sync?since=${encodeURIComponent(sinceCursor)}`, { token });
    assert.equal(pullDelta.payload.vocabulary.length, 1);
    assert.ok(pullDelta.payload.vocabulary[0].deletedAt);

    // OTA sem auth = 401; com Bearer = 200
    const otaUnauth = await jsonRequest(baseUrl, '/api/ota/latest');
    assert.equal(otaUnauth.status, 401);
    const otaAuth = await jsonRequest(baseUrl, '/api/ota/latest', { token });
    assert.equal(otaAuth.status, 200);
    assert.equal(otaAuth.payload.version, '1.0.103');
  });

  test('pushes concorrentes da mesma conta são serializados sem perda no sync incremental', async () => {
    const reg = await jsonRequest(baseUrl, '/api/auth/register', {
      method: 'POST',
      body: { name: 'Concurrent Sync User', email: 'concurrent@example.com', password: 'Password123' },
    });
    const token = reg.payload.token;

    const batchCount = 8;
    const expectedIds = Array.from({ length: batchCount }, () => randomUUID());
    const intermediateCursors = [];

    // Dispara 8 pushes concorrentes (Mac + iPhone + Windows simultâneos) intercalados com pulls
    await Promise.all([
      ...expectedIds.map((id, idx) => jsonRequest(baseUrl, '/api/sync/push', {
        method: 'POST',
        token,
        body: {
          transcriptions: [{
            id,
            text: `Ditado concorrente ${idx}`,
            recordedAt: '2026-12-01T10:00:00.000Z',
            modelName: 'Parakeet Ultra',
            updatedAt: '2026-12-01T10:00:00.000Z',
          }],
        },
      }).then((res) => {
        assert.equal(res.status, 200);
        assert.equal(res.payload.applied.transcriptions, 1);
      })),
      ...Array.from({ length: 4 }, async () => {
        const snap = await jsonRequest(baseUrl, '/api/sync?limit=2', { token });
        assert.equal(snap.status, 200);
        intermediateCursors.push({
          seen: snap.payload.transcriptions.map((t) => t.id),
          cursor: snap.payload.nextCursor,
        });
      }),
    ]);

    // A partir de QUALQUER pull intermediário capturado durante a concorrência, drenar o cursor entrega 100% dos 8 itens sem perda nem duplicidade
    for (const snap of intermediateCursors) {
      const collected = [...snap.seen];
      let cursor = snap.cursor;
      let guard = 0;
      while (true) {
        guard += 1;
        assert.ok(guard <= 20, 'Loop infinito drenando cursor concorrente');
        const page = await jsonRequest(
          baseUrl,
          `/api/sync?cursor=${encodeURIComponent(cursor)}&limit=3`,
          { token },
        );
        assert.equal(page.status, 200);
        collected.push(...page.payload.transcriptions.map((t) => t.id));
        cursor = page.payload.nextCursor;
        if (!page.payload.hasMore) break;
      }
      assert.equal(collected.length, expectedIds.length);
      assert.deepEqual([...new Set(collected)].sort(), [...expectedIds].sort());
    }
  });
});
