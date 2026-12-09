import { createApp, defaultDataFile } from './app.js';

const port = Number(process.env.PORT ?? 4174);
const host = process.env.HOST ?? '127.0.0.1';

const server = await createApp({
  cloudApiUrl: process.env.CLOUD_API_URL ?? process.env.ZSPEAK_CLOUD_API_URL ?? null,
  databaseUrl: process.env.DATABASE_URL ?? null,
  dataFile: process.env.ZSPEAK_DATA_FILE ?? defaultDataFile(),
  downloadDirectory: process.env.ZSPEAK_DOWNLOAD_DIR,
});

server.listen(port, host, () => {
  const backend = process.env.CLOUD_API_URL || process.env.ZSPEAK_CLOUD_API_URL
    ? `cloud (${process.env.CLOUD_API_URL || process.env.ZSPEAK_CLOUD_API_URL})`
    : (process.env.DATABASE_URL ? 'postgres' : 'local-json');
  console.log(`zspeak Site API disponível em http://${host}:${port} [auth=${backend}]`);
});
