// Testes para ActivationKeyManager, ActivationKey e ActivationMode
// Swift Testing framework

import Foundation
import Testing
@testable import zspeak

// MARK: - Defaults do ActivationKeyManager

@Suite("ActivationKeyManager defaults")
struct ActivationKeyManagerDefaultsTests {

    @Test("Default selectedKey é .rightCommand")
    @MainActor
    func testDefaultSelectedKey() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.activation")
        defer { isolated.cleanup() }
        let manager = ActivationKeyManager(userDefaults: isolated.defaults)
        #expect(manager.selectedKey == .rightCommand)
    }

    @Test("Default activationMode é .toggle")
    @MainActor
    func testDefaultActivationMode() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.activation")
        defer { isolated.cleanup() }
        let manager = ActivationKeyManager(userDefaults: isolated.defaults)
        #expect(manager.activationMode == .toggle)
    }

    @Test("Default escapeToCancel é true")
    @MainActor
    func testDefaultEscapeToCancel() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.activation")
        defer { isolated.cleanup() }
        let manager = ActivationKeyManager(userDefaults: isolated.defaults)
        #expect(manager.escapeToCancel == true)
    }

    @Test("Persiste modo Híbrido e tecla customizada no UserDefaults isolado")
    @MainActor
    func testPersistsHybridModeAndCustomKey() {
        let isolated = TestUserDefaults(prefix: "com.zspeak.tests.activation")
        defer { isolated.cleanup() }

        let manager = ActivationKeyManager(userDefaults: isolated.defaults)
        manager.activationMode = .hybrid
        manager.selectedKey = .custom
        manager.customShortcutDescription = "⌥Space"

        let reloaded = ActivationKeyManager(userDefaults: isolated.defaults)
        #expect(reloaded.activationMode == .hybrid)
        #expect(reloaded.selectedKey == .custom)
        #expect(reloaded.customShortcutDescription == "⌥Space")
        #expect(ActivationMode.hybrid.displayName == "Híbrido")
        #expect(ActivationMode.hybrid.descriptionText.contains("300 ms"))
    }
}

// MARK: - Unicidade de raw values

@Suite("Unicidade de raw values")
struct UniquenessTests {

    @Test("Todos os ActivationKey cases têm rawValues únicos")
    func testAllActivationKeysHaveUniqueRawValues() {
        let rawValues = ActivationKey.allCases.map(\.rawValue)
        let uniqueValues = Set(rawValues)
        #expect(rawValues.count == uniqueValues.count,
                "Encontrados rawValues duplicados em ActivationKey")
    }

    @Test("Todos os ActivationMode cases têm rawValues únicos e incluem .hybrid")
    func testAllActivationModesHaveUniqueRawValues() {
        let rawValues = ActivationMode.allCases.map(\.rawValue)
        let uniqueValues = Set(rawValues)
        #expect(rawValues.count == uniqueValues.count,
                "Encontrados rawValues duplicados em ActivationMode")
        #expect(ActivationMode.allCases.contains(.hybrid))
    }
}

// MARK: - Identifiable

@Suite("ActivationKey Identifiable")
struct ActivationKeyIdentifiableTests {

    @Test("id é igual ao rawValue para todos os cases")
    func testActivationKeyIdentifiable() {
        for key in ActivationKey.allCases {
            #expect(key.id == key.rawValue,
                    "ActivationKey.\(key) — id (\(key.id)) difere de rawValue (\(key.rawValue))")
        }
    }
}

// MARK: - Codable

@Suite("Codable round-trip")
struct CodableTests {

    @Test("ActivationKey encode/decode ciclo completo para todos os cases")
    func testActivationKeyCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for key in ActivationKey.allCases {
            let data = try encoder.encode(key)
            let decoded = try decoder.decode(ActivationKey.self, from: data)
            #expect(decoded == key,
                    "ActivationKey.\(key) não sobreviveu ao ciclo encode/decode")
        }
    }

    @Test("ActivationMode encode/decode ciclo completo para todos os cases")
    func testActivationModeCodable() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()

        for mode in ActivationMode.allCases {
            let data = try encoder.encode(mode)
            let decoded = try decoder.decode(ActivationMode.self, from: data)
            #expect(decoded == mode,
                    "ActivationMode.\(mode) não sobreviveu ao ciclo encode/decode")
        }
    }
}
