import AppKit
import CoreText
import SwiftUI

/// Mini-overlay de informação do "modo tray": faixa discreta logo abaixo da
/// barra de menu (borda direita alinhada ao item do tray) que mostra o
/// a cauda recente da transcrição ao vivo em até quatro linhas — o item do
/// tray fica reduzido ao selo de estado. Neste modo o overlay grande
/// (com a animação de voz) fica suprimido durante o ciclo de ditado.
///
/// Fluidez: a JANELA tem tamanho fixo e nunca anima frame — todo movimento
/// (entrada/saída do pill, crescimento, datilografia, dot pulsando) é SwiftUI
/// puro dentro dela, dirigido por Core Animation.
enum TrayInfoOverlay {
    /// Tunável sem rebuild:
    /// `defaults write com.zspeak.app trayInfoOverlayWidth -float 520`
    static let widthDefaultsKey = "trayInfoOverlayWidth"
    static let defaultWidth: CGFloat = ZSTrayTheme.panelWidth
    /// Piso para valores customizados — abaixo disso o texto vira coluna.
    static let minimumWidth: CGFloat = ZSTrayTheme.minimumPanelWidth

    /// Respiro entre a barra de menu e o pill.
    static let topGap: CGFloat = 6
    /// Margem lateral mínima até as bordas da tela.
    static let edgeMargin: CGFloat = 8
    /// Altura máxima da faixa; o frame do painel permanece fixo por ciclo.
    static let pillMaxHeight: CGFloat = ZSTrayTheme.panelMaxHeight
    /// Folga transparente da janela ao redor do pill — espaço para a sombra
    /// e para o overshoot do spring de entrada, sem clipping.
    static let windowPadding: CGFloat = 16
    /// Limita o custo de medir o texto, mesmo em uma gravação longa.
    static let maxDisplayCharacters = 260
    static let previewLines = 4
    static let previewFontSize: CGFloat = 14.5
    static let hintSpacing: CGFloat = 14
    static let escapeWidth: CGFloat = 34

    /// A área do texto não muda na transição entre gravar e finalizar.
    static func previewWidth(panelWidth: CGFloat, escapeToCancel: Bool) -> CGFloat {
        panelWidth - 2 * ZSTrayTheme.horizontalPadding - (escapeToCancel ? hintSpacing + escapeWidth : 0)
    }

    static func width(defaults: UserDefaults = .standard) -> CGFloat {
        let raw = defaults.double(forKey: widthDefaultsKey)
        guard raw > 0 else { return defaultWidth }
        return max(minimumWidth, CGFloat(raw))
    }

    /// Visível durante o ciclo de ditado do modo tray OU quando há um toast/aviso
    /// transitório em `.idle` (erro recente ou troca de fonte `⌃⌥A`).
    /// Some quando o Modo Prompt está ativo — nesse caso o overlay grande está em cena.
    static func isVisible(
        state: AppState.RecordingState,
        trayModeEnabled: Bool,
        promptModeActive: Bool,
        hasTransientNotice: Bool = false
    ) -> Bool {
        trayModeEnabled && !promptModeActive && (state != .idle || hasTransientNotice)
    }

    /// No modo tray o overlay grande não participa do ciclo de ditado — o
    /// feedback vem do item do tray + mini-overlay. Modo Prompt e tradução
    /// continuam usando o overlay grande (a gate do OverlayController fica só
    /// na cláusula de ditado).
    static func suppressesMainOverlay(
        state: AppState.RecordingState,
        trayModeEnabled: Bool
    ) -> Bool {
        trayModeEnabled && state != .idle
    }

    /// Mantém a cauda quando o texto excede o teto, cortando na fronteira de
    /// palavra e sinalizando o corte com reticência.
    static func displayTailText(
        _ text: String,
        maxCharacters: Int = maxDisplayCharacters
    ) -> String {
        let bounded = text.suffix(maxCharacters + 1)
        guard bounded.count > maxCharacters else { return text }
        let tail = bounded.dropFirst()
        if bounded.first?.isWhitespace == true { return "…" + tail }
        let wordAligned = tail
            .drop(while: { !$0.isWhitespace })
            .drop(while: \.isWhitespace)
        return "…" + (wordAligned.isEmpty ? tail : wordAligned)
    }

