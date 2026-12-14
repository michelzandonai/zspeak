import AppKit
import Testing
@testable import zspeak

@MainActor
@Suite("Prévia, comparação e privacidade dos painéis")
struct OverlayInteractionTests {
    @Test("As quatro linhas preservam a palavra mais recente com e sem Esc", arguments: [360, 420, 520])
    func lastWordsRemainVisible(panelWidth: Int) {
        let words = (1...120).map { "palavra\($0)" }
        let original = words.joined(separator: " ")
        for enabled in [true, false] {
            let width = TrayInfoOverlay.previewWidth(panelWidth: CGFloat(panelWidth), escapeToCancel: enabled)
            let preview = TrayInfoOverlay.fittedPreview(original, width: width)
            #expect(preview.hasPrefix("…"))
            #expect(preview.hasSuffix("palavra120"))
            #expect(TrayInfoOverlay.previewFits(preview, width: width))
            let first = preview.dropFirst().split(separator: " ").first.map(String.init)
            #expect(first.map { words.contains($0) } == true)
            #expect(TrayInfoOverlay.fittedPreview("ação 👩🏾‍💻", width: width) == "ação 👩🏾‍💻")
        }
    }

    @Test("A prévia lida com identificadores extensos e quebras de linha")
    func longTokensAndLineBreaks() {
        let width = TrayInfoOverlay.previewWidth(panelWidth: 360, escapeToCancel: true)
        for input in [String(repeating: "W", count: 800), String(repeating: "linha\n", count: 50)] {
            let preview = TrayInfoOverlay.fittedPreview(input + "fim👩🏾‍💻", width: width)
            #expect(preview.hasSuffix("fim👩🏾‍💻"))
            #expect(TrayInfoOverlay.previewFits(preview, width: width))
        }
    }

    @Test("A comparação conserva espaços, caixa, pontuação, acentos e linhas")
    func comparisonPreservesOriginals() {
        let original = "  Ola, mundo!\n\tlet item = x\n"
        let revised = "  Olá, Mundo.\n\tlet item = X\n"
        let diff = PromptWordDiff.sideBySide(original: original, revised: revised)
        #expect(diff.left.map(\.text).joined() == original)
        #expect(diff.right.map(\.text).joined() == revised)
        #expect(diff.left.contains { $0.kind == .removed })
        #expect(diff.right.contains { $0.kind == .added })
        #expect(!diff.highlightsOmitted)
        let insertion = PromptWordDiff.sideBySide(original: "", revised: "Primeira frase.")
        #expect(insertion.left.isEmpty)
        #expect(insertion.right.first?.kind == .added)
    }

    @Test("Durante a geração e em textos extensos a comparação evita o cálculo de destaques")
    func comparisonCostIsBounded() {
        for original in ["curto", String(repeating: "trecho ", count: 800), String(repeating: "á", count: 18_000)] {
            let diff = PromptWordDiff.sideBySide(original: original, revised: "novo", isApplying: original == "curto")
            #expect(diff.highlightsOmitted)
            #expect(diff.left.map(\.text) == [original])
            #expect(diff.right.map(\.text) == ["novo"])
        }
    }

    @Test("O aviso de preparação acompanha a fonte que realmente será usada")
    func sourceLabels() {
        let model = OverlayModel()
        #expect(model.preparingSource == "Preparando microfone")
        model.includesSystemAudio = true
        #expect(model.preparingSource == "Preparando computador e microfone")
        model.includesMicrophone = false
        #expect(model.preparingSource == "Preparando áudio do computador")
        #expect(model.effectiveMicrophoneName == "Áudio do computador")
    }

    @Test("Uma nova tentativa nunca remove a restrição local do arquivo")
    func retryKeepsProtection() {
        for preference in [false, true] {
            #expect(AudioFileView.keepLocal(preference: preference, previous: true))
            #expect(AudioFileView.keepLocal(preference: preference, previous: false) == preference)
            #expect(AudioFileView.privacyDescription(localOnly: true, authenticated: preference).contains("fora da sincronização"))
        }
        #expect(AudioFileView.privacyDescription(localOnly: false, authenticated: true).contains("histórico sincronizado"))
        #expect(AudioFileView.privacyDescription(localOnly: false, authenticated: false).contains("Se você entrar"))
    }

    @Test("A animação pausa em repouso e com movimento reduzido")
    func animationBudget() {
        let compact = LiquidAuroraPlasmaRibbon(style: .compact, isActive: true)
        #expect(!compact.isFrozen)
        #expect(LiquidAuroraPlasmaRibbon(style: .hero, isActive: false).isFrozen)
        #expect(LiquidAuroraPlasmaRibbon(style: .compact, isActive: true, reduceMotion: true).isFrozen)
        #expect(LiquidAuroraPlasmaRibbon.Style.compact.minimumFrameInterval == 1.0 / 30.0)
        #expect(LiquidAuroraPlasmaRibbon.Style.hero.minimumFrameInterval == 1.0 / 60.0)
    }
}
