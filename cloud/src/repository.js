import { createHash, randomBytes, randomUUID } from 'node:crypto';

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const ISO_TIMESTAMP_PATTERN = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?(?:Z|[+-]\d{2}:?\d{2})$/i;
const VALID_PLATFORMS = new Set(['ios', 'macos', 'android', 'windows', 'web']);
const VALID_VOCAB_CONTEXTS = new Set(['global', 'dev']);
const VALID_ORIGINS = new Set(['local', 'mobile', 'file']);

export const DEFAULT_SYNC_LIMIT = 200;
export const MAX_SYNC_LIMIT = 500;
export const DEFAULT_TOMBSTONE_RETENTION_DAYS = 30;
export const SYNC_LIMITS = Object.freeze({
  maxTotalItems: 5000,
  maxVocabularyItems: 3000,
  maxTranscriptionItems: 3000,
  maxPromptItems: 500,
  maxTermLength: 200,
  maxAliasesPerItem: 100,
  maxAliasLength: 120,
  maxTranscriptionTextLength: 500_000,
  maxSpeakerNameEntries: 50,
  maxSpeakerKeyLength: 64,
  maxSpeakerValueLength: 120,
  maxPromptNameLength: 120,
  maxSystemPromptLength: 20_000,
  maxPreferencesDepth: 4,
  maxPreferencesKeys: 100,
  maxPreferencesBytes: 64 * 1024,
});
const CURSOR_PREFIX = 'v1.';

function isPlainObject(value) {
  return value !== null && typeof value === 'object' && !Array.isArray(value);
}

function createBadRequestError(message) {
  const error = new Error(message);
  error.status = 400;
  return error;
}

function validateJsonDepthAndKeys(value, maxDepth, maxKeys) {
  let keys = 0;
  const visit = (node, depth) => {
    if (node === null || typeof node !== 'object') return;
    if (depth > maxDepth) {
      throw createBadRequestError('Preferências excedem a profundidade máxima permitida');
    }
    if (Array.isArray(node)) {
      keys += node.length;
      if (keys > maxKeys) {
        throw createBadRequestError('Preferências excedem o limite máximo de itens');
      }
      for (const item of node) visit(item, depth + 1);
      return;
    }
    const entries = Object.entries(node);
    keys += entries.length;
    if (keys > maxKeys) {
      throw createBadRequestError('Preferências excedem o limite máximo de chaves');
    }
    for (const [, child] of entries) visit(child, depth + 1);
  };
  visit(value, 1);
}

function ensureOptionalArray(value, fieldName, maxLength) {
  if (value === undefined || value === null) return [];
  if (!Array.isArray(value)) {
    throw createBadRequestError(`Campo ${fieldName} deve ser uma lista`);
  }
  if (value.length > maxLength) {
    throw createBadRequestError(`Campo ${fieldName} excede o limite de ${maxLength} itens`);
  }
  return value;
}

export function validateSyncPushPayload(payload) {
  if (!isPlainObject(payload)) {
    throw createBadRequestError('Payload de sincronização inválido');
  }

  const vocabulary = ensureOptionalArray(payload.vocabulary, 'vocabulary', SYNC_LIMITS.maxVocabularyItems);
  const transcriptions = ensureOptionalArray(payload.transcriptions, 'transcriptions', SYNC_LIMITS.maxTranscriptionItems);
  const correctionPrompts = ensureOptionalArray(payload.correctionPrompts, 'correctionPrompts', SYNC_LIMITS.maxPromptItems);

  const totalItems = vocabulary.length + transcriptions.length + correctionPrompts.length;
  if (totalItems > SYNC_LIMITS.maxTotalItems) {
    throw createBadRequestError(`Sincronização excede o limite total de ${SYNC_LIMITS.maxTotalItems} itens`);
  }

  for (const item of vocabulary) {
    if (!isPlainObject(item)) throw createBadRequestError('Item inválido em vocabulary');
    if (item.term !== undefined && item.term !== null) {
      if (typeof item.term !== 'string' || item.term.length > SYNC_LIMITS.maxTermLength) {
        throw createBadRequestError(`Campo term excede o limite de ${SYNC_LIMITS.maxTermLength} caracteres`);
      }
    }
    if (item.aliases !== undefined && item.aliases !== null) {
      if (!Array.isArray(item.aliases) || item.aliases.length > SYNC_LIMITS.maxAliasesPerItem) {
        throw createBadRequestError(`Campo aliases excede o limite de ${SYNC_LIMITS.maxAliasesPerItem} itens`);
      }
      for (const alias of item.aliases) {
        if (typeof alias !== 'string' || alias.length > SYNC_LIMITS.maxAliasLength) {
          throw createBadRequestError(`Alias inválido ou acima de ${SYNC_LIMITS.maxAliasLength} caracteres`);
        }
      }
    }
  }

  for (const item of transcriptions) {
    if (!isPlainObject(item)) throw createBadRequestError('Item inválido em transcriptions');
    if (item.text !== undefined && item.text !== null) {
      if (typeof item.text !== 'string' || item.text.length > SYNC_LIMITS.maxTranscriptionTextLength) {
        throw createBadRequestError(`Campo text excede o limite de ${SYNC_LIMITS.maxTranscriptionTextLength} caracteres`);
      }
    }
    if (item.speakerNames !== undefined && item.speakerNames !== null) {
      if (!isPlainObject(item.speakerNames)) {
        throw createBadRequestError('Campo speakerNames deve ser um objeto');
      }
      const entries = Object.entries(item.speakerNames);
      if (entries.length > SYNC_LIMITS.maxSpeakerNameEntries) {
        throw createBadRequestError(`Campo speakerNames excede o limite de ${SYNC_LIMITS.maxSpeakerNameEntries} entradas`);
      }
      for (const [key, value] of entries) {
        if (key.length > SYNC_LIMITS.maxSpeakerKeyLength || typeof value !== 'string' || value.length > SYNC_LIMITS.maxSpeakerValueLength) {
          throw createBadRequestError('Entrada inválida em speakerNames');
        }
      }
    }
  }

  for (const item of correctionPrompts) {
    if (!isPlainObject(item)) throw createBadRequestError('Item inválido em correctionPrompts');
    if (item.name !== undefined && item.name !== null) {
      if (typeof item.name !== 'string' || item.name.length > SYNC_LIMITS.maxPromptNameLength) {
        throw createBadRequestError(`Campo name do prompt excede o limite de ${SYNC_LIMITS.maxPromptNameLength} caracteres`);
      }
    }
    if (item.systemPrompt !== undefined && item.systemPrompt !== null) {
      if (typeof item.systemPrompt !== 'string' || item.systemPrompt.length > SYNC_LIMITS.maxSystemPromptLength) {
        throw createBadRequestError(`Campo systemPrompt excede o limite de ${SYNC_LIMITS.maxSystemPromptLength} caracteres`);
      }
    }
  }

  if (payload.preferences !== undefined && payload.preferences !== null) {
    if (!isPlainObject(payload.preferences)) {
      throw createBadRequestError('Campo preferences deve ser um objeto');
    }
    if (payload.preferences.values !== undefined && payload.preferences.values !== null && !isPlainObject(payload.preferences.values)) {
      throw createBadRequestError('Campo preferences.values deve ser um objeto');
    }
    const rawValues = isPlainObject(payload.preferences.values)
      ? payload.preferences.values
      : (payload.preferences.values === undefined ? payload.preferences : null);
    if (rawValues) {
      validateJsonDepthAndKeys(rawValues, SYNC_LIMITS.maxPreferencesDepth, SYNC_LIMITS.maxPreferencesKeys);
      if (Buffer.byteLength(JSON.stringify(rawValues), 'utf8') > SYNC_LIMITS.maxPreferencesBytes) {
        throw createBadRequestError(`Preferências excedem o limite de ${SYNC_LIMITS.maxPreferencesBytes} bytes`);
      }
    }
  }
}

