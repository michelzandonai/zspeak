import { randomBytes, scrypt as scryptCallback, timingSafeEqual } from 'node:crypto';
import { promisify } from 'node:util';

const scrypt = promisify(scryptCallback);
const KEY_LENGTH = 64;
const PARAMETERS = Object.freeze({ N: 32768, r: 8, p: 1, maxmem: 64 * 1024 * 1024 });
const MAX_CONCURRENT_SCRYPT = 1;
const MAX_QUEUED_SCRYPT = 32;

export function createConcurrencyLimiter(maxConcurrent = 1, maxQueue = 32) {
  let active = 0;
  let peakActive = 0;
  const queue = [];

  const run = (fn) => new Promise((resolve, reject) => {
    const execute = () => {
      active += 1;
      if (active > peakActive) peakActive = active;
      Promise.resolve()
        .then(fn)
        .then(resolve, reject)
        .finally(() => {
          active -= 1;
          const next = queue.shift();
          if (next) next();
        });
    };

    if (active < maxConcurrent) {
      execute();
    } else if (queue.length < maxQueue) {
      queue.push(execute);
    } else {
      const error = new Error('Serviço ocupado. Tente novamente em instantes.');
      error.status = 503;
      reject(error);
    }
  });

  return {
    run,
    stats: () => ({ active, queued: queue.length, peakActive }),
  };
}

// Serializa scrypt (32 MiB nativos/op) para evitar picos simultâneos e OOM no container.
const scryptLimiter = createConcurrencyLimiter(MAX_CONCURRENT_SCRYPT, MAX_QUEUED_SCRYPT);

export function getScryptConcurrencyStats() {
  return scryptLimiter.stats();
}

export async function hashPassword(password) {
  const salt = randomBytes(16);
  const derivedKey = await scryptLimiter.run(() => scrypt(password, salt, KEY_LENGTH, PARAMETERS));

  return [
    'scrypt',
    PARAMETERS.N,
    PARAMETERS.r,
    PARAMETERS.p,
    salt.toString('base64url'),
    Buffer.from(derivedKey).toString('base64url'),
  ].join('$');
}

export async function verifyPassword(password, encodedHash) {
  try {
    const [algorithm, rawN, rawR, rawP, rawSalt, rawExpected] = String(encodedHash).split('$');
    if (algorithm !== 'scrypt') return false;

    const expected = Buffer.from(rawExpected, 'base64url');
    const salt = Buffer.from(rawSalt, 'base64url');
    const parameters = {
      N: Number(rawN),
      r: Number(rawR),
      p: Number(rawP),
      maxmem: 64 * 1024 * 1024,
    };

    if (expected.length !== KEY_LENGTH || salt.length < 16) return false;
    if (parameters.N !== PARAMETERS.N || parameters.r !== PARAMETERS.r || parameters.p !== PARAMETERS.p) {
      return false;
    }

    const actual = Buffer.from(
      await scryptLimiter.run(() => scrypt(password, salt, expected.length, parameters)),
    );
    return timingSafeEqual(actual, expected);
  } catch (error) {
    if (error?.status === 503) throw error;
    return false;
  }
}
