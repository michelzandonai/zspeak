import SwiftUI
import UIKit

/// InputViewController do teclado customizado zspeak:
/// barra superior reativa em SwiftUI + matriz QWERTY 100% UIKit a 120 Hz com háptico pré-aquecido.
final class KeyboardViewController: UIInputViewController {
    private let haptics = KeyboardHapticEngine()
    private var controller: KeyboardSessionController!
    private var topBarHost: UIHostingController<KeyboardTopBarView>?
    private var qwertyView: NativeQWERTYKeyboardView?
    private var containerHeightConstraint: NSLayoutConstraint?
    private var topBarHeightConstraint: NSLayoutConstraint?
    private var topBarBottomConstraint: NSLayoutConstraint?
    private var qwertyConstraints: [NSLayoutConstraint] = []
    private var currentHeightMode: KeyboardHeightMode = .compact
    private var insertionBuffer: KeyboardTextInsertionBuffer!

    override func viewDidLoad() {
        super.viewDidLoad()
        PairingConfigStore.sharedUserDefaults().set(UIDevice.current.name, forKey: "zspeak.remote.deviceName")
        view.backgroundColor = UIColor(red: 0x1C / 255.0, green: 0x1C / 255.0, blue: 0x1E / 255.0, alpha: 1)

        insertionBuffer = KeyboardTextInsertionBuffer(
            deliverText: { [weak self] text in
                guard let self else { return }
                self.textDocumentProxy.insertText(text)
                self.qwertyView?.syncAutoCapitalization(contextBeforeCursor: self.textDocumentProxy.documentContextBeforeInput)
            },
            contextBeforeCursor: { [weak self] in
                self?.textDocumentProxy.documentContextBeforeInput
            },
            hasWindow: { [weak self] in
                self?.view.window != nil
            }
        )

        controller = KeyboardSessionController(
            clipboardReader: SystemKeyboardClipboardReader(),
            onInsertText: { [weak self] text in
                self?.insertionBuffer.enqueueOrInsert(text)
            },
            onInsertTextDeferred: { [weak self] text, onDelivered in
                self?.insertionBuffer.enqueueOrInsert(text, onDelivered: onDelivered)
            },
            onSubmitInput: {},
            onOpenURL: { [weak self] url in
                self?.openCompanionApp(url: url)
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
            },
            contextBeforeCursor: { [weak self] in
                self?.textDocumentProxy.documentContextBeforeInput
            },
            documentIdentifier: { [weak self] in self?.textDocumentProxy.documentIdentifier },
            isKeyboardVisible: { [weak self] in
                self?.insertionBuffer.isKeyboardVisible == true
            }
        )
        controller.setOpenAccess(hasFullAccess)
        haptics.isEnabled = controller.hapticEnabled

        let topBar = KeyboardTopBarView(
            controller: controller,
            haptics: haptics,
            onOpenSettings: { [weak self] in
                if let url = URL(string: "zspeak://settings") {
                    self?.openCompanionApp(url: url)
                }
            },
            onLatencyChanged: { [weak self] ms in
                self?.qwertyView?.setLatencyMs(ms)
            },
            onHapticsChanged: { [weak self] enabled in
                self?.haptics.isEnabled = enabled
                if enabled {
                    self?.haptics.warmUp()
                }
            },
            onHeightModeChanged: { [weak self] mode in
                self?.updateHeightMode(mode)
            }
        )

        let host = UIHostingController(rootView: topBar)
        host.safeAreaRegions = []
        host.sizingOptions = []
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .clear
        addChild(host)
        view.addSubview(host.view)

        let qwerty = NativeQWERTYKeyboardView(
            needsInputModeSwitchKey: needsInputModeSwitchKey,
            haptics: haptics,
            onInsertText: { [weak self] text in
                self?.textDocumentProxy.insertText(text)
                self?.controller.notifyManualEdit()
            },
            onDeleteBackward: { [weak self] in
                self?.textDocumentProxy.deleteBackward()
                self?.controller.notifyManualEdit()
            },
            onNextKeyboard: { [weak self] in
                self?.advanceToNextInputMode()
            }
        )
        qwerty.translatesAutoresizingMaskIntoConstraints = false
        qwerty.setLatencyMs(controller.lastLatencyMs)
        view.addSubview(qwerty)
        self.qwertyView = qwerty

        let heightConstraint = view.heightAnchor.constraint(equalToConstant: 279)
        heightConstraint.priority = .defaultHigh
        let barHeight = host.view.heightAnchor.constraint(equalToConstant: 46)
        let barBottom = host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6)
        let keyboardConstraints = [
            qwerty.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            qwerty.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            qwerty.topAnchor.constraint(equalTo: host.view.bottomAnchor, constant: 8),
            qwerty.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
        ]
        self.containerHeightConstraint = heightConstraint
        self.topBarHeightConstraint = barHeight
        self.topBarBottomConstraint = barBottom
        self.qwertyConstraints = keyboardConstraints