export function normalizeEmail(value) {
  return String(value ?? '').trim().toLocaleLowerCase('en-US');
}

export function normalizeUuid(value) {
  if (typeof value !== 'string') return null;
  const trimmed = value.trim().toLowerCase();
  return UUID_PATTERN.test(trimmed) ? trimmed : null;
}

export function hashSessionToken(token) {
  return createHash('sha256').update(token).digest('base64url');
}

export function normalizePlatform(raw) {
  const value = String(raw ?? 'web').trim().toLowerCase();
  return VALID_PLATFORMS.has(value) ? value : 'web';
}

function normalizeIsoTimestampString(raw) {
  if (raw instanceof Date) {
    return Number.isNaN(raw.getTime()) ? null : raw.toISOString();
  }
  if (typeof raw !== 'string') return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  const parsed = new Date(trimmed);
  if (Number.isNaN(parsed.getTime())) return null;
  // Preserva precisão de microssegundos do PostgreSQL quando já estiver em ISO-8601 estrito.
  if (ISO_TIMESTAMP_PATTERN.test(trimmed)) return trimmed;
  return parsed.toISOString();
}

function validateStreamTuple(tuple) {
  if (!Array.isArray(tuple) || tuple.length !== 2) return null;
  const ts = normalizeIsoTimestampString(tuple[0]);
  const id = normalizeUuid(tuple[1]);
  if (!ts || !id) return null;
  return [ts, id];
}

export function encodeSyncCursor(state = {}) {
  const payload = { v: 1 };
  if (state.t) payload.t = state.t;
  if (state.vb) payload.vb = state.vb;
  if (state.pr) payload.pr = state.pr;
  if (state.tr) payload.tr = state.tr;
  if (state.pf) payload.pf = state.pf;
  return `${CURSOR_PREFIX}${Buffer.from(JSON.stringify(payload), 'utf8').toString('base64url')}`;
}

export function decodeSyncCursor(raw) {
  if (typeof raw !== 'string' || !raw.startsWith(CURSOR_PREFIX)) return null;
  const encoded = raw.slice(CURSOR_PREFIX.length);
  if (!encoded || encoded.length > 4096) return null;

  let parsed;
  try {
    parsed = JSON.parse(Buffer.from(encoded, 'base64url').toString('utf8'));
  } catch {
    return null;
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed) || parsed.v !== 1) {
    return null;
  }

  const state = { v: 1 };
  if (parsed.t !== undefined) {
    const t = normalizeIsoTimestampString(parsed.t);
    if (!t) return null;
    state.t = t;
  }
  if (parsed.vb !== undefined) {
    const vb = validateStreamTuple(parsed.vb);
    if (!vb) return null;
    state.vb = vb;
  }
  if (parsed.pr !== undefined) {
    const pr = validateStreamTuple(parsed.pr);
    if (!pr) return null;
    state.pr = pr;
  }
  if (parsed.tr !== undefined) {
    const tr = validateStreamTuple(parsed.tr);
    if (!tr) return null;
    state.tr = tr;
  }
  if (parsed.pf !== undefined) {
    const pf = normalizeIsoTimestampString(parsed.pf);
    if (!pf) return null;
    state.pf = pf;
  }

  return state;
}

export function parseSyncCursorInput({ cursor = null, since = null } = {}) {
  const rawCursor = typeof cursor === 'string' && cursor.trim() ? cursor.trim() : null;
  const rawSince = typeof since === 'string' && since.trim() ? since.trim() : null;

  if (rawCursor) {
    if (rawCursor.startsWith(CURSOR_PREFIX)) {
      const decoded = decodeSyncCursor(rawCursor);
      if (!decoded) return { ok: false, error: 'Parâmetro cursor inválido' };
      return { ok: true, state: decoded };
    }
    const iso = normalizeIsoTimestampString(rawCursor);
    if (!iso) return { ok: false, error: 'Parâmetro cursor inválido' };
    return { ok: true, state: { v: 1, t: iso } };
  }

  if (rawSince) {
    if (rawSince.startsWith(CURSOR_PREFIX)) {
      const decoded = decodeSyncCursor(rawSince);
      if (!decoded) return { ok: false, error: 'Parâmetro since inválido' };
      return { ok: true, state: decoded };
    }
    const iso = normalizeIsoTimestampString(rawSince);
    if (!iso) return { ok: false, error: 'Parâmetro since inválido' };
    return { ok: true, state: { v: 1, t: iso } };
  }

  return { ok: true, state: { v: 1 } };
}

