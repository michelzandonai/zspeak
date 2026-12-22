# Comunicação Remota Segura: VPS HTTPS, Cloud Sync e OTA

O servidor remoto embarcado no `zspeak` (`RemoteBridgeServer`) aceita exclusivamente rotas de status, histórico e transcrição de áudio para texto. Não existe terminal, shell, execução de comandos nem leitura de arquivos locais do Mac.

## Garantias ativas nos apps

- **Opt-in seguro no Mac:** em novas instalações, o servidor remoto inicia desabilitado (`isEnabled = false`) e restrito a loopback (`loopbackOnly` em `127.0.0.1:48731`), sem abrir portas na LAN sem opt-in explícito em **Ajustes → Dispositivos**.
- **Segredos fora de texto puro:**
  - **macOS:** token Bearer de 192 bits armazenado no **Keychain** (`service: com.zspeak.app.remoteBridge`, `account: authToken`, com migração automática do `UserDefaults` legado) e mascarado na URL exibida na UI (`?token=••••••••`) quando `revealToken` está oculto.
    - A leitura ocorre fora da main thread, só no primeiro uso (servidor ativo ou tela Dispositivos aberta). O macOS pode pedir a senha após uma atualização; o app abre normalmente e o servidor só escuta depois da resposta. O token do Cloud Sync segue a mesma regra e só é lido quando há conta conectada. Se o acesso for negado, os pareamentos salvos são preservados e o servidor fica desligado até uma nova leitura.
  - **iOS:** token do Remote Bridge e token Cloud Sync no **Keychain compartilhado** (`keychain-access-groups: $(AppIdentifierPrefix)com.michelzandonai.zspeak.shared`) entre App e Keyboard Extension + ATS restrito (`NSAllowsLocalNetworking = true`).
  - **Android:** tokens cifrados em repouso com **AES-256-GCM** no **Android Keystore**, `android:allowBackup="false"` e HTTPS obrigatório fora da LAN (`network_security_config.xml`).
- **Anti-força-bruta e limites:** `429 Too Many Requests` após 10 falhas em 60 s (bloqueio de 5 min com `Retry-After`), limite de 32 conexões simultâneas (`503`), timeout de leitura de 15 s (`408`) e áudio limitado a `25 MB` / 10 min em RAM.
- **Cadastro Cloud fechado por padrão:** `POST /api/auth/register` retorna `403 REGISTRATION_CLOSED` a menos que `ZSPEAK_ALLOW_PUBLIC_REGISTRATION=true` ou um `ZSPEAK_REGISTER_INVITE_CODE` válido (comparado em constant-time) seja enviado em `inviteCode`.

---

## Arquitetura consolidada na VPS (`deploy/vps/`)

Os arquivos versionados `deploy/vps/nginx.zspeak-edge.conf` e `deploy/vps/Caddyfile.example` expõem em HTTPS apenas as rotas necessárias, mantendo `location / { return 403; }` no final:

| Rota pública HTTPS | Destino local na VPS | Proteção |
| --- | --- | --- |
| `/v1/ping`, `/v1/transcribe`, `/v1/remote/*` (inclui `/v1/remote/history`) | Túnel SSH reverso (`127.0.0.1:48731`) | Bearer 192 bits no Mac |
| `/api/*` (Auth, Cloud Sync `/api/sync*`, `/api/ota/latest`) | Backend `cloud/` (`127.0.0.1:48741`) | Bearer / Cookie `HttpOnly` |
| `/v1/ota/latest` | `/opt/zspeak/ota/latest.json` | `auth_request /_zspeak_auth` |
| `/ota/<OTA_TOKEN>/*` | `/opt/zspeak/ota/` (IPA, manifest, APK) | Token hexadecimal aleatório (`openssl rand -hex 16`) |

Consulte `deploy/vps/README.md` para detalhes das variáveis do backend `cloud/` e materialização do template Nginx com placeholder `__OTA_TOKEN__`.

---

## Opção 1 — VPS em HTTPS com túnel reverso sem shell

