import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import os.log

private let selectedTextLogger = Logger(subsystem: "com.zspeak", category: "SelectedTextReader")

struct SelectedTextSelection {
    let text: String
    let bounds: NSRect?
}

enum SelectedTextReadError: LocalizedError, Equatable {
    case accessibilityNotGranted
    case noFocusedApplication
    case noSelection

    var errorDescription: String? {
        switch self {
        case .accessibilityNotGranted:
            return "Permissão de Acessibilidade necessária para ler a seleção."
        case .noFocusedApplication:
            return "Nenhum app em foco para ler a seleção."
        case .noSelection:
            return "Nenhum texto selecionado."
        }
    }
}

@MainActor
protocol SelectedTextReading {
    func readSelectedText(
        preferSavedFocusedApp: Bool,
        allowClipboardFallback: Bool
    ) async throws -> SelectedTextSelection
}

extension SelectedTextReading {
    func readSelectedText() async throws -> SelectedTextSelection {
        try await readSelectedText(preferSavedFocusedApp: true, allowClipboardFallback: true)
    }

    func readSelectedText(preferSavedFocusedApp: Bool) async throws -> SelectedTextSelection {
        try await readSelectedText(
            preferSavedFocusedApp: preferSavedFocusedApp,
            allowClipboardFallback: true
        )
    }
}

@MainActor
struct SelectedTextReader: SelectedTextReading {
    static let axMessagingTimeout: Float = 0.15

    static func axElement(from value: CFTypeRef?) -> AXUIElement? {
        guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    func readSelectedText(
        preferSavedFocusedApp: Bool = true,
        allowClipboardFallback: Bool = true
    ) async throws -> SelectedTextSelection {
        guard AXIsProcessTrusted() else {
            throw SelectedTextReadError.accessibilityNotGranted
        }

        let selectedApp = preferSavedFocusedApp
            ? TextInserter.previousApp ?? NSWorkspace.shared.frontmostApplication
            : NSWorkspace.shared.frontmostApplication

        guard let app = selectedApp else {
            throw SelectedTextReadError.noFocusedApplication
        }

        if let selection = readViaAccessibility(from: app) {
            return selection
        }

        guard allowClipboardFallback else {
            throw SelectedTextReadError.noSelection
        }

        if let selection = await readViaClipboardFallback() {
            return selection
        }

        throw SelectedTextReadError.noSelection
    }

    private func readViaAccessibility(from app: NSRunningApplication) -> SelectedTextSelection? {
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeout)
        let element = focusedElement(in: appElement) ?? focusedSystemElement()
        guard let element else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.axMessagingTimeout)

