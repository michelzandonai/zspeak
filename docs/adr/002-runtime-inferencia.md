# ADR 002: Runtime de Inferencia — CoreML/ANE via FluidAudio

## Status

Aceito

## Contexto

O Parakeet precisa de um runtime para rodar no Apple Silicon. Opcoes avaliadas:

- **FluidAudio** (Swift, CoreML/ANE): lib open source Apache 2.0, mesma usada pelo Spokenly. Auto-download de modelos. SPM.
- **parakeet-mlx** (Python, MLX/Metal): Nativa Apple Silicon via Metal GPU. Requer Python sidecar.
- **onnx-asr** (Python, ONNX Runtime): Cross-platform, CPU. RTFx 36. Requer Python sidecar.
- **NeMo** (Python, PyTorch): Framework oficial NVIDIA. Pesado, requer PyTorch completo.
- **sherpa-onnx** (C++/Swift, ONNX): Cross-platform, suporte Swift. Bom mas sem CoreML/ANE.

## Decisao

Adotamos **FluidAudio** (github.com/FluidInference/FluidAudio) com inferencia via **CoreML / Apple Neural Engine** como runtime padrao de baixa latencia (`Parakeet Ultra`), complementado a partir da v1.0.119 por **MLX Swift (Metal GPU)** no mesmo processo Swift para o modelo opcional **Qwen3-ASR 1.7B** — reaproveitando os pacotes `mlx-swift` e `swift-transformers` ja presentes para a correcao LLM local, sem Python sidecar nem novas dependencias externas.

## Justificativa

### Performance

- ~110x real-time no M4 Pro (1 hora de audio em ~19 segundos)
- No macOS, o encoder do Parakeet Ultra usa `MLComputeUnits.all` por padrao (v1.0.118, tunavel via `asrEncoderComputeUnits`), deixando o Core ML combinar Apple Neural Engine, GPU e CPU conforme a geracao de Apple Silicon — evitando a regressao de ~425 ms por janela observada ao forcar `.cpuAndGPU` em chips como o M3 Pro
- CoreML compilacao otimizada para hardware especifico do dispositivo

### Mesmo stack do Spokenly

- FluidAudio e a mesma lib usada pelo Spokenly em producao (100k+ usuarios)
- README do FluidAudio confirma: Spokenly e usuario
- Provado e validado em producao real
- Versao fixada no macOS: v0.18.3

### O que vem incluso

- ASR usado pelo app macOS: Parakeet Ultra via CoreML
- Diarizacao offline usada no modo Reuniao
- Utilitarios de audio para leitura/resampling de arquivos
- Auto-download de modelos do HuggingFace
- Modelo CoreML: `FluidInference/parakeet-ultra-coreml`

### Processo unico

- Swift nativo — sem Python sidecar, sem WebSocket, sem IPC
- Menor latencia possivel
- Menor consumo de memoria
- Menor complexidade de deploy

### API simples (~5 linhas)

```swift
let models = try await AsrModels.downloadAndLoad(version: .ultra)
let asrManager = AsrManager(config: .default, models: models)
var decoder = try TdtDecoderState(decoderLayers: await asrManager.decoderLayerCount)
let result = try await asrManager.transcribe(samples, decoderState: &decoder)
```

### Integracao

- SPM (Swift Package Manager) e CocoaPods
- macOS 14+, iOS 17+
- Swift 6.0+, Xcode 15+

## Consequencias

### Positivas

- Performance maxima no Apple Silicon (ANE)
- Stack identica ao Spokenly
- Processo unico, sem overhead de IPC
- Biblioteca nativa para ASR, diarizacao e utilitarios de audio
- API simples e bem documentada

### Negativas

- Exclusivo Apple Silicon — nao roda em Intel Macs
- macOS 14+ minimo
- ~1-2 GB de download no primeiro uso (modelos CoreML)
- Dependencia de terceiros (FluidInference)

### Riscos

- Se FluidAudio for abandonado → mitigado: Apache 2.0 permite fork
- Se Apple mudar CoreML API → mitigado: FluidAudio abstrai isso

## Alternativas rejeitadas

- **parakeet-mlx**: Boa performance mas requer Python sidecar (2 processos, WebSocket)
- **onnx-asr**: Simples mas roda em CPU (RTFx 36 vs ~110x no ANE)
- **sherpa-onnx**: Cross-platform mas sem CoreML/ANE optimization
- **NeMo**: Muito pesado (PyTorch completo), overkill para inferencia
