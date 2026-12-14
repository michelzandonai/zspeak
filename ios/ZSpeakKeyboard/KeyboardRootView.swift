import SwiftUI
import UIKit

private enum KeyboardPalette {
    static let background = Color(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0)
    static let topBar = Color(red: 0x28 / 255.0, green: 0x28 / 255.0, blue: 0x2B / 255.0)
    static let composerCard = Color(red: 0x28 / 255.0, green: 0x28 / 255.0, blue: 0x2B / 255.0)
    static let controlCircle = Color(red: 0x3A / 255.0, green: 0x3A / 255.0, blue: 0x3D / 255.0)
    static let insertAccent = Color(red: 0x0A / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0)
}

/// Modo de altura da área de voz/painéis acima (ou substituindo) o QWERTY.
enum KeyboardHeightMode: Equatable {
    case compact
    case composer
    case history
}

/// Barra superior única de voz (`40pt`) que expande para um card compositor estilo Claude (`96pt`)
/// durante o ditado ou para o painel completo de histórico ao segurar `Último`.
struct KeyboardTopBarView: View {
    @Bindable var controller: KeyboardSessionController
    let haptics: KeyboardHapticEngine
    var onOpenSettings: () -> Void = {}
    var onLatencyChanged: (Int?) -> Void = { _ in }
    var onHapticsChanged: (Bool) -> Void = { _ in }
    var onHeightModeChanged: (KeyboardHeightMode) -> Void = { _ in }

    private var isRecording: Bool {
        if case .recording = controller.state { return true }
        return false
    }

    private var isTranscribing: Bool {
        if case .transcribing = controller.state { return true }
        return false
    }

    private var isStarting: Bool {
        if case .starting = controller.state { return true }
        return false
    }

    private var isWaitingReturn: Bool {
        if case .waitingReturn = controller.state { return true }
        return false
    }

    private var isReadyToInsert: Bool {
        if case .readyToInsert = controller.state { return true }
        return false
    }

    private var isErrorWithRetry: Bool {
        if case .error = controller.state, controller.hasPendingRetryAudio { return true }
        return false
    }

    private var isInlineError: Bool {
        if case .error = controller.state, !controller.hasPendingRetryAudio { return true }
        return false
    }

    private var isBusy: Bool {
        isStarting || isTranscribing || isWaitingReturn
    }

    private var isUnpaired: Bool {
        if case .unpaired = controller.state { return true }
        return false
    }

    private var isVoiceCardExpanded: Bool {
        isRecording || isBusy || isReadyToInsert || isErrorWithRetry
    }

    private var isClipboardCardExpanded: Bool {
        !isVoiceCardExpanded && controller.isClipboardPreviewExpanded && controller.clipboardItem != nil
    }

    private var heightMode: KeyboardHeightMode {
        if controller.isHistoryPresented {
            return .history
        }
        return (isVoiceCardExpanded || isClipboardCardExpanded) ? .composer : .compact
    }

    private var statusDotColor: Color {
        if !controller.hasOpenAccess { return .red }
        switch controller.state {
        case .unpaired: return .orange
        case .error: return .red
        case .recording: return .white
        case .starting, .transcribing, .waitingReturn: return .blue
        case .readyToInsert: return .green
        case .idle:
            if controller.isCompanionConnected { return .green }
            if controller.isSleepingForBattery { return .cyan }
            return .yellow
        }
    }

    private var voicePillTitle: String {
        if !controller.hasOpenAccess {
            return "Permitir Acesso Total"
        }
        switch controller.state {
        case .unpaired:
            return "Colar código"
        case .idle:
            if controller.needsModelDownload {
                return "Baixar modelo"
            }
            return "Falar"
        case .starting, .transcribing:
            return "•••"
        case .recording:
            return "Parar"
        case .readyToInsert:
            return "Inserir"
        case .waitingReturn:
            return "Voltando..."
        case .error:
            return controller.needsCompanionWakeInApp ? "Falar" : "Tentar"
        }
    }

    private var voicePillBackground: Color {
        if !controller.hasOpenAccess {
            return Color.red.opacity(0.22)
        }
        switch controller.state {
        case .recording:
            return Color.red
        case .unpaired:
            return Color.blue.opacity(0.24)
        case .starting, .transcribing, .waitingReturn:
            return Color.blue.opacity(0.18)
        default:
            return Color.white.opacity(0.10)
        }
    }

