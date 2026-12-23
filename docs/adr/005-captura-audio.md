# ADR 005: Captura de Audio — AVAudioEngine

## Status
Aceito

## Contexto
O app precisa capturar audio do microfone em tempo real e converter para o formato esperado pelo Parakeet TDT: 16kHz, mono, float32.

Opcoes no macOS:
- **AVAudioEngine**: Framework de alto nivel da Apple. installTap para captura continua.
- **AVCaptureSession**: Framework de camera/audio. Mais confiavel com Bluetooth.
- **CoreAudio (AudioUnit)**: Baixo nivel, maximo controle, complexo.

## Decisao
Adotamos **AVAudioEngine** com `installTap` e **AVAudioConverter** para resample.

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

### Queda do engine antes do primeiro sample
- Com AirPods, abrir o microfone alterna o perfil Bluetooth (musica 48 kHz <-> chamada 24 kHz). O macOS muda o formato no meio da abertura e para o engine sozinho.
- O `AudioCapture` recria o engine no formato novo, na mesma gravacao, ate 3 vezes por sessao. Esgotado o limite, o watchdog de 2 s passa para o proximo microfone. So religa se o microfone padrao continuar o mesmo; se mudou, a escolha volta ao controller, que respeita os bloqueados.
- O observer de `AVAudioEngineConfigurationChange` e instalado antes do `engine.start()`, para nao perder uma queda que ocorra durante a abertura.
- Depois do primeiro sample a regra nao muda: a captura e encerrada e a fala ja gravada e preservada.

### Hot-window padrao e caminho de inicio sem bloqueio na Main Thread
- O cool-down padrao em `AudioCapture.idleCooldownSeconds(defaults:)` voltou para `0` (sempre pronto, ~0 ms) em microfones embutidos/USB. A protecao A2DP continua exclusiva para transporte Bluetooth: fones Bluetooth nunca abrem hot-window em ocioso e desmontam imediatamente ao fim de cada gravacao.
- No inicio da gravacao (`startRecording()`), o `RecordingController` nao executa enumeracao sincrona de `AVCaptureDevice` quando o microfone padrao do sistema esta ativo e nao bloqueado (faz descoberta assincrona apenas como fallback se o start/watchdog falhar).
- `TextInserter.captureRecordingTarget()` moveu as consultas AX IPC do cursor inicial para fora da `@MainActor`, e `insert(_:)` aguarda a conclusao antes de validar o alvo.
- `MicrophoneManager.savePriorityOrder()` evita regravar `microphonePriorityOrder` no `UserDefaults` quando a ordem nao mudou, suprimindo notificacoes espurias para o `CloudSyncManager`.

## Consequencias

### Positivas
- API simples e bem documentada
- Resample nativo sem dependencias
- Funciona com todos microfones suportados pelo macOS
- Overhead minimo

### Negativas
- Bluetooth pode derrubar o engine na abertura; mitigado pelo religamento descrito acima (AVCaptureSession seria mais confiavel)
- Nao captura audio do sistema (so microfone) — nao e necessario para nosso caso

## Alternativas rejeitadas
- **CoreAudio direto**: Muito complexo para o beneficio. AVAudioEngine e wrapper suficiente.
- **AVCaptureSession**: Mais confiavel com Bluetooth, mas API mais complexa e focada em video. Pode ser adotada no futuro se houver problemas com Bluetooth.