Neste modelo, o Mac abre um túnel SSH **somente de saída** para a VPS encaminhando apenas `127.0.0.1:48731`. A VPS não possui acesso de volta ao Mac.

1. **Na VPS**, crie um usuário dedicado sem shell (`/usr/sbin/nologin`, sem senha e sem `sudo`) e restrinja `authorized_keys` conforme `deploy/vps/authorized_keys.example`:
   - `restrict,port-forwarding,permitlisten="127.0.0.1:48731",command="/bin/false"`
   - Em `/etc/ssh/sshd_config`, mantenha `AllowTcpForwarding remote` e `GatewayPorts no`.
2. **Na VPS**, materialize `/opt/zspeak/nginx.conf` a partir de `deploy/vps/nginx.zspeak-edge.conf` substituindo `__OTA_TOKEN__` por um token aleatório gerado com `openssl rand -hex 16` (nunca commitado no Git), valide com `nginx -t` e rode o container `zspeak-edge` isolado (`--read-only`, `--memory 32m`, `--cpus 0.25`).
3. **Na VPS**, suba o serviço `cloud/` (`cloud/docker-compose.yml`) em `127.0.0.1:48741` com `POSTGRES_PASSWORD` forte e `ZSPEAK_REGISTER_INVITE_CODE` (ou registro fechado).
4. **No Mac**, configure o `LaunchAgent` baseado em `deploy/vps/com.zspeak.vps-tunnel.plist.example` encaminhando `-R 127.0.0.1:48731:127.0.0.1:48731`.
5. **No zspeak (Ajustes → Dispositivos):**
   - Habilite o servidor remoto com **Isolamento de rede: Apenas local (Túnel VPS)**.
   - Preencha **URL externa HTTPS (VPS)** com `https://<seu-dominio-vps>` e clique em **Usar**.
   - Pareie iPhone e Android via QR Code ou código `zspeak://pair`.

---

## Publicação OTA segura (`scripts/publish_mobile_ota.sh`)

Nenhum segredo (token OTA, host da VPS, Team ID, UDID ou senhas de keystore) fica salvo no repositório. Crie `~/.config/zspeak/ota.env` (com permissão `600`, ignorado pelo `.gitignore`):

```bash
ZSPEAK_OTA_VPS_HOST="root@seu-servidor"
ZSPEAK_OTA_DOMAIN="zspeak.seu-dominio.com:8444"
ZSPEAK_IOS_TEAM_ID="SEU_TEAM_ID"
ZSPEAK_IOS_DEVICE_UDID="SEU_UDID_IPHONE"
ZSPEAK_ANDROID_KEYSTORE_PATH="$HOME/.config/zspeak/zspeak-release.jks"
ZSPEAK_ANDROID_KEYSTORE_PASSWORD="..."
ZSPEAK_ANDROID_KEY_ALIAS="zspeak"
ZSPEAK_ANDROID_KEY_PASSWORD="..."
```

Comandos comuns:

```bash
# Publica iOS Ad Hoc + Android Release assinado (gera token OTA na VPS se ainda não existir)
./scripts/publish_mobile_ota.sh --notes "Resumo da versão"

# Rotaciona o token do canal OTA na VPS via openssl rand -hex 16 e republica artefatos
./scripts/publish_mobile_ota.sh --rotate-token --notes "Rotação de canal OTA"
```

Durante a validação pós-publicação, o script lê o token Bearer do Remote Bridge diretamente do **Keychain do macOS** (`com.zspeak.app.remoteBridge` / `authToken`), com fallback para `ZSPEAK_REMOTE_BRIDGE_TOKEN`.

---

## Opção 2 — Tailscale com ACL de porta única

Se preferir evitar domínio público exposto na internet, use Tailscale nos aparelhos (com MagicDNS `*.ts.net`) e restrinja a ACL para permitir apenas TCP `48731`:

```json
{
  "acls": [
    {
      "action": "accept",
      "src": ["autogroup:member"],
      "dst": ["tag:zspeak-mac:48731"]
    }
  ]
}
```
