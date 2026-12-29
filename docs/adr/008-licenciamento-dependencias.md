# ADR 008: Licenciamento e Dependências

## Status

Aceito

## Contexto

O projeto zspeak precisa definir sua política de dependências e garantir compatibilidade de licenças para potencial distribuição comercial futura.

## Decisão

Todas as dependências devem ter licenças **Apache 2.0** ou **MIT** (permissivas). Nenhuma dependência GPL/LGPL/AGPL é permitida no core do app.

## Dependências aprovadas

| Dependência | Versão (`Package.swift` / `Package.resolved`) | Licença | Uso | Verificado |
|---|---|---|---|---|
| **FluidAudio** | `exact: "0.18.3"` | Apache 2.0 | ASR (Parakeet Ultra / TDT), VAD (`VadManager`) e diarização offline | github.com/FluidInference/FluidAudio |
| **mlx-swift-lm** | `from: "2.30.6"` (resolvido `2.31.3`) | MIT | Prompt Mode / correção com LLM local opcional (`MLXLLM`, `MLXLMCommon`) e utilitários compartilhados de KVCache/tokenizer | github.com/ml-explore/mlx-swift-lm |
| **mlx-swift** | `upToNextMinor: "0.31.3"` (resolvido `0.31.3`) | MIT | Execução local em Metal GPU para Qwen3-ASR 1.7B (`MLX`, `MLXNN`, `MLXFast`, `MLXFFT`) | github.com/ml-explore/mlx-swift |
| **swift-transformers** | `upToNextMinor: "1.2.0"` (resolvido `1.2.1`) | Apache 2.0 | Download Hub e tokenização local (`Hub`, `Tokenizers`) usados pelo LLM local e pelo Qwen3-ASR 1.7B | github.com/huggingface/swift-transformers |
| **KeyboardShortcuts** | `from: "2.0.0"` (resolvido `2.4.0`) | MIT | Hotkey global customizável | github.com/sindresorhus/KeyboardShortcuts |
| **LaunchAtLogin-Modern** | `from: "1.0.0"` (resolvido `1.1.0`) | MIT | Auto-start com sistema | github.com/sindresorhus/LaunchAtLogin-Modern |

### Dependências transitivas relevantes (`Package.resolved`)

Principais pacotes puxados por `FluidAudio` e `mlx-swift-lm`: `mlx-swift` `0.31.3` (MIT), `EventSource` `1.4.1` (MIT), `yyjson` `0.12.0` (MIT), `swift-transformers` `1.2.1` (Apache 2.0), `swift-huggingface` `0.9.0` (Apache 2.0), `swift-jinja` `2.3.3` (Apache 2.0), `swift-nio` `2.97.0` (Apache 2.0), `swift-crypto` `4.3.0` (Apache 2.0), `swift-collections` `1.4.1` (Apache 2.0), `swift-atomics` `1.3.0` (Apache 2.0), `swift-asn1` `1.6.0` (Apache 2.0), `swift-numerics` `1.1.1` (Apache 2.0) e `swift-system` `1.6.4` (Apache 2.0).

### Modelos ML

| Modelo | Licença | Origem |
|---|---|---|
| **Parakeet Ultra** (CoreML — macOS) | CC-BY-4.0 (confirmar no card) | FluidInference/parakeet-ultra-coreml |
| **Qwen3-ASR 1.7B 8-bit** (MLX — macOS opcional) | Apache 2.0 | mlx-community/Qwen3-ASR-1.7B-8bit |
| **Parakeet TDT 0.6B V3** (CoreML — Windows / histórico) | CC-BY-4.0 | FluidInference/parakeet-tdt-0.6b-v3-coreml |

### APIs do sistema (sem licença necessária)

- AVAudioEngine, AVAudioConverter (Apple)
- CGEvent, CGEventSource (Apple)
- NSPasteboard (Apple)
- MenuBarExtra (Apple SwiftUI)

## Justificativa

### Compatibilidade comercial

- Apache 2.0 e MIT permitem uso comercial sem restrições
- CC-BY-4.0 (Parakeet TDT) exige apenas atribuição — aceitável
- Nenhuma cláusula copyleft que force abertura do nosso código

### Gestão de dependências

- 4 dependências diretas via SPM (`FluidAudio`, `mlx-swift-lm`, `KeyboardShortcuts`, `LaunchAtLogin-Modern`)
- Licenças das 4 dependências diretas e das transitivas no `Package.resolved` conferidas nos checkouts locais (Apache 2.0 ou MIT)
- Nenhuma dependência GPL/LGPL/AGPL no core Swift

### Atribuição necessária

- **NVIDIA**: Atribuição pelo modelo Parakeet (CC-BY-4.0)
- **FluidInference**: Manter NOTICE do Apache 2.0
- **ml-explore**: MIT (`mlx-swift-lm` e `mlx-swift`)
- **Neywa Labs / Prince Canuma**: MIT (`mlx-audio-swift` — referência para arquitetura Swift/MLX do Qwen3-ASR e espectrograma Slaney Mel)
- **Alibaba / Qwen**: Apache 2.0 (modelo Qwen3-ASR 1.7B)
- **sindresorhus**: MIT (`KeyboardShortcuts` e `LaunchAtLogin-Modern`)

## Consequências

### Positivas

- Livre para distribuição comercial
- Sem cláusulas copyleft
- Poucas dependências, fácil de auditar
- Todas as dependências são well-known e mantidas

### Negativas

- CC-BY-4.0 do Parakeet requer atribuição visível (about screen ou docs)
- Se precisar de dependência GPL no futuro, precisará de ADR nova

### Regras

1. Novas dependências devem ser Apache 2.0 ou MIT
2. Dependências GPL/LGPL/AGPL requerem aprovação via ADR
3. Atribuição do Parakeet TDT e FluidAudio deve estar visível no app (About ou Settings)
4. Manter arquivo THIRD_PARTY_LICENSES.md atualizado
