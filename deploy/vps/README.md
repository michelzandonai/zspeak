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
| `ZSPEAK_TOMBSTONE_RETENTION_DAYS` | `30` | Dias de retenção para compactação automática de tombstones deletados |
| `ZSPEAK_OTA_LATEST_FILE` | `/opt/zspeak/ota/latest.json` | Arquivo servido por `GET /api/ota/latest` (autenticado via sessão Cloud) |

### Site (`site/`)

- Configure `CLOUD_API_URL=http://127.0.0.1:48741` (ou `DATABASE_URL`) para que o site use exatamente a mesma base de usuários, política de senha e sessões `HttpOnly` do `cloud/`, sem banco JSON paralelo.
