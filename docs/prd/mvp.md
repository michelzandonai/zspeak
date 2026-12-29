# PRD: zspeak MVP — Transcrição por Voz Local para Desenvolvedores

## 1. Visão do Produto

**zspeak** é um app de ditado por voz para macOS que transcreve fala em texto e insere automaticamente no app ativo. Focado em desenvolvedores brasileiros que falam português com termos técnicos em inglês.

Diferencial: ASR 100% local (sem API keys nem assinatura obrigatória), com **Cloud Sync opcional** para vocabulário, histórico de textos e preferências (áudio/WAVs permanecem locais). Roda no Apple Silicon usando o mesmo motor de transcrição do Spokenly.

---

## 2. Persona

**Michel** — Desenvolvedor de software brasileiro.

- Usa macOS com Apple Silicon diariamente
- Fala português brasileiro misturado com termos técnicos em inglês
- Quer ditar texto enquanto desenvolve (mensagens, commits, docs, prompts para IA)
- Valoriza privacidade (áudio nunca sai do dispositivo)
- Teve projeto anterior abandonado por complexidade — quer algo simples que funcione

---

## 3. Problema

Desenvolvedores brasileiros precisam digitar muito texto ao longo do dia: mensagens, documentação, commits, PRs, prompts para ferramentas de IA. Digitar é lento (~40-80 WPM) comparado a falar (~150-220 WPM). Apps de ditado existentes ou são cloud-only (privacidade), ou não reconhecem termos técnicos em inglês quando o usuário fala português, ou são complexos demais.

---

## 4. Solução

App de menubar que:

1. O usuário pressiona um atalho de teclado (toggle)
2. Fala normalmente em português, incluindo termos técnicos em inglês
3. Pressiona o atalho novamente
4. O texto transcrito aparece automaticamente onde o cursor está

---

## 5. Funcionalidades MVP

### 5.1 Transcrição por voz (P0 — Must Have)

- Transcrever fala em português brasileiro com termos técnicos em inglês
- Modelo padrão **Parakeet Ultra** no macOS (~630 MB, via Core ML/Apple Neural Engine), com opção local de alternância sob demanda para **Qwen3-ASR 1.7B** (~2,47 GB via MLX Swift, alta precisão PT-BR + código com vocabulário por contexto); histórico original do MVP usava Parakeet TDT 0.6B V3 (~496 MB, hoje mantido no Windows)
- ASR 100% local, offline após o primeiro download
- Não gerar texto quando há silêncio (zero alucinação)
- Reconhecer termos: GitHub, git pull, deploy, branch, merge, API, endpoint, TypeScript, Docker, Kubernetes, CI/CD, pull request, commit, etc.

### 5.2 Toggle hotkey (P0 — Must Have)

- Atalho de teclado global (funciona em qualquer app)
- Toggle: pressionar para iniciar, pressionar novamente para parar
- Atalho padrão: Cmd+Shift+Space
- Customizável pelo usuário nas configurações

### 5.3 Inserção automática de texto (P0 — Must Have)

- Texto transcrito inserido automaticamente no app em foco
- Via clipboard + Cmd+V simulado
- Funcionar em: VS Code, Terminal, Slack, browser, Notes, qualquer text field
- Manter o texto transcrito no clipboard como fallback para Cmd+V manual se o paste automático falhar

### 5.4 Indicador visual (P0 — Must Have)

- Ícone no menu bar (tray)
- Estados visuais:
  - **Idle**: ícone cinza — pronto para usar
  - **Gravando**: ícone vermelho — captando áudio
  - **Processando**: ícone amarelo — transcrevendo
- App escondido do Dock (vive apenas no menu bar)
- **Overlay flutuante durante gravação** (referência visual: Spokenly)
  - NSPanel non-activating — não rouba foco do app ativo
  - Waveform com barras verticais rolando da direita para a esquerda
  - Barras reagem ao volume da voz em tempo real (sensibilidade alta, scaling 12x)
  - Exibe ícone e nome do app em foco (capturado antes da gravação)
  - Branding "zspeak" no canto direito
  - Animação a ~45 FPS via Timer (22ms interval)

### 5.5 Controle de silêncio e gravações curtas (P0 — Must Have)

- Gravação é controlada explicitamente pela hotkey (toggle/hold/double tap)
- Buffer de áudio acumula enquanto a sessão está ativa
- Áudios com menos de 0,5s são descartados antes da transcrição
- Silêncio puro ou gravações curtas não inserem texto

### 5.6 Configurações (P1 — Should Have)

- Tela de configurações acessível pelo menu do tray
- Customizar atalho de teclado
- Ligar/desligar som de feedback
- Auto-start com sistema
- Escolher microfone (se múltiplos disponíveis)

### 5.7 Feedback sonoro (P2 — Nice to Have)

- Som sutil ao iniciar gravação
- Som sutil ao parar gravação
- Configurável (on/off)

### 5.8 Histórico (P2 — Nice to Have)

- Últimas N transcrições acessíveis pelo menu do tray
- Copiar transcrição anterior para clipboard

### 5.9 Transcrição de arquivos de áudio (pós-MVP — TASK-002)

- Aba dedicada em Settings (drag & drop + file picker) e atalho no menu do tray
- Suporte universal a formatos via ffmpeg embutido no bundle:
  - Nativo (AVAudioFile): WAV, MP3, M4A, AAC, FLAC, AIFF, CAF
  - Via ffmpeg (áudio): OPUS, OGG (WhatsApp), WMA, AMR, WebM, MKA, 3GP
  - Via ffmpeg (vídeo — extrai trilha de áudio): MP4, MOV, M4V, MKV, AVI, WMV (TASK-014)
