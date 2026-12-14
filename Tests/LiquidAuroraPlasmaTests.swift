import AppKit
import Foundation
import SwiftUI
import Testing
@testable import zspeak

@Suite("LiquidAuroraPlasma")
struct LiquidAuroraPlasmaTests {

    @Test("Envelope de janela zera nas bordas e atinge pico 1 no centro com simetria")
    func windowEnvelopeBoundsAndSymmetry() {
        #expect(LiquidAuroraDynamics.windowEnvelope(u: 0.0) == 0.0)
        #expect(LiquidAuroraDynamics.windowEnvelope(u: 1.0) == 0.0)
        #expect(abs(LiquidAuroraDynamics.windowEnvelope(u: 0.5) - 1.0) < 0.0001)
        #expect(abs(LiquidAuroraDynamics.windowEnvelope(u: 0.25) - LiquidAuroraDynamics.windowEnvelope(u: 0.75)) < 0.0001)
        // Clamping fora de [0, 1]
        #expect(LiquidAuroraDynamics.windowEnvelope(u: -0.5) == 0.0)
        #expect(LiquidAuroraDynamics.windowEnvelope(u: 1.5) == 0.0)
    }

    @Test("Integração de fase é monotônica, acelera com energia vocal e limita stalls")
    func phaseAdvancesMonotonicallyWithoutBackwardsJump() {
        let silentNext = LiquidAuroraDynamics.advancePhase(currentPhase: 10.0, deltaTime: 0.016, energy: 0.0)
        let loudNext = LiquidAuroraDynamics.advancePhase(currentPhase: 10.0, deltaTime: 0.016, energy: 0.9)
        let droppedNext = LiquidAuroraDynamics.advancePhase(currentPhase: loudNext, deltaTime: 0.016, energy: 0.05)

        #expect(silentNext > 10.0)
        #expect(loudNext > silentNext)
        // Ao cair do volume alto para silêncio, a fase NUNCA recua (zero salto).
        #expect(droppedNext > loudNext)

        // Stall longo (ex.: 2s) é clampado em 50 ms para evitar teleporte visual.
        let clampedStall = LiquidAuroraDynamics.advancePhase(currentPhase: 0.0, deltaTime: 2.0, energy: 1.0)
        let maxStep = LiquidAuroraDynamics.advancePhase(currentPhase: 0.0, deltaTime: 0.05, energy: 1.0)
        #expect(abs(clampedStall - maxStep) < 0.0001)
    }

    @Test("Energia amostrada interpola histórico real e mantém calma quando inativo")
    func sampledEnergyTracksVoiceAndCalmIdle() {
        let inactive = LiquidAuroraDynamics.sampledEnergy(at: 0.5, samples: [0.9, 0.9], liveLevel: 0.9, isActive: false)
        #expect(inactive < 0.2)

        let rising: [Float] = [0.1, 0.5, 0.9]
        let left = LiquidAuroraDynamics.sampledEnergy(at: 0.0, samples: rising, liveLevel: 0.5, isActive: true)
        let mid = LiquidAuroraDynamics.sampledEnergy(at: 0.5, samples: rising, liveLevel: 0.5, isActive: true)
        let right = LiquidAuroraDynamics.sampledEnergy(at: 1.0, samples: rising, liveLevel: 0.5, isActive: true)

        #expect(left < mid)
        #expect(mid < right)
        #expect(right <= 1.0 && left >= 0.0)
    }