        guard let text = stringAttribute(kAXSelectedTextAttribute, from: element)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            return nil
        }

        return SelectedTextSelection(
            text: text,
            bounds: selectedTextBounds(in: element)
        )
    }

    private func focusedElement(in appElement: AXUIElement) -> AXUIElement? {
        AXUIElementSetMessagingTimeout(appElement, Self.axMessagingTimeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedUIElementAttribute as CFString,
            &value
        )
        guard error == .success, let element = Self.axElement(from: value) else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.axMessagingTimeout)
        return element
    }

    private func focusedSystemElement() -> AXUIElement? {
        let systemElement = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(systemElement, Self.axMessagingTimeout)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(
            systemElement,
            kAXFocusedUIElementAttribute as CFString,
            &value
        )
        guard error == .success, let element = Self.axElement(from: value) else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.axMessagingTimeout)
        return element
    }

    private func stringAttribute(_ attribute: String, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard error == .success else { return nil }
        return value as? String
    }

    private func selectedTextBounds(in element: AXUIElement) -> NSRect? {
        var rangeValue: CFTypeRef?
        let rangeError = AXUIElementCopyAttributeValue(
            element,
            kAXSelectedTextRangeAttribute as CFString,
            &rangeValue
        )
        guard rangeError == .success,
              let rangeValue,
              CFGetTypeID(rangeValue) == AXValueGetTypeID()
        else {
            return nil
        }

        let rangeAXValue = unsafeDowncast(rangeValue, to: AXValue.self)
        guard
              AXValueGetType(rangeAXValue) == .cfRange
        else {
            return nil
        }

        var selectedRange = CFRange()
        guard AXValueGetValue(rangeAXValue, .cfRange, &selectedRange),
              selectedRange.length > 0,
              let rangeParameter = AXValueCreate(.cfRange, &selectedRange)
        else {
            return nil
        }

        var boundsValue: CFTypeRef?
        let boundsError = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeParameter,
            &boundsValue
        )
        guard boundsError == .success,
              let boundsValue,
              CFGetTypeID(boundsValue) == AXValueGetTypeID()
        else {
            return nil
        }

        let boundsAXValue = unsafeDowncast(boundsValue, to: AXValue.self)
        guard
              AXValueGetType(boundsAXValue) == .cgRect
        else {
            return nil
        }

        var cgRect = CGRect.zero
        guard AXValueGetValue(boundsAXValue, .cgRect, &cgRect),
              !cgRect.isNull,
              !cgRect.isEmpty
        else {
            return nil
        }

        return AccessibilityCoordinateConverter.appKitRect(fromAccessibilityRect: cgRect)
    }

    /// Fallback via Cmd+C unificado com `ClipboardSnapshot`: aguarda qualquer restore
    /// pendente do `TextInserter` antes de fotografar o clipboard do usuário e só
    /// restaura se o `changeCount` não tiver sido alterado por outra operação.
    private func readViaClipboardFallback() async -> SelectedTextSelection? {
        await TextInserter.awaitPendingClipboardRestore()

        let pasteboard = NSPasteboard.general
        let snapshot = ClipboardSnapshot.capture(from: pasteboard)
        // Não limpa nem sobrescreve um item pesado/incompleto (ex.: imagem, PDF, vídeo).
        guard !snapshot.wasSkipped else {
            return nil
        }

        pasteboard.clearContents()
        let baselineChangeCount = pasteboard.changeCount

        guard simulateCopy() else {
            _ = snapshot.restoreIncludingEmpty(to: pasteboard, ifChangeCountIs: baselineChangeCount)
            return nil
        }

        for _ in 0..<12 {
            try? await Task.sleep(for: .milliseconds(25))
            if pasteboard.changeCount != baselineChangeCount {
                break
            }
        }

        let afterCopyChangeCount = pasteboard.changeCount
        let copied = (afterCopyChangeCount != baselineChangeCount)
            ? pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil

        // Só restaura se o pasteboard ainda está no estado deixado pelo nosso Cmd+C
        _ = snapshot.restoreIncludingEmpty(to: pasteboard, ifChangeCountIs: afterCopyChangeCount)

        guard let copied, !copied.isEmpty else { return nil }
        return SelectedTextSelection(
            text: copied,
            bounds: NSRect(origin: NSEvent.mouseLocation, size: .zero)
        )
    }

    private func simulateCopy() -> Bool {
        let source = CGEventSource(stateID: .privateState)

        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 8, keyDown: false)
        else {
            selectedTextLogger.error("CGEvent retornou nil ao simular Cmd+C")
            return false
        }

        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cgAnnotatedSessionEventTap)
        keyUp.post(tap: .cgAnnotatedSessionEventTap)
        return true
    }
}

private enum AccessibilityCoordinateConverter {
    static func appKitRect(fromAccessibilityRect rect: CGRect) -> NSRect {
        guard let screen = screen(containingAccessibilityRect: rect),
              let displayID = screen.displayID
        else {
            return NSRect(origin: NSEvent.mouseLocation, size: rect.size)
        }

        let displayBounds = CGDisplayBounds(displayID)
        let screenFrame = screen.frame
        let x = screenFrame.minX + (rect.minX - displayBounds.minX)
        let y = screenFrame.maxY - (rect.maxY - displayBounds.minY)

        return NSRect(
            x: x,
            y: y,
            width: rect.width,
            height: rect.height
        )
    }

    private static func screen(containingAccessibilityRect rect: CGRect) -> NSScreen? {
        let point = CGPoint(x: rect.midX, y: rect.midY)
        return NSScreen.screens.first { screen in
            guard let displayID = screen.displayID else { return false }
            return CGDisplayBounds(displayID).contains(point)
        } ?? NSScreen.main
    }
}

private extension NSScreen {
    var displayID: CGDirectDisplayID? {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let displayID = deviceDescription[key] as? CGDirectDisplayID {
            return displayID
        }
        if let number = deviceDescription[key] as? NSNumber {
            return CGDirectDisplayID(number.uint32Value)
        }
        return nil
    }
}
