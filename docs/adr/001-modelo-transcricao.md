# ADR 001 · Modelo de transcrição

## Status

Aceito. No macOS, o padrão rápido é o **Parakeet Ultra** (desde a v1.0.70), com alternância opcional sob demanda para o **Qwen3-ASR 1.7B** via MLX Swift a partir da v1.0.119. O Windows usa o Parakeet TDT 0.6B v3.

## Decisão de 29/12/2026 (v1.0.119) — Alternância entre Parakeet Ultra e Qwen3-ASR 1.7B no macOS

- **Motivação:** o Parakeet Ultra (~55 ms no M3 Pro) continua sendo imbatível em latência para ditado instantâneo, mas em fala informal em português brasileiro com forte mistura de termos técnicos em inglês e vocabulário customizado, modelos ASR com decodificador LLM entregam maior precisão e seguem o glossário do usuário por contexto semântico (em vez de reforço guloso por tokens).
- **Modelo secundário escolhido:** `Qwen3-ASR 1.7B` quantizado em 8-bit (`mlx-community/Qwen3-ASR-1.7B-8bit`, licença Apache 2.0, ~2,47 GB, torre de áudio em precisão total + decodificador textual Qwen3 em 8-bit).
- **Implementação nativa sem novas dependências externas:** roda 100% local em processo único sobre os pacotes `mlx-swift` (`0.31.3`), `mlx-swift-lm` (`2.31.3`) e `swift-transformers` (`1.2.1`) já resolvidos no `Package.resolved`, preservando a compatibilidade do CI (`Swift 6.2+`) e zero sidecar Python.
- **Vocabulário nativo por contexto:** o `Qwen3ASRContextBuilder` higieniza, deduplica e injeta os termos ativos do `VocabularyStore` (respeitando escopo `.global` vs `.dev` conforme o app focado) diretamente no prompt de sistema (`<|im_start|>system\n...\n<|im_end|>`), bloqueando marcadores especiais do template ChatML.
- **Alternância e higiene de memória:** o usuário alterna a qualquer momento pelo submenu **Modelo de transcrição** no menu da barra superior ou em **Configurações → Geral** (com download sob demanda em cache isolado `~/Library/Caches/zspeak-asr/models`, barra de progresso, cancelamento e remoção do cache sem colidir com o cache de `LLMCorrectionManager`). O Parakeet Ultra permanece responsável pela prévia ao vivo rápida durante a fala (com commits incrementais desabilitados quando o Qwen3-ASR 1.7B está ativo para garantir que o texto final venha 100% do Qwen3-ASR 1.7B). Ao voltar para o Parakeet Ultra, o Qwen3-ASR 1.7B é descarregado da GPU (`Memory.clearCache()`). Se o cache local estiver ausente ou falhar no boot, o app faz fallback automático para o Parakeet Ultra.

## Decisão de 29/12/2026 (v1.0.118) — Modo automático Core ML e transcrição incremental

- **Compute units do encoder no macOS:** alteramos `Transcriber.preferredEncoderComputeUnits` de `.cpuAndGPU` para `.all` (com override opcional via `defaults write com.zspeak.app asrEncoderComputeUnits <all|ane|gpu>`). Em medição real no Apple M3 Pro com o Parakeet Ultra (`int8`), forçar `.cpuAndGPU` elevava cada janela para 424–428 ms, enquanto `.all` entregou texto idêntico em 51 ms (áudio curto de 2,8 s) e 99 ms (áudio longo de 13,3 s), contra 80 ms e 106 ms em `.cpuAndNeuralEngine`.
- **Transcrição incremental em falas longas (> 12 s):** durante o ditado com prévia ao vivo ativa, cada bloco confirmado pela janela deslizante (cortado no trecho mais silencioso entre 8 s e 12 s) passa pelo mesmo preparo final do batch (`high-pass → Silero VAD → normalização de loudness → padding de 250 ms`, dispensando blocos sem fala) seguido de Parakeet Ultra + rescoring CTC no escopo do app destino, em segundo plano enquanto o usuário continua falando. No encerramento, o `RecordingController` valida o alinhamento bit a bit (fingerprints de 16 amostras no início e na fronteira do corte, sem troca de fonte, sem retry de microfone e mesmo escopo de vocabulário) e transcreve apenas a cauda restante — mantendo a finalização em latência quase constante em vez de reprocessar toda a fala desde `t = 0`. Qualquer divergência ou falha de bloco cai automaticamente para o batch completo. O histórico continua gravando 100% do áudio original.

## Decisão de 18/11/2026 para o macOS

O Parakeet Ultra roda com a FluidAudio 0.18.3 e Core ML, em um cache próprio do zspeak. O vocabulário acústico usa bônus zero, similaridade mínima de 0,70 e pré-checagem de candidatos. O resgate puramente acústico fica desligado para preservar palavras comuns em dicionários pequenos. A prévia usa o decodificador sem reforço acústico e passa pelos aliases do app. A transcrição final usa o contexto de vocabulário do destino. Arquivos usam o vocabulário completo.

