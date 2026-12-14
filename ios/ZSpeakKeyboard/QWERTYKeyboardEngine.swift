import CoreGraphics
import Foundation

/// Camada ativa do teclado QWERTY nativo.
public enum QWERTYKeyboardLayer: Equatable, Sendable {
    case letters
    case numbers
    case symbols
}

/// Ação disparada ao tocar uma tecla do QWERTY nativo.
public enum QWERTYKeyAction: Equatable, Sendable {
    case character(String)
    case shift
    case backspace
    case toggleSymbols
    case toggleSecondarySymbols
    case toggleEmoji
    case nextKeyboard
    case space
    case returnKey

    /// Teclas instantâneas disparam no `touchesBegan` para zero latência percebida.
    public var firesOnTouchDown: Bool {
        switch self {
        case .shift, .backspace, .toggleSymbols, .toggleSecondarySymbols, .toggleEmoji, .nextKeyboard:
            return true
        case .character, .space, .returnKey:
            return false
        }
    }
}

/// Estilo visual base da tecla.
public enum QWERTYKeyStyle: Equatable, Sendable {
    case letter
    case modifier
    case returnKey
}

/// Estado do Shift do teclado QWERTY.
public enum QWERTYShiftState: Equatable, Sendable {
    case off
    case once
    case capsLock

    public var isUppercased: Bool { self != .off }
}

/// Definição geométrica imutável de uma tecla calculada para o tamanho atual da view.
public struct QWERTYKeySpec: Equatable, Sendable {
    public let id: String
    public let label: String
    public let symbolName: String?
    public let action: QWERTYKeyAction
    public let style: QWERTYKeyStyle
    public let frame: CGRect

    public init(
        id: String,
        label: String,
        symbolName: String? = nil,
        action: QWERTYKeyAction,
        style: QWERTYKeyStyle,
        frame: CGRect
    ) {
        self.id = id
        self.label = label
        self.symbolName = symbolName
        self.action = action
        self.style = style
        self.frame = frame
    }
}

/// Catálogo de acentos PT-BR e variantes por toque longo em cada tecla.
public enum QWERTYAccentCatalog {
    private static let table: [String: [String]] = [
        "c": ["ç", "c"],
        "a": ["á", "à", "â", "ã", "ä", "a"],
        "e": ["é", "ê", "è", "ë", "e"],
        "i": ["í", "ì", "î", "ï", "i"],
        "o": ["ó", "ô", "õ", "ò", "ö", "o"],
        "u": ["ú", "ü", "ù", "û", "u"],
        "n": ["ñ", "n"],
        "s": ["ß", "s"],
        "-": ["-", "–", "—", "•"],
        ".": [".", "…"],
        "?": ["?", "¿"],
        "!": ["!", "¡"],
    ]

    public static func variants(for rawChar: String) -> [String] {
        guard !rawChar.isEmpty else { return [] }
        let lower = rawChar.lowercased()
        guard let base = table[lower] else { return [] }
        let isUpper = rawChar != lower && rawChar == rawChar.uppercased()
        if isUpper {
            return base.map { $0.uppercased() }
        }
        return base
    }
}

/// Métricas tipográficas puras das teclas do QWERTY nativo.
///
/// Centraliza opticamente letras minúsculas pela altura-x (`xHeight`) em vez de
/// deixar o `UILabel` centralizar a caixa inteira de `ascender + descender`
/// (o que fazia minúsculas afundarem ~2.6pt para baixo e descendentes como
/// `q, y, p, g, j` encostarem na borda inferior).
public enum QWERTYKeyTypographyLayout {
    public struct StyleMetrics: Equatable, Sendable {
        public let fontSize: CGFloat
        public let isLowercaseLetter: Bool

        public init(fontSize: CGFloat, isLowercaseLetter: Bool) {
            self.fontSize = fontSize
            self.isLowercaseLetter = isLowercaseLetter
        }
    }

