export class FixedWindowRateLimiter {
  #entries = new Map();
  #limit;
  #windowMs;
  #maxEntries;
  #lastPruneAt = 0;

  constructor({ limit = 10, windowMs = 15 * 60 * 1000, maxEntries = 10_000 } = {}) {
    this.#limit = limit;
    this.#windowMs = windowMs;
    this.#maxEntries = Math.max(1, maxEntries);
  }

  consume(key) {
    const now = Date.now();
    const current = this.#entries.get(key);
    let entry;

    if (current) {
      this.#entries.delete(key);
      entry = current.resetAt <= now
        ? { count: 0, resetAt: now + this.#windowMs }
        : current;
    } else {
      if (this.#entries.size >= this.#maxEntries) {
        const pruneInterval = Math.min(1000, this.#windowMs);
        if (now - this.#lastPruneAt >= pruneInterval) {
          this.#prune(now);
          this.#lastPruneAt = now;
        }
        // Evicção LRU (O(1) via ordem de inserção do Map) evita lockout global sob saturação.
        while (this.#entries.size >= this.#maxEntries) {
          const oldestKey = this.#entries.keys().next().value;
          if (oldestKey === undefined) break;
          this.#entries.delete(oldestKey);
        }
      }
      entry = { count: 0, resetAt: now + this.#windowMs };
    }

    entry.count += 1;
    this.#entries.set(key, entry);

    return {
      allowed: entry.count <= this.#limit,
      remaining: Math.max(0, this.#limit - entry.count),
      retryAfterSeconds: Math.max(1, Math.ceil((entry.resetAt - now) / 1000)),
    };
  }

  #prune(now) {
    for (const [key, entry] of this.#entries) {
      if (entry.resetAt <= now) this.#entries.delete(key);
    }
  }
}