function parseTimestamp(raw, fallbackDate) {
  if (raw instanceof Date && !Number.isNaN(raw.getTime())) return raw;
  if (typeof raw === 'string' && raw.trim()) {
    const parsed = new Date(raw);
    if (!Number.isNaN(parsed.getTime())) return parsed;
  }
  return fallbackDate;
}

function parseNullableTimestamp(raw) {
  if (raw === null || raw === undefined || raw === '') return null;
  const parsed = new Date(raw);
  return Number.isNaN(parsed.getTime()) ? null : parsed;
}

function normalizeAliases(raw) {
  if (!Array.isArray(raw)) return [];
  const seen = new Set();
  const result = [];
  for (const item of raw) {
    if (typeof item !== 'string') continue;
    const trimmed = item.trim();
    if (!trimmed) continue;
    const key = trimmed.toLocaleLowerCase('en-US');
    if (seen.has(key)) continue;
    seen.add(key);
    result.push(trimmed);
  }
  return result;
}

function mergeAliases(existingAliases, incomingAliases) {
  return normalizeAliases([...(existingAliases ?? []), ...(incomingAliases ?? [])]);
}

function formatUser(row) {
  if (!row) return null;
  return {
    id: row.id,
    email: row.email,
    name: row.name,
    entitlements: Array.isArray(row.entitlements) ? row.entitlements : [],
    createdAt: row.created_at instanceof Date ? row.created_at.toISOString() : row.created_at,
  };
}

function formatSession(row) {
  return {
    id: row.id,
    deviceName: row.device_name ?? null,
    devicePlatform: row.device_platform,
    appVersion: row.app_version ?? null,
    lastSeenAt: row.last_seen_at instanceof Date ? row.last_seen_at.toISOString() : row.last_seen_at,
    expiresAt: row.expires_at instanceof Date ? row.expires_at.toISOString() : row.expires_at,
    createdAt: row.created_at instanceof Date ? row.created_at.toISOString() : row.created_at,
  };
}

function formatVocabularyRow(row) {
  return {
    id: row.id,
    term: row.term,
    aliases: Array.isArray(row.aliases) ? row.aliases : [],
    weight: Number(row.weight ?? 10.0),
    context: row.context,
    isEnabled: Boolean(row.is_enabled),
    createdAt: row.created_at.toISOString(),
    updatedAt: row.updated_at.toISOString(),
    deletedAt: row.deleted_at ? row.deleted_at.toISOString() : null,
  };
}

function formatTranscriptionRow(row) {
  return {
    id: row.id,
    sourceRecordId: row.source_record_id ?? null,
    text: row.text,
    recordedAt: row.recorded_at.toISOString(),
    modelName: row.model_name,
    durationSeconds: row.duration_seconds === null ? null : Number(row.duration_seconds),
    processingMs: row.processing_ms === null ? null : Number(row.processing_ms),
    targetAppName: row.target_app_name ?? null,
    origin: row.origin,
    deviceName: row.device_name ?? null,
    devicePlatform: row.device_platform ?? null,
    speakerNames: row.speaker_names ?? null,
    updatedAt: row.updated_at.toISOString(),
    deletedAt: row.deleted_at ? row.deleted_at.toISOString() : null,
  };
}

function formatPromptRow(row) {
  return {
    id: row.id,
    name: row.name,
    systemPrompt: row.system_prompt,
    isActive: Boolean(row.is_active),
    updatedAt: row.updated_at.toISOString(),
    deletedAt: row.deleted_at ? row.deleted_at.toISOString() : null,
  };
}

function buildStreamFilter(userId, tuple, fallbackTs) {
  if (tuple) {
    return {
      whereSql: 'user_id = $1 AND (server_synced_at, id) > ($2::timestamptz, $3::uuid)',
      params: [userId, tuple[0], tuple[1]],
    };
  }
  if (fallbackTs) {
    return {
      whereSql: 'user_id = $1 AND server_synced_at > $2::timestamptz',
      params: [userId, fallbackTs],
    };
  }
  return {
    whereSql: 'user_id = $1',
    params: [userId],
  };
}

export class CloudRepository {
  #pool;

  constructor(pool) {
    this.#pool = pool;
  }

  async ping() {
    await this.#pool.query('SELECT 1');
  }

