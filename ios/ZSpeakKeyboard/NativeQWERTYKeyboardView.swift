import UIKit

/// Motor de feedback tátil pré-aquecido para eliminar o atraso de instanciação do Taptic Engine por tecla.
@MainActor
public final class KeyboardHapticEngine {
    public var isEnabled: Bool = true

    private let keyTapImpact = UIImpactFeedbackGenerator(style: .rigid)
    private let mediumImpact = UIImpactFeedbackGenerator(style: .medium)
    private let notification = UINotificationFeedbackGenerator()

    public init() {}

    public func warmUp() {
        guard isEnabled else { return }
        keyTapImpact.prepare()
        mediumImpact.prepare()
    }

    public func keyTap() {
        guard isEnabled else { return }
        keyTapImpact.impactOccurred(intensity: 0.50)
        keyTapImpact.prepare()
    }

    public func actionTap() {
        guard isEnabled else { return }
        mediumImpact.impactOccurred(intensity: 0.85)
        mediumImpact.prepare()
    }

    public func success() {
        guard isEnabled else { return }
        notification.notificationOccurred(.success)
    }
}

/// Teclado QWERTY nativo em UIKit (zero SwiftUI por tecla) fiel ao iOS 26 Dark,
/// com suporte a dois polegares (key rollover), Zero Dead Zones, acentos PT-BR por toque longo e painel de emojis.
@MainActor
final class NativeQWERTYKeyboardView: UIView {
    private let needsInputModeSwitchKey: Bool
    private let haptics: KeyboardHapticEngine
    private let onInsertText: (String) -> Void
    private let onDeleteBackward: () -> Void
    private let onNextKeyboard: () -> Void

    private var layerMode: QWERTYKeyboardLayer = .letters
    private var shiftMachine = QWERTYShiftStateMachine()
    private var rolloverTracker = QWERTYRolloverTracker<ObjectIdentifier>()

    private var currentKeys: [QWERTYKeySpec] = []
    private var capViewsByID: [String: KeyCapView] = [:]
    private var previouslyHighlightedIDs: Set<String> = []

    private var backspaceTouchID: ObjectIdentifier?
    private var backspaceDelayTimer: Timer?
    private var backspaceRepeatTimer: Timer?

    private var accentTouchID: ObjectIdentifier?
    private var accentOriginKeyID: String?
    private var accentDelayTimer: Timer?
    private var isAccentPopupActive = false

    private var lastSpaceTapTime: TimeInterval = -.greatestFiniteMagnitude
    private var canDoubleSpacePeriod = false
    private var lastLatencyMs: Int?

    private let keyPreviewPopup = KeyPreviewPopupView()
    private let accentPopup = AccentPickerPopupView()
    private var emojiPickerView: EmojiPickerView?

    private func ensureEmojiPickerView() -> EmojiPickerView {
        if let existing = emojiPickerView {
            return existing
        }
        let picker = EmojiPickerView(
            onSelectEmoji: { [weak self] emoji in
                self?.haptics.keyTap()
                self?.canDoubleSpacePeriod = false
                self?.onInsertText(emoji)
            },
            onBackspace: { [weak self] in
                self?.haptics.keyTap()
                self?.onDeleteBackward()
            },
            onDismiss: { [weak self] in
                self?.haptics.keyTap()
                self?.dismissEmojiPicker()
            }
        )
        picker.isHidden = true
        addSubview(picker)
        emojiPickerView = picker
        return picker
    }

    init(
        needsInputModeSwitchKey: Bool,
        haptics: KeyboardHapticEngine,
        onInsertText: @escaping (String) -> Void,
        onDeleteBackward: @escaping () -> Void,
        onNextKeyboard: @escaping () -> Void
    ) {
        self.needsInputModeSwitchKey = needsInputModeSwitchKey
        self.haptics = haptics
        self.onInsertText = onInsertText
        self.onDeleteBackward = onDeleteBackward
        self.onNextKeyboard = onNextKeyboard
        super.init(frame: .zero)

        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        clipsToBounds = false

        keyPreviewPopup.isHidden = true
        addSubview(keyPreviewPopup)

        accentPopup.isHidden = true
        addSubview(accentPopup)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        emojiPickerView?.frame = bounds
        rebuildLayoutAndSyncViews()
    }