    var body: some View {
        Group {
            if controller.isHistoryPresented {
                KeyboardHistoryPanelView(controller: controller, haptics: haptics)
            } else {
                VStack(spacing: 3) {
                    if isVoiceCardExpanded {
                        claudeVoiceCard
                    } else if isClipboardCardExpanded, let item = controller.clipboardItem {
                        clipboardPreviewCard(for: item)
                    } else {
                        topVoiceBar
                    }

                    Group {
                        if isBusy {
                            KeyboardLoadingHairlineView(isActive: true)
                        } else {
                            Color.clear
                        }
                    }
                    .frame(height: 2.5)
                    .padding(.horizontal, 6)
                }
            }
        }
        .background(KeyboardPalette.background)
        .onAppear {
            onLatencyChanged(controller.lastLatencyMs)
            onHapticsChanged(controller.hapticEnabled)
            onHeightModeChanged(heightMode)
        }
        .onChange(of: heightMode) { _, newMode in
            onHeightModeChanged(newMode)
        }
        .onChange(of: controller.lastText) { _, newValue in
            if !newValue.isEmpty {
                haptics.success()
            }
        }
        .onChange(of: controller.lastLatencyMs) { _, newValue in
            onLatencyChanged(newValue)
        }
        .onChange(of: controller.hapticEnabled) { _, newValue in
            onHapticsChanged(newValue)
        }
    }

    // MARK: - Card Compositor de Voz Estilo Claude (96pt)

    private var stagedDisplayText: (text: String, isPlaceholder: Bool, isError: Bool) {
        if case .readyToInsert(let draft, _) = controller.state {
            return (draft, false, false)
        }
        if case .error(let msg) = controller.state {
            return (msg, false, true)
        }
        let preview = controller.livePreviewText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !preview.isEmpty {
            return (preview, false, false)
        }
        if isWaitingReturn {
            return ("Abrindo zspeak para capturar sua voz...", true, false)
        }
        if isStarting {
            return ("Preparando microfone...", true, false)
        }
        if isTranscribing {
            if controller.engineMode == .local {
                return ("Transcrevendo no iPhone...", true, false)
            }
            return (
                controller.isMacReachable ? "Transcrevendo áudio no Mac..." : "Conectando ao Mac para enviar...",
                true,
                false
            )
        }
        if controller.engineMode == .local {
            return ("Ouvindo você... fale normalmente", true, false)
        }
        return (
            controller.isMacReachable ? "Ouvindo você... fale normalmente" : "Gravando local — enviará ao conectar",
            true,
            false
        )
    }