  async createUser({ email, name, passwordHash, entitlements = ['zspeak-desktop', 'zspeak-mobile'] }) {
    const normalizedEmail = normalizeEmail(email);
    const id = randomUUID();
    try {
      const result = await this.#pool.query(
        `INSERT INTO users (id, email, name, password_hash, entitlements)
         VALUES ($1, $2, $3, $4, $5)
         RETURNING id, email, name, password_hash, entitlements, created_at, updated_at, disabled_at`,
        [id, normalizedEmail, name.trim(), passwordHash, entitlements],
      );
      return formatUser(result.rows[0]);
    } catch (error) {
      if (error.code === '23505') return null;
      throw error;
    }
  }

  async findUserByEmail(email) {
    const normalizedEmail = normalizeEmail(email);
    const result = await this.#pool.query(
      `SELECT id, email, name, password_hash, entitlements, created_at, updated_at, disabled_at
       FROM users
       WHERE lower(email) = $1 AND disabled_at IS NULL
       LIMIT 1`,
      [normalizedEmail],
    );
    return result.rows[0] ?? null;
  }

  async findUserById(userId) {
    const result = await this.#pool.query(
      `SELECT id, email, name, password_hash, entitlements, created_at, updated_at, disabled_at
       FROM users
       WHERE id = $1 AND disabled_at IS NULL
       LIMIT 1`,
      [userId],
    );
    return result.rows[0] ?? null;
  }

  async updatePasswordHash(userId, newHash, { exceptSessionId = null } = {}) {
    const client = await this.#pool.connect();
    try {
      await client.query('BEGIN');
      await client.query(
        `UPDATE users SET password_hash = $2, updated_at = now() WHERE id = $1`,
        [userId, newHash],
      );
      if (exceptSessionId) {
        await client.query(
          `UPDATE user_sessions
           SET revoked_at = now()
           WHERE user_id = $1 AND id <> $2 AND revoked_at IS NULL`,
          [userId, exceptSessionId],
        );
      }
      await client.query('COMMIT');
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  }

  async createSession({ userId, ttlMs, deviceName = null, devicePlatform = 'web', appVersion = null }) {
    const id = randomUUID();
    const token = randomBytes(32).toString('base64url');
    const tokenHash = hashSessionToken(token);
    const expiresAt = new Date(Date.now() + ttlMs);
    const platform = normalizePlatform(devicePlatform);

    const result = await this.#pool.query(
      `INSERT INTO user_sessions (id, user_id, token_hash, device_name, device_platform, app_version, expires_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7)
       RETURNING id, device_name, device_platform, app_version, last_seen_at, expires_at, created_at`,
      [id, userId, tokenHash, deviceName ? String(deviceName).slice(0, 120) : null, platform, appVersion ? String(appVersion).slice(0, 40) : null, expiresAt],
    );

    return {
      token,
      session: formatSession(result.rows[0]),
    };
  }

  async authenticateToken(token) {
    if (!token) return null;
    const tokenHash = hashSessionToken(token);
    const result = await this.#pool.query(
      `SELECT
         s.id AS session_id,
         s.device_name,
         s.device_platform,
         s.app_version,
         s.last_seen_at,
         s.expires_at,
         s.created_at AS session_created_at,
         u.id,
         u.email,
         u.name,
         u.entitlements,
         u.created_at
       FROM user_sessions s
       JOIN users u ON u.id = s.user_id
       WHERE s.token_hash = $1
         AND s.revoked_at IS NULL
         AND s.expires_at > now()
         AND u.disabled_at IS NULL
       LIMIT 1`,
      [tokenHash],
    );
    const row = result.rows[0];
    if (!row) return null;

    await this.#pool.query(
      `UPDATE user_sessions SET last_seen_at = now() WHERE id = $1`,
      [row.session_id],
    );

    return {
      user: formatUser(row),
      session: formatSession({
        id: row.session_id,
        device_name: row.device_name,
        device_platform: row.device_platform,
        app_version: row.app_version,
        last_seen_at: new Date(),
        expires_at: row.expires_at,
        created_at: row.session_created_at,
      }),
    };
  }

  async revokeSessionByToken(token) {
    if (!token) return false;
    const tokenHash = hashSessionToken(token);
    const result = await this.#pool.query(
      `UPDATE user_sessions
       SET revoked_at = now()
       WHERE token_hash = $1 AND revoked_at IS NULL`,
      [tokenHash],
    );
    return result.rowCount > 0;
  }

  async listSessions(userId) {
    const result = await this.#pool.query(
      `SELECT id, device_name, device_platform, app_version, last_seen_at, expires_at, created_at
       FROM user_sessions
       WHERE user_id = $1 AND revoked_at IS NULL AND expires_at > now()
       ORDER BY last_seen_at DESC`,
      [userId],
    );
    return result.rows.map(formatSession);
  }

  async revokeSessionById(userId, sessionId) {
    const validId = normalizeUuid(sessionId);
    if (!validId) return false;
    const result = await this.#pool.query(
      `UPDATE user_sessions
       SET revoked_at = now()
       WHERE id = $1 AND user_id = $2 AND revoked_at IS NULL`,
      [validId, userId],
    );
    return result.rowCount > 0;
  }

  async pullSync(userId, optionsOrSince = null) {
    let cursorState = { v: 1 };
    let limit = DEFAULT_SYNC_LIMIT;

    if (optionsOrSince instanceof Date || typeof optionsOrSince === 'string') {
      const parsed = parseSyncCursorInput({
        since: optionsOrSince instanceof Date ? optionsOrSince.toISOString() : optionsOrSince,
      });
      if (parsed.ok) cursorState = parsed.state;
    } else if (optionsOrSince && typeof optionsOrSince === 'object') {
      if (optionsOrSince.cursorState) {
        cursorState = optionsOrSince.cursorState;
      } else {
        const parsed = parseSyncCursorInput({
          cursor: optionsOrSince.cursor ?? null,
          since: optionsOrSince.since instanceof Date
            ? optionsOrSince.since.toISOString()
            : (optionsOrSince.since ?? null),
        });
        if (parsed.ok) cursorState = parsed.state;
      }
      if (Number.isInteger(optionsOrSince.limit) && optionsOrSince.limit >= 1) {
        limit = Math.min(optionsOrSince.limit, MAX_SYNC_LIMIT);
      }
    }

    const nextState = {
      v: 1,
      ...(cursorState.t ? { t: cursorState.t } : {}),
      ...(cursorState.vb ? { vb: cursorState.vb } : {}),
      ...(cursorState.pr ? { pr: cursorState.pr } : {}),
      ...(cursorState.tr ? { tr: cursorState.tr } : {}),
      ...(cursorState.pf ? { pf: cursorState.pf } : {}),
    };

    const client = await this.#pool.connect();
    try {
      await client.query('BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY');
      const serverTimeRes = await client.query('SELECT now() AS server_time');
      const serverTime = serverTimeRes.rows[0].server_time.toISOString();

      let remaining = limit;
      let hasMore = false;

      // 1. Vocabulário (filtrado por server_synced_at para nunca perder itens offline/clock skew)
      const vocabFilter = buildStreamFilter(userId, cursorState.vb, cursorState.t);
      const vocabRes = await client.query(
        `SELECT id, term, aliases, weight, context, is_enabled, created_at, updated_at, deleted_at,
                to_char(server_synced_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS server_synced_at_iso
         FROM vocabulary_entries
         WHERE ${vocabFilter.whereSql}
         ORDER BY server_synced_at ASC, id ASC
         LIMIT $${vocabFilter.params.length + 1}`,
        [...vocabFilter.params, remaining + 1],
      );
      let vocabRows = vocabRes.rows;
      if (vocabRows.length > remaining) {
        vocabRows = vocabRows.slice(0, remaining);
        hasMore = true;
        remaining = 0;
      } else {
        remaining -= vocabRows.length;
      }
      if (vocabRows.length > 0) {
        const last = vocabRows[vocabRows.length - 1];
        nextState.vb = [last.server_synced_at_iso, last.id];
      }

      // 2. Prompts de correção
      const promptFilter = buildStreamFilter(userId, cursorState.pr, cursorState.t);
      let promptRows = [];
      if (remaining > 0) {
        const promptsRes = await client.query(
          `SELECT id, name, system_prompt, is_active, updated_at, deleted_at,
                  to_char(server_synced_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS server_synced_at_iso
           FROM correction_prompts
           WHERE ${promptFilter.whereSql}
           ORDER BY server_synced_at ASC, id ASC
           LIMIT $${promptFilter.params.length + 1}`,
          [...promptFilter.params, remaining + 1],
        );
        promptRows = promptsRes.rows;
        if (promptRows.length > remaining) {
          promptRows = promptRows.slice(0, remaining);
          hasMore = true;
          remaining = 0;
        } else {
          remaining -= promptRows.length;
        }
        if (promptRows.length > 0) {
          const last = promptRows[promptRows.length - 1];
          nextState.pr = [last.server_synced_at_iso, last.id];
        }
      } else if (!hasMore) {
        const probe = await client.query(
          `SELECT 1 FROM correction_prompts WHERE ${promptFilter.whereSql} LIMIT 1`,
          promptFilter.params,
        );
        if (probe.rowCount > 0) hasMore = true;
      }

      // 3. Transcrições (tabela potencialmente grande, paginada deterministicamente)
      const transFilter = buildStreamFilter(userId, cursorState.tr, cursorState.t);
      let transRows = [];
      if (remaining > 0) {
        const transRes = await client.query(
          `SELECT id, source_record_id, text, recorded_at, model_name, duration_seconds, processing_ms,
                  target_app_name, origin, device_name, device_platform, speaker_names, updated_at, deleted_at,
                  to_char(server_synced_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS server_synced_at_iso
           FROM transcriptions
           WHERE ${transFilter.whereSql}
           ORDER BY server_synced_at ASC, id ASC
           LIMIT $${transFilter.params.length + 1}`,
          [...transFilter.params, remaining + 1],
        );
        transRows = transRes.rows;
        if (transRows.length > remaining) {
          transRows = transRows.slice(0, remaining);
          hasMore = true;
          remaining = 0;
        } else {
          remaining -= transRows.length;
        }
        if (transRows.length > 0) {
          const last = transRows[transRows.length - 1];
          nextState.tr = [last.server_synced_at_iso, last.id];
        }
      } else if (!hasMore) {
        const probe = await client.query(
          `SELECT 1 FROM transcriptions WHERE ${transFilter.whereSql} LIMIT 1`,
          transFilter.params,
        );
        if (probe.rowCount > 0) hasMore = true;
      }

      // 4. Preferências (singleton por usuário)
      const prefSince = cursorState.pf ?? cursorState.t ?? null;
      const prefsRes = prefSince
        ? await client.query(
            `SELECT preferences, updated_at,
                    to_char(server_synced_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS server_synced_at_iso
             FROM user_preferences
             WHERE user_id = $1 AND server_synced_at > $2::timestamptz`,
            [userId, prefSince],
          )
        : await client.query(
            `SELECT preferences, updated_at,
                    to_char(server_synced_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"') AS server_synced_at_iso
             FROM user_preferences
             WHERE user_id = $1`,
            [userId],
          );

      await client.query('COMMIT');

      const prefRow = prefsRes.rows[0];
      if (prefRow) {
        nextState.pf = prefRow.server_synced_at_iso;
      }

      return {
        serverTime,
        nextCursor: encodeSyncCursor(nextState),
        hasMore,
        vocabulary: vocabRows.map(formatVocabularyRow),
        transcriptions: transRows.map(formatTranscriptionRow),
        correctionPrompts: promptRows.map(formatPromptRow),
        preferences: prefRow
          ? {
              values: prefRow.preferences ?? {},
              updatedAt: prefRow.updated_at.toISOString(),
            }
          : null,
      };
    } catch (error) {
      await client.query('ROLLBACK').catch(() => {});
      throw error;
    } finally {
      client.release();
    }
  }

  async pushSync(userId, payload = {}) {
    validateSyncPushPayload(payload);
    const client = await this.#pool.connect();
    const serverNow = new Date();
    const rekeyedVocabularyIds = {};
    const outcomes = {
      vocabulary: {
        applied: [],
        stale: [],
        crossTenant: [],
        skipped: [],
        rekeyed: {},
      },
      transcriptions: {
        applied: [],
        stale: [],
        crossTenant: [],
        skipped: [],
      },
      correctionPrompts: {
        applied: [],
        stale: [],
        crossTenant: [],
        skipped: [],
      },
      preferences: 'skipped',
    };
    const applied = {
      vocabulary: 0,
      transcriptions: 0,
      correctionPrompts: 0,
      preferences: false,
      skippedCrossTenant: 0,
    };

    try {
      await client.query('BEGIN');
      // Serializa pushes concorrentes da mesma conta para garantir commits monotônicos em server_synced_at.
      await client.query('SELECT pg_advisory_xact_lock(hashtextextended($1, 0))', [userId]);

      const incomingVocab = Array.isArray(payload.vocabulary) ? payload.vocabulary : [];
      for (const item of incomingVocab) {
        const result = await this.#upsertVocabularyItem(client, userId, item, serverNow);
        if (result.rekeyedTo) {
          rekeyedVocabularyIds[result.sourceId] = result.rekeyedTo;
          outcomes.vocabulary.rekeyed[result.sourceId] = result.rekeyedTo;
        }
        if (result.skippedCrossTenant) {
          applied.skippedCrossTenant += 1;
          outcomes.vocabulary.crossTenant.push(result.sourceId);
        } else if (result.status === 'stale') {
          outcomes.vocabulary.stale.push(result.sourceId);
        } else if (result.applied) {
          applied.vocabulary += 1;
          outcomes.vocabulary.applied.push(result.sourceId);
        } else {
          outcomes.vocabulary.skipped.push(result.sourceId);
        }
      }

      const incomingTranscriptions = Array.isArray(payload.transcriptions)
        ? [...payload.transcriptions].sort((a, b) => (a?.sourceRecordId ? 1 : 0) - (b?.sourceRecordId ? 1 : 0))
        : [];
      for (const item of incomingTranscriptions) {
        const result = await this.#upsertTranscriptionItem(client, userId, item, serverNow);
        if (result.skippedCrossTenant) {
          applied.skippedCrossTenant += 1;
          outcomes.transcriptions.crossTenant.push(result.sourceId);
        } else if (result.status === 'stale') {
          outcomes.transcriptions.stale.push(result.sourceId);
        } else if (result.applied) {
          applied.transcriptions += 1;
          outcomes.transcriptions.applied.push(result.sourceId);
        } else {
          outcomes.transcriptions.skipped.push(result.sourceId);
        }
      }

      const incomingPrompts = Array.isArray(payload.correctionPrompts) ? payload.correctionPrompts : [];
      for (const item of incomingPrompts) {
        const result = await this.#upsertPromptItem(client, userId, item, serverNow);
        if (result.skippedCrossTenant) {
          applied.skippedCrossTenant += 1;
          outcomes.correctionPrompts.crossTenant.push(result.sourceId);
        } else if (result.status === 'stale') {
          outcomes.correctionPrompts.stale.push(result.sourceId);
        } else if (result.applied) {
          applied.correctionPrompts += 1;
          outcomes.correctionPrompts.applied.push(result.sourceId);
        } else {
          outcomes.correctionPrompts.skipped.push(result.sourceId);
        }
      }

      if (payload.preferences && typeof payload.preferences === 'object') {
        const prefStatus = await this.#upsertPreferences(client, userId, payload.preferences, serverNow);
        outcomes.preferences = prefStatus;
        applied.preferences = prefStatus === 'applied';
      }

      const serverTimeRes = await client.query('SELECT clock_timestamp() AS server_time');
      const serverTime = serverTimeRes.rows[0].server_time.toISOString();
      await client.query('COMMIT');
      return { serverTime, applied, rekeyedVocabularyIds, outcomes };
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  }

  async compactDeletedTombstones({ olderThanDays = DEFAULT_TOMBSTONE_RETENTION_DAYS } = {}) {
    const days = Number.isInteger(olderThanDays) && olderThanDays >= 1
      ? olderThanDays
      : DEFAULT_TOMBSTONE_RETENTION_DAYS;

    const client = await this.#pool.connect();
    try {
      await client.query('BEGIN');
      const vocabRes = await client.query(
        `DELETE FROM vocabulary_entries
         WHERE deleted_at IS NOT NULL
           AND deleted_at < now() - ($1::int * interval '1 day')`,
        [days],
      );
      const transRes = await client.query(
        `DELETE FROM transcriptions
         WHERE deleted_at IS NOT NULL
           AND deleted_at < now() - ($1::int * interval '1 day')`,
        [days],
      );
      const promptsRes = await client.query(
        `DELETE FROM correction_prompts
         WHERE deleted_at IS NOT NULL
           AND deleted_at < now() - ($1::int * interval '1 day')`,
        [days],
      );
      await client.query('COMMIT');

      const vocabulary = vocabRes.rowCount ?? 0;
      const transcriptions = transRes.rowCount ?? 0;
      const correctionPrompts = promptsRes.rowCount ?? 0;
      return {
        olderThanDays: days,
        vocabulary,
        transcriptions,
        correctionPrompts,
        total: vocabulary + transcriptions + correctionPrompts,
      };
    } catch (error) {
      await client.query('ROLLBACK');
      throw error;
    } finally {
      client.release();
    }
  }

  async #upsertVocabularyItem(client, userId, item, fallbackDate) {
    const id = normalizeUuid(item?.id) ?? randomUUID();
    const term = typeof item?.term === 'string' ? item.term.trim() : '';
    const deletedAt = parseNullableTimestamp(item?.deletedAt);
    if (!term && !deletedAt) return { applied: false, status: 'skipped', sourceId: id };

    const aliases = normalizeAliases(item?.aliases);
    const weight = Number.isFinite(Number(item?.weight)) ? Math.max(0.1, Math.min(50.0, Number(item.weight))) : 10.0;
    const context = VALID_VOCAB_CONTEXTS.has(item?.context) ? item.context : 'global';
    const isEnabled = item?.isEnabled === undefined ? true : Boolean(item.isEnabled);
    const createdAt = parseTimestamp(item?.createdAt, fallbackDate);
    const updatedAt = parseTimestamp(item?.updatedAt, fallbackDate);

    const existingByIdRes = await client.query(
      `SELECT id, user_id, term, aliases, weight, context, is_enabled, updated_at, deleted_at
       FROM vocabulary_entries WHERE id = $1 LIMIT 1`,
      [id],
    );
    const existingById = existingByIdRes.rows[0];
    if (existingById && existingById.user_id !== userId) {
      return { applied: false, status: 'crossTenant', sourceId: id, skippedCrossTenant: true };
    }

    if (!deletedAt && term) {
      const collisionRes = await client.query(
        `SELECT id, term, aliases, weight, context, is_enabled, updated_at
         FROM vocabulary_entries
         WHERE user_id = $1 AND lower(term) = lower($2) AND deleted_at IS NULL AND id <> $3
         LIMIT 1`,
        [userId, term, id],
      );
      const canonical = collisionRes.rows[0];
      if (canonical) {
        const mergedAliases = mergeAliases(canonical.aliases, aliases);
        const takeIncomingMeta = updatedAt >= canonical.updated_at;
        // Atualiza server_synced_at mesmo quando updatedAt é mais antigo para propagar aliases mesclados.
        await client.query(
          `UPDATE vocabulary_entries
           SET term = $2,
               aliases = $3::jsonb,
               weight = $4,
               context = $5,
               is_enabled = $6,
               updated_at = $7,
               server_synced_at = GREATEST(clock_timestamp(), server_synced_at + interval '1 microsecond')
           WHERE id = $1 AND user_id = $8`,
          [
            canonical.id,
            takeIncomingMeta ? term : canonical.term,
            JSON.stringify(mergedAliases),
            takeIncomingMeta ? weight : canonical.weight,
            takeIncomingMeta ? context : canonical.context,
            takeIncomingMeta ? isEnabled : canonical.is_enabled,
            takeIncomingMeta ? updatedAt : canonical.updated_at,
            userId,
          ],
        );
        // Soft-delete do registro antigo ao mesclar rename em canonical para não deixar duplicata ativa.
        if (existingById && existingById.id !== canonical.id && !existingById.deleted_at && updatedAt >= existingById.updated_at) {
          const tombstoneAt = updatedAt > fallbackDate ? updatedAt : fallbackDate;
          await client.query(
            `UPDATE vocabulary_entries
             SET deleted_at = $2,
                 updated_at = GREATEST(updated_at, $2),
                 server_synced_at = GREATEST(clock_timestamp(), server_synced_at + interval '1 microsecond')
             WHERE id = $1 AND user_id = $3 AND deleted_at IS NULL`,
            [existingById.id, tombstoneAt, userId],
          );
        }
        return { applied: true, status: 'applied', sourceId: id, rekeyedTo: canonical.id };
      }
    }

    if (existingById && updatedAt < existingById.updated_at) {
      return { applied: false, status: 'stale', sourceId: id };
    }

    await client.query(
      `INSERT INTO vocabulary_entries
         (id, user_id, term, aliases, weight, context, is_enabled, created_at, updated_at, deleted_at, server_synced_at)
       VALUES ($1, $2, $3, $4::jsonb, $5, $6, $7, $8, $9, $10, clock_timestamp())
       ON CONFLICT (id) DO UPDATE SET
         term = EXCLUDED.term,
         aliases = EXCLUDED.aliases,
         weight = EXCLUDED.weight,
         context = EXCLUDED.context,
         is_enabled = EXCLUDED.is_enabled,
         updated_at = EXCLUDED.updated_at,
         deleted_at = EXCLUDED.deleted_at,
         server_synced_at = GREATEST(clock_timestamp(), vocabulary_entries.server_synced_at + interval '1 microsecond')
       WHERE vocabulary_entries.user_id = EXCLUDED.user_id
         AND vocabulary_entries.updated_at <= EXCLUDED.updated_at`,
      [
        id,
        userId,
        term || existingById?.term || 'deleted',
        JSON.stringify(aliases),
        weight,
        context,
        isEnabled,
        createdAt,
        updatedAt,
        deletedAt,
      ],
    );
    return { applied: true, status: 'applied', sourceId: id };
  }

  async #upsertTranscriptionItem(client, userId, item, fallbackDate) {
    const id = normalizeUuid(item?.id) ?? randomUUID();
    const deletedAt = parseNullableTimestamp(item?.deletedAt);
    const text = typeof item?.text === 'string' ? item.text : '';
    if (!text.trim() && !deletedAt) return { applied: false, status: 'skipped', sourceId: id };

    const existingByIdRes = await client.query(
      `SELECT id, user_id, updated_at, text FROM transcriptions WHERE id = $1 LIMIT 1`,
      [id],
    );
    const existingById = existingByIdRes.rows[0];
    if (existingById && existingById.user_id !== userId) {
      return { applied: false, status: 'crossTenant', sourceId: id, skippedCrossTenant: true };
    }

    const recordedAt = parseTimestamp(item?.recordedAt, fallbackDate);
    const updatedAt = parseTimestamp(item?.updatedAt, recordedAt);
    if (existingById && updatedAt < existingById.updated_at) {
      return { applied: false, status: 'stale', sourceId: id };
    }

    let sourceRecordId = normalizeUuid(item?.sourceRecordId);
    if (sourceRecordId === id) {
      sourceRecordId = null;
    } else if (sourceRecordId) {
      const parentCheck = await client.query(
        `SELECT 1 FROM transcriptions WHERE id = $1 AND user_id = $2 LIMIT 1`,
        [sourceRecordId, userId],
      );
      if (parentCheck.rowCount === 0) {
        sourceRecordId = null;
      }
    }

    const modelName = typeof item?.modelName === 'string' && item.modelName.trim()
      ? item.modelName.trim().slice(0, 120)
      : 'Parakeet Ultra';
    const durationSeconds = Number.isFinite(Number(item?.durationSeconds))
      ? Number(item.durationSeconds)
      : null;
    const processingMs = Number.isFinite(Number(item?.processingMs))
      ? Math.round(Number(item.processingMs))
      : null;
    const targetAppName = typeof item?.targetAppName === 'string' && item.targetAppName.trim()
      ? item.targetAppName.trim().slice(0, 120)
      : null;
    const origin = VALID_ORIGINS.has(item?.origin) ? item.origin : 'local';
    const deviceName = typeof item?.deviceName === 'string' && item.deviceName.trim()
      ? item.deviceName.trim().slice(0, 120)
      : null;
    const devicePlatform = item?.devicePlatform ? normalizePlatform(item.devicePlatform) : null;
    const speakerNames = item?.speakerNames && typeof item.speakerNames === 'object' && !Array.isArray(item.speakerNames)
      ? JSON.stringify(item.speakerNames)
      : null;

    await client.query(
      `INSERT INTO transcriptions
         (id, user_id, source_record_id, text, recorded_at, model_name, duration_seconds, processing_ms,
          target_app_name, origin, device_name, device_platform, speaker_names, updated_at, deleted_at, server_synced_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13::jsonb, $14, $15, clock_timestamp())
       ON CONFLICT (id) DO UPDATE SET
         source_record_id = EXCLUDED.source_record_id,
         text = EXCLUDED.text,
         recorded_at = EXCLUDED.recorded_at,
         model_name = EXCLUDED.model_name,
         duration_seconds = EXCLUDED.duration_seconds,
         processing_ms = EXCLUDED.processing_ms,
         target_app_name = EXCLUDED.target_app_name,
         origin = EXCLUDED.origin,
         device_name = EXCLUDED.device_name,
         device_platform = EXCLUDED.device_platform,
         speaker_names = EXCLUDED.speaker_names,
         updated_at = EXCLUDED.updated_at,
         deleted_at = EXCLUDED.deleted_at,
         server_synced_at = GREATEST(clock_timestamp(), transcriptions.server_synced_at + interval '1 microsecond')
       WHERE transcriptions.user_id = EXCLUDED.user_id
         AND transcriptions.updated_at <= EXCLUDED.updated_at`,
      [
        id,
        userId,
        sourceRecordId,
        text || existingById?.text || '',
        recordedAt,
        modelName,
        durationSeconds,
        processingMs,
        targetAppName,
        origin,
        deviceName,
        devicePlatform,
        speakerNames,
        updatedAt,
        deletedAt,
      ],
    );
    return { applied: true, status: 'applied', sourceId: id };
  }

  async #upsertPromptItem(client, userId, item, fallbackDate) {
    const id = normalizeUuid(item?.id) ?? randomUUID();
    const deletedAt = parseNullableTimestamp(item?.deletedAt);
    const name = typeof item?.name === 'string' ? item.name.trim() : '';
    const systemPrompt = typeof item?.systemPrompt === 'string' ? item.systemPrompt : '';
    if ((!name || !systemPrompt.trim()) && !deletedAt) return { applied: false, status: 'skipped', sourceId: id };

    const existingByIdRes = await client.query(
      `SELECT id, user_id, name, system_prompt, updated_at
       FROM correction_prompts WHERE id = $1 LIMIT 1`,
      [id],
    );
    const existingById = existingByIdRes.rows[0];
    if (existingById && existingById.user_id !== userId) {
      return { applied: false, status: 'crossTenant', sourceId: id, skippedCrossTenant: true };
    }

    const updatedAt = parseTimestamp(item?.updatedAt, fallbackDate);
    if (existingById && updatedAt < existingById.updated_at) {
      return { applied: false, status: 'stale', sourceId: id };
    }

    await client.query(
      `INSERT INTO correction_prompts
         (id, user_id, name, system_prompt, is_active, updated_at, deleted_at, server_synced_at)
       VALUES ($1, $2, $3, $4, $5, $6, $7, clock_timestamp())
       ON CONFLICT (id) DO UPDATE SET
         name = EXCLUDED.name,
         system_prompt = EXCLUDED.system_prompt,
         is_active = EXCLUDED.is_active,
         updated_at = EXCLUDED.updated_at,
         deleted_at = EXCLUDED.deleted_at,
         server_synced_at = GREATEST(clock_timestamp(), correction_prompts.server_synced_at + interval '1 microsecond')
       WHERE correction_prompts.user_id = EXCLUDED.user_id
         AND correction_prompts.updated_at <= EXCLUDED.updated_at`,
      [
        id,
        userId,
        name || existingById?.name || 'Prompt',
        systemPrompt || existingById?.system_prompt || '',
        Boolean(item?.isActive),
        updatedAt,
        deletedAt,
      ],
    );
    return { applied: true, status: 'applied', sourceId: id };
  }

  async #upsertPreferences(client, userId, prefInput, fallbackDate) {
    const rawValues = prefInput?.values && typeof prefInput.values === 'object' && !Array.isArray(prefInput.values)
      ? prefInput.values
      : (!Array.isArray(prefInput) && !prefInput?.values ? prefInput : null);
    if (!rawValues) return 'skipped';

    const cleanValues = { ...rawValues };
    delete cleanValues.updatedAt;
    const updatedAt = parseTimestamp(prefInput.updatedAt, fallbackDate);

    const existingRes = await client.query(
      `SELECT updated_at FROM user_preferences WHERE user_id = $1 LIMIT 1`,
      [userId],
    );
    const existing = existingRes.rows[0];
    if (existing && updatedAt < existing.updated_at) {
      return 'stale';
    }

    await client.query(
      `INSERT INTO user_preferences (user_id, preferences, updated_at, server_synced_at)
       VALUES ($1, $2::jsonb, $3, clock_timestamp())
       ON CONFLICT (user_id) DO UPDATE SET
         preferences = EXCLUDED.preferences,
         updated_at = EXCLUDED.updated_at,
         server_synced_at = GREATEST(clock_timestamp(), user_preferences.server_synced_at + interval '1 microsecond')
       WHERE user_preferences.updated_at <= EXCLUDED.updated_at`,
      [userId, JSON.stringify(cleanValues), updatedAt],
    );
    return 'applied';
  }
}