    func setLatencyMs(_ ms: Int?) {
        guard lastLatencyMs != ms else { return }
        lastLatencyMs = ms
        capViewsByID["r4-space"]?.setLatencyMs(ms)
    }

    func syncAutoCapitalization(contextBeforeCursor: String?) {
        guard layerMode == .letters else { return }
        shiftMachine.applyAutoCapitalization(contextBeforeCursor: contextBeforeCursor)
        updateLabelsOnly()
    }

    func dismissEmojiPicker() {
        emojiPickerView?.isHidden = true
        cancelPendingAccentTimerAndHidePopup()
        stopBackspaceRepeat()
    }

    // MARK: - Construção / Atualização Leve das Teclas

    private func rebuildLayoutAndSyncViews() {
        let specs = QWERTYLayoutEngine.keys(
            in: bounds.size,
            layer: layerMode,
            shiftState: shiftMachine.state,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        currentKeys = specs

        let activeIDs = Set(specs.map(\.id))
        for (id, cap) in capViewsByID where !activeIDs.contains(id) {
            cap.removeFromSuperview()
            capViewsByID.removeValue(forKey: id)
        }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for spec in specs {
            let cap: KeyCapView
            if let existing = capViewsByID[spec.id] {
                cap = existing
            } else {
                cap = KeyCapView()
                capViewsByID[spec.id] = cap
                insertSubview(cap, belowSubview: keyPreviewPopup)
            }
            cap.frame = spec.frame
            cap.apply(spec: spec, shiftState: shiftMachine.state)
            if spec.id == "r4-space" {
                cap.setLatencyMs(lastLatencyMs)
            } else {
                cap.setLatencyMs(nil)
            }
        }
        CATransaction.commit()
        bringSubviewToFront(keyPreviewPopup)
        bringSubviewToFront(accentPopup)
        if let emojiPickerView {
            bringSubviewToFront(emojiPickerView)
        }
        updatePressedHighlights()
    }

    private func updateLabelsOnly() {
        let specs = QWERTYLayoutEngine.keys(
            in: bounds.size,
            layer: layerMode,
            shiftState: shiftMachine.state,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
        if specs.count != currentKeys.count {
            rebuildLayoutAndSyncViews()
            return
        }
        currentKeys = specs
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for spec in specs {
            capViewsByID[spec.id]?.apply(spec: spec, shiftState: shiftMachine.state)
        }
        CATransaction.commit()
    }

    // MARK: - Eventos Touch de Baixa Latência

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard emojiPickerView?.isHidden ?? true, !currentKeys.isEmpty else { return }

        for touch in touches {
            let pt = touch.location(in: self)
            guard let key = QWERTYLayoutEngine.hitTestKey(at: pt, keys: currentKeys) else { continue }
            haptics.keyTap()

            if isAccentPopupActive || accentTouchID != nil {
                cancelPendingAccentTimerAndHidePopup()
            }

            let touchID = ObjectIdentifier(touch)
            let actions = rolloverTracker.beginTouch(touchID, key: key)
            for action in actions {
                performAction(action)
            }

            if key.action == .backspace {
                startBackspaceRepeat(for: touchID)
            } else {
                showPreviewIfLetter(for: key)
                scheduleAccentPickerIfNeeded(for: touchID, key: key)
            }
        }
        updatePressedHighlights()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesMoved(touches, with: event)
        guard emojiPickerView?.isHidden ?? true, !currentKeys.isEmpty else { return }

        for touch in touches {
            let touchID = ObjectIdentifier(touch)
            let pt = touch.location(in: self)

            if isAccentPopupActive && touchID == accentTouchID {
                if accentPopup.updateSelection(atX: pt.x) {
                    haptics.keyTap()
                }
                continue
            }

            if touchID == backspaceTouchID {
                if let backFrame = currentKeys.first(where: { $0.id == "r3-del" })?.frame,
                   !backFrame.insetBy(dx: -20, dy: -20).contains(pt) {
                    stopBackspaceRepeat()
                }
                continue
            }

            guard let key = QWERTYLayoutEngine.hitTestKey(at: pt, keys: currentKeys) else { continue }
            if touchID == accentTouchID, key.id != accentOriginKeyID {
                cancelPendingAccentTimerAndHidePopup()
            }
            if rolloverTracker.moveTouch(touchID, to: key) {
                showPreviewIfLetter(for: key)
                scheduleAccentPickerIfNeeded(for: touchID, key: key)
            }
        }
        updatePressedHighlights()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesEnded(touches, with: event)
        guard emojiPickerView?.isHidden ?? true else { return }

        for touch in touches {
            let touchID = ObjectIdentifier(touch)
            if touchID == backspaceTouchID {
                stopBackspaceRepeat()
            }
            if touchID == accentTouchID {
                if isAccentPopupActive {
                    let chosen = accentPopup.selectedVariant
                    cancelPendingAccentTimerAndHidePopup()
                    rolloverTracker.cancelTouch(touchID)
                    if let chosen {
                        performAction(.character(chosen))
                    }
                    continue
                }
                cancelPendingAccentTimerAndHidePopup()
            }
            if let action = rolloverTracker.endTouch(touchID) {
                performAction(action)
            }
        }
        updatePressedHighlights()
        hidePreviewIfNoActiveLetter()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesCancelled(touches, with: event)
        for touch in touches {
            let touchID = ObjectIdentifier(touch)
            if touchID == backspaceTouchID {
                stopBackspaceRepeat()
            }
            if touchID == accentTouchID {
                cancelPendingAccentTimerAndHidePopup()
            }
            rolloverTracker.cancelTouch(touchID)
        }
        updatePressedHighlights()
        hidePreviewIfNoActiveLetter()
    }

    private func performAction(_ action: QWERTYKeyAction) {
        switch action {
        case .character(let text):
            onInsertText(text)
            canDoubleSpacePeriod = text.first.map { $0.isLetter || $0.isNumber } ?? false
            lastSpaceTapTime = -.greatestFiniteMagnitude
            if shiftMachine.handleCharacterCommitted(isSymbols: layerMode != .letters) {
                updateLabelsOnly()
            }
        case .space:
            let now = CFAbsoluteTimeGetCurrent()
            if layerMode == .letters && canDoubleSpacePeriod && (now - lastSpaceTapTime) < 0.32 {
                onDeleteBackward()
                onInsertText(". ")
                canDoubleSpacePeriod = false
                lastSpaceTapTime = -.greatestFiniteMagnitude
                shiftMachine.applyAutoCapitalization(contextBeforeCursor: ". ")
                updateLabelsOnly()
            } else {
                onInsertText(" ")
                lastSpaceTapTime = now
            }
        case .returnKey:
            onInsertText("\n")
            canDoubleSpacePeriod = false
            lastSpaceTapTime = -.greatestFiniteMagnitude
            if layerMode == .letters {
                shiftMachine.applyAutoCapitalization(contextBeforeCursor: "\n")
                updateLabelsOnly()
            }
        case .backspace:
            onDeleteBackward()
            canDoubleSpacePeriod = false
        case .shift:
            shiftMachine.handleShiftTap(now: CFAbsoluteTimeGetCurrent())
            updateLabelsOnly()
        case .toggleSymbols:
            layerMode = (layerMode == .letters) ? .numbers : .letters
            rebuildLayoutAndSyncViews()
        case .toggleSecondarySymbols:
            layerMode = (layerMode == .numbers) ? .symbols : .numbers
            rebuildLayoutAndSyncViews()
        case .toggleEmoji:
            keyPreviewPopup.isHidden = true
            cancelPendingAccentTimerAndHidePopup()
            let picker = ensureEmojiPickerView()
            picker.frame = bounds
            picker.isHidden = false
            bringSubviewToFront(picker)
        case .nextKeyboard:
            onNextKeyboard()
        }
    }

    // MARK: - Acentos por Toque Longo

    private func scheduleAccentPickerIfNeeded(for touchID: ObjectIdentifier, key: QWERTYKeySpec) {
        accentDelayTimer?.invalidate()
        accentDelayTimer = nil
        accentTouchID = nil
        accentOriginKeyID = nil

        guard case .character(let text) = key.action else { return }
        let variants = QWERTYAccentCatalog.variants(for: text)
        guard !variants.isEmpty else { return }

        accentTouchID = touchID
        accentOriginKeyID = key.id
        accentDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.30, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.accentTouchID == touchID,
                      self.accentOriginKeyID == key.id else {
                    return
                }
                self.keyPreviewPopup.isHidden = true
                self.isAccentPopupActive = true
                self.accentPopup.show(variants: variants, above: key.frame, in: self.bounds)
                self.bringSubviewToFront(self.accentPopup)
                self.haptics.keyTap()
            }
        }
    }

    private func cancelPendingAccentTimerAndHidePopup() {
        accentDelayTimer?.invalidate()
        accentDelayTimer = nil
        accentTouchID = nil
        accentOriginKeyID = nil
        isAccentPopupActive = false
        accentPopup.isHidden = true
    }

    // MARK: - Repetição Contínua de Apagar

    private func startBackspaceRepeat(for touchID: ObjectIdentifier) {
        stopBackspaceRepeat()
        backspaceTouchID = touchID
        backspaceDelayTimer = Timer.scheduledTimer(withTimeInterval: 0.28, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.backspaceTouchID == touchID else { return }
                self.onDeleteBackward()
                self.haptics.keyTap()
                self.backspaceRepeatTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.backspaceTouchID == touchID else { return }
                        self.onDeleteBackward()
                        self.haptics.keyTap()
                    }
                }
            }
        }
    }

    private func stopBackspaceRepeat() {
        backspaceTouchID = nil
        backspaceDelayTimer?.invalidate()
        backspaceDelayTimer = nil
        backspaceRepeatTimer?.invalidate()
        backspaceRepeatTimer = nil
    }

    // MARK: - Feedback Visual Instantâneo

    private func updatePressedHighlights() {
        let highlighted = rolloverTracker.highlightedKeyIDs
        let changed = previouslyHighlightedIDs.symmetricDifference(highlighted)
        guard !changed.isEmpty else { return }
        previouslyHighlightedIDs = highlighted

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for id in changed {
            capViewsByID[id]?.setHighlighted(highlighted.contains(id))
        }
        CATransaction.commit()
    }

    private func showPreviewIfLetter(for key: QWERTYKeySpec) {
        guard !isAccentPopupActive, key.style == .letter, case .character(let text) = key.action else {
            keyPreviewPopup.isHidden = true
            return
        }
        keyPreviewPopup.show(text: text, above: key.frame, in: bounds)
    }

    private func hidePreviewIfNoActiveLetter() {
        if rolloverTracker.highlightedKeyIDs.isEmpty {
            keyPreviewPopup.isHidden = true
        }
    }
}

