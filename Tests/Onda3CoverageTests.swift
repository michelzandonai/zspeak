import AppKit
import Foundation
import Testing
@testable import zspeak

@Suite("Onda 3 - Cobertura direta de modulos macOS")
struct Onda3CoverageTests {

    // MARK: - Helpers

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        let slice = data[offset..<(offset + 2)]
        return slice.enumerated().reduce(UInt16(0)) { acc, pair in
            acc | (UInt16(pair.element) << (8 * pair.offset))
        }
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        let slice = data[offset..<(offset + 4)]
        return slice.enumerated().reduce(UInt32(0)) { acc, pair in
            acc | (UInt32(pair.element) << (8 * pair.offset))
        }
    }

    private static func readInt16LE(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16LE(data, at: offset))
    }

    private static func speakerTempWAVs() -> Set<URL> {
        let dir = FileManager.default.temporaryDirectory
        let items =
            (try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: nil
            )) ?? []
        return Set(
            items.filter {
                $0.lastPathComponent.hasPrefix("zspeak-speaker-") && $0.pathExtension == "wav"
            })
    }

    private static func matchedStrings(in text: String, ranges: [NSRange]) -> [String] {
        ranges.compactMap { Range($0, in: text).map { String(text[$0]) } }
    }

    // MARK: - AudioSampleSanitizer

    @Test("AudioSampleSanitizer preserva bits validos incluindo -0.0")
    func testAudioSampleSanitizerPreservesValidBits() {
        let samples: [Float] = [-1.0, -0.25, -0.0, 0.0, Float.leastNonzeroMagnitude, 0.5, 1.0]
        let sanitized = AudioSampleSanitizer.sanitize(samples)
        #expect(sanitized.count == samples.count)
        for (original, result) in zip(samples, sanitized) {
            #expect(result.bitPattern == original.bitPattern)
        }
        #expect(AudioSampleSanitizer.sanitize([]).isEmpty)
    }

    @Test("AudioSampleSanitizer clampa extremos e zera NaN/infinito mantendo validos intactos")
    func testAudioSampleSanitizerClampsAndZerosInvalid() {
        let samples: [Float] = [0.25, Float.nan, 1.5, -2.5, Float.infinity, -Float.infinity, -0.0, -0.75]
        let sanitized = AudioSampleSanitizer.sanitize(samples)
        #expect(sanitized.count == samples.count)
        #expect(sanitized[0].bitPattern == Float(0.25).bitPattern)
        #expect(sanitized[1] == 0)
        #expect(sanitized[2] == 1)
        #expect(sanitized[3] == -1)
        #expect(sanitized[4] == 0)
        #expect(sanitized[5] == 0)
        #expect(sanitized[6].bitPattern == (-Float(0.0)).bitPattern)
        #expect(sanitized[7].bitPattern == Float(-0.75).bitPattern)
    }

    // MARK: - SafePath

    @Test("SafePath retorna URL valida para diretorios padrao e fallback seguro")
    func testSafePathReturnsValidDirectoryOrFallback() {
        let caches = SafePath.firstURL(for: .cachesDirectory)
        let expectedCaches =
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #expect(caches == expectedCaches)
        #expect(caches.isFileURL)

        let appSupport = SafePath.firstURL(for: .applicationSupportDirectory)
        let expectedAppSupport =
            FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #expect(appSupport == expectedAppSupport)

        let fallback = SafePath.firstURL(for: .trashDirectory, in: .networkDomainMask)
        let expectedFallback =
            FileManager.default.urls(for: .trashDirectory, in: .networkDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #expect(fallback == expectedFallback)
    }

    // MARK: - TextLiteralProtection

    @Test("TextLiteralProtection modo amplo protege codigo, URL, path, flag e tokens compostos")
    func testTextLiteralProtectionBroadRanges() {
        let text = """
            Veja `inline code` e ```
            let x = 1
            ``` além de https://example.com/a?b=1, /usr/local/bin/zspeak, --no-parallel, snake_case e ci/cd em texto comum.
            """
        let matches = Self.matchedStrings(in: text, ranges: TextLiteralProtection.ranges(in: text))
        #expect(matches.contains("`inline code`"))
        #expect(matches.contains("```\nlet x = 1\n```"))
        #expect(matches.contains("https://example.com/a?b=1"))
        #expect(matches.contains("/usr/local/bin/zspeak"))
        #expect(matches.contains("--no-parallel"))
        #expect(matches.contains("snake_case"))
        #expect(matches.contains("ci/cd"))
        #expect(!matches.contains("texto"))
        #expect(!matches.contains("comum"))
    }

    @Test("TextLiteralProtection modo estrito libera aliases simples mas protege literais tecnicos")
    func testTextLiteralProtectionStrictRanges() {
        let text =
            "Use z-speak, anti-gravity e ci/cd, mas preserve `foo`, https://zspeak.dev/x., /tmp/a.wav, --strict, _priv, snake_case e KEY=val."
        let matches = Self.matchedStrings(in: text, ranges: TextLiteralProtection.strictTechnicalRanges(in: text))
        #expect(matches.contains("`foo`"))
        #expect(matches.contains("https://zspeak.dev/x"))
        #expect(matches.contains("/tmp/a.wav"))
        #expect(matches.contains("--strict"))
        #expect(matches.contains("_priv"))
        #expect(matches.contains("snake_case"))
        #expect(matches.contains("KEY=val"))
        #expect(!matches.contains("z-speak"))
        #expect(!matches.contains("anti-gravity"))
        #expect(!matches.contains("ci/cd"))
    }

    // MARK: - FileIngestEntryPoints

    @Test("FileIngestEntryPoints filtra suportados, ordena naturalmente e aciona janela")
    @MainActor
    func testFileIngestHandleOpenFiltersAndSorts() async {
        let queue = FileTranscriptionQueue()
        queue.transcribeHandler = { req, _ in
            let result = FileTranscriptionResult(
                text: "ok",
                segments: nil,
                sourceFileName: req.url.lastPathComponent,
                durationSeconds: 1,
                samples: []
            )
            return FileTranscriptionQueue.Outcome(result: result, recordID: nil)
        }
        var presentedCount = 0
        let entryPoints = FileIngestEntryPoints(queue: queue) {
            presentedCount += 1
        }

        // Apenas extensões não suportadas: não enfileira nem abre janela.
        entryPoints.handleOpen(urls: [
            URL(fileURLWithPath: "/tmp/notas.txt"),
            URL(fileURLWithPath: "/tmp/doc.pdf"),
        ])
        #expect(queue.items.isEmpty)
        #expect(presentedCount == 0)

        // Lote misto: filtra, ordena 2.ogg antes de 10.ogg e preserva modo .plain.
        entryPoints.handleOpen(urls: [
            URL(fileURLWithPath: "/tmp/10.ogg"),
            URL(fileURLWithPath: "/tmp/ignorar.txt"),
            URL(fileURLWithPath: "/tmp/2.ogg"),
            URL(fileURLWithPath: "/tmp/1.wav"),
        ])
        #expect(presentedCount == 1)
        #expect(queue.items.map(\.fileName) == ["1.wav", "2.ogg", "10.ogg"])
        #expect(queue.items.allSatisfy { $0.mode == .plain })
        #expect(queue.items.allSatisfy { $0.localOnly == UserDefaults.standard.bool(forKey: "filesLocalOnly") })
        queue.cancelAll()
    }

    @Test("FileIngestEntryPoints via NSServices trata pasteboard valido e vazio")
    @MainActor
    func testFileIngestServicesPasteboard() {
        let queue = FileTranscriptionQueue()
        queue.transcribeHandler = { req, _ in
            let result = FileTranscriptionResult(
                text: "ok",
                segments: nil,
                sourceFileName: req.url.lastPathComponent,
                durationSeconds: 1,
                samples: []
            )
            return FileTranscriptionQueue.Outcome(result: result, recordID: nil)
        }
        var presentedCount = 0
        let entryPoints = FileIngestEntryPoints(queue: queue) {
            presentedCount += 1
        }

        let emptyPasteboard = NSPasteboard(name: NSPasteboard.Name("com.zspeak.tests.empty.\(UUID().uuidString)"))
        defer { emptyPasteboard.releaseGlobally() }
        emptyPasteboard.clearContents()
        emptyPasteboard.writeObjects([URL(fileURLWithPath: "/tmp/apenas-texto.md") as NSURL])

        var errorMsg: NSString = ""
        entryPoints.transcribeAudioFiles(emptyPasteboard, userData: "", error: &errorMsg)
        #expect(errorMsg.length > 0)
        #expect(queue.items.isEmpty)
        #expect(presentedCount == 0)

        let validPasteboard = NSPasteboard(name: NSPasteboard.Name("com.zspeak.tests.valid.\(UUID().uuidString)"))
        defer { validPasteboard.releaseGlobally() }
        validPasteboard.clearContents()
        validPasteboard.writeObjects([
            URL(fileURLWithPath: "/tmp/10.mp3") as NSURL,
            URL(fileURLWithPath: "/tmp/2.mp3") as NSURL,
            URL(fileURLWithPath: "/tmp/ignore.json") as NSURL,
        ])

        var noError: NSString = ""
        entryPoints.transcribeAudioFiles(validPasteboard, userData: "", error: &noError)
        #expect(noError.length == 0)
        #expect(presentedCount == 1)
        #expect(queue.items.map(\.fileName) == ["2.mp3", "10.mp3"])
        queue.cancelAll()
    }

    // MARK: - SpeakerAudioPlayer (WAV encoding via fluxo real play/stop)

    @Test("SpeakerAudioPlayer ignora array vazio sem criar WAV temporario")
    @MainActor
    func testSpeakerAudioPlayerEmptySamples() {
        let before = Self.speakerTempWAVs()
        let player = SpeakerAudioPlayer()
        defer { player.stop() }

        player.play(samples: [], for: "spk-empty")
        #expect(player.playingSpeakerId == nil)
        #expect(Self.speakerTempWAVs() == before)
    }

    @Test(
        "SpeakerAudioPlayer.makeWAVData via play gera WAV PCM 16-bit mono clampado e limpa ao parar",
        .disabled(
            if: ProcessInfo.processInfo.environment["CI"] != nil,
            "AVAudioPlayer requer dispositivo de saida de audio; rode localmente."
        )
    )
    @MainActor
    func testSpeakerAudioPlayerMakeWAVDataViaPlay() throws {
        // makeWAVData é private static; validamos pelo fluxo real play() sem tocar zspeak/*.swift.
        let before = Self.speakerTempWAVs()
        let player = SpeakerAudioPlayer()
        defer { player.stop() }

        let samples: [Float] = [-2.0, -0.5, 0.0, 0.5, 2.0]
        let sampleRate: UInt32 = 16_000
        player.play(samples: samples, for: "spk-1", sampleRate: Int(sampleRate))
        #expect(player.playingSpeakerId == "spk-1")

        let created = Self.speakerTempWAVs().subtracting(before)
        let wavURL = try #require(created.first)
        #expect(created.count == 1)

        let data = try Data(contentsOf: wavURL)
        let expectedDataSize = UInt32(samples.count * 2)
        #expect(data.count == 44 + Int(expectedDataSize))
        #expect(String(decoding: data[0..<4], as: UTF8.self) == "RIFF")
        #expect(Self.readUInt32LE(data, at: 4) == 36 + expectedDataSize)
        #expect(String(decoding: data[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: data[12..<16], as: UTF8.self) == "fmt ")
        #expect(Self.readUInt32LE(data, at: 16) == 16)
        #expect(Self.readUInt16LE(data, at: 20) == 1)  // PCM
        #expect(Self.readUInt16LE(data, at: 22) == 1)  // mono
        #expect(Self.readUInt32LE(data, at: 24) == sampleRate)
        #expect(Self.readUInt32LE(data, at: 28) == sampleRate * 2)
        #expect(Self.readUInt16LE(data, at: 32) == 2)
        #expect(Self.readUInt16LE(data, at: 34) == 16)
        #expect(String(decoding: data[36..<40], as: UTF8.self) == "data")
        #expect(Self.readUInt32LE(data, at: 40) == expectedDataSize)

        let pcm = (0..<samples.count).map { Self.readInt16LE(data, at: 44 + $0 * 2) }
        #expect(pcm == [-32_767, -16_383, 0, 16_383, 32_767])

        player.play(samples: [0.0], for: "spk-2", sampleRate: Int(sampleRate))
        #expect(player.playingSpeakerId == "spk-2")
        #expect(!FileManager.default.fileExists(atPath: wavURL.path))

        let createdSecond = Self.speakerTempWAVs().subtracting(before)
        let secondURL = try #require(createdSecond.first)
        player.stop()
        #expect(player.playingSpeakerId == nil)
        #expect(!FileManager.default.fileExists(atPath: secondURL.path))
    }

    // MARK: - KeychainMacCloudTokenStorage

    @Suite(
        "KeychainMacCloudTokenStorage (macOS Keychain local)",
        .disabled(
            if: ProcessInfo.processInfo.environment["CI"] != nil,
            "Runner headless CI pode nao liberar login keychain sem unlock."
        )
    )
    struct KeychainTests {
        @Test("Round-trip save/update/read/clear com service unico de teste")
        func testKeychainRoundTrip() {
            let service = "com.zspeak.tests.onda3.\(UUID().uuidString)"
            let storage = KeychainMacCloudTokenStorage(service: service, account: "testToken")
            defer { storage.clearToken() }

            #expect(storage.readToken() == nil)
            storage.saveToken("token-inicial-123")
            #expect(storage.readToken() == "token-inicial-123")

            // Exercita o caminho de SecItemUpdate.
            storage.saveToken("token-atualizado-456")
            #expect(storage.readToken() == "token-atualizado-456")

            storage.clearToken()
            #expect(storage.readToken() == nil)

            // Limpeza idempotente.
            storage.clearToken()
            #expect(storage.readToken() == nil)
        }
    }
}