    private var claudeVoiceCard: some View {
        let preview = stagedDisplayText
        return VStack(alignment: .leading, spacing: 8) {
            Text(preview.text)
                .font(.subheadline)
                .foregroundStyle(
                    preview.isError
                        ? Color.orange
                        : (preview.isPlaceholder ? Color.white.opacity(0.68) : Color.white.opacity(0.95))
                )
                .lineLimit(2)
                .truncationMode(.head)
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, minHeight: 38, maxHeight: 38, alignment: .leading)

            HStack(spacing: 10) {
                // Cancelar / descartar gravação ou rascunho
                Button {
                    haptics.actionTap()
                    if isReadyToInsert {
                        controller.discardDraft()
                    } else if isErrorWithRetry {
                        controller.discardPendingRetry()
                    } else {
                        controller.cancelDictation()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white.opacity(0.90))
                        .frame(width: 34, height: 34)
                        .background(KeyboardPalette.controlCircle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isReadyToInsert ? "Descartar texto" : "Cancelar ditado")

                // Centro: cronômetro + barras verticais reativas ou status do card
                Group {
                    if isRecording {
                        HStack(spacing: 8) {
                            recordingTimerBadge
                                .fixedSize(horizontal: true, vertical: false)
                            KeyboardVoiceBarsView()
                                .frame(height: 28)
                                .frame(maxWidth: .infinity)
                        }
                    } else if isWaitingReturn {
                        Text("Voltando...")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.65))
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if isStarting {
                        Text("Preparando microfone...")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if isTranscribing {
                        Text(controller.engineMode == .local
                             ? "Transcrevendo no iPhone..."
                             : (controller.isMacReachable ? "Transcrevendo no Mac..." : "Reconectando..."))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.cyan.opacity(0.90))
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if case .readyToInsert(_, let ms) = controller.state {
                        Text(ms != nil ? "Pronto • \(ms!) ms" : "Pronto para inserir")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green.opacity(0.90))
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else if isErrorWithRetry {
                        let secs = max(1, Int(controller.pendingRetryDurationSeconds.rounded()))
                        Text("Áudio salvo (\(secs)s)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .center)
                    } else {
                        Spacer()
                    }
                }
                .frame(maxWidth: .infinity)

                // Ação secundária: gravar novamente quando em revisão ou falha com áudio salvo
                if isReadyToInsert || isErrorWithRetry {
                    Button {
                        haptics.actionTap()
                        if isReadyToInsert {
                            controller.discardDraft()
                        }
                        controller.toggleDictation()
                    } label: {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(KeyboardPalette.controlCircle, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Gravar novamente")
                }

                // Ação primária (✓): parar e colar no cursor (sem quebra de linha), confirmar rascunho ou reenviar falha (↻)
                Button {
                    haptics.actionTap()
                    if isRecording {
                        controller.stopAndInsert()
                    } else if isReadyToInsert {
                        controller.confirmInsertDraft(submit: false)
                    } else if isErrorWithRetry {
                        controller.retryPendingAudio()
                    } else if isWaitingReturn {
                        controller.toggleDictation()
                    }
                } label: {
                    Image(systemName: isErrorWithRetry ? "arrow.clockwise" : "checkmark")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(isErrorWithRetry ? .black : .white)
                        .frame(width: 34, height: 34)
                        .background(
                            isErrorWithRetry
                                ? Color.orange
                                : (isStarting || isTranscribing ? KeyboardPalette.insertAccent.opacity(0.40) : KeyboardPalette.insertAccent),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(isStarting || isTranscribing)
                .accessibilityLabel(isErrorWithRetry ? "Reenviar gravação" : (isRecording ? "Parar e colar" : "Colar texto"))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(height: 96)
        .background(
            KeyboardPalette.composerCard,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.8)
        )
    }

    private var recordingTimerBadge: some View {
        let anchor = controller.recordingStartedAt ?? Date()
        return TimelineView(.periodic(from: anchor, by: 1.0)) { context in
            let elapsed = context.date.timeIntervalSince(anchor)
            HStack(spacing: 5) {
                Circle()
                    .fill(Color.red)
                    .frame(width: 6, height: 6)
                Text(RecordingTimerFormatter.format(elapsedSeconds: elapsed) +
                     (controller.engineMode == .remote ? " / 10:00" : ""))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.95))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.red.opacity(0.20), in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(Color.red.opacity(0.45), lineWidth: 0.7)
            )
        }
        .accessibilityLabel(controller.engineMode == .remote ? "Tempo de gravação, limite de dez minutos" : "Tempo de gravação")
    }

    // MARK: - Barra única superior (40pt)

    private var topVoiceBar: some View {
        HStack(spacing: 6) {
            Button {
                haptics.keyTap()
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.76))
                    .frame(width: 28, height: 28)
                    .background(Color.white.opacity(0.08), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Configurações")

            routeStatusBadge

            if controller.hasPendingRetryAudio && !isRecording && !isBusy {
                Button {
                    haptics.actionTap()
                    controller.retryPendingAudio()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10.5, weight: .bold))
                        let secs = Int(controller.pendingRetryDurationSeconds.rounded())
                        Text(secs >= 1 ? "Reenviar \(secs)s" : "Reenviar")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.orange.opacity(0.18), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.orange.opacity(0.35), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Reenviar gravação pendente")
            } else if !isRecording && !isBusy && !isInlineError && (!controller.lastText.isEmpty || controller.hasHistoryItems) {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 10, weight: .semibold))
                    Text("Último")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10), in: Capsule())
                .contentShape(Capsule())
                .onTapGesture {
                    haptics.keyTap()
                    controller.reinsertLastText()
                }
                .highPriorityGesture(
                    LongPressGesture(minimumDuration: 0.35, maximumDistance: 24)
                        .onEnded { _ in
                            haptics.actionTap()
                            controller.openHistory()
                        }
                )
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityLabel("Colar último ou segurar para histórico")
            }

            Group {
                if isRecording {
                    KeyboardVoiceBarsView()
                        .frame(height: 26)
                        .frame(maxWidth: .infinity)
                } else if case .error(let message) = controller.state {
                    Text(message)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if isWaitingReturn {
                    Text("Abrindo zspeak...")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let feedback = controller.clipboardFeedbackMessage {
                    clipboardFeedbackPill(message: feedback)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if controller.state == .idle, let item = controller.clipboardItem {
                    clipboardCompactPill(for: item)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if controller.isSleepingForBattery && controller.state == .idle {
                    Text("Mic em economia")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Spacer(minLength: 4)
                }
            }
            .frame(maxWidth: .infinity)

            if isRecording || isBusy || controller.hasPendingRetryAudio {
                Button {
                    haptics.actionTap()
                    if isRecording || isBusy {
                        controller.cancelDictation()
                    } else {
                        controller.discardPendingRetry()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.red)
                        .frame(width: 28, height: 28)
                        .background(Color.red.opacity(0.18), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isRecording || isBusy ? "Cancelar" : "Descartar gravação pendente")
            }

            voicePillButton
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 6)
        .frame(height: 40)
        .background(
            KeyboardPalette.topBar,
            in: RoundedRectangle(cornerRadius: 20, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.75)
        )
    }

    private var voicePillIconName: String {
        if !controller.hasOpenAccess { return "exclamationmark.triangle.fill" }
        switch controller.state {
        case .unpaired: return "doc.on.clipboard"
        case .idle:
            if controller.needsModelDownload { return "arrow.down.circle.fill" }
            return controller.isSleepingForBattery ? "moon.zzz.fill" : "mic.fill"
        case .starting, .transcribing, .waitingReturn: return "waveform"
        case .recording: return "stop.fill"
        case .readyToInsert: return "arrow.up"
        case .error: return controller.needsCompanionWakeInApp ? "mic.fill" : "arrow.clockwise"
        }
    }

    private var voicePillButton: some View {
        Button {
            handleVoicePillTap()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: voicePillIconName)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                Circle()
                    .fill(statusDotColor)
                    .frame(width: 6, height: 6)

                Text(voicePillTitle)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(voicePillBackground, in: Capsule())
        }
        .buttonStyle(.plain)
        .disabled(isStarting || isTranscribing || !controller.hasOpenAccess)
        .accessibilityLabel(isRecording ? "Parar ditado" : voicePillTitle)
    }

    private var routeStatusBadge: some View {
        let iconName: String
        let foreground: Color
        let bg: Color
        let label: String

        if controller.engineMode == .local {
            if controller.needsModelDownload {
                iconName = "arrow.down.circle.fill"
                foreground = .orange
                bg = Color.orange.opacity(0.16)
                label = "Baixar modelo Parakeet Ultra no app"
            } else {
                iconName = "cpu"
                foreground = .green
                bg = Color.green.opacity(0.15)
                label = "Parakeet Ultra 100% local no iPhone"
            }
        } else {
            let offline = controller.hasConfirmedMacOffline && !isUnpaired
            let isTLS = controller.routeBadge == "VPS TLS"

            if isUnpaired {
                iconName = "link.badge.plus"
                foreground = .orange
                bg = Color.orange.opacity(0.16)
                label = "Não pareado"
            } else if offline {
                iconName = "wifi.exclamationmark"
                foreground = .orange
                bg = Color.orange.opacity(0.16)
                label = "Mac offline"
            } else if isTLS {
                iconName = "lock.shield.fill"
                foreground = .cyan
                bg = Color.cyan.opacity(0.15)
                label = "Conexão segura VPS TLS"
            } else {
                iconName = "wifi"
                foreground = .green
                bg = Color.green.opacity(0.15)
                label = "Conexão local"
            }
        }

        return Image(systemName: iconName)
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(foreground)
            .frame(width: 26, height: 26)
            .background(bg, in: Circle())
            .accessibilityLabel(label)
    }

    // MARK: - Prévia e Colagem da Área de Transferência

    private func clipboardAccentColor(for kind: KeyboardClipboardKind) -> Color {
        switch kind {
        case .image: return Color(red: 0xBF / 255.0, green: 0x5A / 255.0, blue: 0xF2 / 255.0)
        case .document: return .orange
        case .url: return .cyan
        case .text: return KeyboardPalette.insertAccent
        }
    }

    private func clipboardIconName(for item: KeyboardClipboardItem) -> String {
        if item.permissionRestricted {
            return "lock.doc.fill"
        }
        switch item.kind {
        case .image: return "photo.fill"
        case .document: return "doc.text.fill"
        case .url: return "link"
        case .text: return "doc.on.clipboard.fill"
        }
    }

    private func clipboardFeedbackPill(message: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: message.contains("✓") ? "checkmark.circle.fill" : "info.circle.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(message.contains("✓") ? Color.green : Color.cyan)
            Text(message)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            (message.contains("✓") ? Color.green : Color.cyan).opacity(0.16),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder((message.contains("✓") ? Color.green : Color.cyan).opacity(0.35), lineWidth: 0.7)
        )
        .accessibilityLabel(message)
    }

    private func clipboardCompactPill(for item: KeyboardClipboardItem) -> some View {
        let accent = clipboardAccentColor(for: item.kind)
        return HStack(spacing: 5) {
            if let thumbData = item.thumbnailData {
                ClipboardThumbnailView(
                    data: thumbData,
                    cacheKey: item.changeCount,
                    contentMode: .fill
                )
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6)
                )
            } else {
                Image(systemName: clipboardIconName(for: item))
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(accent)
            }

            Text(item.title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.white.opacity(0.92))
                .lineLimit(1)
                .truncationMode(.tail)

            Image(systemName: "chevron.down")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.white.opacity(0.45))
        }
        .padding(.leading, item.thumbnailData != nil ? 4 : 8)
        .padding(.trailing, 7)
        .padding(.vertical, item.thumbnailData != nil ? 3 : 5)
        .background(Color.white.opacity(0.10), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(accent.opacity(0.38), lineWidth: 0.75)
        )
        .contentShape(Capsule())
        .onTapGesture {
            haptics.keyTap()
            controller.toggleClipboardPreview()
        }
        .highPriorityGesture(
            LongPressGesture(minimumDuration: 0.32, maximumDistance: 24)
                .onEnded { _ in
                    haptics.actionTap()
                    if item.insertableText != nil {
                        _ = controller.insertClipboardText()
                    } else {
                        controller.toggleClipboardPreview()
                    }
                }
        )
        .accessibilityLabel("Prévia copiada: \(item.title). Toque para abrir ou segure para colar")
    }

    private func clipboardPreviewCard(for item: KeyboardClipboardItem) -> some View {
        let accent = clipboardAccentColor(for: item.kind)
        return HStack(spacing: 10) {
            if let thumbData = item.thumbnailData {
                ZStack(alignment: .bottomLeading) {
                    ClipboardThumbnailView(
                        data: thumbData,
                        cacheKey: item.changeCount,
                        contentMode: .fit
                    )
                    .frame(width: 62, height: 76)
                    .background(Color.black.opacity(0.32))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.7)
                    )

                    Text(item.typeBadge)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(accent.opacity(0.88), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .padding(3)
                }
                .frame(width: 62, height: 76)
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    if item.thumbnailData == nil {
                        HStack(spacing: 3) {
                            Image(systemName: clipboardIconName(for: item))
                                .font(.system(size: 9.5, weight: .bold))
                            Text(item.typeBadge)
                                .font(.system(size: 9, weight: .bold))
                        }
                        .foregroundStyle(accent)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(accent.opacity(0.18), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                    }

                    Text(item.thumbnailData != nil ? item.title : item.subtitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.95))
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer(minLength: 4)

                    Button {
                        haptics.keyTap()
                        controller.closeClipboardPreview()
                    } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white.opacity(0.75))
                            .frame(width: 22, height: 22)
                            .background(KeyboardPalette.controlCircle, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Recolher prévia")

                    Button {
                        haptics.keyTap()
                        controller.dismissClipboardPreview()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(.white.opacity(0.82))
                            .frame(width: 22, height: 22)
                            .background(KeyboardPalette.controlCircle, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dispensar item copiado")
                }
                .frame(height: 22)

                if controller.isExtractingClipboardOCR {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.cyan)
                        Text("Extraindo texto (OCR local)...")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.cyan.opacity(0.92))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 34, alignment: .leading)
                } else if item.thumbnailData != nil {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.subtitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                        Text(item.previewText)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, minHeight: 30, maxHeight: 34, alignment: .leading)
                } else {
                    Text(item.previewText)
                        .font(item.kind == .url ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(2)
                        .truncationMode(.tail)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .frame(minHeight: 32, maxHeight: 34, alignment: .leading)
                        .background(Color.black.opacity(0.24), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }

                let actionCount = (item.canRunOCR ? 1 : 0)
                    + (item.insertableText != nil ? 1 : 0)
                    + (item.requiresFieldPasteForAttachment ? 1 : 0)

                HStack(spacing: 6) {
                    if let feedback = controller.clipboardFeedbackMessage {
                        Text(feedback)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.cyan)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    } else if item.thumbnailData == nil && !item.permissionRestricted && actionCount <= 1 {
                        Text(item.insertableText != nil ? "Prévia exata do que será colado" : "Pronto para colar no campo")
                            .font(.system(size: 10))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 4)

                    if item.permissionRestricted {
                        Button {
                            haptics.actionTap()
                            controller.refreshClipboardIfNeeded(force: true)
                        } label: {
                            Label("Ler prévia", systemImage: "doc.on.clipboard")
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(KeyboardPalette.insertAccent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize(horizontal: true, vertical: false)
                    } else {
                        if item.canRunOCR {
                            Button {
                                haptics.actionTap()
                                controller.extractAndInsertClipboardImageText()
                            } label: {
                                Label(
                                    item.kind == .document ? "OCR pág. 1" : "Extrair texto",
                                    systemImage: "text.viewfinder"
                                )
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(.white.opacity(0.92))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(KeyboardPalette.controlCircle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                            .disabled(controller.isExtractingClipboardOCR)
                        }

                        if item.insertableText != nil {
                            Button {
                                haptics.actionTap()
                                _ = controller.insertClipboardText()
                            } label: {
                                Label(
                                    item.kind == .document ? "Colar texto" : "Colar",
                                    systemImage: "doc.on.clipboard.fill"
                                )
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(KeyboardPalette.insertAccent, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                        }

                        if item.requiresFieldPasteForAttachment {
                            let isPrimaryAttachment = (item.insertableText == nil)
                            Button {
                                haptics.actionTap()
                                controller.confirmAttachmentReadyForHostPaste()
                            } label: {
                                Label(
                                    item.kind == .image
                                        ? "Colar foto"
                                        : (isPrimaryAttachment ? "Colar arquivo" : "Anexo"),
                                    systemImage: item.kind == .image ? "photo.on.rectangle" : "paperclip"
                                )
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .foregroundStyle(.white)
                                .padding(.horizontal, isPrimaryAttachment ? 10 : 8)
                                .padding(.vertical, 4)
                                .background(
                                    isPrimaryAttachment ? KeyboardPalette.insertAccent : KeyboardPalette.controlCircle,
                                    in: Capsule()
                                )
                            }
                            .buttonStyle(.plain)
                            .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .frame(height: 22)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(height: 96)
        .background(
            KeyboardPalette.composerCard,
            in: RoundedRectangle(cornerRadius: 18, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(accent.opacity(0.26), lineWidth: 0.85)
        )
    }

    // MARK: - Ações da Barra Superior

    private func handleVoicePillTap() {
        if isUnpaired {
            haptics.keyTap()
            if let text = UIPasteboard.general.string {
                _ = controller.applyPairingString(text)
            }
            return
        }
        haptics.actionTap()
        controller.toggleDictation()
    }
}

/// Painel expandido de histórico aberto ao segurar o botão `Último`, com paginação infinita e visualização de detalhe.
private struct KeyboardHistoryPanelView: View {
    @Bindable var controller: KeyboardSessionController
    let haptics: KeyboardHapticEngine
    @State private var copiedBannerVisible = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()

    private static let dayMonthFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM"
        return formatter
    }()

    private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter
    }()

    var body: some View {
        VStack(spacing: 0) {
            if let item = controller.selectedHistoryItem {
                detailView(for: item)
            } else {
                listView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            KeyboardPalette.topBar,
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.8)
        )
    }

    private var listView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.cyan)
                Text("Histórico")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button {
                    haptics.keyTap()
                    controller.closeHistory()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 28, height: 28)
                        .background(KeyboardPalette.controlCircle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fechar histórico")
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            Divider()
                .overlay(Color.white.opacity(0.08))

            if controller.historyItems.isEmpty && !controller.isLoadingHistory {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 24))
                        .foregroundStyle(.white.opacity(0.35))
                    Text("Nenhuma transcrição no histórico ainda")
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.65))
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 0) {
                        ForEach(controller.historyItems) { item in
                            Button {
                                haptics.keyTap()
                                controller.selectHistoryItem(item)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(item.singleLinePreview)
                                        .font(.subheadline)
                                        .foregroundStyle(.white.opacity(0.92))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)

                                    Text(formatCompactTimestamp(item.timestampEpochSeconds))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.white.opacity(0.45))

                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.32))
                                }
                                .padding(.horizontal, 14)
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .onAppear {
                                controller.loadMoreHistoryIfNeeded(currentItem: item)
                            }

                            Divider()
                                .overlay(Color.white.opacity(0.06))
                                .padding(.leading, 14)
                        }

                        if controller.isLoadingHistory {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .tint(.cyan)
                                Text("Carregando mais...")
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.60))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                        } else if controller.hasMoreHistory {
                            Button {
                                haptics.keyTap()
                                controller.loadNextHistoryPage()
                            } label: {
                                Text("Carregar mais")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.cyan)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 12)
                            }
                            .buttonStyle(.plain)
                        } else if !controller.historyItems.isEmpty {
                            Text("Fim do histórico")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.38))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func detailView(for item: TranscriptionHistoryItem) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    haptics.keyTap()
                    copiedBannerVisible = false
                    controller.clearSelectedHistoryItem()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .bold))
                        Text("Voltar")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(.cyan)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)
                }
                .buttonStyle(.plain)

                Spacer()

                Text(formatDetailMetadata(item))
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)

                Button {
                    haptics.keyTap()
                    controller.closeHistory()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                        .frame(width: 28, height: 28)
                        .background(KeyboardPalette.controlCircle, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fechar histórico")
            }
            .padding(.horizontal, 12)
            .frame(height: 44)

            Divider()
                .overlay(Color.white.opacity(0.08))

            ScrollView(.vertical, showsIndicators: true) {
                Text(item.text)
                    .font(.body)
                    .foregroundStyle(.white.opacity(0.95))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .textSelection(.enabled)
            }

            Divider()
                .overlay(Color.white.opacity(0.08))

            HStack(spacing: 8) {
                Button {
                    haptics.keyTap()
                    UIPasteboard.general.string = item.text
                    copiedBannerVisible = true
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1200))
                        copiedBannerVisible = false
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: copiedBannerVisible ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .semibold))
                        Text(copiedBannerVisible ? "Copiado" : "Copiar")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(copiedBannerVisible ? .green : .white.opacity(0.90))
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(KeyboardPalette.controlCircle, in: Capsule())
                }
                .buttonStyle(.plain)

                Button {
                    haptics.actionTap()
                    controller.insertHistoryItem(item, submit: false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "text.insert")
                            .font(.system(size: 12, weight: .semibold))
                        Text("Colar")
                            .font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
                    .frame(height: 36)
                    .background(KeyboardPalette.insertAccent, in: Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(height: 52)
        }
    }

    private func formatCompactTimestamp(_ epochSeconds: Double) -> String {
        let date = Date(timeIntervalSince1970: epochSeconds)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) {
            return Self.timeFormatter.string(from: date)
        }
        if calendar.isDateInYesterday(date) {
            return "Ontem"
        }
        return Self.dayMonthFormatter.string(from: date)
    }

    private func formatDetailMetadata(_ item: TranscriptionHistoryItem) -> String {
        let date = Date(timeIntervalSince1970: item.timestampEpochSeconds)
        var parts = [Self.fullDateFormatter.string(from: date)]
        if let duration = item.durationSeconds, duration >= 0.1 {
            parts.append(String(format: "%.1fs", duration))
        }
        if let ms = item.processingMs, ms > 0 {
            parts.append("\(ms)ms")
        }
        return parts.joined(separator: " • ")
    }
}

