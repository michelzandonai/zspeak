import { createPool, runMigrations } from './db.js';

const pool = createPool();
try {
  await runMigrations(pool);
  console.log('Migrations aplicadas com sucesso.');
} finally {
  await pool.end();
}
