import Foundation

/// Coordena o pipeline de transcrição de arquivos de áudio.
///
/// Responsabilidades:
/// - Instanciar `AudioFileTranscriber` com o closure de transcrição injetado
/// - Aplicar vocabulário customizado (substituições alias → term)
/// - Persistir o resultado no histórico (via hook)
/// - Copiar o texto final para o clipboard
/// - Expor `updateSpeakerNames` para o modo Reunião (renomeação de speakers)
///
/// NÃO segura referências a stores / managers — esses passam via hooks injetados
/// pelo `AppState`. Isso evita acoplamento e permite testes com fakes.
@MainActor
final class FileTranscriptionCoordinator {

    /// Fornece o closure de transcrição para o `AudioFileTranscriber`.
    /// Tipicamente é o método `transcribe(_:)` do `RecordingController`.
    private let transcribe: @MainActor ([Float]) async throws -> String

    /// Manager de diarização — necessário apenas para modo `.meeting`.
    var diarizationManager: DiarizationManager?

    /// Aplica substituições de vocabulário (e opcionalmente normalização) no texto final.
    var applyVocabularyReplacements: (@MainActor (String) -> String)?

    /// Variante com metadados (`replacedRanges` e `replacedTerms`) usada para proteger
    /// termos lowercase/mixed-case customizados do usuário contra capitalização indevida
    /// no início de frases e segmentos `.meeting`. Quando configurado, tem precedência
    /// sobre `applyVocabularyReplacements`.
    var applyVocabularyReplacementsWithMetadata: (@MainActor (String) -> VocabularyReplacements.ReplacementOutcome)?

    /// Fornece termos customizados com inicial minúscula/mixed-case do vocabulário
    /// (ex.: `VocabularyStore.caseSensitiveProtectedTerms()`) para proteção na capitalização.
    var protectedTokensProvider: (@MainActor () -> Set<String>)?

