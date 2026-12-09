import Foundation
import Testing

@Suite("TestUserDefaults - anti-vazamento de plists")
struct TestUserDefaultsTests {

    @Test("cleanup remove o domínio persistente e não deixa .plist em ~/Library/Preferences/")
    func cleanupRemovesPlistFromDisk() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.leakcheck")
        let plistURL = isolated.plistURL
        let suiteName = isolated.suiteName

        // Escreve valores e força sincronização no cfprefsd
        isolated.defaults.set("valor-temporario", forKey: "sampleKey")
        isolated.defaults.set(42, forKey: "sampleInt")
        isolated.defaults.synchronize()
        #expect(isolated.defaults.string(forKey: "sampleKey") == "valor-temporario")

        // Teardown deve limpar o domínio e apagar qualquer .plist do disco
        isolated.cleanup()

        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
        #expect(isolated.defaults.string(forKey: "sampleKey") == nil)

        // Idempotente: chamar cleanup novamente não falha
        isolated.cleanup()
        #expect(!FileManager.default.fileExists(atPath: plistURL.path))

        // Checagem extra: domínio não deve conter chaves persistidas
        #expect(UserDefaults.standard.persistentDomain(forName: suiteName) == nil)
    }

    @Test("withIsolated limpa automaticamente mesmo quando o bloco lança erro")
    func withIsolatedCleansUpOnThrow() {
        enum SampleError: Error { case boom }
        var capturedSuite = ""

        #expect(throws: SampleError.self) {
            try TestUserDefaults.withIsolated(prefix: "com.zspeak.tests.throwcheck") { defaults, suite in
                capturedSuite = suite
                defaults.set(true, forKey: "flag")
                defaults.synchronize()
                throw SampleError.boom
            }
        }

        let expectedPlist = TestUserDefaults.defaultPreferencesDirectory()
            .appendingPathComponent("\(capturedSuite).plist")
        #expect(!FileManager.default.fileExists(atPath: expectedPlist.path))
    }

    @Test("deinit limpa automaticamente o arquivo .plist ao sair de escopo")
    func deinitRemovesPlistAutomatically() {
        let plistURL: URL
        do {
            let isolated = TestUserDefaults(prefix: "com.zspeak.tests.deinitcheck")
            plistURL = isolated.plistURL
            isolated.defaults.set("escopo", forKey: "key")
            isolated.defaults.synchronize()
        }

        #expect(!FileManager.default.fileExists(atPath: plistURL.path))
    }
}