/// Barras verticais de equalizador em tempo real estilo Claude em UIKit puro (`CALayer` + `CADisplayLink`)
/// para garantir rasterização imediata na extensão de teclado iOS 26 mesmo com áudio real ou silêncio.
struct KeyboardVoiceBarsView: UIViewRepresentable {
    func makeUIView(context: Context) -> VoiceEqualizerUIView {
        VoiceEqualizerUIView()
    }

    func updateUIView(_ uiView: VoiceEqualizerUIView, context: Context) {}
}

final class VoiceEqualizerUIView: UIView {
    private final class DisplayLinkTarget: NSObject {
        weak var owner: VoiceEqualizerUIView?
        init(owner: VoiceEqualizerUIView) {
            self.owner = owner
        }
        @objc func handleTick() {
            owner?.stepAnimationFrame()
        }
    }

    private let barCount = VoiceEqualizerLayout.defaultBarCount
    private var barLayers: [CALayer] = []
    private var history: [Float]
    private var smoothedLevel: Float = 0
    private var displayLink: CADisplayLink?
    private var displayLinkTarget: DisplayLinkTarget?

    override init(frame: CGRect) {
        self.history = Array(repeating: 0, count: barCount)
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false

        barLayers.reserveCapacity(barCount)
        for _ in 0..<barCount {
            let barLayer = CALayer()
            barLayer.backgroundColor = UIColor.white.cgColor
            barLayer.cornerRadius = 1.4
            layer.addSublayer(barLayer)
            barLayers.append(barLayer)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        stopDisplayLink()
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 28)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        renderBars()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startDisplayLink()
            renderBars()
        } else {
            stopDisplayLink()
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        history = Array(repeating: 0, count: barCount)
        smoothedLevel = 0
        let target = DisplayLinkTarget(owner: self)
        let link = CADisplayLink(target: target, selector: #selector(DisplayLinkTarget.handleTick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
        link.add(to: .main, forMode: .common)
        self.displayLinkTarget = target
        self.displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        displayLinkTarget = nil
    }

    private func stepAnimationFrame() {
        // Lê exclusivamente o canal binário de 16 bytes (pread, zero alocações e zero IPC em cfprefsd).
        let raw = SharedAudioLevelChannel.shared.readLevel()
        let next = VoiceRibbonDynamics.nextSmoothedLevel(rawLevel: raw, previous: smoothedLevel)
        smoothedLevel = next
        if history.count == barCount {
            history.removeFirst()
            history.append(next)
        }
        renderBars()
    }

    private func renderBars() {
        let profile = VoiceRibbonDynamics.smoothedProfile(history)
        let geometries = VoiceEqualizerLayout.bars(in: bounds.size, profile: profile, barCount: barCount)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for idx in barLayers.indices {
            if idx < geometries.count {
                let g = geometries[idx]
                barLayers[idx].isHidden = false
                barLayers[idx].frame = g.frame
                barLayers[idx].opacity = g.opacity
            } else {
                barLayers[idx].isHidden = true
            }
        }
        CATransaction.commit()
    }
}

/// Fiozinho luminoso azul-ciano abaixo da barra superior durante conexão/transcrição (`isBusy`).
/// Usa CoreAnimation puro (`CAGradientLayer`) para zero superfície Metal/Canvas e zero uso de CPU no teclado.
struct KeyboardLoadingHairlineView: UIViewRepresentable {
    var isActive: Bool = true