    /// Hook opcional para arquivos longos (>30s) via `Transcriber.transcribeFileDiskBacked`
    /// (`dualDecodeArbitration: true` + `transcriptionProgressStream`).
    var transcribeLongFile: (@MainActor (_ url: URL, _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)?

    /// Hook opcional em memória para arquivos longos (>30s) com `dualDecodeArbitration: true`.
    var transcribeLongSamples: (@MainActor (_ samples: [Float], _ onProgress: @escaping @Sendable (Double) -> Void) async throws -> String)?

    /// Hook opcional com progresso real de diarização (`chunksProcessed / totalChunks`) para a UI.
    var onDiarizationProgress: (@MainActor (AudioFileTranscriber.DiarizationProgress) -> Void)?

    /// Persiste o record completo no histórico (opcionalmente com samples).
    /// Retorna o UUID do record criado, ou nil se o store não foi configurado.
    var persistTranscription: (@MainActor (_ text: String, _ modelName: String, _ duration: Double, _ targetAppName: String?, _ samples: [Float]?) -> UUID?)?
    /// Importações privadas nunca podem recorrer ao histórico sincronizado.
    var persistLocalTranscription: (@MainActor (_ text: String, _ modelName: String, _ duration: Double, _ targetAppName: String?, _ samples: [Float]?) -> UUID?)?

    /// Atualiza o map speakerID → nome em um record existente.
    var updateSpeakerNamesInStore: (@MainActor (_ recordID: UUID, _ names: [String: String]) -> Void)?

    /// Fornece o nome legível do modelo ASR atualmente ativo para rotular o histórico.
    var activeModelNameProvider: (@MainActor () -> String)?

    /// Copia o texto final para o clipboard.
    private let textInserter: any TextInserting

    /// Evita gerar WAVs enormes no histórico e libera os samples completos da RAM
    /// para gravações longas importadas (> 30 min), preservando apenas previews de voz em reuniões.
    static let maxPersistedAudioDurationSeconds: Double = 30 * 60

    init(
        transcribe: @escaping @MainActor ([Float]) async throws -> String,
        textInserter: any TextInserting
    ) {
        self.transcribe = transcribe
        self.textInserter = textInserter
    }

    /// Resultado adicional exposto para o `AppState` sincronizar `lastTranscription`
    /// e `lastTranscriptionRecordID` do `LLMCoordinator` após transcrição de arquivo.
    struct FileTranscriptionOutcome {
        let result: FileTranscriptionResult
        let recordID: UUID?
    }

    /// Transcreve um arquivo de áudio (qualquer formato suportado).
    /// - Suporta modo `.plain` (texto corrido) e `.meeting` (com identificação de interlocutores)
    /// - Salva automaticamente no histórico via `persistTranscription` hook
    /// - Copia o texto final para o clipboard (a menos que `copyToClipboard` seja `false`)
    func transcribeFile(
        url: URL,
        mode: AudioFileTranscriber.Mode,
        numSpeakers: Int? = nil,
        preTranscodedURL: URL? = nil,
        copyToClipboard: Bool = true,
        localOnly: Bool = false,
        retryMeeting: MeetingRecovery? = nil,
        onProgress: @escaping @MainActor (FileTranscriptionPhase) -> Void
    ) async throws -> FileTranscriptionOutcome {
        let activeASRName = activeModelNameProvider?() ?? Transcriber.modelName
        let fileTranscriber = AudioFileTranscriber(
            transcribe: { [transcribe] samples in
                try await transcribe(samples)
            },
            diarizer: diarizationManager,
            transcribeLongFile: transcribeLongFile,
            transcribeLongSamples: transcribeLongSamples
        )

        let rawResult = try await fileTranscriber.transcribe(
            url: url,
            mode: mode,
            numSpeakers: numSpeakers,
            preTranscodedURL: preTranscodedURL,
            retryMeeting: retryMeeting,
            onDiarizationProgress: onDiarizationProgress,
            onProgress: onProgress
        )

        try Task.checkCancellation()
        // Aplica vocabulário customizado + normalização PT-BR tanto no texto corrido
        // quanto individualmente em cada `segments[i].text` no modo `.meeting`,
        // preservando casing de termos customizados via ranges/tokens protegidos.
        let result = Self.postProcessResult(
            rawResult,
            applyReplacements: applyVocabularyReplacements,
            applyReplacementsWithMetadata: applyVocabularyReplacementsWithMetadata,
            protectedTokens: protectedTokensProvider?() ?? [],
            normalizeText: TextNormalizationSettings.isEnabled(),
            preservedSegmentIDs: Set(retryMeeting?.recognized.map(\.id) ?? [])
        )

        let modelName: String = {
            switch mode {
            case .plain: return "\(activeASRName) (arquivo)"
            case .meeting: return "\(activeASRName) + Diarizer"
            }
        }()

        let shouldKeepSamples = result.durationSeconds <= Self.maxPersistedAudioDurationSeconds
        let samplesForHistory: [Float]? = shouldKeepSamples
            ? result.samples
            : nil

        let persist = localOnly ? persistLocalTranscription : persistTranscription
        let newID = persist?(
            result.text,
            modelName,
            result.durationSeconds,
            nil,
            samplesForHistory
        )

        // Copia para o clipboard. Em lote a `FileTranscriptionQueue` desliga isto
        // e copia o texto consolidado no fim — senão cada arquivo sobrescreveria
        // o clipboard e sobraria só o último.
        if copyToClipboard {
            textInserter.copyToClipboard(result.text)
        }

        let returnedResult = Self.releaseSamplesIfOversized(result, mode: mode)
        return FileTranscriptionOutcome(result: returnedResult, recordID: newID)
    }

    /// Libera o buffer PCM completo quando o arquivo ultrapassa `maxPersistedAudioDurationSeconds`.
    /// No modo `.meeting`, gera antes os recortes curtos (<=10 s) por speaker caso ainda não existam.
    static func releaseSamplesIfOversized(
        _ result: FileTranscriptionResult,
        mode: AudioFileTranscriber.Mode
    ) -> FileTranscriptionResult {
        guard result.durationSeconds > maxPersistedAudioDurationSeconds,
              !result.samples.isEmpty else {
            return result
        }
        var speakerPreviews = result.speakerPreviews
        if mode == .meeting, speakerPreviews.isEmpty, let segments = result.segments {
            for (speaker, speakerSegments) in Dictionary(grouping: segments, by: \.speakerId) {
                speakerPreviews[speaker] = SpeakerSnippetBuilder.buildSnippet(
                    samples: result.samples,
                    segments: speakerSegments,
                    speakerId: speaker
                )
            }
        }
        return FileTranscriptionResult(
            text: result.text,
            segments: result.segments,
            sourceFileName: result.sourceFileName,
            durationSeconds: result.durationSeconds,
            samples: [],
            speakerPreviews: speakerPreviews,
            failedSegments: result.failedSegments,
            meetingRecovery: result.meetingRecovery
        )
    }

    /// Atualiza o map de nomes de speakers de um registro de transcrição (modo Reunião).
    func updateSpeakerNames(recordID: UUID, names: [String: String]) {
        updateSpeakerNamesInStore?(recordID, names)
    }

    /// Aplica substituições de vocabulário e normalização PT-BR ao resultado da
    /// transcrição de arquivo. No modo `.meeting`, processa cada `segments[i].text`
    /// individualmente e recompõe o texto formatado com timestamps e interlocutores,
    /// protegendo termos lowercase/mixed-case customizados contra capitalização indevida.
    static func postProcessResult(
        _ rawResult: FileTranscriptionResult,
        applyReplacements: ((String) -> String)?,
        applyReplacementsWithMetadata: ((String) -> VocabularyReplacements.ReplacementOutcome)? = nil,
        protectedTokens: Set<String> = [],
        normalizeText: Bool = TextNormalizationSettings.isEnabled(),
        preservedSegmentIDs: Set<UUID> = []
    ) -> FileTranscriptionResult {
        func process(_ input: String) -> String {
            if let applyReplacementsWithMetadata {
                let outcome = applyReplacementsWithMetadata(input)
                guard normalizeText else { return outcome.text }
                return PTBRTextNormalizer.normalize(
                    outcome.text,
                    options: .init(
                        convertNumbers: true,
                        capitalizeSentences: true,
                        protectedRanges: outcome.replacedRanges,
                        protectedTokens: protectedTokens.union(outcome.replacedTerms)
                    )
                )
            }

            var output = applyReplacements?(input) ?? input
            if normalizeText {
                output = PTBRTextNormalizer.normalize(
                    output,
                    options: .init(
                        convertNumbers: true,
                        capitalizeSentences: true,
                        protectedTokens: protectedTokens
                    )
                )
            }
            return output
        }

        if let rawSegments = rawResult.segments {
            let processedSegments = rawSegments.map { segment in
                TranscribedSegment(
                    id: segment.id,
                    speakerId: segment.speakerId,
                    startTimeSeconds: segment.startTimeSeconds,
                    endTimeSeconds: segment.endTimeSeconds,
                    text: preservedSegmentIDs.contains(segment.id) ? segment.text : process(segment.text)
                )
            }
            let formattedText = FileTranscriptionResult.meetingText(
                segments: processedSegments, failedSegments: rawResult.failedSegments
            )
            var recovery = rawResult.meetingRecovery
            recovery?.recognized = processedSegments
            return FileTranscriptionResult(
                text: formattedText,
                segments: processedSegments,
                sourceFileName: rawResult.sourceFileName,
                durationSeconds: rawResult.durationSeconds,
                samples: rawResult.samples,
                speakerPreviews: rawResult.speakerPreviews,
                failedSegments: rawResult.failedSegments,
                meetingRecovery: recovery
            )
        }

        return FileTranscriptionResult(
            text: process(rawResult.text),
            segments: nil,
            sourceFileName: rawResult.sourceFileName,
            durationSeconds: rawResult.durationSeconds,
            samples: rawResult.samples
        )
    }
}