// MARK: - Subviews Leves de Tecla (Estética Nativa iOS 26 Dark)

private final class KeyCapView: UIView {
    private static let letterColor = UIColor(red: 0x46 / 255.0, green: 0x46 / 255.0, blue: 0x49 / 255.0, alpha: 1)
    private static let modifierColor = UIColor(red: 0x33 / 255.0, green: 0x33 / 255.0, blue: 0x36 / 255.0, alpha: 1)
    private static let returnColor = UIColor(red: 0x33 / 255.0, green: 0x33 / 255.0, blue: 0x36 / 255.0, alpha: 1)
    private static let shiftOnceColor = UIColor(red: 0x5A / 255.0, green: 0x5A / 255.0, blue: 0x5E / 255.0, alpha: 1)
    private static let capsLockColor = UIColor.white
    private static let darkInkColor = UIColor(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0, alpha: 1)
    private static let highlightOverlayColor = UIColor.white.withAlphaComponent(0.20)
    private static let bottomBevelColor = UIColor.black.withAlphaComponent(0.35)
    private static let topEdgeColor = UIColor.white.withAlphaComponent(0.08)

    private let backgroundLayer = CALayer()
    private let bevelLayer = CALayer()
    private let highlightLayer = CALayer()
    private let titleLabel = UILabel()
    private let iconView = UIImageView()
    private let latencyLabel = UILabel()
    private var titleVerticalOffset: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false

