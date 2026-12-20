import AppKit
import UniformTypeIdentifiers

/// Snapshot imutável do conteúdo do clipboard, usado para restaurar o que o
/// usuário tinha copiado antes do paste automático da transcrição ou da leitura
/// de texto selecionado.
///
/// A restauração é condicional ao `changeCount`: se qualquer outro app (ou o
/// próprio usuário) escreveu no clipboard depois do snapshot ser capturado,
/// o restore é abortado para não sobrescrever o conteúdo mais novo.
struct ClipboardSnapshot {

    /// Limites padrão para evitar travar a `@MainActor` ao materializar itens enormes.
    static let defaultMaxItemCount = 16
    static let defaultMaxBytesPerType = 1 * 1024 * 1024
    static let defaultMaxTotalBytes = 4 * 1024 * 1024

    private static let skippedRawTypes: Set<String> = [
        "NSFilesPromisePboardType",
        "Apple files promise pasteboard type",
        "com.apple.NSFilePromiseItemMetaData",
        "com.apple.flat-rtfd",
        "NeXT TIFF v4.0 pasteboard type",
        "NeXT Encapsulated PostScript v1.2 pasteboard type",
        "Apple PDF pasteboard type",
        "Apple PICT pasteboard type",
        "Apple PNG pasteboard type",
        "CorePasteboardFlavorType 0x54494646",
    ]

    private static let skippedUTTypeRoots: [UTType] = [
        .image,
        .audiovisualContent,
        .pdf,
        .archive,
        .diskImage,
        .package,
        .executable,
    ]

    /// Itens capturados: cada item preserva apenas os types leves dentro do teto de bytes.
    private let items: [[NSPasteboard.PasteboardType: Data]]

    /// Indica que a captura foi abortada ou ignorou exclusivamente conteúdo pesado/promise,
    /// impedindo que operações temporárias limpem o clipboard original do usuário.
    let wasSkipped: Bool

    /// Snapshot sem conteúdo (clipboard estava vazio na captura).
    static let empty = ClipboardSnapshot(items: [], wasSkipped: false)

    /// Snapshot vazio indicando que o conteúdo original foi preservado sem captura.
    static let skipped = ClipboardSnapshot(items: [], wasSkipped: true)

    /// Snapshot sem conteúdo capturado.
    var isEmpty: Bool { items.isEmpty }

    /// Identifica UTIs pesados ou file promises que não devem ser materializados no `@MainActor`.
    static func shouldSkipType(_ type: NSPasteboard.PasteboardType) -> Bool {
        let raw = type.rawValue
        if skippedRawTypes.contains(raw) || raw.hasPrefix("com.apple.pasteboard.promised-") {
            return true
        }
        guard let utType = UTType(raw) else {
            return false
        }
        return skippedUTTypeRoots.contains { root in
            utType.conforms(to: root)
        }
    }

    /// Captura apenas types leves respeitando tetos de quantidade e bytes.
    /// Se exceder o teto ou encontrar apenas conteúdo pesado/promise, retorna `.skipped`
    /// para manter a transcrição no clipboard como fallback sem travar a UI.
    static func capture(
        from pasteboard: NSPasteboard,
        maxBytesPerType: Int = defaultMaxBytesPerType,
        maxTotalBytes: Int = defaultMaxTotalBytes,
        maxItemCount: Int = defaultMaxItemCount
    ) -> ClipboardSnapshot {
        let pasteboardItems = pasteboard.pasteboardItems ?? []
        guard pasteboardItems.count <= maxItemCount else {
            return .skipped
        }

        var captured: [[NSPasteboard.PasteboardType: Data]] = []
        var totalBytes = 0
        var sawSkippedType = false

        for item in pasteboardItems {
            var dataByType: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types {
                if shouldSkipType(type) {
                    sawSkippedType = true
                    continue
                }
                guard let data = item.data(forType: type) else { continue }
                if data.count > maxBytesPerType || totalBytes + data.count > maxTotalBytes {
                    return .skipped
                }
                totalBytes += data.count
                dataByType[type] = data
            }
            if !dataByType.isEmpty {
                captured.append(dataByType)
            }
        }

        if captured.isEmpty && sawSkippedType {
            return .skipped
        }
        return ClipboardSnapshot(items: captured, wasSkipped: false)
    }

    /// Restaura o snapshot somente se o pasteboard ainda está no estado esperado
    /// (`changeCount` igual a `expected`) e se há algo para restaurar — snapshot
    /// vazio ou ignorado não apaga o clipboard, deixando a transcrição como fallback manual.
    /// Retorna true se restaurou, false se pulou.
    @discardableResult
    func restore(to pasteboard: NSPasteboard, ifChangeCountIs expected: Int) -> Bool {
        guard !wasSkipped, !items.isEmpty, pasteboard.changeCount == expected else { return false }
        writeItems(to: pasteboard)
        return true
    }

    /// Restaura o snapshot condicional ao `changeCount`, inclusive limpando o
    /// pasteboard quando o snapshot original era realmente vazio (não ignorado).
    /// Usado em operações temporárias como `SelectedTextReader` (Cmd+C), onde
    /// o conteúdo transitório não deve permanecer no clipboard se estava vazio.
    @discardableResult
    func restoreIncludingEmpty(to pasteboard: NSPasteboard, ifChangeCountIs expected: Int) -> Bool {
        guard !wasSkipped, pasteboard.changeCount == expected else { return false }
        if items.isEmpty {
            pasteboard.clearContents()
            return true
        }
        writeItems(to: pasteboard)
        return true
    }

    private func writeItems(to pasteboard: NSPasteboard) {
        let restoredItems = items.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry {
                item.setData(data, forType: type)
            }
            return item
        }
        pasteboard.clearContents()
        pasteboard.writeObjects(restoredItems)
    }
}