Na versão 1.0.71, os comandos Git de fábrica e `pull request` usam o perfil de desenvolvimento, que inclui o Codex. A atualização migra as entradas padrão intactas e preserva as personalizadas. A normalização e os aliases preservam URLs, caminhos e outros literais técnicos. Números agrupados são reformatados quando uma indicação explícita de porta e o intervalo válido confirmam o contexto.

O benchmark local avaliou 112 áudios, dos quais 69 eram gravações humanas. Com a configuração escolhida, o Ultra acertou 46 de 72 ocorrências técnicas em áudio sintético, ante 34 do v3 atual. A amostra teve zero inserções indevidas dos termos escolhidos. A pré-checagem preservou todas as saídas medidas e reduziu a mediana de inferência do Ultra com vocabulário de 63,3 para 50,8 ms. A prévia alcançou p95 de 1,06 s em replay de sete áudios, com duas repetições. A latência de colagem e a precisão em ditados técnicos espontâneos dependem de validação no uso diário.

Com o Ultra e 147 gravações locais, o benchmark de preparo mediu erro médio por palavra de 10,58% com trim por RMS, 10,16% com Silero e 9,90% com Silero e condicionamento de sinal. O tempo médio do último perfil foi de 113 ms, incluindo preparo e inferência. A comparação usa as referências salvas na aba Benchmark e sustenta manter o preparo atual.

O retorno à versão anterior usa o bundle assinado 1.0.69. Histórico, preferências e pesos ficam fora do bundle. [Modelo Core ML](https://huggingface.co/FluidInference/parakeet-ultra-coreml) · [Perfil de vocabulário na FluidAudio](https://github.com/FluidInference/FluidAudio/blob/v0.18.3/Documentation/ASR/CustomVocabulary.md)

## Decisão original

## Contexto

O projeto zspeak precisa de um modelo de speech-to-text que:

- Rode 100% local no Apple Silicon (M1+)
- Suporte portugues brasileiro com termos tecnicos em ingles (code-switching)
- Tenha baixa alucinacao (nao gere texto quando ha silencio)
- Seja rapido o suficiente para uso em tempo real
- Tenha tamanho razoavel (< 1 GB)

Modelos avaliados:

| Modelo | Idiomas | Alucinacao em silencio | WER PT-BR | Tamanho |
|---|---|---|---|---|
| OpenAI Whisper (tiny a large-v3) | 99 | Sim | Maior | 39M–1.55B |
| Whisper large-v3-turbo | 99 | Sim | Maior | ~809M |
| NVIDIA Parakeet TDT 0.6B V3 | 25 europeus | Nao | 4.76% FLEURS | ~600M |

## Decisao

Adotamos o **NVIDIA Parakeet TDT 0.6B V3** como modelo unico de transcricao.

## Justificativa

### Performance

- WER PT-BR: 4.76% (FLEURS), 3.96% (CoVoST) — melhor que Whisper large-v3 para portugues
- WER Ingles: 6.34% (Open ASR Leaderboard) — melhor que Whisper large-v3 (7.4%)
- Velocidade: ~110x real-time no Apple Neural Engine via CoreML
- 600M parametros (vs 1.55B do Whisper large-v3) — mais leve e rapido

### Baixa alucinacao

- Arquitetura TDT (Token-and-Duration Transducer) modela duracao dos tokens explicitamente
- Silencio e tratado como "blank frames" — nao gera tokens espurios
- Testado em uso real no Spokenly: confirmado que nao alucina em silencio

### Code-switching PT-BR + EN

- Reconhece termos tecnicos em ingles nativamente (GitHub, git pull, deploy, branch, API)
- Nao precisa de pos-processamento com LLM para corrigir termos
- 25 idiomas europeus incluem portugues

### Tamanho

- ~496 MB (CoreML format)
- Auto-download do HuggingFace: `FluidInference/parakeet-tdt-0.6b-v3-coreml`

### Validacao

- Mesmo modelo usado em producao pelo Spokenly (100k+ usuarios ativos)
- Licenca CC-BY-4.0 (uso comercial permitido)

## Consequencias

### Positivas

- Melhor accuracy para PT-BR que qualquer Whisper
- Sem alucinacao em silencio
- Termos tecnicos reconhecidos sem pipeline adicional
- Modelo compacto, rapido no ANE

### Negativas

- 25 idiomas (vs 99+ do Whisper) — limitacao aceitavel para MVP
- Streaming ASR (EOU model) so suporta ingles por enquanto
- Dependencia do formato CoreML para performance maxima

### Riscos

- Se o modelo parar de ser mantido pela NVIDIA → mitigado: FluidAudio mantem forks CoreML
- Se precisar de idiomas fora dos 25 europeus → precisara de Whisper como fallback

## Alternativas rejeitadas

- **Whisper large-v3**: Mais idiomas, mas alucina em silencio, mais lento, pior WER para PT-BR
- **Whisper large-v3-turbo**: Mais rapido que large-v3, mas ainda alucina
- **Parakeet TDT 1.1B**: Melhor para ingles, mas nao suporta multilingue
- **Modelos cloud (Deepgram, Groq)**: Requisito e 100% local