    /// O limite de caracteres sozinho ainda cortava a última palavra na tela.
    @MainActor
    static func previewFits(_ text: String, width: CGFloat) -> Bool {
        guard !text.isEmpty else { return true }
        let attributed = NSAttributedString(string: text, attributes: [
            .font: NSFont.systemFont(ofSize: previewFontSize, weight: .medium)
        ])
        let typesetter = CTTypesetterCreateWithAttributedString(attributed)
        var position = 0
        for _ in 0..<previewLines {
            // Folga para o arredondamento do desenho pelo SwiftUI.
            position += CTTypesetterSuggestLineBreak(typesetter, position, Double(max(1, width - 2)))
            if position >= attributed.length { return true }
        }
        return false
    }

    @MainActor
    static func fittedPreview(_ text: String, width: CGFloat) -> String {
        let tail = displayTailText(text)
        guard !previewFits(tail, width: width) else { return tail }
        let characters = Array(tail)
        var lower = 1
        var upper = characters.count - 1
        while lower < upper {
            let mid = (lower + upper) / 2
            if previewFits("…" + String(characters[mid...]), width: width) {
                upper = mid
            } else {
                lower = mid + 1
            }
        }
        // Mantém palavras inteiras. Um identificador que ocupe sozinho mais
        // de quatro linhas conserva o final sem dividir caracteres Unicode.
        let start = (lower..<characters.count).first {
            characters[$0 - 1].isWhitespace && !characters[$0].isWhitespace
        } ?? lower
        return "…" + String(characters[start...])
    }

    static func statusLabel(for state: AppState.RecordingState) -> String {
        switch state {
        case .idle: return "PRONTO"
        case .preparing: return "PREPARANDO"
        case .recording: return "AO VIVO"
        case .processing: return "TRANSCREVENDO"
        }
    }

    static func supportingHint(
        for state: AppState.RecordingState,
        escapeToCancel: Bool = true,
        isAwaitingEscapeConfirmation: Bool = false
    ) -> String {
        switch state {
        case .preparing, .recording:
            if isAwaitingEscapeConfirmation {
                return "Esc de novo p/ cancelar"
            }
            return escapeToCancel ? "Esc para cancelar" : ""
        case .processing: return "Finalizando…"
        case .idle: return ""
        }
    }

    static func formattedElapsedTime(_ elapsed: TimeInterval) -> String {
        let totalSeconds = max(0, Int(elapsed.rounded(.down)))
        return "\(totalSeconds / 60):\(String(format: "%02d", totalSeconds % 60))"
    }

    /// Origem da ÁREA DO PILL: logo abaixo da barra de menu, borda direita
    /// alinhada ao item do tray (sem âncora, ao canto direito da tela), sempre
    /// dentro da área visível. `screenVisibleFrame` já exclui a barra de menu.
    /// A janela real é essa área expandida por `windowPadding`.
    static func origin(
        panelSize: NSSize,
        statusItemFrame: NSRect?,
        screenVisibleFrame: NSRect
    ) -> NSPoint {
        let rightEdge = statusItemFrame?.maxX ?? (screenVisibleFrame.maxX - edgeMargin)
        var x = rightEdge - panelSize.width
        x = max(x, screenVisibleFrame.minX + edgeMargin)
        x = min(x, screenVisibleFrame.maxX - edgeMargin - panelSize.width)
        let y = screenVisibleFrame.maxY - topGap - panelSize.height
        return NSPoint(x: x, y: y)
    }
}