    func makeUIView(context: Context) -> LoadingHairlineUIView {
        LoadingHairlineUIView()
    }

    func updateUIView(_ uiView: LoadingHairlineUIView, context: Context) {
        uiView.setActive(isActive)
    }
}

final class LoadingHairlineUIView: UIView {
    private let trackLayer = CALayer()
    private let shimmerLayer = CAGradientLayer()
    private var isAnimating = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true

        trackLayer.backgroundColor = UIColor.cyan.withAlphaComponent(0.14).cgColor
        layer.addSublayer(trackLayer)

        shimmerLayer.colors = [
            UIColor.clear.cgColor,
            UIColor(red: 0.14, green: 0.80, blue: 1.0, alpha: 0.65).cgColor,
            UIColor.white.withAlphaComponent(0.95).cgColor,
            UIColor(red: 0.24, green: 0.56, blue: 1.0, alpha: 0.75).cgColor,
            UIColor.clear.cgColor,
        ]
        shimmerLayer.locations = [0.0, 0.25, 0.5, 0.78, 1.0]
        shimmerLayer.startPoint = CGPoint(x: 0, y: 0.5)
        shimmerLayer.endPoint = CGPoint(x: 1, y: 0.5)
        layer.addSublayer(shimmerLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let radius = bounds.height / 2
        layer.cornerRadius = radius
        trackLayer.frame = bounds
        trackLayer.cornerRadius = radius
        updateAnimationGeometry()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil && isAnimating {
            updateAnimationGeometry()
        } else {
            shimmerLayer.removeAllAnimations()
        }
    }

