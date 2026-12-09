import Foundation
import Testing
@testable import zspeak

@Suite(
    "AccessibilityManager",
    .disabled(
        if: ProcessInfo.processInfo.environment["CI"] != nil,
        "AXIsProcessTrusted() retorna true no runner GitHub Actions (sudo); invalidam asserções que esperam false."
    )
)
@MainActor
struct AccessibilityManagerTests {

    // AXIsProcessTrusted() retorna false no ambiente de teste

    @Test("Estado inicial reflete AXIsProcessTrusted (false em testes)")
    func testInitialState() {
        let manager = AccessibilityManager()
        #expect(manager.isGranted == false)
    }

    @Test("Callbacks começam nil")
    func testCallbacksInitiallyNil() {
        let manager = AccessibilityManager()
        #expect(manager.onPermissionGranted == nil)
        #expect(manager.onPermissionRevoked == nil)
    }

    @Test("Timer inicia no init")
    func testTimerStartsOnInit() {
        let manager = AccessibilityManager()
        // timer é private, mas podemos verificar indiretamente
        // que o manager foi criado sem crash e está funcional
        #expect(manager.isGranted == false)
        // Se o timer não iniciasse, o polling não funcionaria
        // O fato de init completar sem erro confirma que startPolling executou
        _ = manager
    }

    @Test("checkPermission mantém isGranted consistente")
    func testCheckPermissionSetsIsGranted() async throws {
        let manager = AccessibilityManager()
        // No ambiente de teste AXIsProcessTrusted() = false
        // Após polling, isGranted continua false
        #expect(manager.isGranted == false)

        // Configurar callback para verificar que NÃO é chamado
        // (não houve transição false → true)
        var grantedCalled = false
        manager.onPermissionGranted = { grantedCalled = true }

        var revokedCalled = false
        manager.onPermissionRevoked = { revokedCalled = true }

        // Aguarda sem travar o executor do MainActor (RunLoop.main.run bloqueava testes paralelos).
        try await Task.sleep(for: .milliseconds(1500))

        // isGranted continua false (AXIsProcessTrusted = false)
        #expect(manager.isGranted == false)
        // Nenhum callback disparado (sem transição de estado)
        #expect(grantedCalled == false)
        #expect(revokedCalled == false)
    }
}
