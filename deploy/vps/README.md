# Deploy na VPS (`deploy/vps/`)

Arquivos versionados de referência para publicar o edge HTTPS do **zspeak** na VPS sem drift entre produção e repositório.

## Portas locais na VPS (loopback)

| Porta local | Serviço | Rotas publicadas no edge |
| --- | --- | --- |
| `127.0.0.1:48731` | Túnel SSH reverso do Mac (`RemoteBridgeServer`) | `/v1/ping`, `/v1/transcribe`, `/v1/remote/*` (inclui `/v1/remote/history`), `/_zspeak_auth` (interno para `/v1/ota/latest`) |
| `127.0.0.1:48741` | API `cloud/` (`cloud/docker-compose.yml`) | `/api/*` (`client_max_body_size 4m`, `X-Forwarded-Proto`) |
| `/opt/zspeak/ota/` | Artefatos estáticos OTA (iOS IPA, manifest, Android APK) | `/v1/ota/latest` (protegido via `auth_request`) e `/ota/<OTA_TOKEN>/*` |

Qualquer outra rota cai no catch-all `location / { return 403; }`.

## Variáveis e placeholders obrigatórios (fora do Git)

### Edge proxy (`nginx.zspeak-edge.conf` / `Caddyfile.example`)

- **`__OTA_TOKEN__` (Nginx) / `ZSPEAK_OTA_TOKEN` (Caddy):** segredo hexadecimal aleatório do canal OTA (gerar com `openssl rand -hex 16`). **Nunca** commitar token real no repositório.
- **Domínio / TLS:** ajuste `server_name`, `ssl_certificate` e `ssl_certificate_key` conforme o certificado Let's Encrypt da VPS.

Exemplo para materializar `/opt/zspeak/nginx.conf` a partir do template versionado e validar sintaxe antes de recarregar:

```bash
export ZSPEAK_OTA_TOKEN="$(openssl rand -hex 16)" # ou leia de /opt/zspeak/ota.env
sed "s/__OTA_TOKEN__/${ZSPEAK_OTA_TOKEN}/g" deploy/vps/nginx.zspeak-edge.conf > /opt/zspeak/nginx.conf

docker run --rm \
  -v /opt/zspeak/nginx.conf:/etc/nginx/nginx.conf:ro \
  -v /etc/letsencrypt:/etc/letsencrypt:ro \
  -v /opt/zspeak/ota:/opt/zspeak/ota:ro \
  nginx:alpine nginx -t
```

> Os marcadores `# zspeak-ota-auth-start`..`# zspeak-ota-auth-end` e `# zspeak-ota-start`..`# zspeak-ota-end` são preservados para compatibilidade com `scripts/publish_mobile_ota.sh`.

### Backend Cloud Sync (`cloud/docker-compose.yml`)

| Variável | Padrão | Descrição |
| --- | --- | --- |
| `POSTGRES_DB` | `zspeak` | Nome do banco PostgreSQL |
| `POSTGRES_USER` | `zspeak` | Usuário PostgreSQL |
| `POSTGRES_PASSWORD` | *(obrigatória)* | Senha forte do PostgreSQL |
| `ZSPEAK_ALLOW_PUBLIC_REGISTRATION` | `false` | Cadastro público **fechado por padrão** (`403 REGISTRATION_CLOSED`) |
| `ZSPEAK_REGISTER_INVITE_CODE` | *(vazio)* | Quando definido (e cadastro público `false`), libera `/api/auth/register` apenas com `inviteCode` igual em comparação constant-time (`timingSafeEqual`) |
| `ZSPEAK_ALLOWED_HOSTS` | `zspeak.barberon.zandonais.com:8444,127.0.0.1,localhost,::1` | Allowlist de `Host` aceitos em `requestOrigin` (se omitida fora do Compose, aceita apenas loopback `127.0.0.1`, `localhost`, `::1`) |
| `ZSPEAK_TOMBSTONE_RETENTION_DAYS` | `30` | Dias de retenção para compactação automática de tombstones deletados |
| `ZSPEAK_OTA_LATEST_FILE` | `/opt/zspeak/ota/latest.json` | Arquivo servido por `GET /api/ota/latest` (autenticado via sessão Cloud) |

## Rate limit de borda (Nginx)