/// Estado observável do mini-overlay — a rootView é criada UMA vez e o
/// SwiftUI reage às mudanças (com transições), em vez de trocar a árvore
/// inteira a cada palavra transcrita.
@MainActor
@Observable
final class TrayInfoOverlayModel {
    var presentation = TrayPreviewPresentation(
        state: .idle,
        length: 0,
        text: "",
        symbolName: nil,
        isRecordingDot: false,
        isLivePreview: true,
        isPlaceholderText: false
    )
    /// Dirige a transição de entrada/saída do pill (o painel fica em cena
    /// durante a animação de saída antes do orderOut).
    var isShown = false
    /// false nos harnesses estáticos (ImageRenderer não roda o Task de
    /// datilografia — renderiza o texto completo de uma vez).
    var typingEnabled = true
    /// Seam de Reduce Motion (nil = usa o ambiente do sistema) — os testes
    /// forçam um valor para exercitar/congelar os caminhos animados.
    var reduceMotionOverride: Bool?
    /// Instante do primeiro sample; mesma fonte de verdade do overlay grande.
    var recordingStartedAt: Date?
    /// Congela o timer em previews/snapshots.
    var elapsedTimeOverride: TimeInterval?
    /// Fonte do nível real do microfone para a fita de áudio.
    var getAudioLevel: (() -> Float)?
    /// Perfil visual determinístico para harnesses.
    var waveformLevelsOverride: [Float]?

    var sourceLabel: String?
    /// App de destino do paste (`TextInserter.previousApp?.localizedName`).
    var focusedAppName: String?
    /// Ícone real do app de destino (`TextInserter.previousApp?.icon`).
    var focusedAppIcon: NSImage?
    /// Contexto de vocabulário/capitalização do app destino (`true` = `.dev`, `false` = `.global`, `nil` = oculto).
    var isDevContext: Bool?
    /// Espelha `activationKeyManager.escapeToCancel`.
    var escapeToCancel: Bool = true
    /// True quando o 1º ESC foi pressionado numa gravação >5s e aguarda confirmação.
    var isAwaitingEscapeConfirmation: Bool = false
    /// Closure síncrona para detectar clipping do microfone durante gravação.
    var getMicClipping: (@Sendable () -> Bool)?
    /// Estado de clipping atualizado durante a gravação.
    var micClippingActive: Bool = false
    /// Latência medida entre hotkey e primeiro sample (ms).
    var captureLatencyMs: Int?
    /// Controla exibição da latência (`@AppStorage("showOverlayLatency")`).
    var showLatency: Bool = false
    /// Toast transitório exibido em `.idle` (ou inline durante gravação) para erros e `⌃⌥A`.
    var transientNotice: OverlayNotice?

    var presentationState: AppState.RecordingState { presentation.state }
}

/// Conteúdo SwiftUI do mini-overlay: faixa de material ancorada no canto
/// superior direito, com estado, waveform real, timer e transcrição ao vivo.
struct TrayInfoOverlayView: View {
    let model: TrayInfoOverlayModel

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

    private var reduceMotion: Bool {
        model.reduceMotionOverride ?? systemReduceMotion
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.clear
            if model.isShown {
                traySurface
                    .transition(
                        reduceMotion
                            ? .opacity.animation(.easeOut(duration: 0.08))
                            : .asymmetric(
                                insertion: .opacity
                                    .combined(with: .scale(scale: 0.96, anchor: .topTrailing))
                                    .combined(with: .offset(y: -3)),
                                removal: .opacity
                                    .combined(with: .scale(scale: 0.97, anchor: .topTrailing))
                            )
                    )
            }
        }
        .padding(TrayInfoOverlay.windowPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    }

    private var traySurface: some View {
        Group {
            if model.presentationState == .idle, let notice = model.transientNotice {
                toastSurface(notice)
            } else {
                activeDictationSurface
            }
        }
        .padding(.horizontal, ZSTrayTheme.horizontalPadding)
        .padding(.vertical, ZSTrayTheme.verticalPadding)
        .frame(width: TrayInfoOverlay.width(), alignment: .leading)
        .frame(minHeight: model.presentationState == .idle ? 54 : ZSTrayTheme.minimumPanelHeight, alignment: .center)
        .background {
            LiquidAuroraGlassBackground(cornerRadius: ZSTrayTheme.cornerRadius)
        }
        .overlay(
            LiquidAuroraGlassBorder(
                cornerRadius: ZSTrayTheme.cornerRadius,
                semanticTint: surfaceSemanticTint,
                lineWidth: model.presentationState == .idle && model.transientNotice?.kind == .error ? 1.1 : 0.9
            )
        )
        .shadow(color: .black.opacity(0.42), radius: 20, x: 0, y: 8)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        // Crossfade suave entre placeholder ("Ouvindo…") e texto real, e no
        // crescimento do pill a cada quebra de linha.
        .animation(
            reduceMotion ? nil : .smooth(duration: 0.12),
            value: model.presentation.isPlaceholderText
        )
    }

