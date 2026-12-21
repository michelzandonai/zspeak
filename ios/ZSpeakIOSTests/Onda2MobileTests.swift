import Foundation
import XCTest

final class Onda2MobileTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("zspeak-onda2-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testBackgroundAudioRecorderImposesSampleLimitInLocalAndRemoteModes() {
        XCTAssertEqual(
            BackgroundAudioRecorder.effectiveSampleLimit(hasLimitHandler: false),
            BackgroundAudioRecorder.localSampleLimit
        )
        XCTAssertEqual(
            BackgroundAudioRecorder.effectiveSampleLimit(hasLimitHandler: true),
            BackgroundAudioRecorder.remoteSampleLimit
        )
        XCTAssertGreaterThan(BackgroundAudioRecorder.localSampleLimit, 0)
        XCTAssertEqual(BackgroundAudioRecorder.localSampleLimit, 16_000 * 60 * 10)
    }

    func testPendingAudioRetryStoreEnforcesQuotasAndTTL() throws {
        let dir = try makeTempDir("retry")
        let suite = "test.zspeak.onda2.retry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let configStore = PairingConfigStore(userDefaults: defaults)
        let accountStore = CloudAccountStore(userDefaults: defaults)
        let store = PendingAudioRetryStore(
            directory: dir,
            configStore: configStore,
            cloudAccountStore: accountStore,
            maxItems: 2,
            maxTotalBytes: 10,
            maxAgeSeconds: 60,
            now: { now }
        )

        // Item acima do teto total e ignorado.
        store.save(pcmData: Data(repeating: 1, count: 11), requestId: "huge", durationSeconds: 1)
        XCTAssertFalse(store.hasPendingAudio)

        store.save(pcmData: Data(repeating: 1, count: 4), requestId: "r1", durationSeconds: 1)
        now = now.addingTimeInterval(5)
        store.save(pcmData: Data(repeating: 2, count: 4), requestId: "r2", durationSeconds: 1)
        XCTAssertEqual(store.fileSize(ifMatching: "r1"), 4)
        XCTAssertEqual(store.fileSize(ifMatching: "r2"), 4)

        // Excede maxItems=2 -> remove r1.
        now = now.addingTimeInterval(5)
        store.save(pcmData: Data(repeating: 3, count: 4), requestId: "r3", durationSeconds: 1)
        XCTAssertNil(store.load(ifMatching: "r1"))
        XCTAssertNotNil(store.load(ifMatching: "r2"))
        XCTAssertNotNil(store.load(ifMatching: "r3"))

        // Excede maxTotalBytes=10 (r2=4 + r3=4 + r4=7 = 15, e r3+r4=11 > 10) -> remove r2 e r3.
        now = now.addingTimeInterval(5)
        store.save(pcmData: Data(repeating: 4, count: 7), requestId: "r4", durationSeconds: 1)
        XCTAssertNil(store.load(ifMatching: "r2"))
        XCTAssertNil(store.load(ifMatching: "r3"))
        XCTAssertEqual(store.fileSize(ifMatching: "r4"), 7)

        // Expirado por TTL -> remove r4.
        now = now.addingTimeInterval(61)
        XCTAssertFalse(store.hasPendingAudio)
        XCTAssertNil(store.fileSize(ifMatching: "r4"))
    }

    func testCloudSyncBatchesRespectServerCountCaps() throws {
        let vocab = (1...5).map { idx in
            CloudVocabularyDTO(
                id: "v-\(idx)",
                term: "Termo\(idx)",
                aliases: [],
                weight: 10,
                context: "global",
                isEnabled: true,
                createdAt: nil,
                updatedAt: "2026-12-20T00:00:00.000Z",
                deletedAt: nil
            )
        }
        let texts = (1...4).map { idx in
            CloudTranscriptionDTO(
                id: "t-\(idx)",
                text: "Texto \(idx)",
                recordedAt: "2026-12-20T00:00:00.000Z",
                modelName: "parakeet-ultra",
                updatedAt: "2026-12-20T00:00:00.000Z"
            )
        }
        let prompts = (1...3).map { idx in
            CloudPromptDTO(
                id: "p-\(idx)",
                name: "Prompt \(idx)",
                systemPrompt: "Instrução \(idx)",
                isActive: false,
                updatedAt: "2026-12-20T00:00:00.000Z"
            )
        }

        let payload = CloudSyncPushRequest(vocabulary: vocab, transcriptions: texts, correctionPrompts: prompts)
        let perBucket = try payload.batches(
            maxBytes: 1_024 * 1_024,
            maxTotalItems: 100,
            maxVocabularyItems: 2,
            maxTranscriptionItems: 2,
            maxPromptItems: 2
        )
        XCTAssertTrue(perBucket.allSatisfy {
            $0.vocabulary.count <= 2 && $0.transcriptions.count <= 2 && $0.correctionPrompts.count <= 2
        })
        XCTAssertEqual(perBucket.reduce(0) { $0 + $1.vocabulary.count }, 5)
        XCTAssertEqual(perBucket.reduce(0) { $0 + $1.transcriptions.count }, 4)
        XCTAssertEqual(perBucket.reduce(0) { $0 + $1.correctionPrompts.count }, 3)

        let byTotal = try payload.batches(
            maxBytes: 1_024 * 1_024,
            maxTotalItems: 4,
            maxVocabularyItems: 100,
            maxTranscriptionItems: 100,
            maxPromptItems: 100
        )
        XCTAssertEqual(byTotal.count, 3)
        XCTAssertTrue(byTotal.allSatisfy {
            $0.vocabulary.count + $0.transcriptions.count + $0.correctionPrompts.count <= 4
        })

        XCTAssertEqual(CloudSyncPushRequest.defaultMaxTotalItems, 5_000)
        XCTAssertEqual(CloudSyncPushRequest.defaultMaxVocabularyItems, 3_000)
        XCTAssertEqual(CloudSyncPushRequest.defaultMaxTranscriptionItems, 3_000)
        XCTAssertEqual(CloudSyncPushRequest.defaultMaxPromptItems, 500)
    }

    @MainActor
    func testKeyboardDelegatesLargeRemoteRetryAndClearsMemoryWarningCaches() throws {
        let dir = try makeTempDir("kb-retry")
        let suite = "test.zspeak.onda2.kb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let store = PairingConfigStore(userDefaults: defaults)
        store.save(PairingConfig(baseURL: "https://example.test", token: "tok"))
        store.transcriptionEngineMode = .remote
        let accountStore = CloudAccountStore(userDefaults: defaults)
        let retryStore = PendingAudioRetryStore(directory: dir, configStore: store, cloudAccountStore: accountStore)
        let largeData = Data(repeating: 0x11, count: KeyboardSessionController.maxExtensionRetryBytes + 128)
        retryStore.save(pcmData: largeData, requestId: "req-large", durationSeconds: 70)

        var openedURLs: [URL] = []
        let controller = KeyboardSessionController(
            store: store,
            retryStore: retryStore,
            onInsertText: { _ in },
            onSubmitInput: {},
            onOpenURL: { openedURLs.append($0) }
        )

        controller.retryPendingAudio()
        XCTAssertEqual(openedURLs.first?.absoluteString, "zspeak://activate")
        XCTAssertTrue(retryStore.hasPendingAudio)
        if case .error(let msg) = controller.state {
            XCTAssertTrue(msg.contains("app zspeak"))
        } else {
            XCTFail("Esperava estado .error pedindo para abrir o app com áudio grande.")
        }

        controller.handleMemoryWarning()
        XCTAssertTrue(controller.historyItems.isEmpty)
        XCTAssertNil(controller.clipboardItem)
    }

    func testPR41NormalizerCleansArtifactsAndProtectsLiteralsAndLowercaseTerms() {
        let raw = "zspeak usa a PI via VMCP em modelo de A para pulo request de de teste.? veja `a PI` e https://x.dev/kubernetes e macOS. xcodebuild rodou ok. frase normal."
        let out = IOSPTBRTextNormalizer.normalize(
            raw,
            options: .init(
                convertNumbers: true,
                capitalizeSentences: true,
                protectedLowercaseTerms: ["mycli"]
            )
        )
        XCTAssertTrue(out.hasPrefix("zspeak "), out)
        XCTAssertTrue(out.contains("a API via MCP"), out)
        XCTAssertTrue(out.contains("modelo de IA"), out)
        XCTAssertTrue(out.contains("pull request"), out)
        XCTAssertTrue(out.contains("de teste?"), out)
        XCTAssertFalse(out.contains("de de teste"), out)
        XCTAssertTrue(out.contains("`a PI`"), out)
        XCTAssertTrue(out.contains("https://x.dev/kubernetes"), out)
        XCTAssertTrue(out.contains("macOS. xcodebuild rodou ok. Frase normal."), out)

        let custom = IOSPTBRTextNormalizer.normalize(
            "mycli iniciou. topP ajustado.",
            options: .init(protectedLowercaseTerms: ["mycli"])
        )
        XCTAssertEqual(custom, "mycli iniciou. topP ajustado.")
    }

    func testPR41VocabularyReplacementsMatchTermPluralAndSkipDeleted() {
        let entries = [
            IOSVocabularyEntry(term: "endpoint", aliases: ["end point"]),
            IOSVocabularyEntry(term: "Kubernetes", aliases: []),
            IOSVocabularyEntry(term: "Removido", aliases: ["remov"], deletedAt: Date()),
        ]
        let plan = IOSVocabularyReplacements(entries: entries)
        XCTAssertEqual(
            plan.apply(to: "dois endpoints e end points no kubernetes com remov"),
            "dois endpoints e endpoints no Kubernetes com remov"
        )
        XCTAssertEqual(
            plan.apply(to: "veja `kubernetes` e https://x.dev/endpoint"),
            "veja `kubernetes` e https://x.dev/endpoint"
        )
    }

    func testPR41M4AEncoderCompressesSpeechAndChoosePayloadFallsBack() {
        var samples = [Float](repeating: 0, count: 32_000) // 2s a 16 kHz
        for i in samples.indices {
            samples[i] = sin(2.0 * Float.pi * 440.0 * Float(i) / 16_000.0) * 0.25
        }
        let pcm = PCM16AudioEncoder.encodePCM16LE(samples)
        let encoded = M4AAudioEncoder.encodePCM16LE(pcm)
        XCTAssertNotNil(encoded)
        if let encoded {
            XCTAssertGreaterThan(encoded.count, 0)
            XCTAssertLessThan(encoded.count, pcm.count)
        }

        let chosenM4A = M4AAudioEncoder.chooseUploadPayload(pcmData: pcm) { _ in Data(repeating: 1, count: 500) }
        XCTAssertEqual(chosenM4A.contentType, "audio/mp4")
        XCTAssertNil(chosenM4A.audioFormatHeader)

        let fallback = M4AAudioEncoder.chooseUploadPayload(pcmData: pcm) { _ in nil }
        XCTAssertEqual(fallback.contentType, "application/octet-stream")
        XCTAssertEqual(fallback.audioFormatHeader, "pcm16le-16000-mono")
        XCTAssertEqual(fallback.data.count, pcm.count)
    }

    func testPR41HistoryStoreCachesHasItemsAndInvalidatesOnMutations() throws {
        let dir = try makeTempDir("history-cache")
        let store = TranscriptionHistoryStore(directory: dir)
        XCTAssertFalse(store.hasItems)
        XCTAssertFalse(store.hasItems)

        store.append(id: "h-1", text: "Olá mundo")
        XCTAssertTrue(store.hasItems)
        XCTAssertTrue(store.hasItems)

        store.clearAll()
        XCTAssertFalse(store.hasItems)
    }
}