        NSLayoutConstraint.activate([
            heightConstraint,
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            host.view.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
            barHeight,
        ] + keyboardConstraints)

        host.didMove(toParent: self)
        topBarHost = host
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        insertionBuffer.markViewWillAppear()
        controller.setOpenAccess(hasFullAccess)
        controller.onAppear()
        haptics.isEnabled = controller.hapticEnabled
        haptics.warmUp()
        qwertyView?.setLatencyMs(controller.lastLatencyMs)
        qwertyView?.syncAutoCapitalization(contextBeforeCursor: textDocumentProxy.documentContextBeforeInput)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        insertionBuffer.markViewDidAppear(flushDelaySeconds: 0.04)
    }

    override func textDidChange(_ textInput: (any UITextInput)?) {
        super.textDidChange(textInput)
        insertionBuffer.markTextDidChange(flushDelaySeconds: 0.01)
        qwertyView?.syncAutoCapitalization(contextBeforeCursor: textDocumentProxy.documentContextBeforeInput)
        if controller.state == .idle {
            controller.refreshClipboardIfNeeded()
        }
    }

    override func selectionDidChange(_ textInput: (any UITextInput)?) {
        super.selectionDidChange(textInput)
        if controller.state == .idle {
            controller.refreshClipboardIfNeeded()
        }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        qwertyView?.dismissEmojiPicker()
        controller?.handleMemoryWarning()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        insertionBuffer.markViewWillDisappear()
        qwertyView?.dismissEmojiPicker()
        controller.handleKeyboardDisappear()
    }

    private func updateHeightMode(_ mode: KeyboardHeightMode) {
        guard currentHeightMode != mode else { return }
        currentHeightMode = mode
        // Aplica alteração de constraints fora da transação síncrona do SwiftUI (onChange/onAppear)
        // para evitar layout reentrante em _UIHostingView dentro do UIInputViewController.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentHeightMode == mode else { return }
            UIView.performWithoutAnimation {
                switch mode {
                case .compact:
                    self.topBarBottomConstraint?.isActive = false
                    self.topBarHeightConstraint?.constant = 46
                    self.topBarHeightConstraint?.isActive = true
                    NSLayoutConstraint.activate(self.qwertyConstraints)
                    self.qwertyView?.isHidden = false
                    self.containerHeightConstraint?.constant = 279
                case .composer:
                    self.topBarBottomConstraint?.isActive = false
                    self.topBarHeightConstraint?.constant = 104
                    self.topBarHeightConstraint?.isActive = true
                    NSLayoutConstraint.activate(self.qwertyConstraints)
                    self.qwertyView?.isHidden = false
                    self.containerHeightConstraint?.constant = 337
                case .history:
                    let screenHeight = self.view.window?.windowScene?.screen.bounds.height ?? 852
                    let targetHeight = min(620, max(440, floor(screenHeight * 0.72)))
                    self.qwertyView?.isHidden = true
                    NSLayoutConstraint.deactivate(self.qwertyConstraints)
                    self.topBarHeightConstraint?.isActive = false
                    self.topBarBottomConstraint?.isActive = true
                    self.containerHeightConstraint?.constant = targetHeight
                }
                self.view.setNeedsLayout()
                self.view.layoutIfNeeded()
                self.inputView?.invalidateIntrinsicContentSize()
            }
        }
    }

    /// Abre o App Companheiro iOS quando a sessão em background ainda não foi ativada.
    private func openCompanionApp(url: URL) {
        var responder: UIResponder? = self
        while let current = responder {
            if let application = current as? UIApplication {
                application.open(url, options: [:]) { [weak self] opened in
                    if !opened {
                        self?.extensionContext?.open(url, completionHandler: nil)
                    }
                }
                return
            }
            responder = current.next
        }
        extensionContext?.open(url, completionHandler: nil)
    }
}
