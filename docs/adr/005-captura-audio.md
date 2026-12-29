# ADR 005: Captura de Audio — AUHAL Input-Only + Fallback AVAudioEngine

## Status
Aceito

## Contexto
O app precisa capturar audio do microfone em tempo real e converter para o formato esperado pelo Parakeet TDT: 16kHz, mono, float32.

Opcoes no macOS:
- **AVAudioEngine**: Framework de alto nivel da Apple. installTap para captura continua.
- **AVCaptureSession**: Framework de camera/audio. Mais confiavel com Bluetooth.
- **CoreAudio (AudioUnit)**: Baixo nivel, maximo controle, complexo.

## Decisao
Adotamos **`HALInputAudioEngine`** (CoreAudio `kAudioUnitSubType_HALOutput` **somente entrada**, saida desabilitada = `0`) como motor padrao para capturar microfone sem criar `CADefaultDeviceAggregate` nem alterar o `DefaultInputDevice` global do macOS. Mantemos **`AVAudioEngine`** como fallback quando `voiceProcessingEnabled` esta ativo (escolhido na criacao da instancia de `AudioCapture`). Em ambos os casos usamos **AVAudioConverter** (`StreamingResampler`) para resample para 16 kHz mono float32.

## Justificativa

### API moderna
- `installTap(onBus:bufferSize:format:)` fornece callback continuo com `AVAudioPCMBuffer`
- Integracao direta com `AVAudioConverter` para resample
- API async/await compativel

### Resample
- Microfone entrega 44.1kHz ou 48kHz (depende do hardware)
- Parakeet TDT espera 16kHz mono float32
- `AVAudioConverter` faz a conversao eficientemente (ratio 44100/16000 = 2.75625)

### Permissoes
- `NSMicrophoneUsageDescription` no Info.plist
- macOS pede permissao na primeira captura
- Suporte a troca de microfone em runtime

### Consideracoes importantes
- `installTap` sempre entrega 32-bit float a 44.1kHz independente do format passado
- E necessario reter o AVAudioEngine fortemente (ARC pode desalocar)
- Buffer size de 4096 samples e bom default

### Queda do engine com AirPods (antes e logo apos o primeiro sample)
- Com AirPods, abrir o microfone alterna o perfil Bluetooth (A2DP 48 kHz <-> HFP/eSCO 24 kHz). O macOS pode mudar o formato e parar o engine antes **ou logo apos** o primeiro sample, e o `AVAudioEngine` leva ~240 ms apos parar para postar `AVAudioEngineConfigurationChange`.
- O `AudioCapture` tolera essa janela curta em Bluetooth em `isReceivingAudio()` (ate `firstSampleTimeoutSeconds`) para o watchdog de 250 ms do `RecordingController` nao abortar a gravacao antes da notificacao de reconfiguracao chegar.
- O observer de `AVAudioEngineConfigurationChange` e instalado antes do `engine.start()`, para nao perder uma queda que ocorra durante a abertura.
- Quando a notificacao chega no mesmo microfone (antes do primeiro sample em qualquer microfone, ou tambem apos o primeiro sample em Bluetooth), o `AudioCapture` recria o engine no formato novo. No fallback `AVAudioEngine`, mantem a instancia anterior viva ate o novo engine abrir (ou durante o retry de 250 ms), evitando queda de refcount que disparava teardown imediato de eSCO (`tsco -> tacl -> tsco`). No `HALInputAudioEngine`, `stop()` ja libera o `AudioUnit` diretamente. Sao permitidas ate 3 tentativas por sessao; depois do primeiro sample, preserva o audio ja capturado sem redisparar `onFirstSample`. Se o microfone padrao mudou, nao religa e devolve a escolha ao controller, que respeita os bloqueados.
- Em `tearDownHotWindow()`, `endInterruptedCapture()` e `stop()` sem captura ativa, o engine e zerado (`engine = nil`) para liberar o `AUHAL` e devolver os AirPods ao perfil A2DP (48 kHz) em idle.
- Em microfones nao-Bluetooth, apos o primeiro sample a regra nao muda: a captura e encerrada e a fala ja gravada e preservada.