        backgroundLayer.cornerRadius = 8.5
        backgroundLayer.cornerCurve = .continuous
        backgroundLayer.borderWidth = 0.5
        backgroundLayer.borderColor = Self.topEdgeColor.cgColor
        layer.addSublayer(backgroundLayer)

        bevelLayer.backgroundColor = Self.bottomBevelColor.cgColor
        bevelLayer.cornerRadius = 8.5
        bevelLayer.cornerCurve = .continuous
        backgroundLayer.addSublayer(bevelLayer)

        highlightLayer.backgroundColor = Self.highlightOverlayColor.cgColor
        highlightLayer.cornerRadius = 8.5
        highlightLayer.cornerCurve = .continuous
        highlightLayer.isHidden = true
        backgroundLayer.addSublayer(highlightLayer)

        titleLabel.textAlignment = .center
        titleLabel.textColor = .white
        addSubview(titleLabel)

        iconView.contentMode = .scaleAspectFit
        iconView.tintColor = .white
        addSubview(iconView)

        latencyLabel.font = .monospacedSystemFont(ofSize: 9, weight: .medium)
        latencyLabel.textColor = UIColor.white.withAlphaComponent(0.38)
        latencyLabel.textAlignment = .right
        latencyLabel.isHidden = true
        addSubview(latencyLabel)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        backgroundLayer.frame = bounds
        bevelLayer.frame = CGRect(x: 0, y: max(0, bounds.height - 1.0), width: bounds.width, height: 1.0)
        highlightLayer.frame = bounds
        CATransaction.commit()

