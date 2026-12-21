import { createHash, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';
import { constants as fsConstants } from 'node:fs';
import { lstat, open } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { hashPassword, verifyPassword } from './password.js';
import { FixedWindowRateLimiter } from './rate-limiter.js';
import { JsonStore, normalizeEmail } from './store.js';

const DEFAULT_SESSION_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const MAX_BODY_BYTES = 16 * 1024;
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const ARTIFACT_PATTERN = /^[a-z0-9][a-z0-9._-]{0,63}$/;
const SERVER_DIRECTORY = path.dirname(fileURLToPath(import.meta.url));

function parseBooleanEnv(value, fallback = false) {
  if (typeof value === 'boolean') return value;
  if (typeof value !== 'string') return fallback;
  const normalized = value.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1' || normalized === 'yes') return true;
  if (normalized === 'false' || normalized === '0' || normalized === 'no') return false;
  return fallback;
}

function constantTimeStringEquals(actual, expected) {
  if (typeof actual !== 'string' || typeof expected !== 'string') return false;
  const actualHash = createHash('sha256').update(actual, 'utf8').digest();
  const expectedHash = createHash('sha256').update(expected, 'utf8').digest();
  return timingSafeEqual(actualHash, expectedHash);
}

function sendJson(response, status, payload, headers = {}) {
  const normalizedPayload = payload?.error && !payload.message
    ? { ...payload, message: payload.error }
    : payload;
  const body = JSON.stringify(normalizedPayload);
  response.writeHead(status, {
    'Content-Type': 'application/json; charset=utf-8',
    'Content-Length': Buffer.byteLength(body),
    'Cache-Control': 'no-store',
    ...headers,
  });
  response.end(body);
}

function safeUser(user) {
  return {
    id: user.id,
    email: user.email,
    name: user.name,
    entitlements: Array.isArray(user.entitlements) ? user.entitlements : [],
    createdAt: user.createdAt,
  };
}

function parseCookies(rawCookie = '') {
  const cookies = {};
  for (const part of rawCookie.split(';')) {
    const separator = part.indexOf('=');
    if (separator === -1) continue;
    const key = part.slice(0, separator).trim();
    const value = part.slice(separator + 1).trim();
    try {
      cookies[key] = decodeURIComponent(value);
    } catch {
      // Cookie malformado é ignorado.
    }
  }
  return cookies;
}

function requestOrigin(request, trustProxy) {
  const forwardedProto = trustProxy ? request.headers['x-forwarded-proto'] : undefined;
  const protocol = forwardedProto === 'https' ? 'https' : request.socket.encrypted ? 'https' : 'http';
  return `${protocol}://${request.headers.host}`;
}

function isSameOrigin(request, trustProxy) {
  const origin = request.headers.origin;
  if (!origin) return false;
  try {
    return new URL(origin).origin === new URL(requestOrigin(request, trustProxy)).origin;
  } catch {
    return false;
  }
}

async function readJson(request) {
  if (!request.headers['content-type']?.toLowerCase().startsWith('application/json')) {
    const error = new Error('Content-Type deve ser application/json');
    error.status = 415;
    throw error;
  }

  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > MAX_BODY_BYTES) {
      const error = new Error('Corpo da requisição excede o limite');
      error.status = 413;
      throw error;
    }
    chunks.push(chunk);
  }

  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    const error = new Error('JSON inválido');
    error.status = 400;
    throw error;
  }
}

// Política de senha unificada com o backend cloud/ (>=8 caracteres, letras e números).
export function validatePasswordStrength(password) {
  if (typeof password !== 'string' || password.length < 8 || password.length > 128) {
    return 'Use uma senha entre 8 e 128 caracteres';
  }
  if (!/[a-zA-Z]/.test(password) || !/\d/.test(password)) {
    return 'A senha deve conter letras e números';
  }
  return null;
}

