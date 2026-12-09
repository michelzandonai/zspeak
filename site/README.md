# Site do zspeak

Site em React com API Node para apresentação do produto e acesso autenticado aos downloads. A autenticação é unificada com o backend `cloud/` (PostgreSQL compartilhado, mesma política de senha e cookie `HttpOnly`).

## Modos de autenticação

1. **Unificado via `CLOUD_API_URL` (recomendado na VPS/produção):** defina `CLOUD_API_URL=http://127.0.0.1:48741` (serviço `zspeak-api` de `cloud/`). O site delega `/api/auth/*` ao backend `cloud/` usando `X-Auth-Mode: cookie` (sem expor `token` Bearer no JSON) e valida `/api/downloads` e `/api/entitlements` contra a mesma sessão PostgreSQL.
2. **Direto via `DATABASE_URL`:** conecta diretamente ao mesmo PostgreSQL de `cloud/` sem usar JSON paralelo.
3. **Fallback local (apenas dev/testes):** quando nem `CLOUD_API_URL` nem `DATABASE_URL` estão definidos, usa `site/data/zspeak.json` com a mesma política de senha (8+ caracteres, letras e números) e cadastro fechado por padrão (`ZSPEAK_ALLOW_PUBLIC_REGISTRATION=true` ou `ZSPEAK_REGISTER_INVITE_CODE`).

## Rodar localmente

Requer Node.js 22 ou superior.

```bash
cd site
npm install
CLOUD_API_URL=http://127.0.0.1:48741 npm run dev -- --host 127.0.0.1 --port 4173 --strictPort
```

- Site: `http://127.0.0.1:4173`
- API do site: `http://127.0.0.1:4174`

## Validar

```bash
npm test
npm run build
```

## Segurança

- senha com `scrypt` e política unificada (8 a 128 caracteres, letras e números);
- cadastro fechado por padrão (`403 REGISTRATION_CLOSED` ou `403 INVALID_INVITE_CODE` com `timingSafeEqual`);
- token de sessão persistido apenas como hash SHA-256 e nunca devolvido no JSON em sessões web por cookie;
- cookie `HttpOnly`, `SameSite=Strict` e `Secure` + prefixo `__Host-` em produção;
- verificação same-origin para CORS/CSRF;
- rate limit por IP e por combinação IP/conta;
- downloads e catálogo protegidos por sessão e entitlement `zspeak-desktop`.