        titleLabel.frame = bounds.offsetBy(dx: 0, dy: titleVerticalOffset)
        iconView.frame = CGRect(x: (bounds.width - 20) / 2, y: (bounds.height - 20) / 2, width: 20, height: 20)
        latencyLabel.frame = CGRect(x: 8, y: max(0, bounds.height - 14), width: max(0, bounds.width - 14), height: 11)
    }

    func apply(spec: QWERTYKeySpec, shiftState: QWERTYShiftState) {
        var iconTint = UIColor.white
        if spec.action == .shift {
            switch shiftState {
            case .off:
                backgroundLayer.backgroundColor = Self.modifierColor.cgColor
            case .once:
                backgroundLayer.backgroundColor = Self.shiftOnceColor.cgColor
            case .capsLock:
                backgroundLayer.backgroundColor = Self.capsLockColor.cgColor
                iconTint = Self.darkInkColor
            }
        } else {
            switch spec.style {
            case .letter: backgroundLayer.backgroundColor = Self.letterColor.cgColor
            case .modifier: backgroundLayer.backgroundColor = Self.modifierColor.cgColor
            case .returnKey: backgroundLayer.backgroundColor = Self.returnColor.cgColor
            }
        }

        if let symbolName = spec.symbolName {
            titleLabel.isHidden = true
            iconView.isHidden = false
            let weight: UIImage.SymbolWeight = (spec.action == .shift || spec.action == .returnKey) ? .medium : .regular
            let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: weight)
            iconView.image = UIImage(systemName: symbolName, withConfiguration: cfg)
            iconView.tintColor = iconTint
        } else {
            iconView.isHidden = true
            titleLabel.isHidden = false
            titleLabel.text = spec.label
            let metrics = QWERTYKeyTypographyLayout.styleMetrics(for: spec, shiftState: shiftState)
            let font = UIFont.systemFont(ofSize: metrics.fontSize, weight: .regular)
            titleLabel.font = font
            titleLabel.textColor = .white
            titleVerticalOffset = QWERTYKeyTypographyLayout.verticalOffset(
                isLowercaseLetter: metrics.isLowercaseLetter,
                capHeight: font.capHeight,
                xHeight: font.xHeight
            )
            // Atualiza o frame imediatamente: `updateLabelsOnly()` alterna Shift sem chamar `layoutSubviews()`.
            titleLabel.frame = bounds.offsetBy(dx: 0, dy: titleVerticalOffset)
        }
    }

    func setLatencyMs(_ ms: Int?) {
        if let ms, ms > 0 {
            latencyLabel.text = "\(ms) ms"
            latencyLabel.isHidden = false
        } else {
            latencyLabel.text = nil
            latencyLabel.isHidden = true
        }
    }

    func setHighlighted(_ highlighted: Bool) {
        highlightLayer.isHidden = !highlighted
    }
}