- Dois modos de visualização:
  - **Texto corrido:** transcrição plana (simples, ideal para áudios de mensagem)
  - **Reunião:** identifica interlocutores via `OfflineDiarizerManager` do FluidAudio (pyannote 3.1 + WeSpeaker), mostra segmentos com badge colorida por speaker e timestamps
- Resultado mostrado na tela com botões "Copiar" e "Baixar .txt"
- Salvo no histórico (compatível com "Aplicar prompt LLM" a posteriori)
- Modelos de diarização (~600 MB) baixados sob demanda na primeira vez que o usuário usa o modo Reunião

---

## 6. Requisitos Não-Funcionais

### 6.1 Performance

- Transcrição completa em < 1 segundo após fim da fala
- Startup do app em < 3 segundos (modelo já baixado)
- Primeiro uso: download do modelo em < 2 minutos (~630 MB no macOS)
- Idle: < 50 MB RAM, < 1% CPU

### 6.2 Privacidade

- Zero dados de áudio enviados para internet na transcrição local
- Zero telemetria
- Áudio processado em memória, nunca salvo em disco (exceto localmente se o usuário habilitar histórico com áudio)
- ASR sem conta, login ou API keys; **Cloud Sync opcional** (`cloud/`) sincroniza apenas vocabulário, histórico de textos e preferências quando o usuário cria conta e ativa o recurso

### 6.3 Compatibilidade

- macOS 14.0+ (Sonoma)
- Apple Silicon (M1, M2, M3, M4 e variantes)
- NÃO suporta Intel Macs (CoreML/ANE requer Apple Silicon)

### 6.4 Acessibilidade

- Requer permissão de Microfone (solicitada na primeira gravação)
- Requer permissão de Acessibilidade (solicitada na primeira inserção de texto)
- Guia de permissões na primeira execução

---

## 7. Fluxo do Usuário

### Primeiro uso

1. Abrir zspeak pela primeira vez
2. Modelo Parakeet Ultra baixa automaticamente (~630 MB, ~1-2 min)
3. App solicita permissão de microfone → usuário autoriza
4. App solicita permissão de acessibilidade → usuário autoriza nas Configurações do Sistema
5. Ícone cinza aparece no menu bar → pronto para usar

### Uso normal

1. Usuário está em qualquer app (VS Code, Slack, browser...)
2. Cursor posicionado onde quer digitar
3. Pressiona Cmd+Shift+Space → ícone fica vermelho
4. Fala: "Eu vou fazer um deploy do branch main e depois abrir um pull request"
5. Pressiona Cmd+Shift+Space → ícone fica amarelo (processando)
6. ~0.5s depois → texto aparece onde o cursor estava, ícone volta a cinza

### Silêncio

1. Usuário pressiona hotkey
2. Não fala nada (ou fica pensando)
3. Pressiona hotkey novamente
4. Nenhum texto é inserido se o áudio capturado for curto/vazio ou se a transcrição vier vazia

---

## 8. Critérios de Aceite (MVP)

| ID    | Critério                        | Como testar                                                        |
|-------|---------------------------------|--------------------------------------------------------------------|
| CA-01 | Transcreve PT-BR corretamente   | Ditar 10 frases em português, > 90% de acurácia                   |
| CA-02 | Reconhece termos técnicos EN    | Ditar "git pull", "deploy", "API endpoint" → texto correto        |
| CA-03 | Não alucina em silêncio         | Toggle ON → silêncio 10s → Toggle OFF → nenhum texto inserido     |
| CA-04 | Toggle hotkey funciona globalmente | Testar em VS Code, Terminal, browser, Notes                     |
| CA-05 | Texto inserido no app ativo     | Cursor no VS Code, ditar → texto aparece no VS Code               |
| CA-06 | Indicador visual correto        | Ícone muda: cinza → vermelho → amarelo → cinza                    |
| CA-07 | Latência < 1s                   | Medir tempo entre fim da fala e texto inserido                     |
| CA-08 | Funciona offline                | Desconectar Wi-Fi, testar transcrição completa                     |
| CA-09 | Hotkey customizável             | Mudar atalho nas configurações, verificar que funciona             |
| CA-10 | Fallback no clipboard           | Forçar falha de paste automático e verificar que o texto transcrito fica disponível para Cmd+V manual |

---

## 9. Fora do Escopo (MVP)

- Múltiplos modelos de transcrição
- Modo de comandos de voz (controlar Mac por voz)
- iOS / iPadOS
- Windows / Linux
- MCP Server para ferramentas de IA
- Agent Mode
- Text-to-Speech
- Gravação de áudio do sistema
- Batch transcription de múltiplos arquivos simultaneamente

> **Nota:** "Pós-processamento com LLM" foi implementado no Prompt Mode (local via `mlx-swift-lm`). "Speaker Diarization" e "Transcrição de arquivos de áudio" foram movidos para seção 5.9 via TASK-002. "Transcrição de arquivos de vídeo" foi movida para a seção 5.9 via TASK-014. Pós-MVP, o repositório passou a incluir apps **Windows** (`windows/`), **iOS** (`ios/`), **Android** (`android/`), **captura de áudio do sistema**, **transcrição em lote**, **site** (`site/`) e **Cloud Sync opcional** (`cloud/` + `deploy/`).

---

## 10. Métricas de Sucesso

| Métrica                          | Meta                            |
|----------------------------------|---------------------------------|
| Acurácia PT-BR                   | > 90% (avaliação manual)        |
| Acurácia termos técnicos         | > 95% (top 20 termos)           |
| Latência fim-fala → texto        | < 1 segundo                     |
| Alucinação em silêncio           | 0 ocorrências em 100 testes     |
| RAM idle                         | < 50 MB                         |
| Tamanho do app (sem modelo)      | < 10 MB                         |
