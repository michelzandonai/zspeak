import { readFile } from 'node:fs/promises';
import { createPool, runMigrations } from '../src/db.js';
import { hashPassword } from '../src/password.js';
import { CloudRepository } from '../src/repository.js';

async function readStdin() {
  const chunks = [];
  for await (const chunk of process.stdin) {
    chunks.push(chunk);
  }
  return Buffer.concat(chunks).toString('utf8');
}

async function main() {
  const email = process.env.OWNER_EMAIL;
  const name = process.env.OWNER_NAME || 'Michel Zandonai';
  const password = process.env.OWNER_PASSWORD;
  const inputFile = process.argv[2];

  if (!email) {
    throw new Error('OWNER_EMAIL obrigatório');
  }

  const rawInput = inputFile && inputFile !== '-'
    ? await readFile(inputFile, 'utf8')
    : await readStdin();
  const payload = rawInput.trim() ? JSON.parse(rawInput) : {};

  const pool = createPool();
  try {
    await runMigrations(pool);
    const repo = new CloudRepository(pool);

    let user = await repo.findUserByEmail(email);
    let created = false;
    if (!user) {
      if (!password) {
        throw new Error('OWNER_PASSWORD obrigatório para criar conta inicial');
      }
      const passwordHash = await hashPassword(password);
      user = await repo.createUser({
        email,
        name,
        passwordHash,
        entitlements: ['zspeak-desktop', 'zspeak-mobile'],
      });
      created = true;
    }

    const pushResult = await repo.pushSync(user.id, {
      vocabulary: payload.vocabulary ?? [],
      transcriptions: payload.transcriptions ?? [],
      correctionPrompts: payload.correctionPrompts ?? [],
      preferences: payload.preferences ?? null,
    });

    const summary = {
      ok: true,
      created,
      userId: user.id,
      email: user.email,
      applied: pushResult.applied,
      rekeyedCount: Object.keys(pushResult.rekeyedVocabularyIds).length,
    };
    console.log(JSON.stringify(summary));
  } finally {
    await pool.end();
  }
}

await main();
