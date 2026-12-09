import { createPool, runMigrations } from '../src/db.js';
import { CloudRepository, DEFAULT_TOMBSTONE_RETENTION_DAYS } from '../src/repository.js';

const parsedDays = Number.parseInt(process.argv[2] ?? process.env.ZSPEAK_TOMBSTONE_RETENTION_DAYS ?? '', 10);
const olderThanDays = Number.isInteger(parsedDays) && parsedDays >= 1
  ? parsedDays
  : DEFAULT_TOMBSTONE_RETENTION_DAYS;

const pool = createPool();
try {
  await runMigrations(pool);
  const repo = new CloudRepository(pool);
  const result = await repo.compactDeletedTombstones({ olderThanDays });
  console.log(JSON.stringify({ ok: true, ...result }));
} finally {
  await pool.end();
}