    @Test("Filamentos entrelaçados fixam bordas no centro e ampliam com a fala")
    func filamentsPinEdgesAndExpandWithVoice() {
        // Confirma presença de contra-fluxo (velocidade negativa em pelo menos 1 filamento)
        #expect(LiquidAuroraDynamics.filaments.contains { $0.phaseVelocity > 0 })
        #expect(LiquidAuroraDynamics.filaments.contains { $0.phaseVelocity < 0 })

        let size = CGSize(width: 440, height: 62)
        let spec = LiquidAuroraDynamics.filaments[1]

        let quietPts = LiquidAuroraDynamics.filamentPoints(
            spec: spec,
            sampleCount: 64,
            size: size,
            phase: 2.2,
            samples: Array(repeating: 0.05, count: 16),
            liveLevel: 0.05,
            isActive: true,
            maxAmplitude: 26
        )
        let loudPts = LiquidAuroraDynamics.filamentPoints(
            spec: spec,
            sampleCount: 64,
            size: size,
            phase: 2.2,
            samples: Array(repeating: 0.92, count: 16),
            liveLevel: 0.92,
            isActive: true,
            maxAmplitude: 26
        )

        #expect(quietPts.count == 64)
        #expect(loudPts.count == 64)

        let centerY = size.height / 2
        #expect(abs((quietPts.first?.y ?? 0) - centerY) < 0.01)
        #expect(abs((quietPts.last?.y ?? 0) - centerY) < 0.01)
        #expect(abs((loudPts.first?.y ?? 0) - centerY) < 0.01)
        #expect(abs((loudPts.last?.y ?? 0) - centerY) < 0.01)

        let quietPeak = quietPts.map { abs($0.y - centerY) }.max() ?? 0
        let loudPeak = loudPts.map { abs($0.y - centerY) }.max() ?? 0
        #expect(loudPeak > quietPeak * 2.0)
    }

    @MainActor
    @Test("LiquidAuroraClockState congela com frozenPhase e integra suavemente ao vivo")
    func clockStateFreezesAndAccumulates() {
        let clock = LiquidAuroraClockState()
        #expect(clock.phase(at: 100.0, energy: 0.8, frozenPhase: 3.14) == 3.14)

        let p0 = clock.phase(at: 100.0, energy: 0.5, frozenPhase: nil)
        let p1 = clock.phase(at: 100.016, energy: 0.5, frozenPhase: nil)
        let p2 = clock.phase(at: 100.032, energy: 0.9, frozenPhase: nil)

        #expect(p0 == 0)
        #expect(p1 > p0)
        #expect((p2 - p1) > (p1 - p0))
    }

    @MainActor
    @Test("Renderização Liquid Aurora de Modo Tray e Modo Flutuante gera pixels válidos")
    func liquidAuroraOverlaysRenderCleanly() throws {
        let trayModel = TrayInfoOverlayModel()
        trayModel.presentation = TrayLivePreview.presentation(
            state: .recording,
            previewText: "Agora a gente vai ter que dar uma melhorada no zspeak...",
            enabled: true,
            maxWidth: TrayLivePreview.defaultMaxWidth
        )
        trayModel.sourceLabel = "Microfone"
        trayModel.focusedAppName = "Antigravity"
        trayModel.isDevContext = true
        trayModel.captureLatencyMs = 29
        trayModel.showLatency = true
        trayModel.isShown = true
        trayModel.typingEnabled = false
        trayModel.reduceMotionOverride = true
        trayModel.elapsedTimeOverride = 9
        trayModel.waveformLevelsOverride = [0.18, 0.45, 0.82, 0.64, 0.35, 0.76, 0.90, 0.52, 0.24]

        let trayRenderer = ImageRenderer(
            content: TrayInfoOverlayView(model: trayModel)
                .frame(width: 552, height: 180)
        )
        trayRenderer.scale = 2
        let trayImg = try #require(trayRenderer.nsImage)
        #expect(trayImg.size.width > 500 && trayImg.size.height > 150)

        let overlayModel = OverlayModel()
        overlayModel.state = .recording
        overlayModel.focusedAppName = "Antigravity"
        overlayModel.isDevContext = true
        overlayModel.microphoneName = "MacBook Pro Microphone"
        overlayModel.captureLatencyMs = 29
        overlayModel.showLatency = true
        overlayModel.liveTranscriptionPreview = "Vamos transformar esta reunião em um resumo com decisões, riscos e próximos passos."
        overlayModel.waveformAnimationPhaseOverride = 12.42
        overlayModel.waveformLevelOverride = 0.72

        let overlayRenderer = ImageRenderer(
            content: OverlayView(model: overlayModel)
                .frame(width: 440, height: 224)
        )
        overlayRenderer.scale = 2
        let overlayImg = try #require(overlayRenderer.nsImage)
        #expect(overlayImg.size.width >= 440 && overlayImg.size.height >= 200)
    }