    func setActive(_ active: Bool) {
        guard isAnimating != active else { return }
        isAnimating = active
        if active {
            updateAnimationGeometry()
        } else {
            shimmerLayer.removeAllAnimations()
        }
    }

    private func updateAnimationGeometry() {
        shimmerLayer.removeAllAnimations()
        guard isAnimating, window != nil, bounds.width > 8, bounds.height > 0 else { return }
        let segW = max(48, bounds.width * 0.36)
        shimmerLayer.frame = CGRect(x: -segW, y: 0, width: segW, height: bounds.height)
        shimmerLayer.cornerRadius = bounds.height / 2
        if UIAccessibility.isReduceMotionEnabled {
            shimmerLayer.position = CGPoint(x: bounds.width / 2, y: bounds.height / 2)
            return
        }
        let anim = CABasicAnimation(keyPath: "position.x")
        anim.fromValue = -segW / 2
        anim.toValue = bounds.width + segW / 2
        anim.duration = 0.87
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        shimmerLayer.add(anim, forKey: "shimmer")
    }
}

/// Decodifica a miniatura compacta (<= 160px) da área de transferência uma única vez por `changeCount`.
private struct ClipboardThumbnailView: View {
    let data: Data
    let cacheKey: Int
    let contentMode: ContentMode

    @State private var decodedImage: UIImage?

    var body: some View {
        Group {
            if let image = decodedImage {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Color.white.opacity(0.06)
            }
        }
        .onAppear {
            if decodedImage == nil {
                decodedImage = UIImage(data: data)
            }
        }
        .onChange(of: cacheKey) { _, _ in
            decodedImage = UIImage(data: data)
        }
        .onChange(of: data) { _, newData in
            decodedImage = UIImage(data: newData)
        }
    }
}
