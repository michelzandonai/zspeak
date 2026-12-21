import Foundation
import CryptoKit
import FluidAudio
import os

/// Não armazena áudio. A impressão digital impede misturar trechos caso o
/// arquivo tenha sido substituído desde a primeira tentativa.
struct MeetingRecovery: Sendable {
    let audioDigest: Data
    let missing: [SpeakerSegment]
    var recognized: [TranscribedSegment]
}

/// Resultado de uma transcrição de arquivo
struct FileTranscriptionResult: Sendable {
    /// Texto final concatenado — para modo `.meeting`, inclui prefixos de speaker.
    /// Este é o texto copiado para clipboard e baixado como .txt
    let text: String

    /// Segmentos diarizados (apenas no modo `.meeting`)
    let segments: [TranscribedSegment]?

    let sourceFileName: String
    let durationSeconds: Double

    /// Samples PCM 16 kHz mono — usado pelo TranscriptionStore para salvar WAV no histórico
    let samples: [Float]
    /// A fila conserva só os recortes necessários para reconhecer cada voz.
    var speakerPreviews: [String: [Float]] = [:]
    /// Intervalos que o reconhecedor não conseguiu transcrever na reunião.
    var failedSegments: [ClosedRange<TimeInterval>] = []
    var meetingRecovery: MeetingRecovery? = nil

    func exportedText(speakerNames: [String: String] = [:]) -> String {
        guard let segments, !segments.isEmpty else { return text }
        return Self.meetingText(segments: segments, failedSegments: failedSegments, speakerNames: speakerNames)
    }

    static func meetingText(
        segments: [TranscribedSegment],
        failedSegments: [ClosedRange<TimeInterval>],
        speakerNames: [String: String] = [:]
    ) -> String {
        let transcript = segments.map { segment in
            let name = speakerNames[segment.speakerId] ?? segment.speakerId
            return "\(AudioFileTranscriber.formatTimestamp(segment.startTimeSeconds)) \(name): \(segment.text)"
        }.joined(separator: "\n\n")
        guard !failedSegments.isEmpty else { return transcript }
        let intervals = failedSegments.map { interval in
            "\(AudioFileTranscriber.formatTimestamp(interval.lowerBound)) a \(AudioFileTranscriber.formatTimestamp(interval.upperBound))"
        }.joined(separator: ", ")
        return "Transcrição parcial. Trechos sem transcrição de \(intervals).\n\n\(transcript)"
    }
}

/// Segmento transcrito + identificação do interlocutor
struct TranscribedSegment: Identifiable, Sendable {
    let id: UUID
    let speakerId: String
    let startTimeSeconds: Double
    let endTimeSeconds: Double
    let text: String

    init(
        id: UUID = UUID(),
        speakerId: String,
        startTimeSeconds: Double,
        endTimeSeconds: Double,
        text: String
    ) {
        self.id = id
        self.speakerId = speakerId
        self.startTimeSeconds = startTimeSeconds
        self.endTimeSeconds = endTimeSeconds
        self.text = text
    }
}

/// Progresso da transcrição de arquivo — exposto para UI mostrar fase atual
/// Alguns cases carregam progresso 0.0-1.0 para barra determinada; nil = indeterminado
enum FileTranscriptionPhase: Sendable, Equatable {
    /// ffmpeg convertendo formato não-nativo — progress 0.0-1.0 baseado em out_time_us / duration
    case transcoding(progress: Double?)
    /// Lendo e convertendo para 16 kHz mono (rápido, geralmente <1s)
    case loadingSamples
    /// Identificando speakers (modo meeting). `elapsed` é o tempo decorrido desde
    /// o início da chamada do diarizer; `estimated` começa com RTFx ~8x e passa a
    /// refletir o progresso real vindo de `OfflineDiarizerManager.progressCallback`.
    case diarizing(elapsed: TimeInterval, estimated: TimeInterval)
    /// Transcrevendo etapa atual/total.
    /// Em modo .plain: single-pass do arquivo. Em modo .meeting: segmentos de speaker.
    case transcribing(current: Int, total: Int)
}

/// Orquestra o pipeline de transcrição de arquivos:
/// 1. Detecta formato (nativo vs ffmpeg)
/// 2. Se necessário, transcoda via ffmpeg para WAV temporário
/// 3. Carrega samples via FluidAudio.AudioConverter.resampleAudioFile
/// 4. Modo `.plain`: transcreve tudo de uma vez
/// 5. Modo `.meeting`: diariza primeiro e depois transcreve cada segmento
@MainActor
final class AudioFileTranscriber {

    enum Mode: String, Sendable, CaseIterable {
        case plain    // Texto corrido (sem identificar interlocutores)
        case meeting  // Com interlocutores (requer DiarizationManager)
    }

    enum TranscriberError: LocalizedError {
        case unsupportedFormat(extension: String)
        case ffmpegUnavailable
        case audioLoadFailed(String)
        case diarizerUnavailable
        case transcriptionFailed(String)
        case emptyAudio