    @MainActor
    @Test("Estados especiais do Tray Liquid Aurora (ícone real, pill dev, duplo ESC, clipping, toast) cabem em panelMaxHeight")
    func traySpecialStatesRenderWithinPanelMaxHeight() throws {
        // 1. Gravação com ícone real, pill dev, 4 linhas e aviso inline (sem ocultar metaStrip)
        let model = TrayInfoOverlayModel()
        model.presentation = TrayLivePreview.presentation(
            state: .recording,
            previewText: "Esta é uma transcrição mais longa para validar que quatro linhas de texto com app, contexto dev e aviso inline cabem dentro do limite do painel Liquid Aurora sem cortar a base.",
            enabled: true,
            maxWidth: TrayLivePreview.defaultMaxWidth
        )
        model.sourceLabel = "Microfone"
        model.focusedAppName = "Antigravity"
        model.focusedAppIcon = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: nil)
        model.isDevContext = true
        model.captureLatencyMs = 29
        model.showLatency = true
        model.isAwaitingEscapeConfirmation = false
        model.transientNotice = OverlayNotice(message: "Fonte alternada para Microfone", kind: .warning)
        model.isShown = true
        model.typingEnabled = false
        model.reduceMotionOverride = true
        model.elapsedTimeOverride = 14
        model.waveformLevelsOverride = [0.2, 0.5, 0.85, 0.6, 0.35]

        let maxPanelHeight = TrayInfoOverlay.pillMaxHeight + TrayInfoOverlay.windowPadding * 2
        let fullWidth = TrayInfoOverlay.defaultWidth + TrayInfoOverlay.windowPadding * 2
        let devRenderer = ImageRenderer(
            content: TrayInfoOverlayView(model: model)
                .frame(width: fullWidth)
                .fixedSize(horizontal: false, vertical: true)
        )
        devRenderer.scale = 2
        let devImg = try #require(devRenderer.nsImage)
        #expect(devImg.size.height <= maxPanelHeight, "Altura real com ícone + dev (\(devImg.size.height)) excedeu maxPanelHeight (\(maxPanelHeight))")

        // 2. Estado de confirmação de duplo ESC (Esc ×2) com aviso inline
        model.isAwaitingEscapeConfirmation = true
        let escRenderer = ImageRenderer(
            content: TrayInfoOverlayView(model: model)
                .frame(width: fullWidth)
                .fixedSize(horizontal: false, vertical: true)
        )
        escRenderer.scale = 2
        let escImg = try #require(escRenderer.nsImage)
        #expect(escImg.size.height <= maxPanelHeight, "Altura real com duplo ESC (\(escImg.size.height)) excedeu maxPanelHeight (\(maxPanelHeight))")

        // 2. Estado de clipping do microfone + contexto global
        model.isAwaitingEscapeConfirmation = false
        model.micClippingActive = true
        model.isDevContext = false
        model.transientNotice = nil
        let clippingRenderer = ImageRenderer(
            content: TrayInfoOverlayView(model: model)
                .frame(width: fullWidth, height: maxPanelHeight)
        )
        clippingRenderer.scale = 2
        #expect(clippingRenderer.nsImage != nil)

        // 3. Toast transitório de erro em `.idle`
        model.micClippingActive = false
        model.presentation = TrayPreviewPresentation(
            state: .idle,
            length: 0,
            text: "",
            symbolName: nil,
            isRecordingDot: false,
            isLivePreview: false,
            isPlaceholderText: false
        )
        model.transientNotice = OverlayNotice(message: "Microfone indisponível no momento.", kind: .error)
        let toastRenderer = ImageRenderer(
            content: TrayInfoOverlayView(model: model)
                .frame(width: fullWidth, height: 110)
        )
        toastRenderer.scale = 2
        #expect(toastRenderer.nsImage != nil)
    }
}
