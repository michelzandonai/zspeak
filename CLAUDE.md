# zspeak

## Project Overview

- **App:** zspeak — transcrição por voz local para devs (macOS, Windows, iOS e Android)
- **Platform (principal):** macOS 14+ (Sonoma), Apple Silicon (M1+)
- **Language:** Swift 6.1+, SwiftUI
- **IDE:** Xcode com Swift 6.1 ou mais recente

## Tech Stack (macOS)

- **FluidAudio** v0.18.3 (Apache 2.0) — ASR via Core ML e Apple Neural Engine, VAD (`VadManager` em `VADSpeechTrimmer.swift`) e diarização offline
- **Parakeet Ultra** — modelo padrão rápido de transcrição no macOS (~630 MB, PT-BR incluído, Core ML/ANE); Windows usa **Parakeet TDT 0.6B v3**
- **Qwen3-ASR 1.7B** — modelo local opcional de alta precisão no macOS (`mlx-community/Qwen3-ASR-1.7B-8bit`, Apache 2.0, ~2,47 GB, MLX Swift) com glossário do vocabulário nativo no prompt de contexto; alternável pelo menu da barra superior ou em Configurações → Geral
- **mlx-swift-lm** (`>= 2.30.6`, resolvido em `2.31.3`, MIT) + **mlx-swift** (`0.31.3`, MIT) + **swift-transformers** (`1.2.1`, Apache 2.0) — Prompt Mode / correção com LLM local opcional (`MLXLLM`, `MLXLMCommon`) e inferência local do Qwen3-ASR 1.7B (`MLX`, `MLXNN`, `MLXFast`, `MLXFFT`, `Transformers`)
- **AVAudioEngine** — captura de áudio nativa (16kHz mono float32)
- **CGEvent + NSPasteboard** — inserção de texto no app ativo
- **KeyboardShortcuts** (sindresorhus, `>= 2.0.0`, resolvido em `2.4.0`, MIT) — hotkey global customizável
- **LaunchAtLogin-Modern** (sindresorhus, `>= 1.0.0`, resolvido em `1.1.0`, MIT) — auto-start com sistema

## Dependencies (SPM)

| Package | Constraint | URL |
|---------|------------|-----|
| FluidAudio | `exact: "0.18.3"` | https://github.com/FluidInference/FluidAudio |
| mlx-swift-lm | `from: "2.30.6"` | https://github.com/ml-explore/mlx-swift-lm |
| mlx-swift | `upToNextMinor: "0.31.3"` | https://github.com/ml-explore/mlx-swift |
| swift-transformers | `upToNextMinor: "1.2.0"` | https://github.com/huggingface/swift-transformers |
| KeyboardShortcuts | `from: "2.0.0"` | https://github.com/sindresorhus/KeyboardShortcuts |
| LaunchAtLogin-Modern | `from: "1.0.0"` | https://github.com/sindresorhus/LaunchAtLogin-Modern |

## Architecture

- Single process no app macOS (sem sidecar); Remote Bridge e Cloud Sync são opcionais
- MenuBarExtra (tray app, hidden from Dock)
- Pipeline no macOS: `Mic → AVAudioEngine → Parakeet Ultra (Core ML/ANE) ou Qwen3-ASR 1.7B (MLX Swift) → Clipboard → Cmd+V`
- Models auto-downloaded from HuggingFace on first use
- **ASR 100% local + Cloud Sync opcional:** o reconhecimento de fala roda offline após o primeiro download; quando ativado pelo usuário, o Cloud Sync (`cloud/`) sincroniza apenas vocabulário, histórico de textos e preferências (áudio/WAVs permanecem locais).

## Conventions

- Language: Swift, SwiftUI
- Comentários no código em português
- Respostas e comunicação em português
- No sandbox (necessário para inserção de texto via CGEvent)
- Permissões: Microphone + Accessibility (e Gravação de tela/áudio do sistema para captura opcional do áudio do computador)
- Versionamento: a cada alteração implementada, incrementar por padrão o último nível da versão (`1.0.3` → `1.0.4` → `1.0.5`). Só incrementar o segundo nível quando o usuário pedir explicitamente. Veja [`docs/versioning.md`](docs/versioning.md).

## Build Commands

```bash
# Build
xcodebuild -scheme zspeak -configuration Debug build

# Run
# Abrir no Xcode → Cmd+R

# Clean
xcodebuild clean
```

## Project Structure

```
zspeak/
├── zspeak/                 # App macOS (SwiftUI)
│   ├── App.swift
│   ├── AppState.swift
│   ├── AudioCapture.swift
│   ├── RecordingController.swift
│   ├── LLMCoordinator.swift
│   ├── FileTranscriptionCoordinator.swift
│   ├── Transcriber.swift
│   ├── VADSpeechTrimmer.swift
│   ├── HotkeyManager.swift
│   ├── TextInserter.swift
│   ├── CloudSyncManager.swift
│   ├── RemoteBridgeServer.swift
│   └── Views/
├── Tests/                  # Testes e fixtures do macOS
├── ios/                    # App e teclado customizado iOS
├── android/                # App e teclado IME Android
├── windows/                # App Windows (C#/.NET 8, WPF)
├── cloud/                  # API Node/PostgreSQL de Cloud Sync e auth
├── site/                   # Site React e API de downloads
├── deploy/                 # Templates de edge HTTPS da VPS
├── scripts/                # Empacotamento macOS, OTA e benchmarks
├── docs/
│   ├── adr/                # Architecture Decision Records
│   ├── prd/                # Product Requirements
│   └── versioning.md       # Regra e arquivos de versão
├── Package.swift
├── AGENTS.md
└── CLAUDE.md
```

## Key Rules

- Simplicidade é prioridade
- Mesmo stack do Spokenly (FluidAudio + CoreML)
- No macOS, alternância sob demanda entre Parakeet Ultra (padrão rápido, Core ML/ANE) e Qwen3-ASR 1.7B opcional (alta precisão PT-BR + vocabulário nativo por contexto via MLX Swift); Windows usa Parakeet TDT 0.6B v3
- ASR 100% local + Cloud Sync opcional — sem API keys nem cloud para transcrição; sincronização opcional de vocabulário, histórico de textos e preferências via `cloud/`
- PT-BR com termos técnicos em inglês (code-switching nativo do modelo)