- `/api/auth/login` e `/api/auth/register` usam zona dedicada `zspeak_auth` (`rate=10r/m`, `burst=10 nodelay`, `limit_req_status 429`, `client_max_body_size 32k`).
- As demais rotas `/api/*` continuam na zona `zspeak_cloud` (`rate=20r/s`).

## Backup e restore do PostgreSQL (`backup-postgres.sh`)

O script `deploy/vps/backup-postgres.sh` executa `pg_dump --format=custom`, valida com `pg_restore --list`, gera `.sha256`, grava tudo com permissão `0600` (diretório `0700`), cifra opcionalmente via `age` ou `gpg` e aplica retenção por dias.

| Variável | Padrão | Descrição |
| --- | --- | --- |
| `BACKUP_DIR` | `/opt/zspeak/backups/postgres` | Destino absoluto dos backups (`0700`) |
| `POSTGRES_CONTAINER` | `zspeak-db` | Container usado quando `PG_DUMP_MODE=docker` |
| `PG_DUMP_MODE` | `docker` | `docker` ou `local` (sem senha em argumento de CLI; use `.pgpass`/`PGPASSWORD` no env) |
| `BACKUP_ENCRYPT_MODE` | `auto` | `auto` (cifra se `AGE_RECIPIENT`, `GPG_RECIPIENT` ou `BACKUP_GPG_FINGERPRINT` estiver definido), `age`, `gpg` ou `none` |
| `AGE_RECIPIENT` / `GPG_RECIPIENT` | *(vazio)* | Chave pública `age` ou ID/e-mail da chave pública `gpg` |
| `BACKUP_GPG_FINGERPRINT` | *(vazio)* | Fingerprint hexadecimal completo (40 ou 64 chars) para fixar a chave GPG em cron sem `--trust-model always` |
| `BACKUP_GPG_KEYRING_FILE` | *(vazio)* | Arquivo opcional de chave pública `.gpg`/`.asc` importado em keyring isolado temporário |
| `RETENTION_DAYS` | `14` | Remove backups e `.sha256` mais antigos que N dias |
| `VERIFY_BACKUP` | `true` | Executa `pg_restore --list` antes de cifrar e promover o arquivo |

Use `deploy/vps/backup-postgres.sh --dry-run` para validar configuração, ferramentas e resolução/confiança da chave GPG sem gravar dump nem aplicar retenção. Quando `BACKUP_GPG_FINGERPRINT` não é definido, o script exige chave confiável no keyring (`--trust-model pgp`).

### Cron diário recomendado (VPS)

```cron
# Instala em /opt/zspeak/bin/backup-postgres.sh (chmod 0700) com /opt/zspeak/backup.env (chmod 0600)
0 3 * * * set -a && . /opt/zspeak/backup.env && set +a && /opt/zspeak/bin/backup-postgres.sh 2>&1 | logger -t zspeak-backup
```

Copie os backups cifrados para armazenamento externo (fora da VPS) após a geração.

### Procedimento de restore (validar periodicamente em banco isolado)

```bash
cd /opt/zspeak/backups/postgres
BACKUP_FILE="zspeak-YYYYMMDDTHHMMSSZ.dump.age" # ou .dump.gpg / .dump
sha256sum -c "${BACKUP_FILE}.sha256"

# 1) Decifrar para arquivo temporario 0600 (pule se for .dump sem cifragem)
umask 077
age -d -i /caminho/chave-privada.age -o /tmp/restore.dump "$BACKUP_FILE"
# Ou com GPG:
# gpg --decrypt --output /tmp/restore.dump "$BACKUP_FILE"

# 2) Validar indice e restaurar (prefira testar antes em banco temporario!)
docker exec -i zspeak-db pg_restore --list < /tmp/restore.dump >/dev/null
docker exec -i zspeak-db pg_restore \
  -U zspeak -d zspeak --clean --if-exists --no-owner --no-acl \
  < /tmp/restore.dump
rm -f /tmp/restore.dump
```

### Site (`site/`)

- Configure `CLOUD_API_URL=http://127.0.0.1:48741` (ou `DATABASE_URL`) para que o site use exatamente a mesma base de usuários, política de senha e sessões `HttpOnly` do `cloud/`, sem banco JSON paralelo.