function validateRegistration(input) {
  const name = typeof input?.name === 'string' ? input.name.trim() : '';
  const email = typeof input?.email === 'string' ? normalizeEmail(input.email) : '';
  const password = typeof input?.password === 'string' ? input.password : '';
  const errors = {};

  if (name.length < 2 || name.length > 80) errors.name = 'Informe um nome entre 2 e 80 caracteres';
  if (email.length > 254 || !EMAIL_PATTERN.test(email)) errors.email = 'Informe um e-mail válido';
  const passwordError = validatePasswordStrength(password);
  if (passwordError) errors.password = passwordError;

  return { valid: Object.keys(errors).length === 0, errors, value: { name, email, password } };
}

function validateLogin(input) {
  const email = typeof input?.email === 'string' ? normalizeEmail(input.email) : '';
  const password = typeof input?.password === 'string' ? input.password : '';
  return {
    valid: email.length <= 254 && EMAIL_PATTERN.test(email) && password.length >= 1 && password.length <= 128,
    value: { email, password },
  };
}

function clientAddress(request, trustProxy) {
  if (trustProxy) {
    const forwarded = request.headers['x-forwarded-for'];
    if (typeof forwarded === 'string' && forwarded.trim()) {
      return forwarded.split(',')[0].trim();
    }
  }
  return request.socket.remoteAddress || 'unknown';
}

function safeDownloadUrl(value) {
  if (typeof value !== 'string' || value.length > 2048) return null;
  if (value.startsWith('/api/downloads/')) return value;
  try {
    const url = new URL(value);
    return url.protocol === 'https:' ? url.href : null;
  } catch {
    return null;
  }
}

function normalizeCloudApiUrl(raw) {
  if (typeof raw !== 'string' || !raw.trim()) return null;
  const parsed = new URL(raw.trim());
  if (!['http:', 'https:'].includes(parsed.protocol)) {
    throw new Error(`CLOUD_API_URL inválida: ${raw}`);
  }
  return parsed.href.replace(/\/+$/, '');
}

function extractSetCookieHeaders(upstreamHeaders) {
  if (typeof upstreamHeaders.getSetCookie === 'function') {
    const list = upstreamHeaders.getSetCookie();
    if (list.length > 0) return list;
  }
  const single = upstreamHeaders.get('set-cookie');
  return single ? [single] : [];
}

function rewriteCookieHeaderIfNeeded(rawSetCookie, { cookieName, production }) {
  const separator = rawSetCookie.indexOf('=');
  if (separator === -1) return rawSetCookie;
  const semi = rawSetCookie.indexOf(';');
  const value = semi === -1 ? rawSetCookie.slice(separator + 1) : rawSetCookie.slice(separator + 1, semi);
  const rest = semi === -1 ? '' : rawSetCookie.slice(semi);

  let updated = `${cookieName}=${value}${rest}`;
  if (production && !/;\s*Secure\b/i.test(updated)) {
    updated = `${updated}; Secure`;
  } else if (!production && /;\s*Secure\b/i.test(updated)) {
    updated = updated.replace(/;\s*Secure\b/ig, '');
  }
  return updated;
}

function extractUpstreamCookieValue(rawCookieHeader, siteCookieName) {
  const parsed = parseCookies(rawCookieHeader);
  return parsed[siteCookieName] ?? parsed['__Host-zspeak_session'] ?? parsed.zspeak_session ?? null;
}

function cloudUnavailableError() {
  const error = new Error('Serviço Cloud indisponível');
  error.status = 503;
  error.code = 'CLOUD_UNAVAILABLE';
  return error;
}

async function createPostgresBackend(databaseUrl) {
  // Carrega o mesmo repositório PostgreSQL do módulo cloud/ sem duplicar schema nem banco paralelo.
  const dbModule = await import('../../cloud/src/db.js');
  const repoModule = await import('../../cloud/src/repository.js');
  const pool = dbModule.createPool(databaseUrl);
  await dbModule.runMigrations(pool);
  return {
    pool,
    repo: new repoModule.CloudRepository(pool),
  };
}

