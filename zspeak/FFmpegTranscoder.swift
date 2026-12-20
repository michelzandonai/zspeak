import Darwin
import Foundation
import os

/// Wrapper para chamar ffmpeg via Process e transcodar arquivos de áudio para WAV 16kHz mono
/// Usado pelo AudioFileTranscriber quando o formato não é suportado nativamente por AVAudioFile
/// (ex.: .opus/.ogg do WhatsApp, .wma, .amr, etc).
actor FFmpegTranscoder {

    static let shared = FFmpegTranscoder()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.zspeak",
        category: "FFmpegTranscoder"
    )

    enum FFmpegError: LocalizedError {
        case binaryNotFound
        case transcodeFailed(String)
        case timeout
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .binaryNotFound:
                return "ffmpeg não encontrado no bundle do app. Rebuild via scripts/package_app.sh."
            case .transcodeFailed(let details):
                return "Falha ao transcodar áudio: \(details)"
            case .timeout:
                return "Transcodificação excedeu o tempo limite."
            case .launchFailed(let details):
                return "Não foi possível iniciar ffmpeg: \(details)"
            }
        }
    }

    /// Localiza o binário ffmpeg:
    /// 1. Embutido em Contents/MacOS/ffmpeg (produção)
    /// 2. Embutido em Contents/Resources/ffmpeg
    /// 3. Fallback dev: /opt/homebrew/bin/ffmpeg ou /usr/local/bin/ffmpeg
    nonisolated static var bundledFFmpegURL: URL? {
        let bundleURL = Bundle.main.bundleURL

        let macosPath = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent("ffmpeg")
        if FileManager.default.isExecutableFile(atPath: macosPath.path) {
            return macosPath
        }

        let resourcesPath = bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
            .appendingPathComponent("ffmpeg")
        if FileManager.default.isExecutableFile(atPath: resourcesPath.path) {
            return resourcesPath
        }

        // Fallback para dev runs via `swift run` (sem bundle estruturado)
        for devPath in ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"] {
            if FileManager.default.isExecutableFile(atPath: devPath) {
                return URL(fileURLWithPath: devPath)
            }
        }

        return nil
    }

    /// Verifica rapidamente se o ffmpeg está disponível
    nonisolated static var isAvailable: Bool {
        bundledFFmpegURL != nil
    }

    /// Transcoda qualquer formato de áudio suportado pelo ffmpeg para WAV 16kHz mono PCM 16-bit LE.
    /// Retorna URL de arquivo temporário em NSTemporaryDirectory() — caller é responsável por removê-lo.
    /// - Parameters:
    ///   - inputURL: arquivo de entrada
    ///   - timeout: tempo máximo em segundos (default 300s / 5min)
    ///   - executableOverride: substitui o binário ffmpeg — apenas para testes
    ///                         (permite simular transcodificação lenta sem ffmpeg real)
    ///   - onProgress: callback chamado a cada update de progresso (0.0-1.0).
    ///                 Recebe `nil` quando a duração total é desconhecida (raro).
    /// - Returns: URL do WAV temporário gerado
    func transcodeToWAV(
        inputURL: URL,
        timeout: TimeInterval = 300,
        executableOverride: URL? = nil,
        onProgress: (@Sendable (Double?) -> Void)? = nil
    ) async throws -> URL {
        guard let ffmpegURL = executableOverride ?? Self.bundledFFmpegURL else {
            throw FFmpegError.binaryNotFound
        }

        let outputURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("zspeak-\(UUID().uuidString).wav")

        let process = Process()
        process.executableURL = ffmpegURL
        process.arguments = [
            "-nostdin",                 // Não lê stdin (evita hangs)
            "-i", inputURL.path,
            "-vn",                      // Descarta streams de vídeo (TASK-014: aceita .mp4/.mov/.mkv etc)
            "-ar", "16000",             // Sample rate 16 kHz
            "-ac", "1",                 // Mono
            "-c:a", "pcm_s16le",        // PCM 16-bit little-endian
            "-fflags", "+discardcorrupt", // Ignora frames corrompidos
            "-progress", "pipe:2",       // Emite progresso estruturado em stderr
            "-loglevel", "info",         // Precisa info para "Duration:" do header
            "-y",                        // Sobrescreve output se existir
            outputURL.path
        ]

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        // stdout nunca é lido: descartar em /dev/null evita deadlock por pipe cheio.
        process.standardOutput = FileHandle.nullDevice

        // Buffer limitado com decodificação UTF-8 incremental por linha e parse O(1).
        let stderrBuffer = StderrBuffer()
        let terminationWaiter = ProcessTerminationWaiter()

        // Instala o handler antes de `process.run()` para não perder término imediato.
        process.terminationHandler = { proc in
            terminationWaiter.markTerminated(status: proc.terminationStatus)
        }

        // Handler de leitura assíncrona do stderr — parseia progresso e acumula linhas de erro.
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                stderrBuffer.finish()
                handle.readabilityHandler = nil
                return
            }

            stderrBuffer.append(data)

            if let onProgress {
                let (progress, durationDetected) = stderrBuffer.parseProgress()
                if progress != nil || durationDetected {
                    onProgress(progress)
                }
            }
        }

        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            process.terminationHandler = nil
            try? FileManager.default.removeItem(at: outputURL)
            throw FFmpegError.launchFailed(error.localizedDescription)
        }

        let clampedTimeoutMs = Int64(min(max(0, timeout), 86_400) * 1_000)

        // Aguarda o process com timeout. Em timeout ou cancelamento envia SIGTERM
        // e escala para SIGKILL após curta carência caso o ffmpeg ignore SIGTERM.
        let exitStatus: Int32
        do {
            exitStatus = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Int32.self) { group in
                    group.addTask {
                        await terminationWaiter.wait()
                    }

                    group.addTask {
                        try await Task.sleep(for: .milliseconds(clampedTimeoutMs))
                        Self.terminateProcessWithEscalation(process, waiter: terminationWaiter)
                        throw FFmpegError.timeout
                    }

                    // Pega o primeiro que completar (sucesso do process) e cancela o timer.
                    guard let result = try await group.next() else {
                        throw FFmpegError.transcodeFailed("Nenhum resultado do processo")
                    }
                    group.cancelAll()
                    return result
                }
            } onCancel: {
                Self.terminateProcessWithEscalation(process, waiter: terminationWaiter)
            }
        } catch {
            // Timeout ou cancelamento: não deixa handler ativo nem WAV parcial órfão no tmp.
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }

        // Limpa o handler e descarrega eventual linha final sem terminador.
        stderrPipe.fileHandleForReading.readabilityHandler = nil
        stderrBuffer.finish()

        // Task cancelada: o terminate acima encerrou o ffmpeg (ou ele completou
        // na corrida) — o output é descartado e o cancelamento propagado, em vez
        // de mascarar como transcodeFailed.
        if Task.isCancelled {
            try? FileManager.default.removeItem(at: outputURL)
            Self.logger.info("ffmpeg cancelado: \(inputURL.lastPathComponent, privacy: .public)")
            throw CancellationError()
        }

        guard exitStatus == 0 else {
            let errorText = stderrBuffer.lastNonProgressLines() ?? "exit code \(exitStatus)"
            try? FileManager.default.removeItem(at: outputURL)
            Self.logger.error("ffmpeg falhou (\(exitStatus)): \(errorText, privacy: .public)")
            throw FFmpegError.transcodeFailed(errorText)
        }

        // Valida que o arquivo foi gerado
        guard FileManager.default.fileExists(atPath: outputURL.path) else {
            throw FFmpegError.transcodeFailed("Arquivo de saída não foi criado")
        }

        // Garante 100% no fim
        onProgress?(1.0)

        Self.logger.info("ffmpeg ok: \(inputURL.lastPathComponent, privacy: .public) → WAV")
        return outputURL
    }

    // MARK: - Encerramento com escalonamento

    static let defaultTerminationGracePeriod: DispatchTimeInterval = .milliseconds(500)

    private nonisolated static func terminateProcessWithEscalation(
        _ process: Process,
        waiter: ProcessTerminationWaiter,
        gracePeriod: DispatchTimeInterval = defaultTerminationGracePeriod
    ) {
        guard waiter.beginTerminationIfNeeded() else { return }
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + gracePeriod) {
            // Só envia SIGKILL enquanto `terminationHandler` não rodou,
            // evitando atingir um PID já reaproveitado pelo sistema.
            guard !waiter.hasTerminated, pid > 0, process.isRunning else { return }
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Parsers (funções puras testáveis)

    /// Extrai duração total em segundos de uma linha "Duration: HH:MM:SS.xx" do stderr do ffmpeg
    /// Retorna nil se não encontrado
    nonisolated static func parseDuration(_ text: String) -> Double? {
        // Procura pattern "Duration: HH:MM:SS.xx"
        guard let range = text.range(of: #"Duration:\s*(\d+):(\d+):(\d+\.?\d*)"#, options: .regularExpression) else {
            return nil
        }
        let match = String(text[range])
        let scanner = Scanner(string: match)
        _ = scanner.scanUpToCharacters(from: .decimalDigits)

        guard let hours = scanner.scanInt() else { return nil }
        _ = scanner.scanCharacter()
        guard let minutes = scanner.scanInt() else { return nil }
        _ = scanner.scanCharacter()
        guard let seconds = scanner.scanDouble() else { return nil }

        return Double(hours) * 3600 + Double(minutes) * 60 + seconds
    }

    /// Extrai out_time_us em microsegundos de uma linha "out_time_us=XXXXX" do progresso ffmpeg
    /// Retorna nil se não encontrado
    nonisolated static func parseOutTimeMicros(_ text: String) -> Int64? {
        guard let range = text.range(of: #"out_time_us=(\d+)"#, options: .regularExpression) else {
            return nil
        }
        let match = String(text[range])
        let scanner = Scanner(string: match)
        _ = scanner.scanUpToCharacters(from: .decimalDigits)
        return scanner.scanInt64()
    }
}