        var errorDescription: String? {
            switch self {
            case .unsupportedFormat(let ext):
                return "Formato .\(ext) não é suportado. Formatos aceitos: \(AudioFileTranscriber.supportedExtensions.sorted().map { ".\($0)" }.joined(separator: ", "))."
            case .ffmpegUnavailable:
                return "ffmpeg não disponível. Rode scripts/package_app.sh para gerar um bundle com ffmpeg embutido, ou instale via Homebrew em modo dev (brew install ffmpeg)."
            case .audioLoadFailed(let reason):
                return "Não foi possível ler o arquivo de áudio: \(reason)"
            case .diarizerUnavailable:
                return "Modo Reunião requer o DiarizationManager configurado no app."
            case .transcriptionFailed(let reason):
                return "Falha na transcrição: \(reason)"
            case .emptyAudio:
                return "O arquivo de áudio está vazio ou muito curto."
            }
        }
    }

    /// Snapshot detalhado de progresso real da diarização para consumo opcional da UI
    /// sem alterar a assinatura do case `FileTranscriptionPhase.diarizing`.
    struct DiarizationProgress: Sendable, Equatable {
        let elapsed: TimeInterval
        let estimated: TimeInterval
        let chunksProcessed: Int
        let totalChunks: Int
    }

    /// Caixa de posse única para transferir o buffer PCM ao worker detached sem
    /// disparar cópia COW (+230 MB/h) no condicionamento in-place.
    private final class OwnedPCMBuffer: @unchecked Sendable {
        private var storage: [Float]

        init(_ samples: consuming [Float]) {
            self.storage = samples
        }

        init(taking samples: inout [Float]) {
            self.storage = []
            swap(&self.storage, &samples)
        }

        func take() -> [Float] {
            var local: [Float] = []
            swap(&local, &storage)
            return local
        }
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.zspeak",
        category: "AudioFileTranscriber"
    )

    /// Formatos lidos diretamente por AVAudioFile (via FluidAudio.AudioConverter)
    nonisolated static let supportedNativeExtensions: Set<String> = [
        "wav", "mp3", "m4a", "aac", "flac", "aif", "aiff", "caf"
    ]

    /// Formatos que requerem transcodificação via ffmpeg
    /// Inclui containers de áudio E containers de vídeo (TASK-014) — ffmpeg
    /// extrai a trilha de áudio automaticamente e descarta o vídeo via `-vn`.
    nonisolated static let ffmpegExtensions: Set<String> = [
        // Áudio
        "opus", "ogg", "oga", "wma", "amr", "3gp", "webm", "mka",
        // Vídeo (extrai trilha de áudio via ffmpeg)
        "mp4", "mov", "m4v", "mkv", "avi", "wmv"
    ]

    /// Todos os formatos suportados (união dos acima)
    nonisolated static var supportedExtensions: Set<String> {
        supportedNativeExtensions.union(ffmpegExtensions)
    }

