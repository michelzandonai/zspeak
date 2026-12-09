# zspeak no iPhone (Local ANE, Remoto e Cloud Sync)

Use o **Parakeet Ultra** diretamente no teclado customizado do iPhone (`ZSpeakKeyboard`), escolhendo entre transcrição **100% local no Apple Neural Engine (Core ML)** ou **remota via Mac/VPS**, com histórico e vocabulário sincronizados pelo **Cloud Sync**.

## Arquitetura atual

- **App Companheiro (`ZSpeakIOS`) + Teclado (`ZSpeakKeyboard`)** compartilhando dados via App Group (`group.com.michelzandonai.zspeak`) e **Keychain compartilhado** (`keychain-access-groups: $(AppIdentifierPrefix)com.michelzandonai.zspeak.shared` — tokens nunca ficam em `UserDefaults`).
- **Motor padrão:** `Parakeet Ultra` 100% local no iPhone (~603 MB, baixado uma única vez no app).
- **Modo Remoto opcional:** envia apenas áudio PCM16 16 kHz para o Mac via **HTTPS na VPS** ou rede local (`NSAllowsLocalNetworking = true`, ATS ativo fora da LAN).
- **Áudio e bateria:** gravação com `.mixWithOthers` + Bluetooth (não pausa música/podcasts de fundo), remoção imediata do tap do microfone ao concluir e desativação rápida da sessão (`notifyOthersOnDeactivation`) + proteção contra capturas acidentais curtas ou ruído ambiente.

---

## 1. Instalação via OTA Ad Hoc (recomendado)

1. Publique uma nova versão pelo Mac usando `scripts/publish_mobile_ota.sh` (as credenciais de publicação ficam fora do Git em `~/.config/zspeak/ota.env`).
2. No iPhone, abra a URL HTTPS publicada no **Safari** (ou clique no banner **Nova versão disponível** dentro do próprio app **zspeak**).
3. Toque em **Instalar** e confirme no alerta do iOS — a atualização preserva modelo local, vocabulário, histórico e conta.

### Alternativa: compilar pelo Xcode (desenvolvimento)

1. Conecte o iPhone via USB-C e abra `ios/ZSpeakIOS.xcodeproj` no Xcode.
2. Em **Signing & Capabilities**, configure seu **Team** e o App Group `group.com.michelzandonai.zspeak` nos targets `ZSpeakIOS` e `ZSpeakKeyboard`.
3. Selecione seu iPhone e execute **⌘R (Run)**.

---

## 2. Ativar o teclado no iPhone

1. Acesse **Ajustes → Geral → Teclado → Teclados → Adicionar Novo Teclado → zspeak**.
2. Toque em **zspeak** e ative **Permitir Acesso Total** (necessário para comunicação via App Group/Darwin com o app companheiro e modo remoto).

---

## 3. Conta na Nuvem (Cloud Sync)

1. No app **zspeak**, toque em **Entrar** ou **Criar conta** no card **Conta na Nuvem**.
2. Se o servidor estiver com cadastro por convite (`ZSPEAK_REGISTER_INVITE_CODE`), informe o **Código de convite** no formulário de cadastro.
3. Vocabulário customizado e histórico de textos sincronizam automaticamente entre Mac, iPhone, Android e Windows (paginação incremental por `server_synced_at` + dirty-flag local).
4. Se a sessão expirar (`401`), o app pede re-login **sem apagar** vocabulário, histórico nem modelo local.

---

## 4. Pareamento opcional com o Mac (Modo Remoto / OTA)

1. No Mac, abra **zspeak → Configurações → Dispositivos**.
2. Ative o servidor remoto (ou configure a URL externa HTTPS da VPS em **Apenas local (Túnel VPS)**).
3. No app **zspeak** do iPhone, toque em **Escanear QR Code** ou **Colar código** (`zspeak://pair?...`).
4. O token Bearer é salvo diretamente no **Keychain compartilhado** com o teclado (sem precisar copiar manualmente para o teclado quando o App Group está ativo).

---

## 5. Uso no dia a dia

1. Abra o app **zspeak** e baixe o modelo **Parakeet Ultra** (ou selecione **Remoto (Mac/VPS)**).
2. Ative a sessão do microfone no app; em qualquer aplicativo (WhatsApp, Mensagens, Safari, Notas), troque para o teclado **zspeak** (🌐) e toque em **Falar** para ditar inline sem sair do campo de texto.
3. Configure o tempo de desligamento automático por inatividade (**Desligar microfone sem uso**) em **Teclado e Voz** para equilibrar prontidão e bateria.
