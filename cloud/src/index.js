import { createPool, runMigrations } from './db.js';
import { createCloudApp } from './app.js';
import { CloudRepository, DEFAULT_TOMBSTONE_RETENTION_DAYS } from './repository.js';

const port = Number(process.env.PORT ?? 4174);
const host = process.env.HOST ?? '0.0.0.0';
const retentionDays = Number.parseInt(process.env.ZSPEAK_TOMBSTONE_RETENTION_DAYS ?? '', 10);
const tombstoneRetentionDays = Number.isInteger(retentionDays) && retentionDays >= 1
  ? retentionDays
  : DEFAULT_TOMBSTONE_RETENTION_DAYS;
const COMPACTION_INTERVAL_MS = 24 * 60 * 60 * 1000;

const pool = createPool();
await runMigrations(pool);
const repo = new CloudRepository(pool);

async function runCompactionSafe() {
  try {
    const result = await repo.compactDeletedTombstones({ olderThanDays: tombstoneRetentionDays });
    if (result.total > 0) {
      console.log(`Compactação de tombstones (>${result.olderThanDays}d):`, result);
    }
  } catch (error) {
    console.error('Falha na compactação periódica de tombstones:', error);
  }
}

await runCompactionSafe();
const compactionTimer = setInterval(runCompactionSafe, COMPACTION_INTERVAL_MS);
compactionTimer.unref();

const server = await createCloudApp({ pool, repo });
server.listen(port, host, () => {
  console.log(`zspeak Cloud API em http://${host}:${port}`);
});

async function shutdown(signal) {
  console.log(`Encerrando (${signal})...`);
  clearInterval(compactionTimer);
  server.close(async () => {
    await pool.end();
    process.exit(0);
  });
}

process.on('SIGINT', () => shutdown('SIGINT'));
process.on('SIGTERM', () => shutdown('SIGTERM'));