private final class KeyPreviewPopupView: UIView {
    private let label = UILabel()
    private var labelVerticalOffset: CGFloat = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor(red: 0x56 / 255.0, green: 0x56 / 255.0, blue: 0x5A / 255.0, alpha: 1)
        layer.cornerRadius = 10
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.6
        layer.borderColor = UIColor.white.withAlphaComponent(0.16).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.42
        layer.shadowRadius = 6
        layer.shadowOffset = CGSize(width: 0, height: 3)

        label.font = .systemFont(ofSize: 28, weight: .regular)
        label.textColor = .white
        label.textAlignment = .center
        addSubview(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.offsetBy(dx: 0, dy: labelVerticalOffset)
    }

    func show(text: String, above keyFrame: CGRect, in containerBounds: CGRect) {
        label.text = text
        let isLower = text.count == 1 && (text.first.map { $0.isLetter && $0.isLowercase } ?? false)
        let font = label.font ?? UIFont.systemFont(ofSize: 28, weight: .regular)
        labelVerticalOffset = QWERTYKeyTypographyLayout.verticalOffset(
            isLowercaseLetter: isLower,
            capHeight: font.capHeight,
            xHeight: font.xHeight
        )
        let popupWidth = max(keyFrame.width + 14, 46)
        let popupHeight: CGFloat = 52
        let rawX = keyFrame.midX - popupWidth / 2
        let clampedX = min(max(0, rawX), max(0, containerBounds.width - popupWidth))
        let y = keyFrame.minY - popupHeight - 4
        frame = CGRect(x: clampedX, y: y, width: popupWidth, height: popupHeight)
        label.frame = bounds.offsetBy(dx: 0, dy: labelVerticalOffset)
        isHidden = false
    }
}

private final class AccentPickerPopupView: UIView {
    private var variants: [String] = []
    private var itemLabels: [UILabel] = []
    private var itemWidth: CGFloat = 34
    private let itemHeight: CGFloat = 46
    private let horizontalPadding: CGFloat = 6
    private var selectedIndex: Int = 0

