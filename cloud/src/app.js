import { createHash, timingSafeEqual } from 'node:crypto';
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { hashPassword, verifyPassword } from './password.js';
import { FixedWindowRateLimiter } from './rate-limiter.js';
import {
  CloudRepository,
  DEFAULT_SYNC_LIMIT,
  MAX_SYNC_LIMIT,
  normalizeEmail,
  normalizePlatform,
  normalizeUuid,
  parseSyncCursorInput,
} from './repository.js';

const DEFAULT_COOKIE_SESSION_TTL_MS = 7 * 24 * 60 * 60 * 1000;
const DEFAULT_BEARER_SESSION_TTL_MS = 90 * 24 * 60 * 60 * 1000;
const AUTH_MAX_BODY_BYTES = 32 * 1024;
const SYNC_MAX_BODY_BYTES = 3 * 1024 * 1024;
const EMAIL_PATTERN = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;
const DEFAULT_ALLOWED_HOSTS = Object.freeze(['127.0.0.1', 'localhost', '::1']);

function normalizeHostPattern(entry) {
  if (typeof entry !== 'string') return null;
  const trimmed = entry.trim().toLowerCase();
  if (!trimmed || /[\s/?#@\\]/.test(trimmed)) return null;
  const candidate = trimmed.includes(':') && !trimmed.startsWith('[') && trimmed.split(':').length > 2
    ? `[${trimmed}]`
    : trimmed;
  try {
    const parsed = new URL(`http://${candidate}`);
    if (parsed.username || parsed.password || parsed.pathname !== '/' || parsed.search || parsed.hash) {
      return null;
    }
    const portMatch = candidate.match(/]:(\d+)$/) ?? (!candidate.startsWith('[') ? candidate.match(/:(\d+)$/) : null);
    return {
      hostname: parsed.hostname.toLowerCase().replace(/^\[|\]$/g, ''),
      explicitPort: portMatch ? portMatch[1] : null,
    };
  } catch {
    return null;
  }
}

export function resolveAllowedHosts(configured = process.env.ZSPEAK_ALLOWED_HOSTS) {
  const rawList = Array.isArray(configured)
    ? configured
    : (typeof configured === 'string' && configured.trim().length > 0
      ? configured.split(',')
      : DEFAULT_ALLOWED_HOSTS);
  return rawList.map(normalizeHostPattern).filter(Boolean);
}

function effectivePort(parsedUrl) {
  if (parsedUrl.port) return parsedUrl.port;
  return parsedUrl.protocol === 'https:' ? '443' : '80';
}

function isAllowedHost(parsedUrl, allowedHosts) {
  const hostname = parsedUrl.hostname.toLowerCase().replace(/^\[|\]$/g, '');
  const port = effectivePort(parsedUrl);
  return allowedHosts.some((entry) => {
    if (entry.hostname !== hostname) return false;
    if (entry.explicitPort !== null) return entry.explicitPort === port;
    return true;
  });
}

function parseBooleanEnv(value, fallback = false) {
  if (typeof value === 'boolean') return value;
  if (typeof value !== 'string') return fallback;
  const normalized = value.trim().toLowerCase();
  if (normalized === 'true' || normalized === '1' || normalized === 'yes') return true;
  if (normalized === 'false' || normalized === '0' || normalized === 'no') return false;
  return fallback;
}

export function constantTimeStringEquals(actual, expected) {
  if (typeof actual !== 'string' || typeof expected !== 'string') return false;
  // Compara hashes SHA-256 em tempo constante para não vazar nem o comprimento do convite.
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
      // Ignora cookie malformado.
    }
  }
  return cookies;
}