    private var surfaceSemanticTint: Color? {
        if model.isAwaitingEscapeConfirmation {
            return ZSDesign.warningAccent.opacity(0.68)
        }
        if model.presentationState == .idle, let notice = model.transientNotice {
            switch notice.kind {
            case .error: return ZSDesign.dangerAccent.opacity(0.72)
            case .warning: return ZSDesign.warningAccent.opacity(0.68)
            case .info: return LiquidAuroraTheme.cyan.opacity(0.55)
            }
        }
        return nil
    }

    private var activeDictationSurface: some View {
        VStack(alignment: .leading, spacing: ZSTrayTheme.sectionSpacing) {
            statusRail

            Rectangle()
                .fill(LiquidAuroraTheme.hairlineDivider)
                .frame(height: 0.75)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 8) {
                if hasMetaStrip {
                    metaStrip
                }

                HStack(alignment: .firstTextBaseline, spacing: TrayInfoOverlay.hintSpacing) {
                    textContent
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if model.escapeToCancel {
                        LiquidAuroraKeycap(text: "Esc", isWarning: model.isAwaitingEscapeConfirmation)
                            .frame(width: TrayInfoOverlay.escapeWidth, alignment: .trailing)
                            .opacity(model.presentationState == .processing ? 0 : 1)
                            .accessibilityHidden(true)
                    }
                }
            }

            if let notice = model.transientNotice {
                inlineNoticeStrip(notice)
            }
        }
        .task(id: model.presentationState == .recording) {
            guard model.presentationState == .recording, let getClipping = model.getMicClipping else {
                model.micClippingActive = false
                return
            }
            while !Task.isCancelled {
                let clipping = getClipping()
                if model.micClippingActive != clipping {
                    model.micClippingActive = clipping
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }
    }

    private var hasMetaStrip: Bool {
        let hasApp = !(model.focusedAppName ?? "").isEmpty
        let hasContext = model.isDevContext != nil
        let hasLatency = model.showLatency && model.captureLatencyMs != nil
        return hasApp || hasContext || hasLatency || model.micClippingActive || model.isAwaitingEscapeConfirmation
    }

    @ViewBuilder
    private var metaStrip: some View {
        HStack(spacing: 8) {
            if model.micClippingActive {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Mic muito alto — reduza o ganho")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(ZSDesign.dangerAccent)
            } else if model.isAwaitingEscapeConfirmation {
                HStack(spacing: 4) {
                    Image(systemName: "escape")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Pressione ESC novamente para cancelar")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(ZSDesign.warningAccent)
            } else if let appName = model.focusedAppName, !appName.isEmpty {
                HStack(spacing: 6) {
                    if let icon = model.focusedAppIcon {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 15, height: 15)
                            .clipShape(RoundedRectangle(cornerRadius: 3.5, style: .continuous))
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(LiquidAuroraTheme.devPillText.opacity(0.85))
                            .accessibilityHidden(true)
                    }
                    Text(appName)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .foregroundStyle(ZSTrayTheme.textPrimary.opacity(0.88))
            }

            if let isDev = model.isDevContext, !model.micClippingActive && !model.isAwaitingEscapeConfirmation {
                LiquidAuroraContextPill(isDev: isDev)
            }

            Spacer(minLength: 4)

            if model.showLatency, let ms = model.captureLatencyMs {
                Text("\(ms) ms")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(ZSTrayTheme.textSecondary.opacity(0.82))
            }
        }
    }

    private func toastSurface(_ notice: OverlayNotice) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: notice.symbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(noticeColor(for: notice.kind))
                .accessibilityHidden(true)

            Text(notice.message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(ZSTrayTheme.textPrimary)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func inlineNoticeStrip(_ notice: OverlayNotice) -> some View {
        HStack(spacing: 6) {
            Image(systemName: notice.symbolName)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(noticeColor(for: notice.kind))
            Text(notice.message)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(ZSTrayTheme.textPrimary)
                .lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(noticeColor(for: notice.kind).opacity(0.14))
        )
    }

    private func noticeColor(for kind: OverlayNotice.Kind) -> Color {
        switch kind {
        case .info: return ZSDesign.accent
        case .warning: return ZSDesign.warningAccent
        case .error: return ZSDesign.dangerAccent
        }
    }

    private var statusRail: some View {
        HStack(spacing: ZSTrayTheme.inlineSpacing) {
            HStack(spacing: 8) {
                statusGlyph
                Text(model.sourceLabel ?? TrayInfoOverlay.statusLabel(for: model.presentationState))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(
                        model.presentationState == .recording
                            ? ZSTrayTheme.textPrimary
                            : statusAccent
                    )
            }
            .fixedSize()

            ZSTraySignalWaveform(
                isActive: model.presentationState == .recording,
                getAudioLevel: model.getAudioLevel,
                levelsOverride: model.waveformLevelsOverride,
                reduceMotion: reduceMotion
            )
            .frame(maxWidth: .infinity)

            timerContent
                .frame(minWidth: 38, alignment: .trailing)
        }
        .frame(height: 30)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch model.presentationState {
        case .recording:
            LiquidAuroraRecordingDot(reduceMotion: reduceMotion, diameter: 8)
        case .preparing:
            ProgressView()
                .controlSize(.mini)
                .tint(statusAccent)
                .accessibilityHidden(true)
        case .processing:
            Image(systemName: "waveform")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(statusAccent)
                .symbolEffect(.variableColor.iterative, options: .repeating, isActive: !reduceMotion)
                .accessibilityHidden(true)
        case .idle:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(statusAccent)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var timerContent: some View {
        if model.presentationState == .recording {
            TimelineView(.periodic(from: .now, by: 0.5)) { context in
                let elapsed = model.elapsedTimeOverride
                    ?? model.recordingStartedAt.map { max(0, context.date.timeIntervalSince($0)) }
                    ?? 0
                Text(TrayInfoOverlay.formattedElapsedTime(elapsed))
                    .font(.system(size: 13, weight: .medium, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(ZSTrayTheme.textPrimary.opacity(0.92))
                    .contentTransition(.numericText())
            }
        } else {
            Text(model.presentationState == .processing ? TrayInfoOverlay.supportingHint(for: .processing) : "—")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(ZSTrayTheme.textSecondary)
                .fixedSize()
        }
    }

    private var statusAccent: Color {
        switch model.presentationState {
        case .recording: return ZSTrayTheme.recordingAccent
        case .preparing: return ZSTrayTheme.preparingAccent
        case .processing: return ZSTrayTheme.processingAccent
        case .idle: return ZSTrayTheme.textSecondary
        }
    }

    private var accessibilityLabel: String {
        if model.presentationState == .idle, let notice = model.transientNotice {
            return notice.message
        }
        return [
            TrayInfoOverlay.statusLabel(for: model.presentationState),
            model.sourceLabel ?? "",
            model.focusedAppName ?? "",
            model.micClippingActive ? "Microfone muito alto. Reduza o ganho." : "",
            model.transientNotice?.message ?? "",
            model.presentation.text,
            TrayInfoOverlay.supportingHint(
                for: model.presentationState,
                escapeToCancel: model.escapeToCancel,
                isAwaitingEscapeConfirmation: model.isAwaitingEscapeConfirmation
            ),
        ]
        .filter { !$0.isEmpty }
        .joined(separator: ". ")
    }

    @ViewBuilder
    private var textContent: some View {
        if model.presentation.isPlaceholderText {
            Text(model.presentation.text)
                .font(.system(size: TrayInfoOverlay.previewFontSize, weight: .medium))
                .foregroundStyle(ZSTrayTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .transition(.opacity)
        } else {
            TrayProgressiveText(
                text: TrayInfoOverlay.fittedPreview(
                    model.presentation.text,
                    width: TrayInfoOverlay.previewWidth(
                        panelWidth: TrayInfoOverlay.width(), escapeToCancel: model.escapeToCancel
                    )
                ),
                animate: model.typingEnabled && !reduceMotion
            )
            .transition(.opacity)
        }
    }
}

/// Datilografia do texto ao vivo no pill — mesmo padrão do
/// ProgressiveTranscriptText do overlay grande (revealStep: correções
/// interiores trocam no lugar, só a cauda nova é datilografada), com fonte
/// pequena e sem animação por passo (a cadência de ~30-50 chars/s já dá a
/// sensação de digitação).
private struct TrayProgressiveText: View {
    let text: String
    let animate: Bool

    @State private var displayedText: String = ""
    @State private var targetText: String = ""
    @State private var revealTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .topLeading) {
            // Reserva a altura do alvo antes da datilografia/onAppear. Sem
            // esta sonda invisível, o texto podia crescer para fora do painel
            // no primeiro frame de estados como `.processing`.
            transcriptText(text)
                .hidden()
                .accessibilityHidden(true)

            transcriptText(animate ? displayedText : text)
                .foregroundStyle(ZSTrayTheme.textPrimary)
        }
            .onAppear { updateRevealTarget(text) }
            .onChange(of: text) { _, newValue in
                updateRevealTarget(newValue)
            }
            .onChange(of: animate) {
                updateRevealTarget(text)
            }
            .onDisappear {
                revealTask?.cancel()
                revealTask = nil
            }
    }

    private func transcriptText(_ value: String) -> some View {
        Text(value)
            .font(.system(size: TrayInfoOverlay.previewFontSize, weight: .medium))
            .multilineTextAlignment(.leading)
            .lineSpacing(2.5)
            .lineLimit(TrayInfoOverlay.previewLines)
            .truncationMode(.head)
            .fixedSize(horizontal: false, vertical: true)
    }

    @MainActor
    private func updateRevealTarget(_ target: String) {
        targetText = target

        guard animate else {
            revealTask?.cancel()
            revealTask = nil
            displayedText = target
            return
        }

        guard revealTask == nil else { return }
        revealTask = Task { @MainActor in
            await revealCurrentTarget()
        }
    }

    @MainActor
    private func revealCurrentTarget() async {
        defer {
            let shouldContinue = !Task.isCancelled && displayedText != targetText && animate
            revealTask = nil
            if shouldContinue {
                updateRevealTarget(targetText)
            }
        }

        revealLoop: while displayedText != targetText, !Task.isCancelled {
            let nextTarget = targetText
            let step = ProgressiveTextReveal.revealStep(
                current: displayedText,
                target: nextTarget
            )

            // Correções interiores trocam no lugar — sem apagar/redigitar.
            if displayedText != step.base {
                withAnimation(.easeOut(duration: 0.12)) {
                    displayedText = step.base
                }
            }

            while displayedText != nextTarget, !Task.isCancelled {
                if targetText != nextTarget {
                    continue revealLoop
                }

                let remaining = max(0, nextTarget.count - displayedText.count)
                let batchSize = ProgressiveTextReveal.batchSize(
                    remainingCharacterCount: remaining
                )
                displayedText = ProgressiveTextReveal.nextText(
                    current: displayedText,
                    target: nextTarget,
                    maxCharacters: batchSize
                )

                let delay = ProgressiveTextReveal.frameDelayMilliseconds(
                    remainingCharacterCount: max(0, nextTarget.count - displayedText.count)
                )
                if delay > 0 {
                    try? await Task.sleep(for: .milliseconds(Int64(delay)))
                } else {
                    await Task.yield()
                }
            }
        }
    }
}

/// Painel do mini-overlay: não rouba foco, não intercepta cliques e vive no
/// nível da barra de status. Frame FIXO por ciclo de apresentação (calculado
/// uma vez no primeiro present) — a janela nunca anima nem redimensiona; todo
/// movimento acontece no SwiftUI interno. Sombra desenhada pelo SwiftUI
/// (hasShadow da janela ficaria com artefatos ao redor da área transparente).
@MainActor
final class TrayInfoOverlayPanel: NSPanel {

    private let model = TrayInfoOverlayModel()
    private var isPresented = false
    /// Invalida o orderOut agendado se um novo present chegar durante a
    /// animação de saída.
    private var dismissGeneration = 0

    /// Seam testável do "Reduce Motion" do sistema (mesmo padrão do
    /// OverlayPanel) — xctest headless reporta true e congelaria os caminhos
    /// animados que os harnesses precisam exercitar.
    var prefersReducedMotion: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    init() {
        super.init(
            contentRect: NSRect(
                x: 0, y: 0,
                width: TrayInfoOverlay.defaultWidth + TrayInfoOverlay.windowPadding * 2,
                height: TrayInfoOverlay.pillMaxHeight + TrayInfoOverlay.windowPadding * 2
            ),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // Puramente informativo — cliques atravessam para o que estiver atrás.
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isReleasedWhenClosed = false

        let hostingController = NSHostingController(
            rootView: TrayInfoOverlayView(model: model)
        )
        // SEM constraints de tamanho do SwiftUI na janela: o default
        // (.standardBounds) impõe o tamanho "ideal" do conteúdo e o autolayout
        // redimensionava o painel por baixo do setFrame manual (painel inflava
        // milhares de pt e o pill "descia" a cada fala). Frame 100% manual.
        hostingController.sizingOptions = []
        contentView = hostingController.view
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// Atualiza o conteúdo e garante o painel visível. O frame é calculado só
    /// no PRIMEIRO present do ciclo (janela fixa; tela e posição não mudam no
    /// meio do ditado) — atualizações seguintes só alimentam o modelo.
    func present(
        _ presentation: TrayPreviewPresentation,
        recordingStartedAt: Date? = nil,
        anchoredTo button: NSStatusBarButton?
    ) {
        model.reduceMotionOverride = prefersReducedMotion()
        model.presentation = presentation
        model.recordingStartedAt = recordingStartedAt

        guard !isPresented else { return }
        guard let screen = button?.window?.screen ?? NSScreen.main else { return }
        isPresented = true
        dismissGeneration += 1

        let pillArea = NSRect(
            origin: TrayInfoOverlay.origin(
                panelSize: NSSize(width: TrayInfoOverlay.width(), height: TrayInfoOverlay.pillMaxHeight),
                statusItemFrame: button?.window?.frame,
                screenVisibleFrame: screen.visibleFrame
            ),
            size: NSSize(width: TrayInfoOverlay.width(), height: TrayInfoOverlay.pillMaxHeight)
        )
        setFrame(
            pillArea.insetBy(
                dx: -TrayInfoOverlay.windowPadding,
                dy: -TrayInfoOverlay.windowPadding
            ),
            display: true
        )
        alphaValue = 1
        orderFrontRegardless()

        // A entrada anima como transição SwiftUI — o hop de runloop garante
        // que a primeira renderização aconteça com isShown=false para a
        // transição de inserção rodar com resposta rápida (~140 ms).
        let reduce = prefersReducedMotion()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            withAnimation(
                reduce
                    ? .easeOut(duration: 0.08)
                    : .spring(response: 0.16, dampingFraction: 0.88)
            ) {
                self.model.isShown = true
            }
        }
    }

    func dismiss() {
        guard isPresented else { return }
        isPresented = false
        dismissGeneration += 1
        let generation = dismissGeneration

        withAnimation(
            prefersReducedMotion()
                ? .easeOut(duration: 0.1)
                : .easeIn(duration: 0.16)
        ) {
            model.isShown = false
        }

        // orderOut depois da transição de saída do pill.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard let self, !self.isPresented, generation == self.dismissGeneration else { return }
            self.orderOut(nil)
        }
    }

    /// Acesso do harness visual/testes ao modelo (datilografia, seams).
    var overlayModel: TrayInfoOverlayModel { model }
}