export async function createApp(options = {}) {
  const cloudApiUrl = normalizeCloudApiUrl(
    options.cloudApiUrl !== undefined
      ? options.cloudApiUrl
      : (process.env.CLOUD_API_URL ?? process.env.ZSPEAK_CLOUD_API_URL ?? null),
  );
  const databaseUrl = options.databaseUrl !== undefined
    ? options.databaseUrl
    : (!cloudApiUrl ? (process.env.DATABASE_URL ?? null) : null);

  const downloadDirectory = path.resolve(options.downloadDirectory ?? path.resolve(SERVER_DIRECTORY, '../downloads'));
  const rateLimiter = options.rateLimiter ?? new FixedWindowRateLimiter(options.rateLimit);
  const loginIpRateLimiter = options.loginIpRateLimiter
    ?? options.rateLimiter
    ?? new FixedWindowRateLimiter(options.loginIpRateLimit ?? options.rateLimit);
  const loginEmailRateLimiter = options.loginEmailRateLimiter
    ?? options.rateLimiter
    ?? new FixedWindowRateLimiter(options.loginEmailRateLimit ?? options.rateLimit);
  const sessionTtlMs = options.sessionTtlMs ?? DEFAULT_SESSION_TTL_MS;
  const production = options.production ?? process.env.NODE_ENV === 'production';
  const trustProxy = options.trustProxy ?? process.env.TRUST_PROXY === 'true';
  const cloudTimeoutMs = Number.isInteger(options.cloudTimeoutMs) && options.cloudTimeoutMs > 0
    ? options.cloudTimeoutMs
    : 10_000;
  const cookieName = production ? '__Host-zspeak_session' : 'zspeak_session';

  const allowPublicRegistration = options.allowPublicRegistration
    ?? parseBooleanEnv(process.env.ZSPEAK_ALLOW_PUBLIC_REGISTRATION, false);
  const rawInviteCode = options.registerInviteCode !== undefined
    ? options.registerInviteCode
    : process.env.ZSPEAK_REGISTER_INVITE_CODE;
  const registerInviteCode = typeof rawInviteCode === 'string' && rawInviteCode.trim().length > 0
    ? rawInviteCode.trim()
    : null;
  const registrationMode = allowPublicRegistration
    ? 'open'
    : (registerInviteCode ? 'invite_only' : 'closed');

  let authBackend = 'local-json';
  let store = null;
  let pgPool = null;
  let cloudRepo = null;
  let cloudOrigin = null;

  if (cloudApiUrl) {
    authBackend = 'cloud-http';
    cloudOrigin = new URL(cloudApiUrl).origin;
  } else if (databaseUrl) {
    authBackend = 'cloud-postgres';
    const pg = await createPostgresBackend(databaseUrl);
    pgPool = pg.pool;
    cloudRepo = pg.repo;
  } else {
    const dataFile = options.dataFile ?? path.resolve(SERVER_DIRECTORY, '../data/zspeak.json');
    store = options.store ?? await new JsonStore(dataFile).init();
  }

  const configuredDownloads = options.downloads ?? {
    macos: process.env.ZSPEAK_MACOS_DOWNLOAD_URL,
    windows: process.env.ZSPEAK_WINDOWS_DOWNLOAD_URL,
  };
  const platforms = [
    { id: 'macos', name: 'macOS', url: safeDownloadUrl(configuredDownloads.macos) },
    { id: 'windows', name: 'Windows', url: safeDownloadUrl(configuredDownloads.windows) },
  ].map((platform) => ({
    ...platform,
    statusLabel: platform.url ? 'Download disponível' : 'Publicação em preparação',
  }));

  // Evita revelar por tempo de resposta se um e-mail existe (modos local-json e cloud-postgres).
  const dummyPasswordHash = authBackend === 'cloud-http'
    ? null
    : await hashPassword('DummyPassword-Only-For-Timing-123');

  function sessionCookie(token, maxAgeSeconds) {
    const attributes = [
      `${cookieName}=${encodeURIComponent(token)}`,
      'Path=/',
      'HttpOnly',
      'SameSite=Strict',
      `Max-Age=${maxAgeSeconds}`,
    ];
    if (production) attributes.push('Secure');
    return attributes.join('; ');
  }

  function buildCloudCookieHeader(request) {
    const token = extractUpstreamCookieValue(request.headers.cookie, cookieName);
    if (!token) return null;
    // Envia ambos os nomes possíveis para compatibilidade entre dev e produção atrás de proxy.
    return `zspeak_session=${encodeURIComponent(token)}; __Host-zspeak_session=${encodeURIComponent(token)}`;
  }

  async function fetchCloud(pathname, init = {}) {
    try {
      return await fetch(`${cloudApiUrl}${pathname}`, {
        ...init,
        signal: AbortSignal.timeout(cloudTimeoutMs),
      });
    } catch {
      throw cloudUnavailableError();
    }
  }

  async function proxyToCloud(request, pathname, { method, body = undefined, forwardCookie = false } = {}) {
    const headers = {
      Origin: cloudOrigin,
      'X-Auth-Mode': 'cookie',
      'X-Forwarded-For': clientAddress(request, trustProxy),
    };
    if (body !== undefined) {
      headers['Content-Type'] = 'application/json';
    }
    if (forwardCookie) {
      const cookieHeader = buildCloudCookieHeader(request);
      if (cookieHeader) headers.Cookie = cookieHeader;
    }

    const upstream = await fetchCloud(pathname, {
      method,
      headers,
      body: body !== undefined ? JSON.stringify(body) : undefined,
    });
    const payload = await upstream.json().catch(() => ({}));
    // Garante defesa em profundidade: nunca expor token Bearer no JSON para o navegador.
    if (payload && typeof payload === 'object' && 'token' in payload) {
      delete payload.token;
    }

    const responseHeaders = {};
    const setCookies = extractSetCookieHeaders(upstream.headers);
    if (setCookies.length > 0) {
      responseHeaders['Set-Cookie'] = setCookies.map((raw) =>
        rewriteCookieHeaderIfNeeded(raw, { cookieName, production }),
      );
    }
    const retryAfter = upstream.headers.get('retry-after');
    if (retryAfter) responseHeaders['Retry-After'] = retryAfter;

    return { status: upstream.status, payload, headers: responseHeaders };
  }

  async function authenticatedUser(request) {
    if (authBackend === 'cloud-http') {
      const cookieHeader = buildCloudCookieHeader(request);
      if (!cookieHeader) return null;
      const upstream = await fetchCloud('/api/auth/me', {
        method: 'GET',
        headers: {
          Cookie: cookieHeader,
          'X-Forwarded-For': clientAddress(request, trustProxy),
        },
      });
      if (upstream.status >= 500) {
        throw cloudUnavailableError();
      }
      if (!upstream.ok) return null;
      const payload = await upstream.json().catch(() => null);
      if (!payload?.user) return null;
      return { user: safeUser(payload.user), token: null };
    }

    const token = parseCookies(request.headers.cookie)[cookieName];
    if (!token) return null;

    if (authBackend === 'cloud-postgres') {
      const auth = await cloudRepo.authenticateToken(token);
      if (!auth?.user) return null;
      return { user: safeUser(auth.user), token };
    }

    const session = store.findSession(token);
    if (!session) return null;
    const user = store.findUserById(session.userId);
    if (!user) return null;
    return { user: safeUser(user), token };
  }

  async function issueLocalSession(response, user, status = 200) {
    if (authBackend === 'cloud-postgres') {
      const issued = await cloudRepo.createSession({
        userId: user.id,
        ttlMs: sessionTtlMs,
        devicePlatform: 'web',
      });
      return sendJson(response, status, { ok: true, user: safeUser(user), session: issued.session }, {
        'Set-Cookie': sessionCookie(issued.token, Math.floor(sessionTtlMs / 1000)),
      });
    }

    const session = await store.createSession(user.id, sessionTtlMs);
    return sendJson(response, status, { ok: true, user: safeUser(user) }, {
      'Set-Cookie': sessionCookie(session.token, Math.floor(sessionTtlMs / 1000)),
    });
  }

  const server = createServer(async (request, response) => {
    response.setHeader('X-Content-Type-Options', 'nosniff');
    response.setHeader('X-Frame-Options', 'DENY');
    response.setHeader('Referrer-Policy', 'no-referrer');
    response.setHeader('Cross-Origin-Resource-Policy', 'same-origin');

    try {
      const url = new URL(request.url, requestOrigin(request, trustProxy));
      const method = request.method ?? 'GET';

      if (request.headers.origin && !isSameOrigin(request, trustProxy)) {
        return sendJson(response, 403, { error: 'Origem não permitida' });
      }
      if (['POST', 'PUT', 'PATCH', 'DELETE'].includes(method) && !isSameOrigin(request, trustProxy)) {
        return sendJson(response, 403, { error: 'Verificação CSRF falhou' });
      }

      if (method === 'GET' && url.pathname === '/api/health') {
        if (authBackend === 'cloud-http') {
          try {
            const upstream = await fetchCloud('/api/health');
            if (!upstream.ok) {
              return sendJson(response, 503, { status: 'degraded', authBackend, code: 'CLOUD_UNAVAILABLE', error: 'Serviço Cloud indisponível' });
            }
            return sendJson(response, 200, { status: 'ok', authBackend, db: 'ok' });
          } catch {
            return sendJson(response, 503, { status: 'degraded', authBackend, code: 'CLOUD_UNAVAILABLE', error: 'Serviço Cloud indisponível' });
          }
        }
        if (authBackend === 'cloud-postgres') {
          await cloudRepo.ping();
          return sendJson(response, 200, { status: 'ok', authBackend, db: 'ok' });
        }
        return sendJson(response, 200, { status: 'ok' });
      }

      if (method === 'GET' && url.pathname === '/api/auth/config') {
        if (authBackend === 'cloud-http') {
          const proxied = await proxyToCloud(request, '/api/auth/config', { method: 'GET' });
          return sendJson(response, proxied.status, proxied.payload, proxied.headers);
        }
        return sendJson(response, 200, {
          ok: true,
          registrationMode,
          passwordPolicy: {
            minLength: 8,
            maxLength: 128,
            requireLetterAndNumber: true,
          },
        });
      }

      if (method === 'POST' && url.pathname === '/api/auth/register') {
        if (authBackend === 'cloud-http') {
          const body = await readJson(request);
          const proxied = await proxyToCloud(request, '/api/auth/register', {
            method: 'POST',
            body: { ...body, devicePlatform: 'web' },
          });
          return sendJson(response, proxied.status, proxied.payload, proxied.headers);
        }

        const attempt = rateLimiter.consume(`register:${clientAddress(request, trustProxy)}`);
        if (!attempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': attempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request);

        // Mesma regra de cadastro fechado por padrão do backend cloud/.
        if (!allowPublicRegistration) {
          if (!registerInviteCode) {
            return sendJson(response, 403, {
              error: 'Cadastro público desabilitado. Solicite acesso ao administrador.',
              code: 'REGISTRATION_CLOSED',
            });
          }
          const providedInviteCode = typeof body?.inviteCode === 'string' ? body.inviteCode.trim() : '';
          if (!providedInviteCode || !constantTimeStringEquals(providedInviteCode, registerInviteCode)) {
            return sendJson(response, 403, {
              error: 'Código de convite inválido ou ausente.',
              code: 'INVALID_INVITE_CODE',
            });
          }
        }

        const validation = validateRegistration(body);
        if (!validation.valid) return sendJson(response, 422, { error: 'Dados inválidos', fields: validation.errors });

        const passwordHash = await hashPassword(validation.value.password);
        const user = authBackend === 'cloud-postgres'
          ? await cloudRepo.createUser({ ...validation.value, passwordHash })
          : await store.createUser({ ...validation.value, passwordHash });
        if (!user) return sendJson(response, 409, { error: 'Não foi possível criar a conta com este e-mail' });
        return await issueLocalSession(response, user, 201);
      }

      if (method === 'POST' && url.pathname === '/api/auth/login') {
        if (authBackend === 'cloud-http') {
          const body = await readJson(request);
          const proxied = await proxyToCloud(request, '/api/auth/login', {
            method: 'POST',
            body: { ...body, devicePlatform: 'web' },
          });
          return sendJson(response, proxied.status, proxied.payload, proxied.headers);
        }

        const address = clientAddress(request, trustProxy);
        const ipAttempt = loginIpRateLimiter.consume(`login-ip:${address}`);
        if (!ipAttempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': ipAttempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request);
        const validation = validateLogin(body);
        if (!validation.valid) return sendJson(response, 401, { error: 'E-mail ou senha inválidos' });

        // Limite por e-mail sem IP impede bypass por rotação de IPs e evita chaves inválidas.
        const emailAttempt = loginEmailRateLimiter.consume(`login-email:${validation.value.email}`);
        if (!emailAttempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': emailAttempt.retryAfterSeconds,
          });
        }
        const accountAttempt = rateLimiter.consume(`login-account:${address}:${validation.value.email}`);
        if (!accountAttempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': accountAttempt.retryAfterSeconds,
          });
        }

        if (authBackend === 'cloud-postgres') {
          const userRow = await cloudRepo.findUserByEmail(validation.value.email);
          const passwordMatches = await verifyPassword(
            validation.value.password,
            userRow?.password_hash ?? dummyPasswordHash,
          );
          if (!userRow || !passwordMatches) return sendJson(response, 401, { error: 'E-mail ou senha inválidos' });
          const user = {
            id: userRow.id,
            email: userRow.email,
            name: userRow.name,
            entitlements: userRow.entitlements ?? [],
            createdAt: userRow.created_at instanceof Date ? userRow.created_at.toISOString() : userRow.created_at,
          };
          return await issueLocalSession(response, user, 200);
        }

        const user = store.findUserByEmail(validation.value.email);
        const passwordMatches = await verifyPassword(
          validation.value.password,
          user?.passwordHash ?? dummyPasswordHash,
        );
        if (!user || !passwordMatches) return sendJson(response, 401, { error: 'E-mail ou senha inválidos' });
        return await issueLocalSession(response, user, 200);
      }

      if (method === 'POST' && url.pathname === '/api/auth/logout') {
        if (authBackend === 'cloud-http') {
          const proxied = await proxyToCloud(request, '/api/auth/logout', {
            method: 'POST',
            forwardCookie: true,
          });
          return sendJson(response, proxied.status, proxied.payload, {
            ...proxied.headers,
            'Set-Cookie': sessionCookie('', 0),
          });
        }

        const auth = await authenticatedUser(request);
        if (auth?.token) {
          if (authBackend === 'cloud-postgres') {
            await cloudRepo.revokeSessionByToken(auth.token);
          } else {
            await store.deleteSession(auth.token);
          }
        }
        return sendJson(response, 200, { ok: true, success: true }, {
          'Set-Cookie': sessionCookie('', 0),
        });
      }

      if (method === 'GET' && url.pathname === '/api/auth/me') {
        const auth = await authenticatedUser(request);
        if (!auth?.user) return sendJson(response, 401, { error: 'Autenticação necessária' });
        return sendJson(response, 200, { ok: true, user: safeUser(auth.user) });
      }

      if (method === 'GET' && url.pathname === '/api/entitlements') {
        const auth = await authenticatedUser(request);
        if (!auth?.user) return sendJson(response, 401, { error: 'Autenticação necessária' });
        return sendJson(response, 200, { entitlements: auth.user.entitlements });
      }

      // O visitante consulta a disponibilidade antes de criar conta. Links e
      // arquivos continuam sujeitos à sessão e à autorização de download.
      if (method === 'GET' && url.pathname === '/api/releases/status') {
        return sendJson(response, 200, {
          platforms: platforms.map(({ id, statusLabel }) => ({ id, statusLabel })),
        });
      }

      if (method === 'GET' && url.pathname === '/api/downloads') {
        const auth = await authenticatedUser(request);
        if (!auth?.user) return sendJson(response, 401, { error: 'Autenticação necessária' });
        if (!auth.user.entitlements.includes('zspeak-desktop')) {
          return sendJson(response, 403, { error: 'Downloads não incluídos na sua conta' });
        }
        return sendJson(response, 200, { platforms });
      }

      const downloadMatch = method === 'GET' && url.pathname.match(/^\/api\/downloads\/([^/]+)$/);
      if (downloadMatch) {
        const auth = await authenticatedUser(request);
        if (!auth?.user) return sendJson(response, 401, { error: 'Autenticação necessária' });
        if (!auth.user.entitlements.includes('zspeak-desktop')) {
          return sendJson(response, 403, { error: 'Download não incluído na sua conta' });
        }

        let artifact;
        try {
          artifact = decodeURIComponent(downloadMatch[1]);
        } catch {
          return sendJson(response, 404, { error: 'Download não encontrado' });
        }
        if (!ARTIFACT_PATTERN.test(artifact)) return sendJson(response, 404, { error: 'Download não encontrado' });
        const filePath = path.resolve(downloadDirectory, artifact);
        if (path.dirname(filePath) !== downloadDirectory) return sendJson(response, 404, { error: 'Download não encontrado' });

        let fileHandle;
        let metadata;
        try {
          // lstat + O_NOFOLLOW recusam symlinks em downloadDirectory e evitam TOCTOU na abertura.
          metadata = await lstat(filePath);
          if (metadata.isSymbolicLink() || !metadata.isFile()) {
            return sendJson(response, 404, { error: 'Download não encontrado' });
          }
          fileHandle = await open(filePath, fsConstants.O_RDONLY | (fsConstants.O_NOFOLLOW ?? 0));
          metadata = await fileHandle.stat();
          if (!metadata.isFile()) {
            await fileHandle.close();
            return sendJson(response, 404, { error: 'Download não encontrado' });
          }
        } catch (error) {
          await fileHandle?.close().catch(() => {});
          if (error.code === 'ENOENT' || error.code === 'ELOOP') {
            return sendJson(response, 404, { error: 'Download não encontrado' });
          }
          throw error;
        }

        response.writeHead(200, {
          'Content-Type': 'application/octet-stream',
          'Content-Length': metadata.size,
          'Content-Disposition': `attachment; filename="${artifact}"`,
          'Cache-Control': 'private, no-store',
        });
        const stream = fileHandle.createReadStream({ autoClose: true });
        response.on('close', () => {
          if (!stream.destroyed) stream.destroy();
        });
        stream.on('error', () => {
          if (!response.headersSent) {
            sendJson(response, 500, { error: 'Erro interno' });
          } else {
            response.destroy();
          }
        });
        return stream.pipe(response);
      }

      if (url.pathname.startsWith('/api/')) return sendJson(response, 404, { error: 'Endpoint não encontrado' });
      return sendJson(response, 404, { error: 'Recurso não encontrado' });
    } catch (error) {
      if (error.status) {
        return sendJson(response, error.status, {
          error: error.message,
          ...(error.code ? { code: error.code } : {}),
        });
      }
      console.error(error);
      return sendJson(response, 500, { error: 'Erro interno' });
    }
  });

  if (pgPool) {
    server.on('close', () => {
      pgPool.end().catch(() => {});
    });
  }

  return server;
}

export function defaultDataFile() {
  return path.resolve(SERVER_DIRECTORY, '../data/zspeak.json');
}