function requestOrigin(request, trustProxy, allowedHosts) {
  const rawHost = request.headers.host;
  if (typeof rawHost !== 'string' || !rawHost.trim() || /[\s/?#@\\]/.test(rawHost)) {
    return null;
  }
  const forwardedProto = trustProxy
    ? String(request.headers['x-forwarded-proto'] ?? '').split(',')[0].trim().toLowerCase()
    : '';
  const protocol = forwardedProto === 'https' ? 'https' : request.socket.encrypted ? 'https' : 'http';
  let parsed;
  try {
    parsed = new URL(`${protocol}://${rawHost.trim()}`);
  } catch {
    return null;
  }
  if (parsed.username || parsed.password || parsed.pathname !== '/' || parsed.search || parsed.hash) {
    return null;
  }
  if (!isAllowedHost(parsed, allowedHosts)) {
    return null;
  }
  return parsed.origin;
}

function isSameOrigin(request, expectedOrigin) {
  const origin = request.headers.origin;
  if (!origin || !expectedOrigin) return false;
  try {
    return new URL(origin).origin === expectedOrigin;
  } catch {
    return false;
  }
}

function isCookieAuthRequest(request) {
  // Requisições de navegador (com Origin) sempre usam cookie HttpOnly; impede bypass via X-Auth-Mode: bearer.
  if (request.headers.origin) return true;
  const authMode = String(request.headers['x-auth-mode'] ?? '').trim().toLowerCase();
  return authMode === 'cookie';
}

function extractBearerToken(request) {
  const header = request.headers.authorization;
  if (typeof header !== 'string') return null;
  const match = header.match(/^Bearer\s+(.+)$/i);
  return match ? match[1].trim() : null;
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

async function readJson(request, maxBytes = AUTH_MAX_BODY_BYTES) {
  if (!request.headers['content-type']?.toLowerCase().startsWith('application/json')) {
    const error = new Error('Content-Type deve ser application/json');
    error.status = 415;
    throw error;
  }

  const chunks = [];
  let size = 0;
  for await (const chunk of request) {
    size += chunk.length;
    if (size > maxBytes) {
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

function deviceMetaFrom(request, body) {
  return {
    deviceName: body?.deviceName ?? request.headers['x-device-name'] ?? null,
    devicePlatform: normalizePlatform(body?.devicePlatform ?? request.headers['x-device-platform'] ?? 'web'),
    appVersion: body?.appVersion ?? request.headers['x-app-version'] ?? null,
  };
}

export async function createCloudApp(options = {}) {
  const pool = options.pool;
  const repo = options.repo ?? new CloudRepository(pool);
  const rateLimiter = options.rateLimiter ?? new FixedWindowRateLimiter(options.rateLimit);
  const loginIpRateLimiter = options.loginIpRateLimiter
    ?? options.rateLimiter
    ?? new FixedWindowRateLimiter(options.loginIpRateLimit ?? options.rateLimit);
  const loginEmailRateLimiter = options.loginEmailRateLimiter
    ?? options.rateLimiter
    ?? new FixedWindowRateLimiter(options.loginEmailRateLimit ?? options.rateLimit);
  const syncPushRateLimiter = options.syncPushRateLimiter ?? new FixedWindowRateLimiter(
    options.syncPushRateLimit ?? { limit: 60, windowMs: 60 * 1000 },
  );
  const production = options.production ?? process.env.NODE_ENV === 'production';
  const trustProxy = options.trustProxy ?? process.env.TRUST_PROXY === 'true';
  const allowedHosts = resolveAllowedHosts(options.allowedHosts);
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
  const cookieName = production ? '__Host-zspeak_session' : 'zspeak_session';
  const otaLatestFile = options.otaLatestFile ?? process.env.ZSPEAK_OTA_LATEST_FILE ?? '/opt/zspeak/ota/latest.json';
  const dummyPasswordHash = await hashPassword('DummyPassword-Only-For-Timing-123');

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

  async function authenticateRequest(request) {
    const bearer = extractBearerToken(request);
    if (bearer) {
      const auth = await repo.authenticateToken(bearer);
      return auth ? { ...auth, token: bearer, transport: 'bearer' } : null;
    }
    const cookieToken = parseCookies(request.headers.cookie)[cookieName];
    if (cookieToken) {
      const auth = await repo.authenticateToken(cookieToken);
      return auth ? { ...auth, token: cookieToken, transport: 'cookie' } : null;
    }
    return null;
  }

  return createServer(async (request, response) => {
    response.setHeader('X-Content-Type-Options', 'nosniff');
    response.setHeader('X-Frame-Options', 'DENY');
    response.setHeader('Referrer-Policy', 'no-referrer');
    response.setHeader('Cross-Origin-Resource-Policy', 'same-origin');

    try {
      const origin = requestOrigin(request, trustProxy, allowedHosts);
      if (!origin) {
        return sendJson(response, 400, { error: 'Host não permitido' });
      }
      const rawUrl = request.url ?? '/';
      if (!rawUrl.startsWith('/') || rawUrl.startsWith('//')) {
        return sendJson(response, 400, { error: 'URL inválida' });
      }
      const url = new URL(rawUrl, origin);
      if (url.origin !== origin) {
        return sendJson(response, 400, { error: 'Host não permitido' });
      }
      const method = request.method ?? 'GET';
      const hasOrigin = Boolean(request.headers.origin);
      const hasBearer = Boolean(extractBearerToken(request));
      const hasCookie = Boolean(parseCookies(request.headers.cookie)[cookieName]);

      if (hasOrigin && !isSameOrigin(request, origin)) {
        return sendJson(response, 403, { error: 'Origem não permitida' });
      }
      if (['POST', 'PUT', 'PATCH', 'DELETE'].includes(method) && !hasBearer && hasCookie && !isSameOrigin(request, origin)) {
        return sendJson(response, 403, { error: 'Verificação CSRF falhou' });
      }

      if (method === 'GET' && url.pathname === '/api/health') {
        await repo.ping();
        return sendJson(response, 200, { ok: true, status: 'ok', db: 'ok' });
      }

      if (method === 'GET' && url.pathname === '/api/auth/config') {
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
        const attempt = rateLimiter.consume(`register:${clientAddress(request, trustProxy)}`);
        if (!attempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': attempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request);

        // Cadastro fechado por padrão: exige opt-in público explícito ou código de convite válido.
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
        if (!validation.valid) {
          return sendJson(response, 422, { error: 'Dados inválidos', fields: validation.errors });
        }

        const passwordHash = await hashPassword(validation.value.password);
        const user = await repo.createUser({ ...validation.value, passwordHash });
        if (!user) {
          return sendJson(response, 409, { error: 'Não foi possível criar a conta com este e-mail' });
        }

        const meta = deviceMetaFrom(request, body);
        const useCookieAuth = isCookieAuthRequest(request);
        const ttlMs = useCookieAuth ? DEFAULT_COOKIE_SESSION_TTL_MS : DEFAULT_BEARER_SESSION_TTL_MS;
        const issued = await repo.createSession({ userId: user.id, ttlMs, ...meta });
        const headers = useCookieAuth
          ? { 'Set-Cookie': sessionCookie(issued.token, Math.floor(ttlMs / 1000)) }
          : {};
        const payload = {
          ok: true,
          expiresAt: issued.session.expiresAt,
          user,
          session: issued.session,
        };
        if (!useCookieAuth) {
          payload.token = issued.token;
        }
        return sendJson(response, 201, payload, headers);
      }

      if (method === 'POST' && url.pathname === '/api/auth/login') {
        const address = clientAddress(request, trustProxy);
        const ipAttempt = loginIpRateLimiter.consume(`login-ip:${address}`);
        if (!ipAttempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Tente novamente mais tarde.' }, {
            'Retry-After': ipAttempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request);
        const validation = validateLogin(body);
        if (!validation.valid) {
          return sendJson(response, 401, { error: 'E-mail ou senha inválidos' });
        }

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

        const userRow = await repo.findUserByEmail(validation.value.email);
        const passwordMatches = await verifyPassword(
          validation.value.password,
          userRow?.password_hash ?? dummyPasswordHash,
        );
        if (!userRow || !passwordMatches) {
          return sendJson(response, 401, { error: 'E-mail ou senha inválidos' });
        }

        const meta = deviceMetaFrom(request, body);
        const useCookieAuth = isCookieAuthRequest(request);
        const ttlMs = useCookieAuth ? DEFAULT_COOKIE_SESSION_TTL_MS : DEFAULT_BEARER_SESSION_TTL_MS;
        const issued = await repo.createSession({ userId: userRow.id, ttlMs, ...meta });
        const user = {
          id: userRow.id,
          email: userRow.email,
          name: userRow.name,
          entitlements: userRow.entitlements ?? [],
          createdAt: userRow.created_at instanceof Date ? userRow.created_at.toISOString() : userRow.created_at,
        };
        const headers = useCookieAuth
          ? { 'Set-Cookie': sessionCookie(issued.token, Math.floor(ttlMs / 1000)) }
          : {};
        const payload = {
          ok: true,
          expiresAt: issued.session.expiresAt,
          user,
          session: issued.session,
        };
        if (!useCookieAuth) {
          payload.token = issued.token;
        }
        return sendJson(response, 200, payload, headers);
      }

      if (method === 'POST' && url.pathname === '/api/auth/logout') {
        const auth = await authenticateRequest(request);
        if (auth) {
          await repo.revokeSessionByToken(auth.token);
        }
        return sendJson(response, 200, { ok: true, success: true }, {
          'Set-Cookie': sessionCookie('', 0),
        });
      }

      if (method === 'GET' && url.pathname === '/api/auth/me') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });
        return sendJson(response, 200, { ok: true, user: auth.user, session: auth.session });
      }

      if (method === 'POST' && url.pathname === '/api/auth/change-password') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });

        const attempt = rateLimiter.consume(`change-pw:${auth.user.id}`);
        if (!attempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas tentativas. Aguarde antes de tentar novamente.' }, {
            'Retry-After': attempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request);
        const currentPassword = typeof body?.currentPassword === 'string' ? body.currentPassword : '';
        const newPassword = typeof body?.newPassword === 'string' ? body.newPassword : '';
        const revokeOtherSessions = Boolean(body?.revokeOtherSessions);

        const passwordError = validatePasswordStrength(newPassword);
        if (passwordError) {
          return sendJson(response, 422, { error: passwordError, fields: { newPassword: passwordError } });
        }

        const userRow = await repo.findUserById(auth.user.id);
        const matches = await verifyPassword(currentPassword, userRow?.password_hash ?? dummyPasswordHash);
        if (!userRow || !matches) {
          // HTTP 400 (não 401) para diferenciar senha atual errada de sessão expirada nos clientes.
          return sendJson(response, 400, {
            error: 'Senha atual incorreta',
            code: 'INVALID_CURRENT_PASSWORD',
          });
        }

        const newHash = await hashPassword(newPassword);
        await repo.updatePasswordHash(auth.user.id, newHash, {
          exceptSessionId: revokeOtherSessions ? auth.session.id : null,
        });
        return sendJson(response, 200, { ok: true });
      }

      if (method === 'GET' && url.pathname === '/api/auth/sessions') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });
        const sessions = await repo.listSessions(auth.user.id);
        return sendJson(response, 200, {
          ok: true,
          currentSessionId: auth.session.id,
          sessions: sessions.map((s) => ({ ...s, isCurrent: s.id === auth.session.id })),
        });
      }

      const sessionDeleteMatch = method === 'DELETE' && url.pathname.match(/^\/api\/auth\/sessions\/([^/]+)$/);
      if (sessionDeleteMatch) {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });
        const targetId = normalizeUuid(sessionDeleteMatch[1]);
        if (!targetId) return sendJson(response, 422, { error: 'Identificador de sessão inválido' });
        const revoked = await repo.revokeSessionById(auth.user.id, targetId);
        if (!revoked) return sendJson(response, 404, { error: 'Sessão não encontrada' });
        return sendJson(response, 200, { ok: true });
      }

      if (method === 'GET' && url.pathname === '/api/sync') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });

        const cursorParam = url.searchParams.get('cursor');
        const sinceParam = url.searchParams.get('since');
        const limitParam = url.searchParams.get('limit');

        const parsedCursor = parseSyncCursorInput({ cursor: cursorParam, since: sinceParam });
        if (!parsedCursor.ok) {
          return sendJson(response, 422, { error: parsedCursor.error });
        }

        let limit = DEFAULT_SYNC_LIMIT;
        if (limitParam !== null && limitParam !== '') {
          if (!/^\d+$/.test(limitParam)) {
            return sendJson(response, 422, { error: 'Parâmetro limit inválido' });
          }
          const parsedLimit = Number.parseInt(limitParam, 10);
          if (!Number.isSafeInteger(parsedLimit) || parsedLimit < 1) {
            return sendJson(response, 422, { error: 'Parâmetro limit deve ser maior que zero' });
          }
          limit = Math.min(parsedLimit, MAX_SYNC_LIMIT);
        }

        const delta = await repo.pullSync(auth.user.id, {
          cursorState: parsedCursor.state,
          limit,
        });
        return sendJson(response, 200, { ok: true, ...delta });
      }

      if (method === 'POST' && url.pathname === '/api/sync/push') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });

        const attempt = syncPushRateLimiter.consume(`sync-push:${auth.user.id}`);
        if (!attempt.allowed) {
          return sendJson(response, 429, { error: 'Muitas sincronizações em sequência. Tente novamente mais tarde.' }, {
            'Retry-After': attempt.retryAfterSeconds,
          });
        }

        const body = await readJson(request, SYNC_MAX_BODY_BYTES);
        const result = await repo.pushSync(auth.user.id, body);
        return sendJson(response, 200, { ok: true, ...result });
      }

      if (method === 'GET' && url.pathname === '/api/ota/latest') {
        const auth = await authenticateRequest(request);
        if (!auth) return sendJson(response, 401, { error: 'Autenticação necessária' });

        let raw;
        try {
          raw = await readFile(otaLatestFile, 'utf8');
        } catch (error) {
          if (error.code === 'ENOENT') {
            return sendJson(response, 404, { error: 'Nenhuma versão OTA publicada' });
          }
          throw error;
        }
        let parsed;
        try {
          parsed = JSON.parse(raw);
        } catch {
          return sendJson(response, 503, {
            error: 'Metadados OTA temporariamente indisponíveis',
            code: 'OTA_METADATA_INVALID',
          });
        }
        if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
          return sendJson(response, 503, {
            error: 'Metadados OTA temporariamente indisponíveis',
            code: 'OTA_METADATA_INVALID',
          });
        }
        return sendJson(response, 200, parsed);
      }

      return sendJson(response, 404, { error: 'Endpoint não encontrado' });
    } catch (error) {
      if (error.status) return sendJson(response, error.status, { error: error.message });
      console.error(error);
      return sendJson(response, 500, { error: 'Erro interno' });
    }
  });
}