    private let loadSamples: @Sendable (URL) throws -> [Float]
    private let writeTempWAV: @Sendable ([Float], Int) throws -> URL
    private let ffmpeg = FFmpegTranscoder.shared
    private let transcribe: ([Float]) async throws -> String
    private let transcribeLongFile: (@MainActor (_ url: URL, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)?
    private let transcribeLongSamples: (@MainActor (_ samples: [Float], _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)?
    private let diarizer: DiarizationManager?

    /// - Parameters:
    ///   - transcribe: closure padrão de transcrição (arquivos curtos e segmentos de reunião)
    ///   - diarizer: manager de diarização — necessário apenas para modo `.meeting`
    ///   - loadSamples: loader injetável para testes
    ///   - transcribeLongFile: closure disk-backed com `dualDecodeArbitration: true` e progresso
    ///     real via `transcriptionProgressStream` para arquivos `.plain` acima de 30s
    ///   - transcribeLongSamples: closure em memória com `dualDecodeArbitration: true` e progresso
    ///     para arquivos `.plain` acima de 30s quando disk-backed não estiver configurado
    ///   - writeTempWAV: gravador de WAV temporário (injetável para testes; roda fora do MainActor)
    init(
        transcribe: @escaping ([Float]) async throws -> String,
        diarizer: DiarizationManager?,
        loadSamples: @escaping @Sendable (URL) throws -> [Float] = { url in
            try AudioConverter().resampleAudioFile(url)
        },
        transcribeLongFile: (@MainActor (_ url: URL, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)? = nil,
        transcribeLongSamples: (@MainActor (_ samples: [Float], _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)? = nil,
        writeTempWAV: @escaping @Sendable ([Float], Int) throws -> URL = { samples, sampleRate in
            try AudioFileTranscriber.writeTemporaryWAV(samples: samples, sampleRate: sampleRate)
        }
    ) {
        self.transcribe = transcribe
        self.diarizer = diarizer
        self.loadSamples = loadSamples
        self.transcribeLongFile = transcribeLongFile
        self.transcribeLongSamples = transcribeLongSamples
        self.writeTempWAV = writeTempWAV
    }

    /// Valida se a extensão do arquivo é suportada
    nonisolated static func isSupported(url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    /// Transcreve um arquivo de áudio
    /// - Parameters:
    ///   - url: arquivo de entrada (qualquer formato suportado)
    ///   - mode: `.plain` (texto corrido) ou `.meeting` (com interlocutores)
    ///   - preTranscodedURL: WAV 16 kHz mono já convertido por quem chamou
    ///     (usado pelo prefetch da `FileTranscriptionQueue`). Quando presente,
    ///     o passo de ffmpeg é pulado e o arquivo NÃO é apagado aqui — o dono
    ///     é quem passou.
    ///   - onProgress: callback chamado em cada fase do processo
    func transcribe(
        url: URL,
        mode: Mode,
        numSpeakers: Int? = nil,
        preTranscodedURL: URL? = nil,
        retryMeeting: MeetingRecovery? = nil,
        onDiarizationProgress: (@MainActor (DiarizationProgress) -> Void)? = nil,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> FileTranscriptionResult {
        let ext = url.pathExtension.lowercased()

        guard Self.supportedExtensions.contains(ext) else {
            throw TranscriberError.unsupportedFormat(extension: ext)
        }

        // Fase 1: transcodificação (se necessário)
        var workingURL = url
        var tempWAVToCleanup: URL?
        defer {
            if let temp = tempWAVToCleanup {
                try? FileManager.default.removeItem(at: temp)
            }
        }

        if let preTranscodedURL {
            workingURL = preTranscodedURL
        } else if Self.ffmpegExtensions.contains(ext) {
            guard FFmpegTranscoder.isAvailable else {
                throw TranscriberError.ffmpegUnavailable
            }
            onProgress(.transcoding(progress: nil))
            do {
                let tempWAV = try await ffmpeg.transcodeToWAV(inputURL: url) { progress in
                    Task { @MainActor in
                        onProgress(.transcoding(progress: progress))
                    }
                }
                workingURL = tempWAV
                tempWAVToCleanup = tempWAV
            } catch let error as FFmpegTranscoder.FFmpegError {
                throw TranscriberError.audioLoadFailed(error.localizedDescription)
            }
        }

        // Fase 2: carrega samples 16 kHz mono float32
        onProgress(.loadingSamples)
        var samples: [Float]
        do {
            samples = try await Self.loadSamplesOffMainActor(from: workingURL, using: loadSamples)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw TranscriberError.audioLoadFailed(error.localizedDescription)
        }

        guard samples.count > 8000 else {  // Menos de 0.5s
            throw TranscriberError.emptyAudio
        }

        let durationSeconds = Double(samples.count) / 16000.0
        let sourceFileName = url.lastPathComponent

        // Fase 3: transcrição conforme modo
        switch mode {
        case .plain:
            let shouldRetainSamples = durationSeconds <= Self.maxRetainedPlainDurationSeconds
            let retainedSamples: [Float]
            let ownedBox: OwnedPCMBuffer
            if shouldRetainSamples {
                retainedSamples = samples
                ownedBox = OwnedPCMBuffer(samples)
                samples = []
            } else {
                // Acima de 30 min o histórico não persiste o WAV completo; transfere
                // posse única para condicionar in-place sem pico COW (+230 MB/h).
                retainedSamples = []
                ownedBox = OwnedPCMBuffer(taking: &samples)
            }
            let finalText = try await transcribePlain(
                ownedSamples: ownedBox,
                durationSeconds: durationSeconds,
                onProgress: onProgress
            )
            return FileTranscriptionResult(
                text: finalText,
                segments: nil,
                sourceFileName: sourceFileName,
                durationSeconds: durationSeconds,
                samples: retainedSamples
            )

        case .meeting:
            if let retryMeeting {
                guard try await Self.audioDigest(samples) == retryMeeting.audioDigest else {
                    throw TranscriberError.transcriptionFailed(
                        "O áudio mudou desde a primeira tentativa. Transcreva o arquivo inteiro para evitar misturar gravações."
                    )
                }
                return try await transcribeMeetingSegments(
                    retryMeeting.missing, samples: samples, sourceFileName: sourceFileName,
                    retryMeeting: retryMeeting, onProgress: onProgress
                )
            }
            guard let diarizer else {
                throw TranscriberError.diarizerUnavailable
            }

            // Começa com estimativa RTFx ~8x e refina em tempo real com o
            // `progressCallback` (chunksProcessed, totalChunks) do OfflineDiarizerManager.
            let initialEstimated = Double(samples.count) / 16000.0 / Self.diarizerRTFx
            let tracker = DiarizationProgressTracker(
                fallbackEstimated: initialEstimated,
                onProgress: onProgress,
                onDetailedProgress: onDiarizationProgress
            )
            tracker.emitInitial()
            let pollTask = Task { @MainActor in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if Task.isCancelled { return }
                    tracker.tick()
                }
            }

            let speakerSegments: [SpeakerSegment]
            do {
                speakerSegments = try await diarizer.diarize(
                    samples: samples,
                    numSpeakers: numSpeakers
                ) { chunksProcessed, totalChunks in
                    Task { @MainActor in
                        tracker.update(chunksProcessed: chunksProcessed, totalChunks: totalChunks)
                    }
                }
                tracker.close()
                pollTask.cancel()
                try Task.checkCancellation()
            } catch {
                tracker.close()
                pollTask.cancel()
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                throw TranscriberError.transcriptionFailed(error.localizedDescription)
            }

            // Se diarização retornou nada, faz fallback para texto corrido.
            if speakerSegments.isEmpty {
                let shouldRetainSamples = durationSeconds <= Self.maxRetainedPlainDurationSeconds
                let retainedSamples = shouldRetainSamples ? samples : []
                let ownedBox = shouldRetainSamples
                    ? OwnedPCMBuffer(samples)
                    : OwnedPCMBuffer(taking: &samples)
                let finalText = try await transcribePlain(
                    ownedSamples: ownedBox,
                    durationSeconds: durationSeconds,
                    onProgress: onProgress
                )
                return FileTranscriptionResult(
                    text: finalText,
                    segments: nil,
                    sourceFileName: sourceFileName,
                    durationSeconds: durationSeconds,
                    samples: retainedSamples
                )
            }

            return try await transcribeMeetingSegments(
                speakerSegments, samples: samples, sourceFileName: sourceFileName, onProgress: onProgress
            )
        }
    }

    /// Mantém falas recuperáveis e identifica lacunas na tela, no histórico e na exportação.
    func transcribeMeetingSegments(
        _ speakerSegments: [SpeakerSegment], samples: [Float], sourceFileName: String,
        retryMeeting: MeetingRecovery? = nil,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> FileTranscriptionResult {
        var transcribed: [TranscribedSegment] = []
        var missing: [SpeakerSegment] = []
        let duration = Double(samples.count) / 16_000
        for (index, segment) in speakerSegments.enumerated() {
            try Task.checkCancellation()
            onProgress(.transcribing(current: index + 1, total: speakerSegments.count))
            // Valida antes do padding. Um trecho fora do arquivo não pode repetir
            // o fim da fala anterior nem provocar overflow ao calcular o índice PCM.
            let start = segment.startTimeSeconds.isFinite ? min(duration, max(0, segment.startTimeSeconds)) : duration
            let end = segment.endTimeSeconds.isFinite ? min(duration, max(start, segment.endTimeSeconds)) : start
            let marker = SpeakerSegment(speakerId: segment.speakerId, startTimeSeconds: start, endTimeSeconds: end)
            guard end > start else {
                missing.append(marker)
                continue
            }
            let slice = DiarizationManager.slice(
                samples: samples, from: start, to: end,
                paddingSeconds: Self.diarizedSegmentPaddingSeconds
            )
            guard slice.count > 1_600 else {
                missing.append(marker)
                continue
            }
            do {
                let prepared = try await Self.prepareSegmentOffMainActor(slice)
                let text = try await transcribe(prepared).trimmingCharacters(in: .whitespacesAndNewlines)
                try Task.checkCancellation()
                guard !text.isEmpty else {
                    missing.append(marker)
                    continue
                }
                transcribed.append(TranscribedSegment(
                    speakerId: segment.speakerId,
                    startTimeSeconds: start,
                    endTimeSeconds: end,
                    text: text
                ))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                Self.logger.error("Falha na transcrição do trecho \(index).")
                missing.append(marker)
            }
        }
        try Task.checkCancellation()
        guard !transcribed.isEmpty else {
            let reason = retryMeeting == nil
                ? "Nenhuma fala da reunião pôde ser transcrita. Tente novamente."
                : "Nenhum trecho adicional foi recuperado. A transcrição anterior continua disponível."
            throw TranscriberError.transcriptionFailed(reason)
        }
        if let retryMeeting {
            transcribed.append(contentsOf: retryMeeting.recognized)
            transcribed.sort { $0.startTimeSeconds < $1.startTimeSeconds }
        }
        let failed = missing.map { $0.startTimeSeconds...$0.endTimeSeconds }
        var recovery: MeetingRecovery?
        if missing.contains(where: { $0.durationSeconds > 0 }) {
            let digest: Data
            if let retryMeeting { digest = retryMeeting.audioDigest }
            else { digest = try await Self.audioDigest(samples) }
            recovery = MeetingRecovery(audioDigest: digest, missing: missing, recognized: transcribed)
        }
        return FileTranscriptionResult(
            text: FileTranscriptionResult.meetingText(segments: transcribed, failedSegments: failed),
            segments: transcribed, sourceFileName: sourceFileName,
            durationSeconds: duration, samples: samples, failedSegments: failed, meetingRecovery: recovery
        )
    }

    /// Compara os dados PCM, inclusive quando o ffmpeg recria o WAV temporário.
    /// Só percorre o áudio se houver trechos recuperáveis ou uma nova tentativa.
    private nonisolated static func audioDigest(_ samples: [Float]) async throws -> Data {
        let task = Task.detached(priority: .userInitiated) {
            var hasher = SHA256()
            try samples.withUnsafeBytes { bytes in
                let block = 1_048_576
                for start in stride(from: 0, to: bytes.count, by: block) {
                    try Task.checkCancellation()
                    let end = min(start + block, bytes.count)
                    hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes[start..<end]))
                }
            }
            return Data(hasher.finalize())
        }
        return try await withTaskCancellationHandler {
            let digest = try await task.value
            try Task.checkCancellation()
            return digest
        } onCancel: {
            task.cancel()
        }
    }

    /// Gate monotônico no MainActor para impedir que callbacks tardios de
    /// `Task { @MainActor }` regridam a barra de progresso após `100/100` ou cancelamento.
    @MainActor
    private final class MonotonicProgressEmitter {
        private var closed = false
        private var highestPercent = 0
        private let onProgress: @MainActor (FileTranscriptionPhase) -> Void

        init(onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void) {
            self.onProgress = onProgress
        }

        func emitInitial() {
            guard !closed else { return }
            onProgress(.transcribing(current: 0, total: 100))
        }

        func emit(fraction: Double) {
            guard !closed, fraction.isFinite else { return }
            let pct = min(99, max(1, Int((fraction * 100.0).rounded())))
            guard pct > highestPercent else { return }
            highestPercent = pct
            onProgress(.transcribing(current: pct, total: 100))
        }

        func finish() {
            guard !closed else { return }
            closed = true
            highestPercent = 100
            onProgress(.transcribing(current: 100, total: 100))
        }

        func close() {
            closed = true
        }
    }

    private func transcribePlain(
        ownedSamples: OwnedPCMBuffer,
        durationSeconds: Double,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let isLongFile = durationSeconds > Self.longFileDurationThresholdSeconds
        let shouldWriteDiskBackedWAV = isLongFile && transcribeLongFile != nil

        // O caminho de texto corrido também recebe reuniões sem interlocutores
        // identificados. Não anuncie sucesso nem substitua o clipboard por vazio.
        func validatedText(_ rawText: String) throws -> String {
            let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else {
                throw TranscriberError.transcriptionFailed("Nenhuma fala foi identificada neste arquivo.")
            }
            return text
        }

        do {
            let progressGate: MonotonicProgressEmitter? = (shouldWriteDiskBackedWAV || (isLongFile && transcribeLongSamples != nil))
                ? MonotonicProgressEmitter(onProgress: onProgress)
                : nil
            progressGate?.emitInitial()
            defer { progressGate?.close() }

            // Condicionamento, padding e gravação do WAV temporário rodam fora do
            // MainActor para não travar a UI em arquivos longos (ex.: 30 min+).
            let preparedArtifact = try await Self.preparePlainAudioOffMainActor(
                ownedSamples: ownedSamples,
                writeDiskBackedWAV: shouldWriteDiskBackedWAV,
                writeWAV: writeTempWAV
            )
            defer {
                if let tempWAV = preparedArtifact.tempWAV {
                    try? FileManager.default.removeItem(at: tempWAV)
                }
            }
            try Task.checkCancellation()

            // Arquivos longos (>30s): prioriza transcrição disk-backed com
            // `dualDecodeArbitration: true` e progresso real via `transcriptionProgressStream`.
            if isLongFile, let transcribeLongFile, let tempWAV = preparedArtifact.tempWAV, let progressGate {
                let text = try await transcribeLongFile(tempWAV) { fraction in
                    Task { @MainActor in
                        progressGate.emit(fraction: fraction)
                    }
                }
                try Task.checkCancellation()
                let result = try validatedText(text)
                progressGate.finish()
                return result
            }

            if isLongFile, let transcribeLongSamples, let progressGate {
                let text = try await transcribeLongSamples(preparedArtifact.samples) { fraction in
                    Task { @MainActor in
                        progressGate.emit(fraction: fraction)
                    }
                }
                try Task.checkCancellation()
                let result = try validatedText(text)
                progressGate.finish()
                return result
            }

            onProgress(.transcribing(current: 1, total: 1))
            let text = try await transcribe(preparedArtifact.samples)
            try Task.checkCancellation()
            return try validatedText(text)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as TranscriberError {
            try Task.checkCancellation()
            throw error
        } catch {
            try Task.checkCancellation()
            throw TranscriberError.transcriptionFailed(error.localizedDescription)
        }
    }

    /// Gate de progresso no MainActor para combinar `progressCallback` real do
    /// `OfflineDiarizerManager` com ticks periódicos sem sobrescrever a estimativa
    /// real nem emitir atualizações tardias após o fim/cancelamento da diarização.
    @MainActor
    private final class DiarizationProgressTracker {
        private let started = Date()
        private let fallbackEstimated: TimeInterval
        private let onProgress: @MainActor (FileTranscriptionPhase) -> Void
        private let onDetailedProgress: (@MainActor (DiarizationProgress) -> Void)?
        private var latestEstimated: TimeInterval
        private var latestChunksProcessed = 0
        private var latestTotalChunks = 0
        private var hasRealProgress = false
        private var closed = false

        init(
            fallbackEstimated: TimeInterval,
            onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void,
            onDetailedProgress: (@MainActor (DiarizationProgress) -> Void)? = nil
        ) {
            self.fallbackEstimated = fallbackEstimated
            self.latestEstimated = fallbackEstimated
            self.onProgress = onProgress
            self.onDetailedProgress = onDetailedProgress
        }

        func emitInitial() {
            guard !closed else { return }
            onProgress(.diarizing(elapsed: 0, estimated: fallbackEstimated))
            onDetailedProgress?(DiarizationProgress(
                elapsed: 0,
                estimated: fallbackEstimated,
                chunksProcessed: 0,
                totalChunks: 0
            ))
        }

        func update(chunksProcessed: Int, totalChunks: Int) {
            guard !closed else { return }
            let elapsed = Date().timeIntervalSince(started)
            latestChunksProcessed = max(0, chunksProcessed)
            latestTotalChunks = max(0, totalChunks)
            let updated = AudioFileTranscriber.diarizationEstimatedTotal(
                elapsed: elapsed,
                chunksProcessed: chunksProcessed,
                totalChunks: totalChunks,
                fallback: latestEstimated
            )
            if chunksProcessed > 0, totalChunks > 0, updated.isFinite, updated > 0 {
                latestEstimated = updated
                hasRealProgress = true
            }
            onProgress(.diarizing(elapsed: elapsed, estimated: latestEstimated))
            onDetailedProgress?(DiarizationProgress(
                elapsed: elapsed,
                estimated: latestEstimated,
                chunksProcessed: latestChunksProcessed,
                totalChunks: latestTotalChunks
            ))
        }

        func tick() {
            guard !closed else { return }
            let elapsed = Date().timeIntervalSince(started)
            let estimated = hasRealProgress ? max(elapsed, latestEstimated) : fallbackEstimated
            onProgress(.diarizing(elapsed: elapsed, estimated: estimated))
            onDetailedProgress?(DiarizationProgress(
                elapsed: elapsed,
                estimated: estimated,
                chunksProcessed: latestChunksProcessed,
                totalChunks: latestTotalChunks
            ))
        }

        func close() {
            closed = true
        }
    }

    /// Calcula a duração total estimada da diarização a partir de `(chunksProcessed, totalChunks)`.
    nonisolated static func diarizationEstimatedTotal(
        elapsed: TimeInterval,
        chunksProcessed: Int,
        totalChunks: Int,
        fallback: TimeInterval
    ) -> TimeInterval {
        guard elapsed.isFinite, elapsed >= 0, chunksProcessed > 0, totalChunks > 0 else {
            return fallback
        }
        let clampedProcessed = min(totalChunks, chunksProcessed)
        let fraction = Double(clampedProcessed) / Double(totalChunks)
        guard fraction > 0 else { return fallback }
        let eta = elapsed / fraction
        return eta.isFinite && eta > 0 ? max(elapsed, eta) : fallback
    }

    /// Executa condicionamento in-place, padding e gravação opcional do WAV temporário fora do MainActor,
    /// respeitando cancelamento e limpando o arquivo temporário caso a task seja cancelada no meio.
    nonisolated static func preparePlainAudioOffMainActor(
        samples: [Float],
        writeDiskBackedWAV: Bool,
        writeWAV: @escaping @Sendable ([Float], Int) throws -> URL = { samples, sampleRate in
            try AudioFileTranscriber.writeTemporaryWAV(samples: samples, sampleRate: sampleRate)
        }
    ) async throws -> (samples: [Float], tempWAV: URL?) {
        try await preparePlainAudioOffMainActor(
            ownedSamples: OwnedPCMBuffer(samples),
            writeDiskBackedWAV: writeDiskBackedWAV,
            writeWAV: writeWAV
        )
    }

    private nonisolated static func preparePlainAudioOffMainActor(
        ownedSamples: OwnedPCMBuffer,
        writeDiskBackedWAV: Bool,
        writeWAV: @escaping @Sendable ([Float], Int) throws -> URL
    ) async throws -> (samples: [Float], tempWAV: URL?) {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { () throws -> (samples: [Float], tempWAV: URL?) in
            try Task.checkCancellation()
            var working = ownedSamples.take()
            SpeechSignalConditioner.conditionAudioInPlaceIfEnabled(&working)
            try Task.checkCancellation()
            let shouldPadBoundaries = shouldApplyPlainBoundaryPadding(sampleCount: working.count)
            let prepared: [Float]
            if !shouldPadBoundaries && working.count >= 16_000 {
                // Evita cópia extra em arquivos >8s quando não há padding de borda nem mínimo.
                prepared = working
                working = []
            } else {
                prepared = prepareSamplesForASR(
                    working,
                    addBoundaryPadding: shouldPadBoundaries
                )
                working = []
            }
            try Task.checkCancellation()

            guard writeDiskBackedWAV else {
                return (prepared, nil)
            }
            let wavURL = try writeWAV(prepared, 16_000)
            do {
                try Task.checkCancellation()
            } catch {
                try? FileManager.default.removeItem(at: wavURL)
                throw error
            }
            // O caminho em disco só consome a URL. Libera o PCM condicionado
            // antes da inferência e preserva o original apenas quando abaixo do limite.
            return ([], wavURL)
        }
        return try await withTaskCancellationHandler {
            do {
                let result = try await task.value
                do {
                    try Task.checkCancellation()
                } catch {
                    if let tempWAV = result.tempWAV {
                        try? FileManager.default.removeItem(at: tempWAV)
                    }
                    throw error
                }
                return result
            } catch {
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    nonisolated static func prepareSegmentOffMainActor(_ slice: [Float]) async throws -> [Float] {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) { () throws -> [Float] in
            try Task.checkCancellation()
            var conditioned = slice
            SpeechSignalConditioner.conditionAudioInPlaceIfEnabled(&conditioned)
            try Task.checkCancellation()
            return prepareSamplesForASR(conditioned)
        }
        return try await withTaskCancellationHandler {
            let result = try await task.value
            try Task.checkCancellation()
            return result
        } onCancel: {
            task.cancel()
        }
    }

    /// Limite a partir do qual arquivos `.plain` ativam `transcribeDiskBacked` +
    /// `dualDecodeArbitration: true` + `transcriptionProgressStream`.
    nonisolated static let longFileDurationThresholdSeconds: Double = 30.0

    /// Acima de 30 min, o modo `.plain` não retém o `[Float]` completo em RAM
    /// (sincronizado com `FileTranscriptionCoordinator.maxPersistedAudioDurationSeconds`).
    nonisolated static let maxRetainedPlainDurationSeconds: Double = 30 * 60

    /// Máximo de samples PCM 16-bit mono suportado pelo cabeçalho RIFF/WAV de 32 bits (~4 GB).
    nonisolated static let maxWAVSampleCount: Int = (Int(UInt32.max) - 36) / MemoryLayout<Int16>.size

    /// Valida os limites do cabeçalho RIFF/WAV antes de converter para evitar overflow de UInt32.
    nonisolated static func validateWAVHeaderBounds(sampleCount: Int, sampleRate: Int) throws {
        guard sampleRate > 0, sampleRate <= Int(UInt32.max / 2) else {
            throw TranscriberError.audioLoadFailed("Sample rate inválido para WAV temporário: \(sampleRate).")
        }
        guard sampleCount >= 0, sampleCount <= maxWAVSampleCount else {
            throw TranscriberError.audioLoadFailed("Áudio excede o limite de 4 GB do formato WAV temporário.")
        }
    }

    /// Grava samples PCM 16 kHz mono float32 em WAV PCM 16-bit temporário
    /// em blocos de 64 KiB, inclusive em arquivos de várias horas.
    nonisolated static func writeTemporaryWAV(
        samples: [Float],
        sampleRate: Int = 16_000
    ) throws -> URL {
        try validateWAVHeaderBounds(sampleCount: samples.count, sampleRate: sampleRate)

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-long-\(UUID().uuidString).wav")
        let rate = UInt32(sampleRate)
        let dataByteCount = samples.count * MemoryLayout<Int16>.size
        let dataSize = UInt32(dataByteCount)
        let fileSize = UInt32(36) + dataSize

        @inline(__always)
        func appendLE<T: FixedWidthInteger>(_ value: T, to buffer: inout Data) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { buffer.append(contentsOf: $0) }
        }

        var data = Data(capacity: 44)
        data.append(contentsOf: "RIFF".utf8)
        appendLE(fileSize, to: &data)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &data)
        appendLE(UInt16(1), to: &data)
        appendLE(UInt16(1), to: &data)
        appendLE(rate, to: &data)
        appendLE(rate * 2, to: &data)
        appendLE(UInt16(2), to: &data)
        appendLE(UInt16(16), to: &data)
        data.append(contentsOf: "data".utf8)
        appendLE(dataSize, to: &data)
        try Task.checkCancellation()
        try data.write(to: url, options: .withoutOverwriting)
        var completed = false
        defer { if !completed { try? FileManager.default.removeItem(at: url) } }
        let file = try FileHandle(forWritingTo: url)
        defer { if !completed { try? file.close() } }
        try file.seekToEnd()
        let blockSize = 32_768
        var block = [Int16](repeating: 0, count: blockSize)
        let scale = Float(Int16.max)
        for start in stride(from: 0, to: samples.count, by: blockSize) {
            try Task.checkCancellation()
            let count = min(blockSize, samples.count - start)
            for offset in 0..<count {
                let value = samples[start + offset]
                let clamped = value.isFinite ? max(-1, min(1, value)) : 0
                block[offset] = Int16((clamped * scale).rounded()).littleEndian
            }
            try block.withUnsafeBytes { rawBytes in
                try file.write(contentsOf: rawBytes.prefix(count * MemoryLayout<Int16>.size))
            }
        }
        try file.close()
        completed = true
        return url
    }

    /// Duração do chunk de fallback manual. O caminho principal usa single-pass
    /// para deixar o `AsrManager` aplicar o chunking interno com estado do decoder.
    nonisolated static let chunkDurationSeconds: Double = 45.0

    /// Overlap do fallback manual para reduzir corte de fonemas/palavras na borda.
    nonisolated static let chunkOverlapSeconds: Double = 1.0

    /// Limite mínimo para ativar fallback manual: arquivos < 60s usam um único range.
    nonisolated static let chunkingThresholdSeconds: Double = 60.0

    /// Padding aplicado ao redor de segmentos diarizados para não cortar fonemas.
    nonisolated static let diarizedSegmentPaddingSeconds: Double = 0.35

    /// Silêncio sintético nas bordas do áudio enviado ao ASR. Ajuda o encoder a
    /// não perder a primeira/última sílaba em arquivos que começam "secos".
    nonisolated static let asrBoundaryPaddingSeconds: Double = 0.25

    /// Para texto corrido, padding de borda é mais útil em frases curtas. Em
    /// arquivos longos, o chunker interno do FluidAudio já tem contexto suficiente.
    nonisolated static let plainBoundaryPaddingMaxDurationSeconds: Double = 8.0

    /// Divide samples em chunks de fallback com overlap.
    /// Função pura — testável. Áudios curtos retornam um único chunk.
    nonisolated static func makeChunks(
        samples: [Float],
        sampleRate: Int = 16000
    ) -> [[Float]] {
        makeChunkRanges(sampleCount: samples.count, sampleRate: sampleRate).map { range in
            Array(samples[range])
        }
    }

    /// Divide o áudio em ranges de fallback sem pré-alocar todos os chunks.
    nonisolated static func makeChunkRanges(
        sampleCount: Int,
        sampleRate: Int = 16000
    ) -> [Range<Int>] {
        let totalSeconds = Double(sampleCount) / Double(sampleRate)

        // Áudio curto: retorna como um único chunk
        if totalSeconds <= chunkingThresholdSeconds {
            return [0..<sampleCount]
        }

        let chunkSize = max(1, Int(chunkDurationSeconds * Double(sampleRate)))
        let overlapSize = max(0, min(chunkSize - 1, Int(chunkOverlapSeconds * Double(sampleRate))))
        var ranges: [Range<Int>] = []
        var idx = 0
        while idx < sampleCount {
            let end = min(idx + chunkSize, sampleCount)
            ranges.append(idx..<end)
            if end == sampleCount { break }
            idx = max(idx + 1, end - overlapSize)
        }
        return ranges
    }

    /// Garante amostras finitas dentro do intervalo esperado por CoreML.
    nonisolated static func sanitizeSamples(_ samples: [Float]) -> [Float] {
        AudioSampleSanitizer.sanitize(samples)
    }

    /// Leitura, resampling e sanitização podem percorrer arquivos de horas.
    /// O conversor pertence à task de trabalho; nenhum estado não-Sendable
    /// atravessa atores e a UI continua livre para progresso/cancelamento.
    nonisolated static func loadSamplesOffMainActor(
        from url: URL,
        using loader: @escaping @Sendable (URL) throws -> [Float]
    ) async throws -> [Float] {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let loaded = try loader(url)
            try Task.checkCancellation()
            let sanitized = sanitizeSamples(loaded)
            try Task.checkCancellation()
            return sanitized
        }
        return try await withTaskCancellationHandler {
            do {
                let samples = try await task.value
                try Task.checkCancellation()
                return samples
            } catch {
                // O leitor pode falhar em I/O depois de receber cancelamento.
                // Preserva a intenção de cancelar, sem marcar a fila como erro.
                try Task.checkCancellation()
                throw error
            }
        } onCancel: {
            task.cancel()
        }
    }

    /// O ASR do FluidAudio exige pelo menos 1s de áudio. Para capturas/segmentos
    /// curtos válidos, completamos com silêncio em vez de falhar a transcrição.
    nonisolated static func padSamplesForASRIfNeeded(
        _ samples: [Float],
        sampleRate: Int = 16000
    ) -> [Float] {
        AudioSamplePadding.addingSilence(to: samples, minimumCount: sampleRate)
    }

    /// Prepara áudio de arquivo/segmento para o ASR priorizando assertividade:
    /// padding silencioso nas bordas + mínimo de 1s exigido pelo FluidAudio.
    nonisolated static func prepareSamplesForASR(
        _ samples: [Float],
        sampleRate: Int = 16000,
        addBoundaryPadding: Bool = true
    ) -> [Float] {
        guard addBoundaryPadding else {
            return padSamplesForASRIfNeeded(samples, sampleRate: sampleRate)
        }

        let paddingCount = max(0, Int(asrBoundaryPaddingSeconds * Double(sampleRate)))
        guard paddingCount > 0 else {
            return padSamplesForASRIfNeeded(samples, sampleRate: sampleRate)
        }

        return AudioSamplePadding.addingSilence(
            to: samples, leading: paddingCount, trailing: paddingCount, minimumCount: sampleRate
        )
    }

    nonisolated static func shouldApplyPlainBoundaryPadding(
        sampleCount: Int,
        sampleRate: Int = 16000
    ) -> Bool {
        Double(sampleCount) / Double(sampleRate) <= plainBoundaryPaddingMaxDurationSeconds
    }

    /// Real-time factor empírico do diarizer FluidAudio em Apple Silicon (~8x)
    nonisolated static let diarizerRTFx: Double = 8.0

    /// Sub-fase cosmética da diarização baseada em % do tempo decorrido vs estimado.
    /// Função pura — testável.
    nonisolated static func diarizingSubphase(elapsed: TimeInterval, estimated: TimeInterval) -> String {
        guard estimated > 0 else { return "Identificando interlocutores..." }
        let ratio = elapsed / estimated
        if ratio > 1.0 {
            return "Finalizando..."
        } else if ratio >= 0.8 {
            return "Agrupando interlocutores..."
        } else if ratio >= 0.3 {
            return "Extraindo características vocais..."
        } else {
            return "Analisando segmentos de voz..."
        }
    }

    /// Formata segundos como [HH:MM:SS] ou [MM:SS]
    nonisolated static func formatTimestamp(_ seconds: Double) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "[%02d:%02d:%02d]", h, m, s)
        }
        return String(format: "[%02d:%02d]", m, s)
    }
}