/// Coordena o término do `Process` sem corrida entre `process.run()`, `wait()` e `SIGKILL`.
private final class ProcessTerminationWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var status: Int32?
    private var continuation: CheckedContinuation<Int32, Never>?
    private var didStartTermination = false

    var hasTerminated: Bool {
        lock.withLock { status != nil }
    }

    func beginTerminationIfNeeded() -> Bool {
        lock.withLock {
            guard status == nil, !didStartTermination else { return false }
            didStartTermination = true
            return true
        }
    }

    func markTerminated(status exitStatus: Int32) {
        let cont: CheckedContinuation<Int32, Never>? = lock.withLock {
            guard status == nil else { return nil }
            status = exitStatus
            let pending = continuation
            continuation = nil
            return pending
        }
        cont?.resume(returning: exitStatus)
    }

    func wait() async -> Int32 {
        await withCheckedContinuation { cont in
            let immediate: Int32? = lock.withLock {
                if let status {
                    return status
                }
                continuation = cont
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }
}

/// Buffer thread-safe com ring buffer limitado, enquadramento de linhas em bytes
/// (decodificação UTF-8 sem perder caracteres multibyte partidos entre chunks) e
/// parsing incremental O(1) de `Duration:` e `out_time_us=`.
final class StderrBuffer: @unchecked Sendable {
    static let maxNonProgressLines = 64
    static let maxPendingLineBytes = 16 * 1024

    private let lock = NSLock()
    private var pendingBytes = Data()
    private var nonProgressRing: [String]
    private var ringWriteIndex = 0
    private var ringCount = 0
    private var totalDurationSeconds: Double?
    private var lastOutTimeMicros: Int64?
    private var pendingDurationDetected = false
    private var pendingProgressUpdate = false

    init() {
        self.nonProgressRing = [String](repeating: "", count: Self.maxNonProgressLines)
    }

    func append(_ data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        pendingBytes.append(data)
        drainCompleteLinesLocked()

        // Protege contra linhas gigantes sem `\n` ou `\r` em stderr corrompido.
        if pendingBytes.count > Self.maxPendingLineBytes {
            let line = String(decoding: pendingBytes, as: UTF8.self)
            processLineLocked(line)
            pendingBytes.removeAll(keepingCapacity: true)
        }
    }

    /// Processa eventual linha final sem terminador ao fechar o pipe.
    func finish() {
        lock.lock()
        defer { lock.unlock() }
        drainCompleteLinesLocked()
        guard !pendingBytes.isEmpty else { return }
        let line = String(decoding: pendingBytes, as: UTF8.self)
        pendingBytes.removeAll(keepingCapacity: false)
        processLineLocked(line)
    }

    private func drainCompleteLinesLocked() {
        var lineStart = pendingBytes.startIndex
        let end = pendingBytes.endIndex
        var cursor = lineStart

        while cursor < end {
            let byte = pendingBytes[cursor]
            if byte == 0x0A || byte == 0x0D {
                if cursor > lineStart {
                    let lineData = pendingBytes[lineStart..<cursor]
                    processLineLocked(String(decoding: lineData, as: UTF8.self))
                }
                cursor = pendingBytes.index(after: cursor)
                // Ignora o `\n` de um par `\r\n`.
                if byte == 0x0D, cursor < end, pendingBytes[cursor] == 0x0A {
                    cursor = pendingBytes.index(after: cursor)
                }
                lineStart = cursor
            } else {
                cursor = pendingBytes.index(after: cursor)
            }
        }

        if lineStart > pendingBytes.startIndex {
            pendingBytes.removeSubrange(pendingBytes.startIndex..<lineStart)
        }
    }

    private func processLineLocked(_ line: String) {
        // Parse O(1) de duração apenas enquanto ainda desconhecida (sem re-varrer histórico).
        if totalDurationSeconds == nil,
           line.contains("Duration:"),
           let dur = FFmpegTranscoder.parseDuration(line) {
            totalDurationSeconds = dur
            pendingDurationDetected = true
        }

        if line.contains("out_time_us="),
           let micros = FFmpegTranscoder.parseOutTimeMicros(line) {
            lastOutTimeMicros = micros
            pendingProgressUpdate = true
        }

        if !line.isEmpty && (!line.contains("=") || line.localizedCaseInsensitiveContains("error")) {
            nonProgressRing[ringWriteIndex] = line
            ringWriteIndex = (ringWriteIndex + 1) % Self.maxNonProgressLines
            if ringCount < Self.maxNonProgressLines {
                ringCount += 1
            }
        }
    }

    /// Retorna o progresso incremental mais recente (O(1)).
    /// `durationDetected = true` somente na primeira chamada após detectar `Duration:`.
    func parseProgress() -> (progress: Double?, durationDetected: Bool) {
        lock.lock()
        defer { lock.unlock() }

        let detectedDuration = pendingDurationDetected
        pendingDurationDetected = false
        let hasProgressUpdate = pendingProgressUpdate
        pendingProgressUpdate = false

        guard detectedDuration || hasProgressUpdate else {
            return (nil, false)
        }
        guard let total = totalDurationSeconds, total > 0,
              let micros = lastOutTimeMicros else {
            return (nil, detectedDuration)
        }

        let currentSeconds = Double(micros) / 1_000_000.0
        let progress = min(1.0, max(0.0, currentSeconds / total))
        return (progress, detectedDuration)
    }

    /// Retorna as últimas linhas não-progresso armazenadas no ring buffer para mensagem de erro.
    func lastNonProgressLines() -> String? {
        lock.lock()
        defer { lock.unlock() }

        guard ringCount > 0 else { return nil }
        let takeCount = min(5, ringCount)
        var result: [String] = []
        result.reserveCapacity(takeCount)
        for offset in stride(from: takeCount, through: 1, by: -1) {
            let idx = (ringWriteIndex - offset + Self.maxNonProgressLines) % Self.maxNonProgressLines
            result.append(nonProgressRing[idx])
        }
        let joined = result.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    /// Exposto apenas para verificação de limite de memória em testes.
    var bufferedNonProgressCount: Int {
        lock.withLock { ringCount }
    }
}

/// Remove arquivos temporários criados pelo transcoder
extension FFmpegTranscoder {
    nonisolated func cleanup(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