    /// Determina se a tecla exibe uma única letra minúscula da camada alfabética.
    public static func isLowercaseLetter(spec: QWERTYKeySpec, shiftState: QWERTYShiftState) -> Bool {
        guard spec.style == .letter, !shiftState.isUppercased else { return false }
        guard spec.label.count == 1, let first = spec.label.first else { return false }
        return first.isLetter && first.isLowercase
    }

    /// Tamanho de fonte consistente entre maiúsculas, minúsculas, números/símbolos e modificadores.
    public static func styleMetrics(for spec: QWERTYKeySpec, shiftState: QWERTYShiftState) -> StyleMetrics {
        if spec.action == .toggleSymbols || spec.action == .toggleSecondarySymbols {
            return StyleMetrics(fontSize: 16, isLowercaseLetter: false)
        }
        if isLowercaseLetter(spec: spec, shiftState: shiftState) {
            return StyleMetrics(fontSize: 24, isLowercaseLetter: true)
        }
        if spec.style == .letter, spec.label.count == 1, let first = spec.label.first, first.isLetter {
            return StyleMetrics(fontSize: 23, isLowercaseLetter: false)
        }
        return StyleMetrics(fontSize: 22.5, isLowercaseLetter: false)
    }

    /// Deslocamento vertical óptico para o `UILabel` da tecla.
    ///
    /// Mantém TODAS as letras minúsculas da fileira na mesma linha de base
    /// tipográfica enquanto eleva a banda de `xHeight` ao centro geométrico da
    /// tecla (igual ao teclado nativo do iOS).
    public static func verticalOffset(
        isLowercaseLetter: Bool,
        capHeight: CGFloat,
        xHeight: CGFloat
    ) -> CGFloat {
        guard isLowercaseLetter, capHeight > xHeight, xHeight > 0 else { return 0 }
        return -((capHeight - xHeight) * 0.5) - 0.5
    }
}

/// Gerador puro do layout nativo iOS 26 Dark (10-9-7 com linha 2 centralizada e linha 4 idêntica)
/// e hit-test sem zonas mortas nos intervalos entre teclas.
public enum QWERTYLayoutEngine {
    public static let letterRow1 = ["q", "w", "e", "r", "t", "y", "u", "i", "o", "p"]
    public static let letterRow2 = ["a", "s", "d", "f", "g", "h", "j", "k", "l"]
    public static let letterRow3 = ["z", "x", "c", "v", "b", "n", "m"]