### Canais distintos com fones Bluetooth (`HALInputAudioEngine`, v1.0.117)
- O `AVAudioEngine` no macOS cria um `CADefaultDeviceAggregate` acoplando entrada e saida. Alem disso, abrir o microfone dos AirPods forca o `coreaudiod` a sair de A2DP (48 kHz estereo, `tacl`) para HFP/eSCO (`tsco`), gerando delay (~775-919 ms) e variacao de qualidade/volume no audio do computador.
- Por padrao (quando `voiceProcessingEnabled` esta desligado), o `AudioCapture` usa o `HALInputAudioEngine` (`kAudioUnitSubType_HALOutput` **somente entrada**, saida desabilitada = `0`), vinculado direto ao `AudioDeviceID` sem criar aggregate device e sem alterar o `DefaultInputDevice` global do macOS. O `AVAudioEngine` permanece disponivel como fallback para `voiceProcessingEnabled`.
- O `MicrophoneManager` expoe `preferLocalMicrophoneOverBluetooth` (padrao ligado em `useSystemDefault`). Quando o padrao do macOS e Bluetooth e existe microfone fisico local permitido (`BuiltIn`, `USB`, `Thunderbolt`, `PCI`, `FireWire` ou `AVB` — nunca `Virtual` nem Continuity), o `zspeak` usa o microfone local em hot-window (~0 ms) mantendo os AirPods 100% intocados em A2DP 48 kHz. Sem microfone local (ex.: clamshell) ou com a opcao desligada, continua usando o microfone dos AirPods com a recuperacao abaixo.
- Em hardware real (MacBook Pro + AirPods Pro conectados), a latencia HAL caiu para 9,4 ms frio (vs. 105,3 ms) e 0,0 ms no fast path quente.

### Hot-window padrao e caminho de inicio sem bloqueio na Main Thread
- O cool-down padrao em `AudioCapture.idleCooldownSeconds(defaults:)` voltou para `0` (sempre pronto, ~0 ms) em microfones embutidos/USB. A protecao A2DP continua exclusiva para transporte Bluetooth: fones Bluetooth nunca abrem hot-window em ocioso e desmontam imediatamente ao fim de cada gravacao.
- Com `HALInputAudioEngine`, um microfone fisico local selecionado sobre o padrao Bluetooth mantem hot-window mesmo apos `stop()` e em trocas de rota para AirPods, sem tocar no dispositivo padrao do macOS.
- No encerramento (`stop()`), o `HALInputAudioEngine` usa drain curto de 25 ms (> 2 callbacks de 512 frames em 48 kHz), mantendo 50 ms apenas no fallback `AVAudioEngine`; a emissao para a previa ao vivo roda em blocos de 125 ms (v1.0.118).
- No inicio da gravacao (`startRecording()`), o `RecordingController` nao executa enumeracao sincrona de `AVCaptureDevice` quando o microfone padrao do sistema esta ativo e nao bloqueado — ou quando ja ha microfone fisico local conectado em cache sob `preferLocalMicrophoneOverBluetooth` (faz descoberta assincrona apenas como fallback se o start/watchdog falhar).
- `TextInserter.captureRecordingTarget()` moveu as consultas AX IPC do cursor inicial para fora da `@MainActor`, e `insert(_:)` aguarda a conclusao antes de validar o alvo.
- `MicrophoneManager.savePriorityOrder()` evita regravar `microphonePriorityOrder` no `UserDefaults` quando a ordem nao mudou, suprimindo notificacoes espurias para o `CloudSyncManager`.

## Consequencias

### Positivas
- API simples e bem documentada
- Resample nativo sem dependencias
- Funciona com todos microfones suportados pelo macOS
- Overhead minimo

### Negativas
- `HALInputAudioEngine` exige controle explicito de ciclo de vida (`lifecycleLock`, `withExtendedLifetime` no dispose e restauracao segura de `BufferFrameSize`).
- No fallback `AVAudioEngine` (e quando o usuario usa os AirPods como entrada direta), Bluetooth pode derrubar o engine na troca de perfil; mitigado pela recuperacao acima.
- Nao captura audio do sistema (so microfone) — audio do computador e tratado separado via `ScreenCaptureKit`.

## Alternativas rejeitadas
- **Manter apenas `AVAudioEngine`**: acoplava entrada e saida via `CADefaultDeviceAggregate` e exigia trocar o `DefaultInputDevice` global do macOS, impedindo hot-window local enquanto os AirPods seguem em A2DP 48 kHz.
- **`AVCaptureSession`**: mais voltada a video/sessoes de camera e com maior complexidade para controle fino de buffer PCM em baixa latencia.
