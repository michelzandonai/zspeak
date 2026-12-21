import { readdir, readFile } from 'node:fs/promises';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';

const { Pool } = pg;
const SRC_DIR = path.dirname(fileURLToPath(import.meta.url));
export const DEFAULT_MIGRATIONS_DIR = path.resolve(SRC_DIR, '../migrations');

export function resolvePoolConfig(connectionString = process.env.DATABASE_URL, env = process.env) {
  const base = {
    max: 12,
    idleTimeoutMillis: 30_000,
    connectionTimeoutMillis: 10_000,
  };
  if (connectionString) {
    return { ...base, connectionString };
  }
  if (env.PGHOST && env.PGUSER && env.PGDATABASE) {
    const parsedPort = env.PGPORT ? Number.parseInt(env.PGPORT, 10) : 5432;
    if (!Number.isInteger(parsedPort) || parsedPort < 1 || parsedPort > 65535) {
      throw new Error('PGPORT inválida');
    }
    return {
      ...base,
      host: env.PGHOST,
      port: parsedPort,
      user: env.PGUSER,
      password: env.PGPASSWORD,
      database: env.PGDATABASE,
    };
  }
  throw new Error('DATABASE_URL ou variáveis PGHOST/PGUSER/PGDATABASE não configuradas');
}

export function createPool(connectionString = process.env.DATABASE_URL) {
  return new Pool(resolvePoolConfig(connectionString));
}

export async function runMigrations(pool, migrationsDir = DEFAULT_MIGRATIONS_DIR) {
  const files = (await readdir(migrationsDir))
    .filter((name) => !name.startsWith('.') && name.endsWith('.sql'))
    .sort();

  const client = await pool.connect();
  try {
    await client.query(`
      CREATE TABLE IF NOT EXISTS schema_migrations (
        version text PRIMARY KEY,
        applied_at timestamptz NOT NULL DEFAULT now()
      );
    `);

    const appliedResult = await client.query('SELECT version FROM schema_migrations');
    const applied = new Set(appliedResult.rows.map((row) => row.version));

    for (const file of files) {
      if (applied.has(file)) continue;
      const sql = await readFile(path.join(migrationsDir, file), 'utf8');
      await client.query('BEGIN');
      try {
        await client.query(sql);
        await client.query('INSERT INTO schema_migrations (version) VALUES ($1)', [file]);
        await client.query('COMMIT');
      } catch (error) {
        await client.query('ROLLBACK');
        throw error;
      }
    }
  } finally {
    client.release();
  }
}