    public static let numberRow1 = ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]
    public static let numberRow2 = ["-", "/", ":", ";", "(", ")", "$", "&", "@", "\""]
    public static let numberRow3 = [".", ",", "?", "!", "'"]

    public static let symbolRow1 = ["[", "]", "{", "}", "#", "%", "^", "*", "+", "="]
    public static let symbolRow2 = ["_", "\\", "|", "~", "<", ">", "€", "£", "¥", "•"]
    public static let symbolRow3 = [".", ",", "?", "!", "'"]

    public static let horizontalGap: CGFloat = 6
    public static let verticalGap: CGFloat = 11

    public static func keys(
        in size: CGSize,
        isSymbols: Bool,
        shiftState: QWERTYShiftState,
        needsInputModeSwitchKey: Bool
    ) -> [QWERTYKeySpec] {
        keys(
            in: size,
            layer: isSymbols ? .numbers : .letters,
            shiftState: shiftState,
            needsInputModeSwitchKey: needsInputModeSwitchKey
        )
    }

    public static func keys(
        in size: CGSize,
        layer: QWERTYKeyboardLayer,
        shiftState: QWERTYShiftState,
        needsInputModeSwitchKey: Bool
    ) -> [QWERTYKeySpec] {
        guard size.width > 40, size.height > 40 else { return [] }

        let width = size.width
        let rowCount: CGFloat = 4
        let totalVerticalGaps = verticalGap * (rowCount - 1)
        let rowHeight = (size.height - totalVerticalGaps) / rowCount
        let keyW = (width - horizontalGap * 9) / 10

        var specs: [QWERTYKeySpec] = []
        specs.reserveCapacity(32)

        func rowY(_ rowIndex: Int) -> CGFloat {
            CGFloat(rowIndex) * (rowHeight + verticalGap)
        }

        func appendEqualRow(_ chars: [String], rowIndex: Int, idPrefix: String, uppercased: Bool) {
            let count = CGFloat(chars.count)
            let gapTotal = horizontalGap * max(0, count - 1)
            let equalWidth = (width - gapTotal) / max(1, count)
            let y = rowY(rowIndex)
            for (idx, raw) in chars.enumerated() {
                let text = uppercased ? raw.uppercased() : raw
                let x = CGFloat(idx) * (equalWidth + horizontalGap)
                specs.append(
                    QWERTYKeySpec(
                        id: "\(idPrefix)-\(idx)",
                        label: text,
                        action: .character(text),
                        style: .letter,
                        frame: CGRect(x: x, y: y, width: equalWidth, height: rowHeight)
                    )
                )
            }
        }

        let letters7W = 7 * keyW + 6 * horizontalGap
        let letters7StartX = (width - letters7W) / 2
        let sideGap = max(horizontalGap, CGFloat(12))
        let sideW = max(38, letters7StartX - sideGap)

        switch layer {
        case .letters:
            let upper = shiftState.isUppercased
            appendEqualRow(letterRow1, rowIndex: 0, idPrefix: "r1", uppercased: upper)

            // Linha 2: 9 letras (A..L) com a mesma largura da linha 1, centralizadas.
            let y2 = rowY(1)
            let row2TotalW = 9 * keyW + 8 * horizontalGap
            let startX2 = (width - row2TotalW) / 2
            for (idx, raw) in letterRow2.enumerated() {
                let text = upper ? raw.uppercased() : raw
                let x = startX2 + CGFloat(idx) * (keyW + horizontalGap)
                specs.append(
                    QWERTYKeySpec(
                        id: "r2-\(idx)",
                        label: text,
                        action: .character(text),
                        style: .letter,
                        frame: CGRect(x: x, y: y2, width: keyW, height: rowHeight)
                    )
                )
            }

            // Linha 3: Shift + 7 letras centralizadas + Apagar
            let y3 = rowY(2)
            let shiftSymbol: String
            switch shiftState {
            case .off: shiftSymbol = "shift"
            case .once: shiftSymbol = "shift.fill"
            case .capsLock: shiftSymbol = "capslock.fill"
            }
            specs.append(
                QWERTYKeySpec(
                    id: "r3-shift",
                    label: "",
                    symbolName: shiftSymbol,
                    action: .shift,
                    style: .modifier,
                    frame: CGRect(x: 0, y: y3, width: sideW, height: rowHeight)
                )
            )
            for (idx, raw) in letterRow3.enumerated() {
                let text = upper ? raw.uppercased() : raw
                let x = letters7StartX + CGFloat(idx) * (keyW + horizontalGap)
                specs.append(
                    QWERTYKeySpec(
                        id: "r3-\(idx)",
                        label: text,
                        action: .character(text),
                        style: .letter,
                        frame: CGRect(x: x, y: y3, width: keyW, height: rowHeight)
                    )
                )
            }
            specs.append(
                QWERTYKeySpec(
                    id: "r3-del",
                    label: "",
                    symbolName: "delete.left",
                    action: .backspace,
                    style: .modifier,
                    frame: CGRect(x: width - sideW, y: y3, width: sideW, height: rowHeight)
                )
            )

        case .numbers, .symbols:
            let row1 = (layer == .numbers) ? numberRow1 : symbolRow1
            let row2 = (layer == .numbers) ? numberRow2 : symbolRow2
            let row3 = (layer == .numbers) ? numberRow3 : symbolRow3

            appendEqualRow(row1, rowIndex: 0, idPrefix: "r1", uppercased: false)
            appendEqualRow(row2, rowIndex: 1, idPrefix: "r2", uppercased: false)

            let y3 = rowY(2)
            specs.append(
                QWERTYKeySpec(
                    id: "r3-sym-toggle",
                    label: layer == .numbers ? "#+=" : "123",
                    action: .toggleSecondarySymbols,
                    style: .modifier,
                    frame: CGRect(x: 0, y: y3, width: sideW, height: rowHeight)
                )
            )

            let innerStart = sideW + sideGap
            let innerEnd = width - sideW - sideGap
            let innerWidth = max(40, innerEnd - innerStart)
            let symCount = CGFloat(row3.count)
            let symGapTotal = horizontalGap * max(0, symCount - 1)
            let symW = (innerWidth - symGapTotal) / max(1, symCount)
            for (idx, sym) in row3.enumerated() {
                let x = innerStart + CGFloat(idx) * (symW + horizontalGap)
                specs.append(
                    QWERTYKeySpec(
                        id: "r3-\(idx)",
                        label: sym,
                        action: .character(sym),
                        style: .letter,
                        frame: CGRect(x: x, y: y3, width: symW, height: rowHeight)
                    )
                )
            }

            specs.append(
                QWERTYKeySpec(
                    id: "r3-del",
                    label: "",
                    symbolName: "delete.left",
                    action: .backspace,
                    style: .modifier,
                    frame: CGRect(x: width - sideW, y: y3, width: sideW, height: rowHeight)
                )
            )
        }

        // Linha 4 idêntica ao teclado nativo iOS 26: [123/ABC] [😊 ou 🌐] [espaço limpo] [↵]
        let y4 = rowY(3)
        let modeW = sideW
        let auxW = max(38, min(46, (keyW * 1.28).rounded()))
        let returnW = max(72, (width * 0.235).rounded())

        let modeX: CGFloat = 0
        let auxX = modeW + horizontalGap
        let spaceX = auxX + auxW + horizontalGap
        let returnX = width - returnW
        let spaceW = max(40, returnX - horizontalGap - spaceX)

        specs.append(
            QWERTYKeySpec(
                id: "r4-mode",
                label: layer == .letters ? "123" : "ABC",
                action: .toggleSymbols,
                style: .modifier,
                frame: CGRect(x: modeX, y: y4, width: modeW, height: rowHeight)
            )
        )

        if needsInputModeSwitchKey {
            specs.append(
                QWERTYKeySpec(
                    id: "r4-globe",
                    label: "",
                    symbolName: "globe",
                    action: .nextKeyboard,
                    style: .modifier,
                    frame: CGRect(x: auxX, y: y4, width: auxW, height: rowHeight)
                )
            )
        } else {
            specs.append(
                QWERTYKeySpec(
                    id: "r4-emoji",
                    label: "",
                    symbolName: "face.smiling",
                    action: .toggleEmoji,
                    style: .modifier,
                    frame: CGRect(x: auxX, y: y4, width: auxW, height: rowHeight)
                )
            )
        }

        specs.append(
            QWERTYKeySpec(
                id: "r4-space",
                label: "",
                action: .space,
                style: .letter,
                frame: CGRect(x: spaceX, y: y4, width: spaceW, height: rowHeight)
            )
        )

        specs.append(
            QWERTYKeySpec(
                id: "r4-return",
                label: "",
                symbolName: "return",
                action: .returnKey,
                style: .returnKey,
                frame: CGRect(x: returnX, y: y4, width: returnW, height: rowHeight)
            )
        )

        return specs
    }

    /// Resolve a tecla exata ou a mais próxima quando o dedo toca no espaço entre teclas (zero zona morta).
    public static func hitTestKey(at point: CGPoint, keys: [QWERTYKeySpec]) -> QWERTYKeySpec? {
        if let direct = keys.first(where: { $0.frame.contains(point) }) {
            return direct
        }
        var bestKey: QWERTYKeySpec?
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for key in keys {
            let clampedX = min(max(point.x, key.frame.minX), key.frame.maxX)
            let clampedY = min(max(point.y, key.frame.minY), key.frame.maxY)
            let dx = point.x - clampedX
            let dy = point.y - clampedY
            let distSq = dx * dx + dy * dy
            if distSq < bestDistSq {
                bestDistSq = distSq
                bestKey = key
            }
        }
        return bestKey
    }
}

