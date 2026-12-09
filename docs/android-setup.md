# zspeak no Android (Release Assinado, Cloud Sync e OTA)

Use o teclado de voz nativo do **zspeak** em qualquer app Android com captura PCM16 16 kHz, **Cloud Sync** (histórico, vocabulário e preferências), atualizações **OTA** automáticas e proteção de credenciais via **Android Keystore (AES-256-GCM)**.

## Garantias de segurança no Android

- **Tokens cifrados em repouso:** o token Bearer do Remote Bridge e o token de sessão Cloud Sync são criptografados com **AES-256-GCM** usando chave gerada no **Android Keystore** (com migração transparente de instalações antigas).
- **Sem backup em nuvem do sistema:** `android:allowBackup="false"` no `AndroidManifest.xml`.
- **HTTPS obrigatório fora da rede local:** `network_security_config.xml` bloqueia HTTP cleartext globalmente (`cleartextTrafficPermitted="false"`), liberando HTTP apenas para `localhost`, `127.0.0.1`, emulador (`10.0.2.2`) e nomes de rede local/Tailscale (`*.local`, `*.lan`, `*.home.arpa`, `*.ts.net`).

---

## 1. Instalação (OTA Release Assinado)

### Via página OTA (recomendado)

1. Publique o release pelo Mac com `scripts/publish_mobile_ota.sh` (gera `app-release.apk` assinado via `assembleRelease`).
2. Abra o link HTTPS da página OTA no Android, baixe o APK e autorize a instalação.
3. Nas versões seguintes, o próprio app **zspeak** detecta atualizações automaticamente via `/api/ota/latest` (quando logado no Cloud Sync) com fallback para `/v1/ota/latest` (via Remote Bridge), verifica o **SHA-256** e abre o instalador.

### Compilação local de Release Assinado

Configure as variáveis de assinatura (fora do Git) e rode `assembleRelease`:

```bash
export ZSPEAK_ANDROID_KEYSTORE_PATH="$HOME/.config/zspeak/zspeak-release.jks"
export ZSPEAK_ANDROID_KEYSTORE_PASSWORD="..."
export ZSPEAK_ANDROID_KEY_ALIAS="zspeak"
export ZSPEAK_ANDROID_KEY_PASSWORD="..."

./android/gradlew -p android assembleRelease --no-daemon --console=plain
adb install -r android/app/build/outputs/apk/release/app-release.apk
```

*(Para desenvolvimento local ou emulador Android `10.0.2.2`, ainda é possível usar `./android/gradlew -p android assembleDebug` — nunca publique APK debug em produção.)*

---

## 2. Ativar o teclado e permissões

1. Abra o app **zspeak** no Android.
2. Toque em **Liberar mic** para conceder permissão de microfone (`RECORD_AUDIO`).
3. Toque em **Ativar IME** e habilite **zspeak (Voz via Mac)** nas configurações do Android.
4. Opcional: toque em **Liberar ícone flutuante** para manter um controle arrastável ao minimizar o teclado durante ditados longos.

---

## 3. Conta na Nuvem (Cloud Sync)

1. No card **CONTA E CLOUD SYNC** da tela inicial do app Android, informe a URL HTTPS do servidor (padrão: servidor Cloud da VPS) e toque em **Entrar** ou **Criar conta**.
2. Em servidores com cadastro fechado por convite, preencha o campo **Código de convite (opcional)**.
3. O sync bidirecional atualiza histórico de transcrições, vocabulário customizado e preferências do teclado usando paginação por `server_synced_at` (`nextCursor`/`hasMore`) e dirty-flags locais.
4. **Proteção de dados locais:** tanto o **Logout** quanto uma eventual expiração de sessão (**HTTP 401**) preservam integralmente seu histórico e vocabulário locais — basta entrar novamente para retomar a sincronização.

---

## 4. Parear com o Mac (VPS HTTPS ou Rede Local)

1. No Mac, abra **zspeak → Configurações → Dispositivos**.
2. Para uso fora de casa (5G/Wi-Fi externo), use **Isolamento de rede: Apenas local (Túnel VPS)** com sua URL HTTPS configurada (ver `docs/remote-security-vps.md`).
3. Copie o link `zspeak://pair?...` (ou escaneie o QR Code) e toque em **Colar código** no Android.
4. Toque em **Testar conexão** para confirmar o status **VPS TLS** (ou **Local** na LAN) e o modelo **Parakeet Ultra** pronto.

---

## 5. Usar em qualquer app

1. Em qualquer campo de texto (WhatsApp, Chrome, Slack), troque para o teclado **zspeak** (🌐).
2. Toque em **Falar** para iniciar e em **✓** para inserir o texto no cursor (segure **Último** para abrir o histórico sincronizado).
