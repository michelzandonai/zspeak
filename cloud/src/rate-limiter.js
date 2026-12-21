const KNOWN_RATE_LIMIT_BUCKETS = new Set([
  'login-ip',
  'login-email',
  'login-account',
  'register',
  'change-pw',
  'sync-push',
]);

function resolveBucketName(key) {
  if (typeof key !== 'string') return 'default';
  const separator = key.indexOf(':');
  if (separator <= 0) return 'default';
  const prefix = key.slice(0, separator);
  return KNOWN_RATE_LIMIT_BUCKETS.has(prefix) ? prefix : 'default';
}

export class FixedWindowRateLimiter {
  // Maps LRU independentes por namespace evitam que rajadas de IPs evictem limite por e-mail e vice-versa.
  #buckets = new Map();
  #limit;
  #windowMs;
  #maxEntries;

  constructor({ limit = 20, windowMs = 15 * 60 * 1000, maxEntries = 10_000 } = {}) {
    this.#limit = limit;
    this.#windowMs = windowMs;
    this.#maxEntries = Math.max(1, maxEntries);
  }

  #getBucket(name) {
    let bucket = this.#buckets.get(name);
    if (!bucket) {
      bucket = { entries: new Map(), lastPruneAt: 0 };
      this.#buckets.set(name, bucket);
    }
    return bucket;
  }

  consume(key) {
    const now = Date.now();
    const bucket = this.#getBucket(resolveBucketName(key));
    const entries = bucket.entries;
    const current = entries.get(key);
    let entry;

    if (current) {
      entries.delete(key);
      entry = current.resetAt <= now
        ? { count: 0, resetAt: now + this.#windowMs }
        : current;
    } else {
      if (entries.size >= this.#maxEntries) {
        const pruneInterval = Math.min(1000, this.#windowMs);
        if (now - bucket.lastPruneAt >= pruneInterval) {
          this.#prune(entries, now);
          bucket.lastPruneAt = now;
        }
        // Evicção LRU (O(1) via ordem de inserção do Map) evita lockout global sob saturação.
        while (entries.size >= this.#maxEntries) {
          const oldestKey = entries.keys().next().value;
          if (oldestKey === undefined) break;
          entries.delete(oldestKey);
        }
      }
      entry = { count: 0, resetAt: now + this.#windowMs };
    }

    entry.count += 1;
    entries.set(key, entry);

    return {
      allowed: entry.count <= this.#limit,
      remaining: Math.max(0, this.#limit - entry.count),
      retryAfterSeconds: Math.max(1, Math.ceil((entry.resetAt - now) / 1000)),
    };
  }

  #prune(entries, now) {
    for (const [key, entry] of entries) {
      if (entry.resetAt <= now) entries.delete(key);
    }
  }
}