/// Controlador de digitação rápida com dois polegares (key rollover sem perda ou troca de ordem).
public struct QWERTYRolloverTracker<TouchID: Hashable> {
    private struct Entry {
        let id: TouchID
        var key: QWERTYKeySpec
        var committed: Bool
    }

    private var entries: [Entry] = []

    public init() {}

    public var highlightedKeyIDs: Set<String> {
        Set(entries.map(\.key.id))
    }

    public func activeKey(for id: TouchID) -> QWERTYKeySpec? {
        entries.first(where: { $0.id == id })?.key
    }

    /// Inicia um toque. Se outro dedo ainda segurava uma tecla comitável, comita a anterior primeiro na ordem exata.
    public mutating func beginTouch(_ id: TouchID, key: QWERTYKeySpec) -> [QWERTYKeyAction] {
        var emitted: [QWERTYKeyAction] = []

        if !key.action.firesOnTouchDown {
            for idx in entries.indices where !entries[idx].committed && !entries[idx].key.action.firesOnTouchDown {
                entries[idx].committed = true
                emitted.append(entries[idx].key.action)
            }
        }

        let instant = key.action.firesOnTouchDown
        entries.append(Entry(id: id, key: key, committed: instant))
        if instant {
            emitted.append(key.action)
        }
        return emitted
    }

