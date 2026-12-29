# zspeak

Transcrição por voz com ASR 100% local para devs, nativa no macOS e Windows, com apps complementares para iOS e Android.

O zspeak captura o microfone, transcreve localmente com o Parakeet e insere o
texto no aplicativo que estava em foco. O reconhecimento de fala não usa API keys
nem telemetria; **Cloud Sync é opcional** e, quando ativado pelo usuário,
sincroniza apenas vocabulário, histórico de textos e preferências via backend
`cloud/` (arquivos de áudio/WAV permanecem locais).

## Plataformas

| | macOS | Windows |
|---|---|---|
| Sistema | macOS 14+, Apple Silicon | Windows 11 x64 |
| Interface | SwiftUI, menu bar e overlay | C#/.NET 8, WPF, tray e overlay |
| Captura | AVAudioEngine | NAudio/WASAPI |
| ASR | FluidAudio (Core ML/ANE) + MLX Swift | sherpa-onnx + ONNX Runtime |
| Inserção | Clipboard + `Cmd+V` | Clipboard + `Ctrl+V` |
| Modelo | Parakeet Ultra (padrão) ou Qwen3-ASR 1.7B | Parakeet TDT 0.6B V3 |

- [Guia do macOS](#macos)
- [Guia do Windows](windows/README.md)
- [Guia do iPhone](docs/iphone-setup.md)
- [Guia do Android](docs/android-setup.md)
- [Cloud Sync, VPS HTTPS e OTA](docs/remote-security-vps.md)
- [Deploy na VPS](deploy/vps/README.md)
- [Estado técnico do port Windows](docs/HANDOFF-WINDOWS.md)
- [Prompt pronto para sincronizar no Mac](docs/PROMPT-MAC.md)
- [Site oficial](https://michelzandonai.github.io/zspeak/)

## Como funciona

```text
Microfone -> áudio mono 16 kHz -> Parakeet -> Clipboard -> app em foco
```

1. Use a hotkey global para começar a gravação.
2. Fale normalmente e use a hotkey novamente para encerrar.
3. A transcrição acontece localmente.
4. O resultado é copiado e colado no aplicativo anteriormente focado.

O modelo é baixado e validado na primeira execução. Depois de armazenado no
cache local, o reconhecimento funciona offline.

## Windows

A implementação Windows está isolada em [`windows/`](windows/) e preserva o
aplicativo macOS. O P0 inclui:

- aplicativo de bandeja e overlay WPF;
- captura WASAPI em float32 mono, 16 kHz;
- hotkey global `Ctrl+Alt+Espaço`;
- transcrição local com sherpa-onnx e Parakeet TDT V3;
- restauração de foco, clipboard e envio de `Ctrl+V`;
- configurações e histórico em `%LOCALAPPDATA%\zspeak`;
- instalador Inno Setup por usuário, sem exigir Visual Studio ou .NET instalado;
- testes unitários, integração Win32, prova offline e smoke test empacotado.

Para compilar:

```powershell
dotnet restore windows/ZSpeak.Windows.sln --locked-mode
dotnet build windows/ZSpeak.Windows.sln -c Release --no-restore
dotnet test windows/ZSpeak.Windows.sln -c Release --no-build
```

Para publicar e gerar o instalador local, com Inno Setup 6 instalado:

```powershell
windows\scripts\package.cmd
```

O instalador público ainda precisa de assinatura de código antes de uma release.
Builds, modelos e caches não são commitados no repositório.

## macOS

### Requisitos

- macOS 14 Sonoma ou superior;
- Apple Silicon (M1 ou mais novo);
- Xcode com Swift 6.1 ou mais recente;
- permissões de Microfone e Acessibilidade;
- internet no primeiro uso para baixar o modelo.

### Sincronizar em outro Mac

Você não precisa baixar o modelo manualmente. Se o repositório ainda não existe:

```bash
git clone https://github.com/michelzandonai/zspeak.git
cd zspeak
```

Se já existe e não há alterações locais pendentes:

```bash
git switch main
git pull --ff-only origin main
```

Depois abra `Package.swift` no Xcode, aguarde o Swift Package Manager resolver as
dependências, selecione `My Mac` e use `Cmd+R`.

Pelo terminal:

```bash
xcodebuild -scheme zspeak -configuration Debug -destination 'platform=macOS' build
```

Na primeira captura, autorize o microfone e a Acessibilidade em
`System Settings -> Privacy & Security`. O app baixa o Parakeet Ultra pelo
FluidAudio no primeiro uso e o mantém em cache para os próximos usos offline.

### Recursos atuais do macOS

- alternância local entre **Parakeet Ultra** (padrão rápido, ~55 ms) e **Qwen3-ASR 1.7B** opcional (alta precisão PT-BR + código com vocabulário por contexto via MLX Swift) pelo menu da barra superior ou em Configurações → Geral;
- hotkey global nos modos `Toggle`, `Hold` e `Double Tap`;
- seleção e prioridade de microfones;
- Prompt Mode com LLM local opcional;
- transcrição de arquivos em lote e histórico local;
- captura opcional do áudio do computador junto com o microfone;
- lista dos áudios recentes da pasta de downloads, do mais novo para o mais antigo;
- Serviços do Finder e "Abrir com" para vários arquivos de uma vez;
- inicialização com o sistema;
- cancelamento da gravação com `Esc`, quando habilitado.

### Transcrever áudio do computador usando AirPods ou outros fones

Em **Configurações → Microfone**, ative **Capturar áudio do computador** e deixe
**Incluir meu microfone** desligado. O zspeak captura o som dos apps diretamente,
sem abrir o microfone, sem pré-aquecê-lo e sem selecionar outro microfone como
fallback. Mantenha seus fones como saída no macOS. Use o mesmo atalho para
iniciar, reproduza o vídeo ou áudio e pare para transcrever. O resultado fica
no histórico local. Também é possível iniciar antes de dar play.

Durante a gravação, **Control + Option + A (⌃⌥A)** alterna entre ouvir o
computador e ouvir sua voz, mantendo o áudio anterior, o timer e a transcrição
na mesma sessão. Aperte novamente para voltar. O indicador mostra a fonte ativa.
Configure outra combinação em **Configurações → Atalhos de Teclado → Fonte da
gravação**. Fora de uma gravação, o atalho escolhe a fonte da próxima sessão.
A abertura do novo dispositivo pode causar uma breve transição entre fontes.

Para gravar sua voz junto, ligue **Incluir meu microfone**; as duas fontes são
misturadas. Nesse modo, use fones para evitar eco. As opções valem para a
próxima gravação.

O macOS exige autorização em **Privacidade e Segurança → Gravação de tela e
áudio do sistema**. A captura fica aberta somente durante a gravação e usa
apenas o áudio. A permissão de microfone é necessária somente nos modos que
incluem sua voz. Tudo é transcrito localmente.

### Transcrever áudios do WhatsApp

Baixe o áudio normalmente e abra **Transcrever arquivo**. A aba **Na pasta**
lista o que chegou na sua pasta de downloads, **do mais novo para o mais
antigo**, com a hora em que chegou — um download novo aparece sozinho, sem
precisar clicar em atualizar. A aba **Anexados** guarda o que você arrastou ou
escolheu na janela.

- Marque quantos quiser e use **Transcrever selecionados** para mandar o lote.
- **Trocar pasta** aponta para outro diretório, se você não baixa em `Downloads`.
- A data mostrada é a de **chegada na pasta**, não a da gravação: um áudio
  antigo encaminhado e baixado agora aparece no topo, que é onde você espera.

Clicar em **Transcrever** abre o texto ali mesmo, embaixo do arquivo, com botão
de copiar. Também funciona pelo Finder: selecione os arquivos, botão direito →
Serviços → **Transcrever com zspeak** (ou Abrir com → zspeak). E a janela aceita
seleção múltipla e arrastar vários arquivos de uma vez.

### Empacotamento local

```bash
scripts/package_app.sh
```

Uma distribuição pública para macOS exige identidade Developer ID e
notarização. O script aceita `SIGNING_IDENTITY`; sem ela, usa uma identidade
autoassinada apenas para desenvolvimento local. A identidade é **fixada no
primeiro uso** e reaproveitada nos builds seguintes: trocar de certificado
invalida a permissão de Acessibilidade já concedida, porque o macOS casa o grant
pelo requisito designado do app.

## Benchmark Windows

Medição em Windows 11 Pro x64, Intel Core i7-9700K, 16 GiB RAM, sherpa-onnx
1.13.4 em CPU com `modified_beam_search`:

| Métrica | Resultado |
|---|---:|
| Carga do modelo | 3,241 s |
| Pico de memória | 838,8 MiB |
| Áudio curto, 2,785 s | 0,276 s; RTF 0,0992 |
| Áudio longo, 13,245 s | 1,037 s; RTF 0,0783 |

Os testes confirmaram PT-BR e os termos `pipeline`, `deploy`, `Kubernetes`,
`PostgreSQL`, `cache`, `Redis` e `pull request`.

## Estrutura

```text
zspeak/
├── zspeak/                 # aplicativo macOS (SwiftUI)
├── ios/                    # app e teclado customizado iOS
├── android/                # app e teclado IME Android
├── windows/                # aplicativo Windows independente (C#/.NET 8, WPF)
├── cloud/                  # API Node/PostgreSQL de auth e Cloud Sync opcional
├── site/                   # site React e API de acesso aos downloads
├── deploy/                 # templates de proxy edge HTTPS da VPS
├── Tests/                  # testes e fixtures do macOS
├── docs/                   # decisões, handoffs, versionamento e guias
├── scripts/                # empacotamento macOS, publicação OTA e benchmarks
├── Package.swift
├── AGENTS.md
└── CLAUDE.md
```

## Privacidade

- ASR 100% local e offline após o primeiro download do modelo, sem API keys nem telemetria;
- **Cloud Sync opcional** (`cloud/`): desativado por padrão; quando você cria conta e ativa, sincroniza apenas vocabulário, histórico de textos e preferências (áudio/WAVs nunca são enviados);
- áudio de gravação mantido somente em memória no fluxo Windows (e salvo localmente no macOS apenas quando o usuário habilita histórico de áudio);
- modelo, preferências e histórico armazenados localmente em cada plataforma;
- Remote Bridge opcional para ditar de iOS/Android via Mac/VPS (veja [`docs/remote-security-vps.md`](docs/remote-security-vps.md)).

As dependências e licenças do Windows estão documentadas em
[`windows/THIRD-PARTY-NOTICES.md`](windows/THIRD-PARTY-NOTICES.md).