    var selectedVariant: String? {
        guard variants.indices.contains(selectedIndex) else { return nil }
        return variants[selectedIndex]
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor(red: 0x3C / 255.0, green: 0x3C / 255.0, blue: 0x40 / 255.0, alpha: 1)
        layer.cornerRadius = 11
        layer.cornerCurve = .continuous
        layer.borderWidth = 0.7
        layer.borderColor = UIColor.white.withAlphaComponent(0.18).cgColor
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.48
        layer.shadowRadius = 10
        layer.shadowOffset = CGSize(width: 0, height: 4)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    func show(variants: [String], above keyFrame: CGRect, in containerBounds: CGRect) {
        self.variants = variants
        self.selectedIndex = 0

        for label in itemLabels {
            label.removeFromSuperview()
        }
        itemLabels.removeAll()

        itemWidth = max(32, min(38, keyFrame.width + 4))
        let totalWidth = horizontalPadding * 2 + CGFloat(variants.count) * itemWidth
        let totalHeight = itemHeight + 8

        let rawX = keyFrame.midX - totalWidth / 2
        let clampedX = min(max(2, rawX), max(2, containerBounds.width - totalWidth - 2))
        let y = keyFrame.minY - totalHeight - 6
        frame = CGRect(x: clampedX, y: y, width: totalWidth, height: totalHeight)

        let accentFont = UIFont.systemFont(ofSize: 22, weight: .regular)
        for (idx, char) in variants.enumerated() {
            let isLower = char.count == 1 && (char.first.map { $0.isLetter && $0.isLowercase } ?? false)
            let yOffset = QWERTYKeyTypographyLayout.verticalOffset(
                isLowercaseLetter: isLower,
                capHeight: accentFont.capHeight,
                xHeight: accentFont.xHeight
            )
            // Mantém o fundo da seleção centralizado na caixa (y: 4) e eleva apenas o glifo minúsculo via baselineOffset.
            let lbl = UILabel(
                frame: CGRect(
                    x: horizontalPadding + CGFloat(idx) * itemWidth,
                    y: 4,
                    width: itemWidth,
                    height: itemHeight
                )
            )
            lbl.textAlignment = .center
            lbl.font = accentFont
            if yOffset != 0 {
                lbl.attributedText = NSAttributedString(
                    string: char,
                    attributes: [
                        .font: accentFont,
                        .baselineOffset: -yOffset,
                    ]
                )
            } else {
                lbl.text = char
            }
            lbl.layer.cornerRadius = 7
            lbl.layer.cornerCurve = .continuous
            lbl.layer.masksToBounds = true
            addSubview(lbl)
            itemLabels.append(lbl)
        }

        applySelectionHighlight()
        isHidden = false
    }

    @discardableResult
    func updateSelection(atX containerX: CGFloat) -> Bool {
        guard !variants.isEmpty else { return false }
        let localX = containerX - frame.minX - horizontalPadding
        let rawIndex = Int(floor(localX / itemWidth))
        let clamped = min(max(0, rawIndex), variants.count - 1)
        guard clamped != selectedIndex else { return false }
        selectedIndex = clamped
        applySelectionHighlight()
        return true
    }

    private func applySelectionHighlight() {
        let activeBg = UIColor(red: 0x0A / 255.0, green: 0x84 / 255.0, blue: 0xFF / 255.0, alpha: 1)
        for (idx, lbl) in itemLabels.enumerated() {
            if idx == selectedIndex {
                lbl.backgroundColor = activeBg
                lbl.textColor = .white
            } else {
                lbl.backgroundColor = .clear
                lbl.textColor = UIColor.white.withAlphaComponent(0.92)
            }
        }
    }
}

private final class EmojiPickerView: UIView {
    private static let emojis: [String] = [
        "😀", "😃", "😄", "😁", "😅", "😂", "🤣", "😊",
        "😇", "🙂", "😉", "😍", "🥰", "😘", "😋", "😜",
        "🤪", "🤨", "🧐", "🤓", "😎", "🥳", "🤩", "😔",
        "😢", "😭", "😤", "😡", "🤯", "😳", "🥺", "🤔",
        "🤫", "🤭", "🫠", "🫡", "😴", "🤮", "🤧", "😷",
        "👍", "👎", "👏", "🙌", "🤝", "🙏", "💪", "✌️",
        "🤞", "👌", "🫶", "❤️", "🧡", "💛", "💚", "💙",
        "💜", "🖤", "🤍", "🔥", "✨", "⭐", "⚡", "🎉",
        "🚀", "💡", "⚠️", "✅", "❌", "📌", "💬", "👀",
    ]

    private let onSelectEmoji: (String) -> Void
    private let onBackspace: () -> Void
    private let onDismiss: () -> Void