    /// Atualiza o alvo caso o dedo deslize suavemente antes de soltar.
    @discardableResult
    public mutating func moveTouch(_ id: TouchID, to key: QWERTYKeySpec) -> Bool {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return false }
        guard !entries[idx].committed else { return false }
        guard !key.action.firesOnTouchDown else { return false }
        if entries[idx].key.id == key.id {
            return false
        }
        entries[idx].key = key
        return true
    }

    /// Finaliza um toque, retornando a ação pendente se ainda não foi comitada por rollover.
    public mutating func endTouch(_ id: TouchID) -> QWERTYKeyAction? {
        guard let idx = entries.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = entries.remove(at: idx)
        return entry.committed ? nil : entry.key.action
    }

    public mutating func cancelTouch(_ id: TouchID) {
        entries.removeAll { $0.id == id }
    }

    public mutating func removeAll() {
        entries.removeAll()
    }
}

/// Máquina de estados do Shift com suporte a toque único, duplo-toque para Caps Lock e auto-capitalização.
public struct QWERTYShiftStateMachine: Equatable, Sendable {
    public private(set) var state: QWERTYShiftState = .off
    private var lastShiftTapTime: TimeInterval = -.greatestFiniteMagnitude

    public init() {}

    @discardableResult
    public mutating func handleShiftTap(now: TimeInterval) -> QWERTYShiftState {
        let isDoubleTap = (now - lastShiftTapTime) < 0.35
        lastShiftTapTime = now

        if isDoubleTap && state == .once {
            state = .capsLock
        } else if state == .off {
            state = .once
        } else {
            state = .off
        }
        return state
    }

    @discardableResult
    public mutating func handleCharacterCommitted(isSymbols: Bool) -> Bool {
        guard !isSymbols, state == .once else { return false }
        state = .off
        return true
    }

    /// Ativa Shift automático no início do campo, após quebra de linha ou após `. `, `! `, `? `.
    public mutating func applyAutoCapitalization(contextBeforeCursor: String?) {
        guard state != .capsLock else { return }
        guard let contextBeforeCursor, !contextBeforeCursor.isEmpty else {
            state = .once
            return
        }
        if contextBeforeCursor.hasSuffix("\n") || contextBeforeCursor.hasSuffix("\r") {
            state = .once
            return
        }
        var trimmedTrailingSpaces = contextBeforeCursor[...]
        while let last = trimmedTrailingSpaces.last, last == " " || last == "\t" {
            trimmedTrailingSpaces = trimmedTrailingSpaces.dropLast()
        }
        if trimmedTrailingSpaces.isEmpty {
            state = .once
            return
        }
        let hadTrailingSpace = trimmedTrailingSpaces.count < contextBeforeCursor.count
        if hadTrailingSpace, let last = trimmedTrailingSpaces.last, last == "." || last == "!" || last == "?" {
            state = .once
        } else {
            state = .off
        }
    }
}