    private let scrollView = UIScrollView()
    private let gridContainer = UIView()
    private let bottomBar = UIView()
    private let abcButton = UIButton(type: .system)
    private let backspaceButton = UIButton(type: .system)
    private var emojiButtons: [UIButton] = []

    init(
        onSelectEmoji: @escaping (String) -> Void,
        onBackspace: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.onSelectEmoji = onSelectEmoji
        self.onBackspace = onBackspace
        self.onDismiss = onDismiss
        super.init(frame: .zero)

        backgroundColor = UIColor(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0, alpha: 1)

        scrollView.showsVerticalScrollIndicator = true
        addSubview(scrollView)
        scrollView.addSubview(gridContainer)

        for (idx, emoji) in Self.emojis.enumerated() {
            let btn = UIButton(type: .system)
            btn.tag = idx
            btn.setTitle(emoji, for: .normal)
            btn.titleLabel?.font = .systemFont(ofSize: 27)
            btn.addTarget(self, action: #selector(handleEmojiTap(_:)), for: .touchUpInside)
            gridContainer.addSubview(btn)
            emojiButtons.append(btn)
        }

        addSubview(bottomBar)

        abcButton.setTitle("ABC", for: .normal)
        abcButton.setTitleColor(.white, for: .normal)
        abcButton.titleLabel?.font = .systemFont(ofSize: 16, weight: .regular)
        abcButton.backgroundColor = UIColor(red: 0x33 / 255.0, green: 0x33 / 255.0, blue: 0x36 / 255.0, alpha: 1)
        abcButton.layer.cornerRadius = 8.5
        abcButton.layer.cornerCurve = .continuous
        abcButton.addTarget(self, action: #selector(handleDismissTap), for: .touchUpInside)
        bottomBar.addSubview(abcButton)

        let cfg = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
        backspaceButton.setImage(UIImage(systemName: "delete.left", withConfiguration: cfg), for: .normal)
        backspaceButton.tintColor = .white
        backspaceButton.backgroundColor = UIColor(red: 0x33 / 255.0, green: 0x33 / 255.0, blue: 0x36 / 255.0, alpha: 1)
        backspaceButton.layer.cornerRadius = 8.5
        backspaceButton.layer.cornerCurve = .continuous
        backspaceButton.addTarget(self, action: #selector(handleBackspaceTap), for: .touchUpInside)
        bottomBar.addSubview(backspaceButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) não suportado")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let barHeight: CGFloat = 44
        let scrollHeight = max(0, bounds.height - barHeight - 6)
        scrollView.frame = CGRect(x: 0, y: 0, width: bounds.width, height: scrollHeight)
        bottomBar.frame = CGRect(x: 0, y: scrollHeight + 6, width: bounds.width, height: barHeight)

        abcButton.frame = CGRect(x: 0, y: 0, width: 64, height: barHeight)
        backspaceButton.frame = CGRect(x: max(0, bounds.width - 54), y: 0, width: 54, height: barHeight)

        let columns = 8
        let cellW = bounds.width / CGFloat(columns)
        let cellH: CGFloat = 42
        for (idx, btn) in emojiButtons.enumerated() {
            let row = idx / columns
            let col = idx % columns
            btn.frame = CGRect(
                x: CGFloat(col) * cellW,
                y: CGFloat(row) * cellH,
                width: cellW,
                height: cellH
            )
        }
        let rows = (emojiButtons.count + columns - 1) / columns
        let contentHeight = CGFloat(rows) * cellH
        gridContainer.frame = CGRect(x: 0, y: 0, width: bounds.width, height: contentHeight)
        scrollView.contentSize = CGSize(width: bounds.width, height: contentHeight)
    }

    @objc private func handleEmojiTap(_ sender: UIButton) {
        guard Self.emojis.indices.contains(sender.tag) else { return }
        onSelectEmoji(Self.emojis[sender.tag])
    }

    @objc private func handleBackspaceTap() {
        onBackspace()
    }

    @objc private func handleDismissTap() {
        onDismiss()
    }
}
