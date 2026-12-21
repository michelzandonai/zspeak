import Foundation
import Observation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif
#if canImport(Vision)
import Vision
#endif

/// Categoria do item atualmente copiado na área de transferência do iOS.
public enum KeyboardClipboardKind: String, Equatable, Sendable {
    case text
    case url
    case image
    case document
}

/// Snapshot leve (seguro contra Jetsam) de texto, link, foto ou documento copiado.
public struct KeyboardClipboardItem: Equatable, Sendable {
    public let changeCount: Int
    public let kind: KeyboardClipboardKind
    public let title: String
    public let subtitle: String
    public let previewText: String
    public let insertableText: String?
    public let thumbnailData: Data?
    public let typeBadge: String
    public let canRunOCR: Bool
    public let requiresFieldPasteForAttachment: Bool
    public let permissionRestricted: Bool

    public init(
        changeCount: Int,
        kind: KeyboardClipboardKind,
        title: String,
        subtitle: String,
        previewText: String,
        insertableText: String? = nil,
        thumbnailData: Data? = nil,
        typeBadge: String,
        canRunOCR: Bool = false,
        requiresFieldPasteForAttachment: Bool = false,
        permissionRestricted: Bool = false
    ) {
        self.changeCount = changeCount
        self.kind = kind
        self.title = title
        self.subtitle = subtitle
        self.previewText = previewText
        self.insertableText = insertableText
        self.thumbnailData = thumbnailData
        self.typeBadge = typeBadge
        self.canRunOCR = canRunOCR
        self.requiresFieldPasteForAttachment = requiresFieldPasteForAttachment
        self.permissionRestricted = permissionRestricted
    }
}

/// Abstração testável da área de transferência do teclado customizado iOS.
@MainActor
public protocol KeyboardClipboardReading: AnyObject {
    func currentChangeCount() -> Int
    func readItem(changeCount: Int, allowPayloadRead: Bool) -> KeyboardClipboardItem?
    func recognizeTextFromCurrentAttachment(expectedKind: KeyboardClipboardKind) async -> String?
    func hasAttachmentReadyInPasteboard() -> Bool
}

#if canImport(UIKit)
/// Leitor de produção do `UIPasteboard.general` otimizado para o limite de memória da Keyboard Extension (~48–64 MB):
/// faz downscale imediato via `ImageIO`/`PDFKit` sem manter fotos em resolução total em RAM e executa OCR sob demanda via `Vision`.
@MainActor
public final class SystemKeyboardClipboardReader: KeyboardClipboardReading {
    public nonisolated static let maxThumbnailPixelSize: Int = 160
    public nonisolated static let maxOCRPixelSize: Int = 1280
    public nonisolated static let maxInsertableTextChars: Int = 50_000
    public nonisolated static let maxExtractedDocumentChars: Int = 8_000
    public nonisolated static let maxExtractedPDFPages: Int = 5
    public nonisolated static let maxDocumentFileBytes: Int = 20 * 1024 * 1024
    private nonisolated static let maxTextFileBytes: Int = 200 * 1024

    private nonisolated static let imagePasteboardTypes: [String] = [
        "public.png",
        "public.jpeg",
        "public.heic",
        "org.webmproject.webp",
        "public.tiff",
        "com.compuserve.gif",
        "public.image",
    ]

    private nonisolated static let pdfPasteboardType = "com.adobe.pdf"
    private nonisolated static let rtfPasteboardType = "public.rtf"
    private nonisolated static let fileURLPasteboardType = "public.file-url"

    private nonisolated static let officeDocumentTypeBadges: [(type: String, badge: String)] = [
        ("org.openxmlformats.wordprocessingml.document", "DOCX"),
        ("com.microsoft.word.doc", "DOC"),
        ("org.openxmlformats.spreadsheetml.sheet", "XLSX"),
        ("com.microsoft.excel.xls", "XLS"),
        ("org.openxmlformats.presentationml.presentation", "PPTX"),
        ("com.microsoft.powerpoint.ppt", "PPT"),
        ("public.zip-archive", "ZIP"),
    ]

    private nonisolated static let textFileExtensions: Set<String> = [
        "txt", "md", "markdown", "json", "csv", "tsv", "xml", "yaml", "yml",
        "swift", "py", "ts", "tsx", "js", "jsx", "html", "htm", "css", "sql",
        "sh", "log", "ini", "toml", "env", "rtf",
    ]

    private nonisolated static let imageFileExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp",
    ]

    public init() {}

    public func currentChangeCount() -> Int {
        UIPasteboard.general.changeCount
    }

    public func hasAttachmentReadyInPasteboard() -> Bool {
        let pb = UIPasteboard.general
        if pb.hasImages { return true }
        let docTypes = [Self.pdfPasteboardType, Self.fileURLPasteboardType, Self.rtfPasteboardType]
            + Self.officeDocumentTypeBadges.map(\.type)
        return pb.contains(pasteboardTypes: docTypes)
    }

    public func readItem(changeCount: Int, allowPayloadRead: Bool) -> KeyboardClipboardItem? {
        let pb = UIPasteboard.general
        let hasPDF = pb.contains(pasteboardTypes: [Self.pdfPasteboardType])
        let hasFileURL = pb.contains(pasteboardTypes: [Self.fileURLPasteboardType])
        let hasRTF = pb.contains(pasteboardTypes: [Self.rtfPasteboardType])
        let matchedOffice = Self.officeDocumentTypeBadges.first { pb.contains(pasteboardTypes: [$0.type]) }
        let hasImages = pb.hasImages
        let hasURLs = pb.hasURLs
        let hasStrings = pb.hasStrings

        guard hasPDF || hasFileURL || hasRTF || matchedOffice != nil || hasImages || hasURLs || hasStrings else {
            return nil
        }

        // Quando a leitura anterior para este changeCount foi bloqueada pelo iOS, devolve apenas metadados sem disparar novo aviso.
        if !allowPayloadRead {
            if hasPDF {
                return Self.permissionRestrictedItem(kind: .document, badge: "PDF", title: "Documento PDF", changeCount: changeCount)
            }
            if let office = matchedOffice {
                return Self.permissionRestrictedItem(kind: .document, badge: office.badge, title: "Documento \(office.badge)", changeCount: changeCount)
            }
            if hasFileURL {
                return Self.permissionRestrictedItem(kind: .document, badge: "ARQ", title: "Documento copiado", changeCount: changeCount)
            }
            if hasImages {
                return Self.permissionRestrictedItem(kind: .image, badge: "FOTO", title: "Foto copiada", changeCount: changeCount)
            }
            if hasRTF {
                return Self.permissionRestrictedItem(kind: .document, badge: "RTF", title: "Documento RTF", changeCount: changeCount)
            }
            return Self.permissionRestrictedItem(
                kind: hasURLs ? .url : .text,
                badge: hasURLs ? "LINK" : "TEXTO",
                title: hasURLs ? "Link copiado" : "Texto copiado",
                changeCount: changeCount
            )
        }

        // 1. PDF diretamente na área de transferência (respeitando teto Jetsam antes do parse PDFKit)
        if hasPDF {
            let fileName = pb.url?.isFileURL == true ? pb.url?.lastPathComponent : nil
            let pdfItem: KeyboardClipboardItem? = autoreleasepool {
                guard let pdfData = pb.data(forPasteboardType: Self.pdfPasteboardType) else { return nil }
                return Self.inspectPDFDocument(
                    data: pdfData,
                    fileName: fileName,
                    changeCount: changeCount,
                    maxBytes: Self.maxDocumentFileBytes
                )
            }
            if let pdfItem {
                return pdfItem
            }
            if !hasImages && !hasStrings {
                return Self.permissionRestrictedItem(kind: .document, badge: "PDF", title: fileName ?? "Documento PDF", changeCount: changeCount)
            }
        }

        // 2. Arquivo local copiado (Files, WhatsApp, Mail, etc.)
        if hasFileURL, let url = pb.url, url.isFileURL {
            if let item = Self.inspectLocalFileURL(
                url,
                changeCount: changeCount,
                hasInlineImageFallback: hasImages
            ) {
                return item
            }
        }

        // 3. Documento Office/ZIP binário (nunca carrega Data em RAM apenas para medir tamanho)
        if let office = matchedOffice {
            return KeyboardClipboardItem(
                changeCount: changeCount,
                kind: .document,
                title: "Documento \(office.badge)",
                subtitle: "\(office.badge) • Documento copiado",
                previewText: "Documento pronto na área de transferência. Toque no campo → Colar para anexar.",
                insertableText: nil,
                thumbnailData: nil,
                typeBadge: office.badge,
                canRunOCR: false,
                requiresFieldPasteForAttachment: true
            )
        }

        // 4. RTF com texto extraível (sem imagem prioritária)
        if hasRTF && !hasImages {
            let rtfItem: KeyboardClipboardItem? = autoreleasepool {
                guard let rtfData = pb.data(forPasteboardType: Self.rtfPasteboardType),
                      rtfData.count <= Self.maxTextFileBytes,
                      let decoded = Self.decodeRTFText(rtfData),
                      !decoded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return nil
                }
                let capped = String(decoded.prefix(Self.maxInsertableTextChars))
                return KeyboardClipboardItem(
                    changeCount: changeCount,
                    kind: .document,
                    title: Self.compactSingleLineTitle(from: capped, fallback: "Documento RTF"),
                    subtitle: "RTF • \(Self.textMetricsSummary(for: capped))",
                    previewText: Self.makePreviewSnippet(from: capped, maxLength: 240),
                    insertableText: capped,
                    thumbnailData: nil,
                    typeBadge: "RTF",
                    canRunOCR: false,
                    requiresFieldPasteForAttachment: true
                )
            }
            if let rtfItem {
                return rtfItem
            }
        }

        // 5. Foto / Imagem copiada (verifica tipo antes de ler Data e faz downscale imediato via ImageIO)
        if hasImages {
            let fileName = pb.url?.isFileURL == true ? pb.url?.lastPathComponent : nil
            for type in Self.imagePasteboardTypes where pb.contains(pasteboardTypes: [type]) {
                let thumb = autoreleasepool { () -> (thumbnailData: Data, width: Int, height: Int)? in
                    guard let rawData = pb.data(forPasteboardType: type) else { return nil }
                    return Self.makeImageThumbnailAndDimensions(from: rawData, maxPixelSize: Self.maxThumbnailPixelSize)
                }
                if let thumb {
                    return Self.buildImageItem(
                        changeCount: changeCount,
                        fileName: fileName,
                        thumbnailData: thumb.thumbnailData,
                        width: thumb.width,
                        height: thumb.height
                    )
                }
            }
            if let fallback = autoreleasepool(invoking: { () -> (thumbnailData: Data, width: Int, height: Int)? in
                guard let image = pb.image else { return nil }
                return Self.makeImageThumbnail(from: image, maxPixelSize: CGFloat(Self.maxThumbnailPixelSize))
            }) {
                return Self.buildImageItem(
                    changeCount: changeCount,
                    fileName: fileName,
                    thumbnailData: fallback.thumbnailData,
                    width: fallback.width,
                    height: fallback.height
                )
            }
            return Self.permissionRestrictedItem(kind: .image, badge: "FOTO", title: fileName ?? "Foto copiada", changeCount: changeCount)
        }

        // 6. Link / Texto copiado
        if hasURLs || hasStrings {
            if let rawString = pb.string, !rawString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return Self.inspectTextOrURL(string: rawString, changeCount: changeCount)
            }
            if let url = pb.url, !url.isFileURL {
                return Self.inspectTextOrURL(string: url.absoluteString, changeCount: changeCount)
            }
            if hasFileURL {
                return Self.permissionRestrictedItem(kind: .document, badge: "ARQ", title: "Documento copiado", changeCount: changeCount)
            }
            return Self.permissionRestrictedItem(
                kind: hasURLs ? .url : .text,
                badge: hasURLs ? "LINK" : "TEXTO",
                title: hasURLs ? "Link copiado" : "Texto copiado",
                changeCount: changeCount
            )
        }

        if hasFileURL {
            return Self.permissionRestrictedItem(kind: .document, badge: "ARQ", title: "Documento copiado", changeCount: changeCount)
        }

        return nil
    }

    public func recognizeTextFromCurrentAttachment(expectedKind: KeyboardClipboardKind) async -> String? {
        guard let cgImage = extractBoundedCGImageForOCR(expectedKind: expectedKind) else { return nil }
        return await Self.recognizeText(in: cgImage)
    }

    public nonisolated static func recognizeText(in cgImage: CGImage) async -> String? {
        #if canImport(Vision)
        return await Task.detached(priority: .userInitiated) { () -> String? in
            autoreleasepool {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["pt-BR", "en-US"]
                request.usesLanguageCorrection = true

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([request])
                } catch {
                    return nil
                }
                let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
                let joined = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                return joined.isEmpty ? nil : joined
            }
        }.value
        #else
        return nil
        #endif
    }

    /// Gera um `CGImage` limitado a `maxOCRPixelSize` (<= 1280px) alinhado à mesma prioridade de `readItem`.
    private func extractBoundedCGImageForOCR(expectedKind: KeyboardClipboardKind) -> CGImage? {
        let pb = UIPasteboard.general

        // Quando o item exibido é um PDF/documento, prioriza a página 1 do PDF (evitando OCR em ícone de arquivo).
        if expectedKind == .document {
            if let pdfImage = extractBoundedPDFPageOneCGImage(from: pb) {
                return pdfImage
            }
        }

        // Imagens inline por UTI específico (sem carregar payloads inexistentes)
        for type in Self.imagePasteboardTypes where pb.contains(pasteboardTypes: [type]) {
            let cgImage: CGImage? = autoreleasepool {
                guard let rawData = pb.data(forPasteboardType: type) else { return nil }
                return Self.makeBoundedCGImage(from: rawData, maxPixelSize: Self.maxOCRPixelSize)
            }
            if let cgImage {
                return cgImage
            }
        }

        // Imagens copiadas via fileURL (ex.: app Arquivos)
        if pb.contains(pasteboardTypes: [Self.fileURLPasteboardType]),
           let fileURL = pb.url,
           fileURL.isFileURL,
           let fileImage = Self.makeBoundedCGImage(fromImageFileURL: fileURL, maxPixelSize: Self.maxOCRPixelSize) {
            return fileImage
        }

        // Fallback via UIImage já decodificada
        if let cgFromUIImage = autoreleasepool(invoking: { () -> CGImage? in
            guard let img = pb.image else { return nil }
            return Self.makeBoundedCGImage(from: img, maxPixelSize: CGFloat(Self.maxOCRPixelSize))
        }) {
            return cgFromUIImage
        }

        if expectedKind != .document {
            return extractBoundedPDFPageOneCGImage(from: pb)
        }
        return nil
    }

    private func extractBoundedPDFPageOneCGImage(from pb: UIPasteboard) -> CGImage? {
        #if canImport(PDFKit)
        if pb.contains(pasteboardTypes: [Self.pdfPasteboardType]) {
            let rendered: CGImage? = autoreleasepool {
                guard let pdfData = pb.data(forPasteboardType: Self.pdfPasteboardType),
                      pdfData.count <= Self.maxDocumentFileBytes else {
                    return nil
                }
                return Self.renderPDFPageOneCGImage(from: pdfData, maxPixelSize: CGFloat(Self.maxOCRPixelSize))
            }
            if let rendered {
                return rendered
            }
        }
        if pb.contains(pasteboardTypes: [Self.fileURLPasteboardType]),
           let fileURL = pb.url,
           fileURL.isFileURL,
           fileURL.pathExtension.lowercased() == "pdf" {
            let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
            if fileSize > 0, fileSize <= Self.maxDocumentFileBytes {
                return autoreleasepool {
                    guard let pdfData = try? Data(contentsOf: fileURL) else { return nil }
                    return Self.renderPDFPageOneCGImage(from: pdfData, maxPixelSize: CGFloat(Self.maxOCRPixelSize))
                }
            }
        }
        #endif
        return nil
    }

    /// Extrai `CGImage` limitado de um arquivo de imagem local (usado no OCR de fotos copiadas via `fileURL`).
    public nonisolated static func makeBoundedCGImage(
        fromImageFileURL fileURL: URL,
        maxPixelSize: Int = maxOCRPixelSize
    ) -> CGImage? {
        let ext = fileURL.pathExtension.lowercased()
        guard imageFileExtensions.contains(ext) else { return nil }
        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 0, fileSize <= maxDocumentFileBytes else { return nil }
        return autoreleasepool {
            guard let data = try? Data(contentsOf: fileURL) else { return nil }
            return makeBoundedCGImage(from: data, maxPixelSize: maxPixelSize)
        }
    }

    // MARK: - Helpers Puros e Testáveis

    /// Downscale direto via `ImageIO` sem decodificar a imagem original inteira em memória.
    public nonisolated static func makeImageThumbnailAndDimensions(
        from data: Data,
        maxPixelSize: Int = maxThumbnailPixelSize
    ) -> (thumbnailData: Data, width: Int, height: Int)? {
        #if canImport(ImageIO)
        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                return nil
            }
            var pixelWidth = 0
            var pixelHeight = 0
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                pixelWidth = props[kCGImagePropertyPixelWidth] as? Int ?? 0
                pixelHeight = props[kCGImagePropertyPixelHeight] as? Int ?? 0
                if let orientation = props[kCGImagePropertyOrientation] as? Int, [5, 6, 7, 8].contains(orientation) {
                    swap(&pixelWidth, &pixelHeight)
                }
            }
            guard let cgThumb = makeBoundedCGImage(from: source, maxPixelSize: max(32, maxPixelSize)) else {
                return nil
            }
            if pixelWidth == 0 || pixelHeight == 0 {
                pixelWidth = cgThumb.width
                pixelHeight = cgThumb.height
            }
            let uiThumb = UIImage(cgImage: cgThumb)
            guard let encoded = uiThumb.jpegData(compressionQuality: 0.78) ?? uiThumb.pngData() else {
                return nil
            }
            return (encoded, pixelWidth, pixelHeight)
        }
        #else
        return nil
        #endif
    }

    public nonisolated static func makeImageThumbnail(
        from image: UIImage,
        maxPixelSize: CGFloat = CGFloat(maxThumbnailPixelSize)
    ) -> (thumbnailData: Data, width: Int, height: Int)? {
        autoreleasepool {
            let pixelW = max(1, Int((image.size.width * image.scale).rounded()))
            let pixelH = max(1, Int((image.size.height * image.scale).rounded()))
            guard let cgThumb = makeBoundedCGImage(from: image, maxPixelSize: max(32, maxPixelSize)) else {
                return nil
            }
            let uiThumb = UIImage(cgImage: cgThumb)
            guard let encoded = uiThumb.jpegData(compressionQuality: 0.78) ?? uiThumb.pngData() else {
                return nil
            }
            return (encoded, pixelW, pixelH)
        }
    }

    public nonisolated static func inspectPDFDocument(
        data: Data,
        fileName: String?,
        changeCount: Int,
        maxBytes: Int = maxDocumentFileBytes
    ) -> KeyboardClipboardItem? {
        let displayTitle: String
        if let fileName, !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            displayTitle = fileName
        } else {
            displayTitle = "Documento PDF"
        }
        let sizeLabel = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)

        // Proteção Jetsam: PDFs muito grandes degradam para anexo sem decodificar árvores CoreGraphics na extension.
        if data.count > maxBytes {
            return KeyboardClipboardItem(
                changeCount: changeCount,
                kind: .document,
                title: displayTitle,
                subtitle: "PDF • \(sizeLabel)",
                previewText: "PDF grande pronto na área de transferência. Toque no campo → Colar para anexar.",
                insertableText: nil,
                thumbnailData: nil,
                typeBadge: "PDF",
                canRunOCR: false,
                requiresFieldPasteForAttachment: true
            )
        }

        #if canImport(PDFKit)
        return autoreleasepool {
            guard let document = PDFDocument(data: data), document.pageCount > 0 else { return nil }
            let pageCount = document.pageCount
            let pageLabel = pageCount == 1 ? "1 pág." : "\(pageCount) págs."

            var thumbData: Data?
            if let firstPage = document.page(at: 0) {
                thumbData = renderPDFPageThumbnailData(page: firstPage, maxPixelSize: CGFloat(maxThumbnailPixelSize))
            }

            var extractedParts: [String] = []
            var totalChars = 0
            let limitPages = min(pageCount, maxExtractedPDFPages)
            for pageIndex in 0..<limitPages where totalChars < maxExtractedDocumentChars {
                if let rawPageText = document.page(at: pageIndex)?.string {
                    let cleaned = rawPageText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        let remaining = maxExtractedDocumentChars - totalChars
                        let slice = String(cleaned.prefix(remaining))
                        extractedParts.append(slice)
                        totalChars += slice.count
                    }
                }
            }
            let extractedText = extractedParts.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)

            if !extractedText.isEmpty {
                return KeyboardClipboardItem(
                    changeCount: changeCount,
                    kind: .document,
                    title: displayTitle,
                    subtitle: "PDF • \(pageLabel) • \(sizeLabel)",
                    previewText: makePreviewSnippet(from: extractedText, maxLength: 220),
                    insertableText: extractedText,
                    thumbnailData: thumbData,
                    typeBadge: "PDF",
                    canRunOCR: false,
                    requiresFieldPasteForAttachment: true
                )
            }

            return KeyboardClipboardItem(
                changeCount: changeCount,
                kind: .document,
                title: displayTitle,
                subtitle: "PDF • \(pageLabel) • \(sizeLabel)",
                previewText: "PDF sem texto selecionável. Use OCR pág. 1 ou toque no campo → Colar.",
                insertableText: nil,
                thumbnailData: thumbData,
                typeBadge: "PDF",
                canRunOCR: true,
                requiresFieldPasteForAttachment: true
            )
        }
        #else
        return nil
        #endif
    }

    public nonisolated static func inspectTextOrURL(
        string rawString: String,
        changeCount: Int
    ) -> KeyboardClipboardItem? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let containsWhitespaceOrNewline = trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        if !containsWhitespaceOrNewline,
           let url = URL(string: trimmed),
           let scheme = url.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = url.host,
           !host.isEmpty {
            let capped = String(trimmed.prefix(maxInsertableTextChars))
            let compactPath = url.path == "/" ? "" : url.path
            let title = compactSingleLineTitle(from: host + compactPath, fallback: host)
            return KeyboardClipboardItem(
                changeCount: changeCount,
                kind: .url,
                title: title,
                subtitle: "Link • \(scheme.uppercased())",
                previewText: makePreviewSnippet(from: capped, maxLength: 220),
                insertableText: capped,
                thumbnailData: nil,
                typeBadge: "LINK",
                canRunOCR: false,
                requiresFieldPasteForAttachment: false
            )
        }

        let capped = String(rawString.prefix(maxInsertableTextChars))
        return KeyboardClipboardItem(
            changeCount: changeCount,
            kind: .text,
            title: compactSingleLineTitle(from: capped, fallback: "Texto copiado"),
            subtitle: "Texto • \(textMetricsSummary(for: capped))",
            previewText: makePreviewSnippet(from: capped, maxLength: 240),
            insertableText: capped,
            thumbnailData: nil,
            typeBadge: "TEXTO",
            canRunOCR: false,
            requiresFieldPasteForAttachment: false
        )
    }

    public nonisolated static func inspectLocalFileURL(
        _ url: URL,
        changeCount: Int,
        hasInlineImageFallback: Bool = false
    ) -> KeyboardClipboardItem? {
        let fileName = url.lastPathComponent.isEmpty ? "Documento" : url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        let badge = ext.isEmpty ? "ARQ" : String(ext.prefix(5)).uppercased()
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0

        if ext == "pdf" {
            if fileSize > 0, fileSize <= maxDocumentFileBytes, let data = try? Data(contentsOf: url),
               let pdfItem = inspectPDFDocument(data: data, fileName: fileName, changeCount: changeCount) {
                return pdfItem
            }
        } else if imageFileExtensions.contains(ext) {
            if fileSize > 0, fileSize <= maxDocumentFileBytes, let data = try? Data(contentsOf: url),
               let thumb = makeImageThumbnailAndDimensions(from: data, maxPixelSize: maxThumbnailPixelSize) {
                return buildImageItem(
                    changeCount: changeCount,
                    fileName: fileName,
                    thumbnailData: thumb.thumbnailData,
                    width: thumb.width,
                    height: thumb.height
                )
            }
            if hasInlineImageFallback {
                // Deixa o fluxo de imagem inline ler o payload do UIPasteboard preservando o nome do arquivo.
                return nil
            }
        } else if textFileExtensions.contains(ext) {
            if fileSize > 0, fileSize <= maxTextFileBytes, let data = try? Data(contentsOf: url) {
                let text: String?
                if ext == "rtf" {
                    text = decodeRTFText(data)
                } else {
                    text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
                }
                if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let capped = String(text.prefix(maxInsertableTextChars))
                    let sizeLabel = ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
                    return KeyboardClipboardItem(
                        changeCount: changeCount,
                        kind: .document,
                        title: fileName,
                        subtitle: "\(badge) • \(sizeLabel) • \(textMetricsSummary(for: capped))",
                        previewText: makePreviewSnippet(from: capped, maxLength: 240),
                        insertableText: capped,
                        thumbnailData: nil,
                        typeBadge: badge,
                        canRunOCR: false,
                        requiresFieldPasteForAttachment: true
                    )
                }
            }
        }

        let sizeLabel = fileSize > 0
            ? ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)
            : "pronto p/ colar"
        return KeyboardClipboardItem(
            changeCount: changeCount,
            kind: .document,
            title: fileName,
            subtitle: "\(badge) • \(sizeLabel)",
            previewText: "Documento pronto na área de transferência. Toque no campo → Colar para anexar.",
            insertableText: nil,
            thumbnailData: nil,
            typeBadge: badge,
            canRunOCR: false,
            requiresFieldPasteForAttachment: true
        )
    }

    private nonisolated static func buildImageItem(
        changeCount: Int,
        fileName: String?,
        thumbnailData: Data,
        width: Int,
        height: Int
    ) -> KeyboardClipboardItem {
        let title: String
        if let fileName, !fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = fileName
        } else {
            title = "Foto copiada"
        }
        let subtitle = (width > 0 && height > 0) ? "Imagem • \(width) × \(height) px" : "Imagem copiada"
        return KeyboardClipboardItem(
            changeCount: changeCount,
            kind: .image,
            title: title,
            subtitle: subtitle,
            previewText: "Pronta para colar no campo ou extrair texto (OCR).",
            insertableText: nil,
            thumbnailData: thumbnailData,
            typeBadge: "FOTO",
            canRunOCR: true,
            requiresFieldPasteForAttachment: true
        )
    }

    private nonisolated static func permissionRestrictedItem(
        kind: KeyboardClipboardKind,
        badge: String,
        title: String,
        changeCount: Int
    ) -> KeyboardClipboardItem {
        KeyboardClipboardItem(
            changeCount: changeCount,
            kind: kind,
            title: title,
            subtitle: "Toque para liberar prévia",
            previewText: "Permita \"Colar de Outros Apps\" nos Ajustes do zspeak ou toque em Ler prévia.",
            insertableText: nil,
            thumbnailData: nil,
            typeBadge: badge,
            canRunOCR: false,
            requiresFieldPasteForAttachment: kind == .image || kind == .document,
            permissionRestricted: true
        )
    }

    private nonisolated static func makeBoundedCGImage(from data: Data, maxPixelSize: Int) -> CGImage? {
        #if canImport(ImageIO)
        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
                return nil
            }
            return makeBoundedCGImage(from: source, maxPixelSize: maxPixelSize)
        }
        #else
        return nil
        #endif
    }

    #if canImport(ImageIO)
    private nonisolated static func makeBoundedCGImage(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(32, maxPixelSize),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
    #endif

    private nonisolated static func makeBoundedCGImage(from image: UIImage, maxPixelSize: CGFloat) -> CGImage? {
        let rawW = max(1, image.size.width * image.scale)
        let rawH = max(1, image.size.height * image.scale)
        let longest = max(rawW, rawH)
        let scaleFactor = longest > maxPixelSize ? (maxPixelSize / longest) : 1.0
        let targetSize = CGSize(
            width: max(1, (rawW * scaleFactor).rounded()),
            height: max(1, (rawH * scaleFactor).rounded())
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = false
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }

    #if canImport(PDFKit)
    private nonisolated static func renderPDFPageThumbnailData(page: PDFPage, maxPixelSize: CGFloat) -> Data? {
        guard let cgImage = renderPDFPageCGImage(page: page, maxPixelSize: maxPixelSize) else { return nil }
        let uiImage = UIImage(cgImage: cgImage)
        return uiImage.jpegData(compressionQuality: 0.80) ?? uiImage.pngData()
    }

    private nonisolated static func renderPDFPageOneCGImage(from data: Data, maxPixelSize: CGFloat) -> CGImage? {
        autoreleasepool {
            guard let document = PDFDocument(data: data), let firstPage = document.page(at: 0) else { return nil }
            return renderPDFPageCGImage(page: firstPage, maxPixelSize: maxPixelSize)
        }
    }

    private nonisolated static func renderPDFPageCGImage(page: PDFPage, maxPixelSize: CGFloat) -> CGImage? {
        let box = page.bounds(for: .mediaBox)
        let rawW = max(1, box.width)
        let rawH = max(1, box.height)
        let longest = max(rawW, rawH)
        let factor = maxPixelSize / longest
        let targetSize = CGSize(
            width: max(1, (rawW * factor).rounded()),
            height: max(1, (rawH * factor).rounded())
        )
        let pageThumb = page.thumbnail(of: targetSize, for: .mediaBox)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let rendered = UIGraphicsImageRenderer(size: targetSize, format: format).image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(origin: .zero, size: targetSize))
            pageThumb.draw(in: CGRect(origin: .zero, size: targetSize))
        }
        return rendered.cgImage
    }
    #endif

    private nonisolated static func decodeRTFText(_ data: Data) -> String? {
        guard let attributed = try? NSAttributedString(
            data: data,
            options: [.documentType: NSAttributedString.DocumentType.rtf],
            documentAttributes: nil
        ) else {
            return nil
        }
        return attributed.string
    }

    private nonisolated static func compactSingleLineTitle(from text: String, fallback: String) -> String {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? fallback
        if firstLine.count <= 28 {
            return firstLine
        }
        return String(firstLine.prefix(27)) + "…"
    }

    private nonisolated static func textMetricsSummary(for text: String) -> String {
        let charCount = text.count
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count
        if lines > 1 {
            return "\(lines) linhas • \(charCount) chars"
        }
        return "\(charCount) chars"
    }

    private nonisolated static func makePreviewSnippet(from text: String, maxLength: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > maxLength else { return trimmed }
        return String(trimmed.prefix(max(1, maxLength - 1))) + "…"
    }
}
#endif

/// Edição incremental mínima aplicada diretamente no campo de texto ativo.
public struct InlineTextEdit: Equatable, Sendable {
    public let deleteCount: Int
    public let insertText: String

    public init(deleteCount: Int, insertText: String) {
        self.deleteCount = deleteCount
        self.insertText = insertText
    }
}

/// Calcula edições incrementais seguras para streaming ao vivo da transcrição no campo de texto.
public enum LiveInlineTextDiffer {
    private static let noLeadingSpaceSuffixes: Set<Character> = ["(", "["]
    private static let noLeadingSpacePrefixes: Set<Character> = [".", ",", "!", "?", ";", ":", ")", "]"]

    /// Normaliza o texto ditado e adiciona espaço inicial quando o contexto antes do cursor exige separação.
    public static func formatForInlineInsert(_ rawText: String, contextBeforeCursor: String?) -> String {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        if let lastChar = contextBeforeCursor?.last,
           !lastChar.isWhitespace,
           !lastChar.isNewline,
           !noLeadingSpaceSuffixes.contains(lastChar),
           let firstChar = trimmed.first,
           !noLeadingSpacePrefixes.contains(firstChar) {
            return " " + trimmed
        }
        return trimmed
    }

    /// Calcula remoção mínima e sufixo novo usando o maior prefixo comum, sem apagar texto alheio se o cursor mudou.
    public static func computeEdit(
        currentInserted: String,
        target: String,
        contextBeforeCursor: String?
    ) -> InlineTextEdit {
        let curChars = Array(currentInserted)
        let tgtChars = Array(target)

        var common = 0
        while common < curChars.count && common < tgtChars.count && curChars[common] == tgtChars[common] {
            common += 1
        }

        let deleteCount = curChars.count - common
        let suffixToInsert = String(tgtChars[common...])

        if deleteCount > 0 {
            let tailToDelete = String(curChars[common...])
            if let context = contextBeforeCursor, !context.hasSuffix(tailToDelete) {
                return InlineTextEdit(deleteCount: 0, insertText: target)
            }
            return InlineTextEdit(deleteCount: deleteCount, insertText: suffixToInsert)
        }

        return InlineTextEdit(deleteCount: 0, insertText: suffixToInsert)
    }

    /// Retorna quantos caracteres da prévia ao vivo podem ser removidos com segurança no cancelamento.
    public static func computeCancelDeletion(
        currentInserted: String,
        contextBeforeCursor: String?
    ) -> Int {
        guard !currentInserted.isEmpty else { return 0 }
        if let context = contextBeforeCursor, !context.hasSuffix(currentInserted) {
            return 0
        }
        return currentInserted.count
    }
}

/// Fila segura de inserção para `UIInputViewController`:
/// garante que textos emitidos durante `viewWillAppear` ou retorno do app companheiro
/// aguardem a reconexão do `UITextDocumentProxy` (`viewDidAppear`, `textDidChange` ou fallback),
/// preservando ordem FIFO, reformatando o espaçamento inicial com o contexto real do campo focado
/// e confirmando a entrega via `onDelivered` somente depois de chamar `deliverText`.
@MainActor
public final class KeyboardTextInsertionBuffer {
    private struct PendingEntry {
        let text: String
        let onDelivered: (@MainActor () -> Void)?
    }

    public private(set) var isViewAppearingOrVisible = false
    public private(set) var isInputProxyReady = false
    private var pendingEntries: [PendingEntry] = []

    public var pendingTexts: [String] {
        pendingEntries.map(\.text)
    }

    private let deliverText: @MainActor (String) -> Void
    private let contextBeforeCursor: @MainActor () -> String?
    private let hasWindow: @MainActor () -> Bool
    private let fallbackDelaySeconds: TimeInterval
    private var pendingFlushTask: Task<Void, Never>?

    public init(
        deliverText: @escaping @MainActor (String) -> Void,
        contextBeforeCursor: @escaping @MainActor () -> String? = { nil },
        hasWindow: @escaping @MainActor () -> Bool = { true },
        fallbackDelaySeconds: TimeInterval = 0.08
    ) {
        self.deliverText = deliverText
        self.contextBeforeCursor = contextBeforeCursor
        self.hasWindow = hasWindow
        self.fallbackDelaySeconds = fallbackDelaySeconds
    }

    /// Baseado estritamente no ciclo `viewWillAppear`/`viewWillDisappear`, pois `view.window`
    /// costuma permanecer não-nulo durante a animação de saída ou em segundo plano.
    public var isKeyboardVisible: Bool {
        isViewAppearingOrVisible
    }

    public func markViewWillAppear() {
        isViewAppearingOrVisible = true
    }

    public func markViewDidAppear(flushDelaySeconds: TimeInterval = 0.04) {
        isViewAppearingOrVisible = true
        isInputProxyReady = true
        flushPending(delaySeconds: flushDelaySeconds)
    }

    public func markTextDidChange(flushDelaySeconds: TimeInterval = 0.01) {
        guard isViewAppearingOrVisible else { return }
        isInputProxyReady = true
        flushPending(delaySeconds: flushDelaySeconds)
    }

    public func markViewWillDisappear() {
        isViewAppearingOrVisible = false
        isInputProxyReady = false
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        // Descarta entradas pendentes sem disparar `onDelivered`, preservando o resultado no App Group
        // para ser recuperado e colado automaticamente no próximo `viewWillAppear`.
        pendingEntries.removeAll()
    }

    public func enqueueOrInsert(_ text: String, onDelivered: (@MainActor () -> Void)? = nil) {
        guard !text.isEmpty else {
            onDelivered?()
            return
        }
        if isInputProxyReady && isViewAppearingOrVisible && hasWindow() && pendingEntries.isEmpty {
            deliverText(text)
            onDelivered?()
            return
        }
        pendingEntries.append(PendingEntry(text: text, onDelivered: onDelivered))
        scheduleFallbackFlush()
    }

    private func scheduleFallbackFlush() {
        pendingFlushTask?.cancel()
        let delayMs = UInt64(max(0, fallbackDelaySeconds * 1000.0).rounded())
        pendingFlushTask = Task { @MainActor [weak self] in
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs))
            }
            guard let self, !Task.isCancelled, !self.pendingEntries.isEmpty,
                  self.isViewAppearingOrVisible, self.hasWindow() else { return }
            self.isInputProxyReady = true
            self.flushNow()
        }
    }

    private func flushPending(delaySeconds: TimeInterval) {
        guard isInputProxyReady, !pendingEntries.isEmpty else { return }
        pendingFlushTask?.cancel()
        let delayMs = UInt64(max(0, delaySeconds * 1000.0).rounded())
        if delayMs == 0 {
            flushNow()
            return
        }
        pendingFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard let self, !Task.isCancelled else { return }
            self.flushNow()
        }
    }

    private func flushNow() {
        guard isInputProxyReady, isViewAppearingOrVisible, hasWindow(), !pendingEntries.isEmpty else { return }
        pendingFlushTask = nil
        let queued = pendingEntries
        pendingEntries.removeAll()
        for entry in queued {
            let formatted = LiveInlineTextDiffer.formatForInlineInsert(
                entry.text,
                contextBeforeCursor: contextBeforeCursor()
            )
            if !formatted.isEmpty {
                deliverText(formatted)
            }
            entry.onDelivered?()
        }
    }
}

/// Máquina de estados do teclado customizado iOS (`ZSpeakKeyboard`).
/// Comunica exclusivamente com o Mac via HTTP/long-poll — compatível com Apple ID gratuito.
@MainActor
@Observable
public final class KeyboardSessionController {
    public enum DictationState: Equatable {
        case unpaired
        case idle
        case starting
        case recording(requestId: String)
        case transcribing(requestId: String)
        case readyToInsert(text: String, latencyMs: Int?)
        case waitingReturn(requestId: String)
        case error(String)
    }

    private enum FinishAction {
        case pasteOnly
        case pasteAndSubmit
    }

    public private(set) var state: DictationState = .unpaired
    public private(set) var engineMode: TranscriptionEngineMode = .local
    public private(set) var isLocalModelInstalled = false
    public private(set) var needsModelDownload = false
    public private(set) var isMacReachable = false
    public private(set) var hasConfirmedMacOffline = false
    public private(set) var isCompanionConnected = false
    public private(set) var isActivatingMic = false
    public private(set) var needsCompanionWakeInApp = false
    public private(set) var isSleepingForBattery = false
    public private(set) var macModelName = "Parakeet Ultra"
    public private(set) var routeBadge: String = "Local"
    public private(set) var livePreviewText: String = ""
    public private(set) var recordingStartedAt: Date?
    public private(set) var lastText: String = ""
    public private(set) var lastLatencyMs: Int?
    public private(set) var hasOpenAccess = true
    public private(set) var hasPendingRetryAudio = false
    public private(set) var pendingRetryDurationSeconds: Double = 0
    public private(set) var isHistoryPresented = false
    public private(set) var historyItems: [TranscriptionHistoryItem] = []
    public private(set) var selectedHistoryItem: TranscriptionHistoryItem?
    public private(set) var isLoadingHistory = false
    public private(set) var hasMoreHistory = false
    public private(set) var hasHistoryItems = false
    public private(set) var clipboardItem: KeyboardClipboardItem?
    public private(set) var isClipboardPreviewExpanded = false
    public private(set) var isExtractingClipboardOCR = false
    public private(set) var clipboardFeedbackMessage: String?
    public var hapticEnabled: Bool {
        didSet { store.hapticEnabled = hapticEnabled }
    }
    public var autoRecordOnOpen: Bool {
        didSet { store.autoRecordOnOpen = autoRecordOnOpen }
    }

    private let store: PairingConfigStore
    private let retryStore: PendingAudioRetryStore
    private let historyStore: TranscriptionHistoryStore
    private let client: any ZSpeakRemoteClientProtocol
    private let clipboardReader: (any KeyboardClipboardReading)?
    private let onInsertText: @MainActor (String) -> Void
    private let onInsertTextDeferred: (@MainActor (String, @escaping @MainActor () -> Void) -> Void)?
    private let onSubmitInput: @MainActor () -> Void
    private let onDeleteBackward: @MainActor () -> Void
    private let contextBeforeCursor: @MainActor () -> String?
    private let onOpenURL: @MainActor (URL) -> Void
    private let documentIdentifier: (@MainActor () -> UUID?)?
    private let isKeyboardVisible: @MainActor () -> Bool
    private var dictationTarget: (requestID: String, documentID: UUID)?
    private let submitDelayMs: UInt64
    private var activeTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var localPreviewTask: Task<Void, Never>?
    private var localResultTask: Task<Void, Never>?
    private var historyLoadTask: Task<Void, Never>?
    private var pendingAutoRecordWakeTask: Task<Void, Never>?
    private var clipboardOCRTask: Task<Void, Never>?
    private var clipboardFeedbackTask: Task<Void, Never>?
    private var lastInspectedClipboardChangeCount: Int?
    private var dismissedClipboardChangeCount: Int?
    private var darwinObserver: SharedDarwinObserver?
    private var pendingLocalStartRequestID: String?
    private var pendingAutoRecordOnWake = false
    private var finishAction: FinishAction = .pasteOnly
    private var insertedLivePreview: String = ""
    private var inlineBaseContext: String?
    private let historyPageSize = 20
    private var localHistoryOffset = 0
    private var localHasMore = false
    private var remoteHistoryOffset = 0
    private var remoteHasMore = false
    private var remoteHistoryUnsupported = false

    public init(
        store: PairingConfigStore = PairingConfigStore(),
        retryStore: PendingAudioRetryStore? = nil,
        historyStore: TranscriptionHistoryStore? = nil,
        client: any ZSpeakRemoteClientProtocol = ZSpeakAPIClient(),
        clipboardReader: (any KeyboardClipboardReading)? = nil,
        onInsertText: @escaping @MainActor (String) -> Void,
        onInsertTextDeferred: (@MainActor (String, @escaping @MainActor () -> Void) -> Void)? = nil,
        onSubmitInput: @escaping @MainActor () -> Void = {},
        onOpenURL: @escaping @MainActor (URL) -> Void,
        onDeleteBackward: @escaping @MainActor () -> Void = {},
        contextBeforeCursor: @escaping @MainActor () -> String? = { nil },
        documentIdentifier: (@MainActor () -> UUID?)? = nil,
        isKeyboardVisible: @escaping @MainActor () -> Bool = { true },
        submitDelayMs: UInt64 = 45
    ) {
        self.store = store
        self.retryStore = retryStore ?? PendingAudioRetryStore(configStore: store)
        self.historyStore = historyStore ?? TranscriptionHistoryStore()
        self.client = client
        self.clipboardReader = clipboardReader
        self.onInsertText = onInsertText
        self.onInsertTextDeferred = onInsertTextDeferred
        self.onSubmitInput = onSubmitInput
        self.onOpenURL = onOpenURL
        self.onDeleteBackward = onDeleteBackward
        self.contextBeforeCursor = contextBeforeCursor
        self.documentIdentifier = documentIdentifier
        self.isKeyboardVisible = isKeyboardVisible
        self.submitDelayMs = submitDelayMs
        self.lastText = store.lastText ?? ""
        self.lastLatencyMs = store.lastLatencyMs
        self.hapticEnabled = store.hapticEnabled
        self.autoRecordOnOpen = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady
        self.hasHistoryItems = !self.lastText.isEmpty
        let historyStoreRef = self.historyStore
        let seedText = self.lastText
        let seedLatency = self.lastLatencyMs
        DispatchQueue.global(qos: .utility).async { [weak self] in
            historyStoreRef.seedFromLastTextIfEmpty(seedText, latencyMs: seedLatency)
            let hasItems = historyStoreRef.hasItems
            if hasItems {
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.hasHistoryItems = true
                }
            }
        }

        self.engineMode = store.transcriptionEngineMode
        self.isLocalModelInstalled = store.localModelInstalled
        self.needsModelDownload = (self.engineMode == .local && !self.isLocalModelInstalled)
        let loadedConfig = store.load()
        if self.engineMode == .local {
            self.routeBadge = "iPhone"
            self.state = .idle
            self.isMacReachable = true
            self.hasConfirmedMacOffline = false
            self.macModelName = "Parakeet Ultra"
            if store.isCompanionLocallyAlive() {
                self.isCompanionConnected = true
                self.isSleepingForBattery = false
                self.macModelName = store.companionModelName
            } else {
                let autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
                self.isSleepingForBattery = autoSleeping
                self.needsCompanionWakeInApp = autoSleeping
            }
        } else {
            self.routeBadge = Self.routeBadge(for: loadedConfig)
            self.state = loadedConfig == nil ? .unpaired : .idle
            if store.isCompanionLocallyAlive() {
                self.isCompanionConnected = true
                self.isSleepingForBattery = false
                self.isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable()
                self.hasConfirmedMacOffline = !self.isMacReachable && store.hasLocalHeartbeatBridge && !store.companionMacReachable
                self.macModelName = store.companionModelName
            } else {
                let autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
                self.isSleepingForBattery = autoSleeping
                self.needsCompanionWakeInApp = autoSleeping
                if store.wasMacRecentlyReachable() {
                    self.isMacReachable = true
                    self.hasConfirmedMacOffline = false
                }
            }
        }
        refreshPendingRetryState()
        self.darwinObserver = SharedDarwinObserver(
            events: [.companionStateChanged, .previewUpdated, .resultReady]
        ) { [weak self] event in
            self?.handleDarwinEvent(event)
        }
    }

    public func setOpenAccess(_ granted: Bool) {
        hasOpenAccess = granted
        if !granted {
            clearClipboardState()
        }
    }

    public func onAppear() {
        hapticEnabled = store.hapticEnabled
        autoRecordOnOpen = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady
        engineMode = store.transcriptionEngineMode
        isLocalModelInstalled = store.localModelInstalled
        needsModelDownload = (engineMode == .local && !isLocalModelInstalled)
        hasHistoryItems = !lastText.isEmpty || hasHistoryItems
        let historyStoreRef = historyStore
        let seedText = store.lastText
        let seedLatency = store.lastLatencyMs
        DispatchQueue.global(qos: .utility).async { [weak self] in
            historyStoreRef.seedFromLastTextIfEmpty(seedText, latencyMs: seedLatency)
            let hasItems = historyStoreRef.hasItems
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.hasHistoryItems = !self.lastText.isEmpty || hasItems
            }
        }
        refreshPendingRetryState()

        let config = store.load()
        if engineMode == .remote {
            guard config != nil else {
                routeBadge = "Local"
                state = .unpaired
                return
            }
            routeBadge = Self.routeBadge(for: config)
        } else {
            routeBadge = "iPhone"
            isMacReachable = true
            hasConfirmedMacOffline = false
            macModelName = "Parakeet Ultra"
        }

        if case .unpaired = state {
            state = .idle
        }
        let shouldAutoRecord = store.autoRecordOnOpen
            && store.micActivationMode == .alwaysReady
            && !store.micSessionExplicitlyDisabled
            && !needsModelDownload
        let autoSleeping: Bool
        if store.isCompanionLocallyAlive() {
            autoSleeping = false
            isCompanionConnected = true
            isSleepingForBattery = false
            needsCompanionWakeInApp = false
            if engineMode == .remote {
                isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable() || isMacReachable
                hasConfirmedMacOffline = false
            }
            macModelName = store.companionModelName
            if case .error = state, !hasPendingRetryAudio, store.companionState != "error" {
                state = .idle
            }
            if store.hasLocalHeartbeatBridge,
               !store.micSessionExplicitlyDisabled,
               !shouldAutoRecord,
               (CFAbsoluteTimeGetCurrent() - store.companionHeartbeatTimestamp) >= 5.0
                || (engineMode == .local && isLocalModelInstalled && !store.localModelLoaded) {
                store.setLocalControl(action: "ping", requestId: UUID().uuidString)
                SharedDarwinBridge.post(.localCommand)
            }
        } else {
            autoSleeping = store.hasLocalHeartbeatBridge && store.companionState == "offline" && Self.isAutoSleep(store.companionSleepReason)
            if store.hasLocalHeartbeatBridge {
                isCompanionConnected = false
                isSleepingForBattery = autoSleeping
                needsCompanionWakeInApp = autoSleeping
            } else {
                isSleepingForBattery = false
            }
            if autoSleeping, case .error = state, !hasPendingRetryAudio {
                state = .idle
            }
            if engineMode == .remote && store.wasMacRecentlyReachable() {
                isMacReachable = true
                hasConfirmedMacOffline = false
            }
            if store.hasLocalHeartbeatBridge && store.micActivationMode == .alwaysReady && !store.micSessionExplicitlyDisabled && !autoSleeping {
                store.setLocalControl(action: "ping", requestId: UUID().uuidString)
                SharedDarwinBridge.post(.localCommand)
            }
        }

        var hadPendingRecovery = false
        if store.isCompanionLocallyAlive() {
            if store.companionState == "recording",
               let activeReqID = resolvedActiveRequestID() {
                resumeActiveRecording(config: config, requestId: activeReqID)
                return
            }
            if store.companionState == "transcribing",
               let activeReqID = resolvedActiveRequestID() {
                recordingStartedAt = nil
                isCompanionConnected = true
                dictationTarget = documentIdentifier?().map { (activeReqID, $0) }
                state = .transcribing(requestId: activeReqID)
                activeTask?.cancel()
                activeTask = Task {
                    await awaitAndInsertResult(config: config, requestId: activeReqID, clearPending: true)
                }
                return
            }
        }

        if let pendingID = store.pendingRequestID, !pendingID.isEmpty {
            if store.completedResultRequestID == pendingID, store.completedResultText != nil {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: pendingID)
                }
            } else if store.isCompletedResultFresh(),
                      let completedReqID = store.completedResultRequestID?.nilIfEmpty {
                // Prioriza resultado recém-concluído (ex.: captura feita no app zspeak) sobre pendingID obsoleto.
                hadPendingRecovery = true
                store.pendingRequestID = completedReqID
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: completedReqID)
                }
            } else if store.isPendingRequestExpired(maxAge: 180) {
                store.pendingRequestID = nil
            } else {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: pendingID)
                }
            }
        } else if case .recording(let activeReqID) = state {
            if store.completedResultRequestID == activeReqID, store.completedResultText != nil {
                hadPendingRecovery = true
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: config, requestId: activeReqID)
                }
            } else {
                hadPendingRecovery = true
                resumeActiveRecording(config: config, requestId: activeReqID)
            }
        } else if let activeReqID = store.activeRecordingRequestID?.nilIfEmpty,
                  !store.isPendingRequestExpired(maxAge: 180) {
            hadPendingRecovery = true
            store.pendingRequestID = activeReqID
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: activeReqID)
            }
        } else if store.isCompletedResultFresh(),
                  let completedReqID = store.completedResultRequestID?.nilIfEmpty {
            // Recupera e cola transcrição concluída recentemente mesmo se o teclado reiniciou
            // sem passar por handleKeyboardDisappear() ou depois do companion limpar activeRecording.
            hadPendingRecovery = true
            store.pendingRequestID = completedReqID
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: completedReqID)
            }
        }

        if !hadPendingRecovery, case .waitingReturn = state {
            // Usuário voltou do app zspeak sem gravação ativa nem resultado pendente (ex.: cancelou ou expirou).
            state = .idle
        }

        pendingAutoRecordWakeTask?.cancel()
        pendingAutoRecordWakeTask = nil
        pendingAutoRecordOnWake = false
        if shouldAutoRecord, !hadPendingRecovery, state == .idle, hasOpenAccess {
            if store.isCompanionLocallyAlive() {
                startDictation(allowAppSwitchOnFailure: false)
            } else if store.hasLocalHeartbeatBridge && !autoSleeping {
                pendingAutoRecordOnWake = true
                pendingAutoRecordWakeTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(800))
                    guard let self, !Task.isCancelled else { return }
                    self.pendingAutoRecordOnWake = false
                    self.pendingAutoRecordWakeTask = nil
                }
            }
        }

        if engineMode == .remote, let config {
            Task {
                await refreshPing(config: config)
                let stillShouldAutoRecord = store.autoRecordOnOpen && store.micActivationMode == .alwaysReady && !store.micSessionExplicitlyDisabled
                if !hadPendingRecovery, stillShouldAutoRecord, state == .idle, isCompanionConnected, hasOpenAccess {
                    startDictation(allowAppSwitchOnFailure: false)
                }
            }
        }

        if !hadPendingRecovery, state == .idle, !shouldAutoRecord {
            refreshClipboardIfNeeded()
        }
    }

    public func applyPairingString(_ raw: String) -> Bool {
        guard let parsed = PairingConfig.parse(pairingString: raw) else {
            state = .error("Código inválido. Copie no app zspeak do iPhone ou Mac.")
            return false
        }
        store.save(parsed)
        routeBadge = Self.routeBadge(for: parsed)
        state = .idle
        Task {
            await refreshPing(config: parsed)
        }
        return true
    }

    private var isReadyForMode: Bool {
        engineMode == .local || store.load() != nil
    }

    private func idleStateForMode() -> DictationState {
        isReadyForMode ? .idle : .unpaired
    }

    /// Liga ou desliga o microfone em segundo plano direto do teclado sem precisar abrir Configurações.
    public func toggleMicSession() {
        guard isReadyForMode else {
            state = .unpaired
            return
        }

        if isCompanionConnected || store.isCompanionLocallyAlive() {
            switch state {
            case .recording, .transcribing, .starting, .waitingReturn:
                cancelDictation()
            case .error:
                state = .idle
            default:
                break
            }
            pendingAutoRecordOnWake = false
            isActivatingMic = false
            store.micSessionExplicitlyDisabled = true
            store.setLocalControl(action: "deactivate", requestId: UUID().uuidString)
            SharedDarwinBridge.post(.localCommand)
            store.updateCompanionHeartbeat(
                state: "offline",
                macReachable: isMacReachable,
                modelName: macModelName
            )
            isCompanionConnected = false
            return
        }

        store.micSessionExplicitlyDisabled = false
        needsCompanionWakeInApp = false
        isActivatingMic = true
        if case .error = state, !hasPendingRetryAudio {
            state = .idle
        }
        let reqID = UUID().uuidString
        store.setLocalControl(action: "activate", requestId: reqID)
        SharedDarwinBridge.post(.localCommand)

        activeTask?.cancel()
        activeTask = Task {
            for _ in 0..<30 {
                if Task.isCancelled { return }
                if store.isCompanionLocallyAlive() {
                    isActivatingMic = false
                    isCompanionConnected = true
                    needsCompanionWakeInApp = false
                    return
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            if Task.isCancelled { return }
            isActivatingMic = false
            isCompanionConnected = false
            needsCompanionWakeInApp = true
            store.clearLocalControl()
            state = .error("iOS encerrou o mic — toque em Falar")
        }
    }

    public func wakeCompanionInAppOrRetry() {
        closeClipboardPreview()
        guard isReadyForMode else {
            state = .unpaired
            return
        }
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        isActivatingMic = false
        isSleepingForBattery = false
        needsCompanionWakeInApp = false
        if case .error = state {
            state = .idle
        }
        startDictation(allowAppSwitchOnFailure: true)
    }

    public func toggleDictation() {
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        switch state {
        case .unpaired:
            return
        case .idle:
            // Em 1 único toque: tenta gravar direto no teclado via Darwin; se o iOS encerrou/dormiu o app,
            // abre zspeak://record automaticamente sem exigir 2º toque nem cair na tela de ajustes.
            startDictation(allowAppSwitchOnFailure: true)
        case .recording:
            stopAndInsert()
        case .readyToInsert:
            confirmInsertDraft()
        case .waitingReturn(let reqID):
            if engineMode == .local {
                activeTask?.cancel()
                activeTask = Task {
                    await recoverPendingRequest(config: store.load(), requestId: reqID)
                }
                return
            }
            guard let config = store.load() else {
                state = .unpaired
                return
            }
            activeTask?.cancel()
            activeTask = Task {
                await recoverPendingRequest(config: config, requestId: reqID)
            }
        case .error:
            isSleepingForBattery = false
            needsCompanionWakeInApp = false
            state = .idle
            startDictation(allowAppSwitchOnFailure: true)
        case .starting, .transcribing:
            break
        }
    }

    public func stopForReview() {
        guard case .recording(let reqID) = state else { return }
        finishAction = .pasteOnly
        stopAndTranscribe(requestId: reqID)
    }

    public func stopAndInsert() {
        guard case .recording(let reqID) = state else { return }
        finishAction = .pasteOnly
        stopAndTranscribe(requestId: reqID)
    }

    public func confirmInsertDraft(submit: Bool = false) {
        guard case .readyToInsert(let text, _) = state else { return }
        insertFormattedText(text, submit: false)
        resetInlinePreviewState()
        state = idleStateForMode()
    }

    public func discardDraft() {
        resetInlinePreviewState()
        state = idleStateForMode()
    }

    public func cancelDictation() {
        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        localResultTask?.cancel()
        localResultTask = nil
        store.pendingRequestID = nil
        store.clearActiveRecording()
        recordingStartedAt = nil
        store.clearLivePreview()
        store.publishAudioLevel(0)
        let pendingStartID = pendingLocalStartRequestID
        pendingLocalStartRequestID = nil
        pendingAutoRecordOnWake = false
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        finishAction = .pasteOnly
        resetInlinePreviewState()

        let currentReqID: String?
        switch state {
        case .recording(let id), .transcribing(let id), .waitingReturn(let id):
            currentReqID = id
        case .starting:
            currentReqID = pendingStartID
        default:
            currentReqID = nil
        }

        let locallyAlive = store.isCompanionLocallyAlive()
        if let reqID = currentReqID {
            store.setLocalControl(action: "cancel", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
        }

        activeTask?.cancel()
        activeTask = nil
        state = idleStateForMode()

        if engineMode == .remote, !locallyAlive, let reqID = currentReqID, let config = store.load() {
            Task {
                _ = try? await client.sendCommand(config: config, action: "cancel", requestId: reqID)
            }
        }
    }

    /// Preserva gravação/transcrição ativa ao minimizar o teclado (pausando apenas loops da extension) e fecha o histórico.
    public func handleKeyboardDisappear() {
        pendingAutoRecordWakeTask?.cancel()
        pendingAutoRecordWakeTask = nil
        pendingAutoRecordOnWake = false
        closeHistory()
        closeClipboardPreview()
        clearClipboardFeedback()
        switch state {
        case .recording(let reqID):
            previewTask?.cancel()
            previewTask = nil
            localPreviewTask?.cancel()
            localPreviewTask = nil
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            let startedAt = recordingStartedAt?.timeIntervalSince1970
                ?? (store.activeRecordingStartedAt > 0 ? store.activeRecordingStartedAt : Date().timeIntervalSince1970)
            store.pendingRequestID = reqID
            store.markActiveRecording(requestId: reqID, startedAt: startedAt)
        case .transcribing(let reqID):
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            store.pendingRequestID = reqID
        default:
            break
        }
    }

    public func reinsertLastText() {
        guard !lastText.isEmpty else { return }
        insertFormattedText(lastText, submit: false)
    }

    // MARK: - Prévia e Colagem da Área de Transferência (Texto, Link, Foto e Documento)

    /// Inspeciona `UIPasteboard` no máximo uma vez por `changeCount`, persistindo itens dispensados e bloqueios iOS 16+.
    public func refreshClipboardIfNeeded(force: Bool = false) {
        guard hasOpenAccess, let reader = clipboardReader else {
            clearClipboardState()
            return
        }
        let changeCount = reader.currentChangeCount()
        let persistedDismissed = dismissedClipboardChangeCount ?? store.clipboardDismissedChangeCount
        if !force {
            if persistedDismissed == changeCount {
                dismissedClipboardChangeCount = changeCount
                lastInspectedClipboardChangeCount = changeCount
                clipboardItem = nil
                closeClipboardPreview()
                return
            }
            if lastInspectedClipboardChangeCount == changeCount {
                return
            }
        } else {
            dismissedClipboardChangeCount = nil
            store.clipboardDismissedChangeCount = nil
            if store.clipboardDeniedChangeCount == changeCount {
                store.clipboardDeniedChangeCount = nil
            }
        }

        lastInspectedClipboardChangeCount = changeCount
        let allowPayloadRead = force || (store.clipboardDeniedChangeCount != changeCount)
        let item = reader.readItem(changeCount: changeCount, allowPayloadRead: allowPayloadRead)
        if let item, item.permissionRestricted {
            store.clipboardDeniedChangeCount = changeCount
        } else if store.clipboardDeniedChangeCount != nil && store.clipboardDeniedChangeCount != changeCount {
            store.clipboardDeniedChangeCount = nil
        }

        if item?.changeCount != clipboardItem?.changeCount || item == nil {
            clipboardOCRTask?.cancel()
            clipboardOCRTask = nil
            isExtractingClipboardOCR = false
        }
        clipboardItem = item
        if item == nil {
            isClipboardPreviewExpanded = false
        }
    }

    /// Alterna o card expandido de prévia da área de transferência (ou força releitura se acesso restrito).
    public func toggleClipboardPreview() {
        guard let item = clipboardItem else { return }
        if item.permissionRestricted {
            refreshClipboardIfNeeded(force: true)
            if clipboardItem != nil {
                isClipboardPreviewExpanded = true
            }
            return
        }
        isClipboardPreviewExpanded.toggle()
    }

    /// Recolhe o card expandido de prévia e cancela qualquer OCR em andamento, mantendo o chip na barra superior.
    public func closeClipboardPreview() {
        isClipboardPreviewExpanded = false
        clipboardOCRTask?.cancel()
        clipboardOCRTask = nil
        isExtractingClipboardOCR = false
    }

    /// Dispensa o item atual da área de transferência de forma persistente até uma nova cópia (`changeCount` distinto).
    public func dismissClipboardPreview() {
        if let currentCount = clipboardItem?.changeCount {
            dismissedClipboardChangeCount = currentCount
            store.clipboardDismissedChangeCount = currentCount
        }
        closeClipboardPreview()
        clipboardItem = nil
        clearClipboardFeedback()
    }

    /// Cola exatamente o texto, link ou texto extraído de documento no campo ativo preservando formatação original.
    @discardableResult
    public func insertClipboardText() -> Bool {
        guard let item = clipboardItem,
              let raw = item.insertableText,
              !raw.isEmpty else {
            return false
        }
        onInsertText(raw)
        closeClipboardPreview()
        showClipboardFeedback("Colado ✓", durationMs: 2200)
        return true
    }

    /// Executa OCR local via Apple Vision na foto ou página 1 de PDF escaneado e cola o texto extraído no campo ativo.
    public func extractAndInsertClipboardImageText() {
        guard let reader = clipboardReader,
              let item = clipboardItem,
              item.canRunOCR,
              !isExtractingClipboardOCR else {
            return
        }
        let expectedChangeCount = item.changeCount
        let expectedKind = item.kind
        isExtractingClipboardOCR = true
        clipboardOCRTask?.cancel()
        clipboardOCRTask = Task { @MainActor [weak self] in
            let recognized = await reader.recognizeTextFromCurrentAttachment(expectedKind: expectedKind)
            guard let self, !Task.isCancelled else { return }
            self.isExtractingClipboardOCR = false
            self.clipboardOCRTask = nil
            guard self.state == .idle,
                  self.hasOpenAccess,
                  self.isKeyboardVisible(),
                  self.clipboardItem?.changeCount == expectedChangeCount else {
                return
            }
            let trimmed = recognized?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmed.isEmpty {
                let formatted = LiveInlineTextDiffer.formatForInlineInsert(
                    trimmed,
                    contextBeforeCursor: self.contextBeforeCursor()
                )
                self.onInsertText(formatted.isEmpty ? trimmed : formatted)
                self.isClipboardPreviewExpanded = false
                self.showClipboardFeedback("Texto extraído e colado ✓", durationMs: 2600)
            } else {
                self.showClipboardFeedback("Nenhum texto legível encontrado", durationMs: 2600)
            }
        }
    }

    /// Confirma que a foto ou arquivo segue disponível na área de transferência e orienta a colagem nativa de anexo
    /// (exigida pelo iOS, pois `UITextDocumentProxy` só injeta texto diretamente).
    public func confirmAttachmentReadyForHostPaste() {
        guard let item = clipboardItem else { return }
        let ready = clipboardReader?.hasAttachmentReadyInPasteboard() ?? true
        guard ready else {
            refreshClipboardIfNeeded(force: true)
            showClipboardFeedback("Item não está mais na área de transferência", durationMs: 2600)
            return
        }
        isClipboardPreviewExpanded = false
        let message = item.kind == .image
            ? "Foto pronta — toque no campo → Colar"
            : "Arquivo pronto — toque no campo → Colar"
        showClipboardFeedback(message, durationMs: 4200)
    }

    private func showClipboardFeedback(_ message: String, durationMs: UInt64) {
        clipboardFeedbackTask?.cancel()
        clipboardFeedbackMessage = message
        clipboardFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(durationMs))
            guard let self, !Task.isCancelled else { return }
            self.clipboardFeedbackMessage = nil
            self.clipboardFeedbackTask = nil
        }
    }

    private func clearClipboardFeedback() {
        clipboardFeedbackTask?.cancel()
        clipboardFeedbackTask = nil
        clipboardFeedbackMessage = nil
    }

    private func clearClipboardState() {
        closeClipboardPreview()
        clearClipboardFeedback()
        clipboardItem = nil
        lastInspectedClipboardChangeCount = nil
        dismissedClipboardChangeCount = nil
    }

    // MARK: - Histórico de transcrições

    public func openHistory() {
        switch state {
        case .recording, .starting, .transcribing, .waitingReturn:
            return
        default:
            break
        }
        historyLoadTask?.cancel()
        historyLoadTask = nil
        closeClipboardPreview()
        historyStore.seedFromLastTextIfEmpty(store.lastText, latencyMs: store.lastLatencyMs)

        isHistoryPresented = true
        selectedHistoryItem = nil
        historyItems = []
        localHistoryOffset = 0
        remoteHistoryOffset = 0
        remoteHistoryUnsupported = false

        let localPage = historyStore.page(offset: 0, limit: historyPageSize)
        historyItems = localPage.items
        localHistoryOffset = localPage.items.count
        localHasMore = localPage.hasMore

        let config = store.load()
        remoteHasMore = (config != nil)
        hasMoreHistory = localHasMore || remoteHasMore
        hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty

        guard let config else { return }
        isLoadingHistory = true
        historyLoadTask = Task { [weak self] in
            await self?.fetchAndMergeRemoteHistoryPage(config: config, offset: 0)
        }
    }

    public func closeHistory() {
        historyLoadTask?.cancel()
        historyLoadTask = nil
        isHistoryPresented = false
        selectedHistoryItem = nil
        isLoadingHistory = false
    }

    public func selectHistoryItem(_ item: TranscriptionHistoryItem) {
        selectedHistoryItem = item
    }

    public func clearSelectedHistoryItem() {
        selectedHistoryItem = nil
    }

    public func loadMoreHistoryIfNeeded(currentItem: TranscriptionHistoryItem) {
        guard isHistoryPresented, !isLoadingHistory, hasMoreHistory else { return }
        guard let idx = historyItems.firstIndex(where: { $0.id == currentItem.id }) else { return }
        let thresholdIndex = max(0, historyItems.count - 3)
        guard idx >= thresholdIndex else { return }
        loadNextHistoryPage()
    }

    public func loadNextHistoryPage() {
        guard isHistoryPresented, !isLoadingHistory, hasMoreHistory else { return }

        if localHasMore {
            let nextLocal = historyStore.page(offset: localHistoryOffset, limit: historyPageSize)
            localHistoryOffset += nextLocal.items.count
            localHasMore = nextLocal.hasMore
            historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(
                existing: historyItems,
                incoming: nextLocal.items
            )
            hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty
        }

        if let config = store.load(), remoteHasMore, !remoteHistoryUnsupported {
            isLoadingHistory = true
            let offsetToFetch = remoteHistoryOffset
            historyLoadTask?.cancel()
            historyLoadTask = Task { [weak self] in
                await self?.fetchAndMergeRemoteHistoryPage(config: config, offset: offsetToFetch)
            }
        } else {
            hasMoreHistory = localHasMore || (remoteHasMore && !remoteHistoryUnsupported)
        }
    }

    public func insertHistoryItem(_ item: TranscriptionHistoryItem, submit: Bool) {
        let trimmed = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lastText = trimmed
        store.lastText = trimmed
        if let ms = item.processingMs {
            lastLatencyMs = ms
            store.lastLatencyMs = ms
        }
        insertFormattedText(trimmed, submit: submit)
        closeHistory()
    }

    private func fetchAndMergeRemoteHistoryPage(config: PairingConfig, offset: Int) async {
        defer { isLoadingHistory = false }
        do {
            guard let response = try await client.fetchHistory(
                config: config,
                offset: offset,
                limit: historyPageSize
            ) else {
                remoteHistoryUnsupported = true
                remoteHasMore = false
                hasMoreHistory = localHasMore
                return
            }
            guard !Task.isCancelled, isHistoryPresented else { return }

            let mapped = response.items.map { item in
                TranscriptionHistoryItem(
                    id: item.id,
                    text: item.text,
                    timestampEpochSeconds: item.timestampEpochSeconds,
                    durationSeconds: item.durationSeconds,
                    processingMs: item.processingMs,
                    sourceApp: item.sourceApp
                )
            }
            historyItems = TranscriptionHistoryStore.mergeUniqueNewestFirst(
                existing: historyItems,
                incoming: mapped
            )
            remoteHistoryOffset = offset + response.items.count
            remoteHasMore = response.hasMore && !response.items.isEmpty
            hasMoreHistory = localHasMore || remoteHasMore
            hasHistoryItems = !historyItems.isEmpty || !lastText.isEmpty
        } catch is CancellationError {
            return
        } catch {
            remoteHasMore = false
            hasMoreHistory = localHasMore
        }
    }

    /// Sem efeito quando a prévia vive no compositor próprio do teclado (zero IPC durante digitação).
    public func notifyManualEdit() {}

    /// Limite seguro para carregar áudio PCM em memória dentro da keyboard extension (Jetsam).
    /// Áudios maiores que ~2 MB (~65s PCM16 16 kHz) são delegados ao app companheiro.
    public static let maxExtensionRetryBytes: Int = 2 * 1_024 * 1_024

    /// Libera buffers transientes de UI/caches em resposta a aviso de memória do sistema.
    public func handleMemoryWarning() {
        historyLoadTask?.cancel()
        historyLoadTask = nil
        clipboardOCRTask?.cancel()
        clipboardOCRTask = nil
        historyItems.removeAll(keepingCapacity: false)
        selectedHistoryItem = nil
        localHistoryOffset = 0
        localHasMore = false
        remoteHistoryOffset = 0
        remoteHasMore = false
        isLoadingHistory = false
        clipboardItem = nil
        insertedLivePreview = ""
        inlineBaseContext = nil
        if case .recording = state {
            return
        }
        if case .transcribing = state {
            return
        }
        activeTask?.cancel()
        activeTask = nil
    }

    public func retryPendingAudio() {
        closeClipboardPreview()
        guard let reqID = retryStore.metadata?.requestId.nilIfEmpty,
              let pendingBytes = retryStore.fileSize(ifMatching: reqID), pendingBytes > 0 else {
            refreshPendingRetryState()
            return
        }
        dictationTarget = documentIdentifier?().map { (reqID, $0) }

        if engineMode == .local || pendingBytes > Self.maxExtensionRetryBytes {
            finishAction = .pasteOnly
            if store.isCompanionLocallyAlive() || store.hasLocalHeartbeatBridge {
                store.setLocalControl(action: "retry", requestId: reqID)
                SharedDarwinBridge.post(.localCommand)
                state = .transcribing(requestId: reqID)
                activeTask?.cancel()
                activeTask = Task {
                    await awaitAndInsertResult(config: nil, requestId: reqID, clearPending: false)
                }
            } else if let url = URL(string: "zspeak://activate") {
                onOpenURL(url)
                if pendingBytes > Self.maxExtensionRetryBytes && engineMode == .remote {
                    state = .error("Áudio grande salvo — abra o app zspeak para reenviar.")
                }
            } else {
                state = .error("Abra o app zspeak para reprocessar o áudio salvo.")
            }
            return
        }

        guard let pcmData = retryStore.load(ifMatching: reqID) else {
            refreshPendingRetryState()
            return
        }

        guard let config = store.load() else {
            state = .unpaired
            return
        }
        finishAction = .pasteOnly
        state = .transcribing(requestId: reqID)
        activeTask?.cancel()
        activeTask = Task {
            do {
                let response = try await client.transcribePCM16(
                    config: config,
                    pcmData: pcmData,
                    requestId: reqID,
                    sourceApp: "iPhone",
                    mode: "final"
                )
                guard !Task.isCancelled else { return }
                isMacReachable = true
                retryStore.clear(ifMatching: reqID)
                store.clearCompletedResult()
                refreshPendingRetryState()
                commitFinalTranscription(
                    text: response.text,
                    latencyMs: response.processingMs,
                    sequence: response.sequence,
                    requestId: response.requestId ?? reqID,
                    durationSeconds: response.durationSeconds
                )
            } catch is CancellationError {
                return
            } catch {
                retryStore.updateError(error.localizedDescription, ifMatching: reqID)
                refreshPendingRetryState()
                resetInlinePreviewState()
                state = .error(error.localizedDescription)
            }
        }
    }

    public func discardPendingRetry() {
        retryStore.clear()
        refreshPendingRetryState()
        if case .error = state {
            state = idleStateForMode()
        }
    }

    private func refreshPendingRetryState() {
        hasPendingRetryAudio = retryStore.hasPendingAudio
        pendingRetryDurationSeconds = retryStore.metadata?.durationSeconds ?? 0
    }

    // MARK: - Fluxo principal

    private func startDictation(allowAppSwitchOnFailure: Bool = true) {
        if needsModelDownload {
            if let url = URL(string: "zspeak://download-model") {
                onOpenURL(url)
            }
            return
        }
        let config = store.load()
        if engineMode == .remote, config == nil {
            state = .unpaired
            return
        }

        let reqID = UUID().uuidString
        dictationTarget = documentIdentifier?().map { (reqID, $0) }
        livePreviewText = ""
        insertedLivePreview = ""
        inlineBaseContext = nil
        finishAction = .pasteOnly
        pendingAutoRecordOnWake = false
        store.micSessionExplicitlyDisabled = false
        needsCompanionWakeInApp = false
        closeHistory()
        closeClipboardPreview()
        store.clearLivePreview()
        store.clearLocalControl()
        store.companionStartingRequestID = nil
        store.companionAckRequestID = nil
        store.publishAudioLevel(0)
        pendingLocalStartRequestID = nil

        if store.isCompanionLocallyAlive() {
            let started = Date()
            pendingLocalStartRequestID = reqID
            recordingStartedAt = started
            store.pendingRequestID = reqID
            store.markActiveRecording(requestId: reqID, startedAt: started.timeIntervalSince1970)
            store.setLocalControl(action: "start", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
            inlineBaseContext = nil
            insertedLivePreview = ""
            // Gravação local é instantânea e não espera ping do servidor nem animação de espera.
            state = .recording(requestId: reqID)
            startPreviewPolling(config: config, requestId: reqID)
            activeTask?.cancel()
            activeTask = Task {
                await awaitLocalStartAckOrFallback(
                    config: config,
                    requestId: reqID,
                    allowAppSwitchOnFailure: allowAppSwitchOnFailure
                )
            }
            return
        }

        // Modo sob demanda ou companheiro suspenso no iOS: acorda ou abre o app direto sem bloquear no servidor.
        if store.micActivationMode == .onClick && !isCompanionConnected {
            if allowAppSwitchOnFailure {
                openCompanionForImmediateRecording(requestId: reqID)
            }
            return
        }

        if store.hasLocalHeartbeatBridge && store.micActivationMode == .alwaysReady {
            let companionKnownOffline = (store.companionState == "offline")
            pendingLocalStartRequestID = reqID
            store.pendingRequestID = reqID
            store.setLocalControl(action: "start", requestId: reqID)
            SharedDarwinBridge.post(.localCommand)
            state = .starting
            activeTask?.cancel()
            activeTask = Task {
                await awaitLocalWakeAckOrOpenApp(
                    config: config,
                    requestId: reqID,
                    companionKnownOffline: companionKnownOffline,
                    allowAppSwitchOnFailure: allowAppSwitchOnFailure
                )
            }
            return
        }

        if engineMode == .local || config == nil {
            if allowAppSwitchOnFailure {
                openCompanionForImmediateRecording(requestId: reqID)
            }
            return
        }

        if let config {
            state = .starting
            activeTask?.cancel()
            activeTask = Task {
                await sendRemoteStartCommand(config: config, requestId: reqID)
            }
        }
    }

    private func isCompanionConfirmingStart(requestId: String) -> Bool {
        if store.companionStartingRequestID == requestId {
            return true
        }
        return store.companionState == "starting" && store.isCompanionLocallyAlive(maxAge: 5.0)
    }

    private func openCompanionForImmediateRecording(requestId: String) {
        isActivatingMic = false
        isCompanionConnected = false
        needsCompanionWakeInApp = false
        isSleepingForBattery = false
        recordingStartedAt = nil
        dictationTarget = documentIdentifier?().map { (requestId, $0) }
        store.pendingRequestID = requestId
        state = .waitingReturn(requestId: requestId)
        if let url = URL(string: "zspeak://record?req=\(reqIDCompat(requestId))") {
            onOpenURL(url)
        }
    }

    private func awaitLocalStartAckOrFallback(
        config: PairingConfig?,
        requestId: String,
        allowAppSwitchOnFailure: Bool
    ) async {
        var maxTicks = 80 // 1200 ms inicial
        let extendedMaxTicks = 234 // ~3510 ms quando o app confirmou "starting" (ex.: Bluetooth HFP)
        var sawExplicitOffline = false
        var tick = 0
        while tick < maxTicks {
            if Task.isCancelled { return }
            if store.companionAckRequestID == requestId {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                return
            }
            if store.companionState == "error" {
                pendingLocalStartRequestID = nil
                previewTask?.cancel()
                previewTask = nil
                localPreviewTask?.cancel()
                localPreviewTask = nil
                resetInlinePreviewState()
                state = .error(store.companionLastError ?? "Erro no microfone.")
                return
            }
            if store.localControlRequestID != requestId && store.companionState == "offline" {
                sawExplicitOffline = true
                break
            }
            if maxTicks < extendedMaxTicks && isCompanionConfirmingStart(requestId: requestId) {
                isCompanionConnected = true
                maxTicks = extendedMaxTicks
            }
            if case .recording(let current) = state, current == requestId {
                try? await Task.sleep(for: .milliseconds(15))
                tick += 1
                continue
            }
            return
        }
        if Task.isCancelled { return }
        guard case .recording(let current) = state, current == requestId, pendingLocalStartRequestID == requestId else {
            return
        }

        // Companion não confirmou ou respondeu offline: limpa o estado otimista.
        pendingLocalStartRequestID = nil
        recordingStartedAt = nil
        if store.pendingRequestID == requestId {
            store.pendingRequestID = nil
        }
        store.clearActiveRecording()
        store.companionStartingRequestID = nil
        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        let targetReqID: String
        if store.localControlRequestID == requestId {
            store.clearLocalControl()
            targetReqID = requestId
        } else if sawExplicitOffline {
            targetReqID = requestId
        } else {
            store.setLocalControl(action: "cancel", requestId: requestId)
            SharedDarwinBridge.post(.localCommand)
            targetReqID = UUID().uuidString
        }
        isCompanionConnected = false

        if !allowAppSwitchOnFailure {
            needsCompanionWakeInApp = true
            let autoSleeping = Self.isAutoSleep(store.companionSleepReason)
            isSleepingForBattery = autoSleeping
            state = autoSleeping ? .idle : .error("iOS encerrou o mic — toque em Falar")
            return
        }

        if store.micActivationMode == .alwaysReady && store.hasLocalHeartbeatBridge {
            // 1 único toque: sem tela de erro nem 2º toque — abre o app já gravando e reativando a sessão.
            openCompanionForImmediateRecording(requestId: targetReqID)
            return
        }

        // Se o bridge remoto estiver configurado e acessível, tenta disparo inline antes de abrir o app.
        if engineMode == .remote, let config, isMacReachable {
            await sendRemoteStartCommand(config: config, requestId: targetReqID)
            return
        }

        if engineMode == .local || store.hasLocalHeartbeatBridge || !isMacReachable || config == nil {
            openCompanionForImmediateRecording(requestId: targetReqID)
            return
        }

        if let config {
            await sendRemoteStartCommand(config: config, requestId: targetReqID)
        }
    }

    private func reqIDCompat(_ requestId: String) -> String { requestId }

    private func awaitLocalWakeAckOrOpenApp(
        config: PairingConfig?,
        requestId: String,
        companionKnownOffline: Bool,
        allowAppSwitchOnFailure: Bool
    ) async {
        // Sonda Darwin rápida: 300 ms se já marcado offline, 600 ms se apenas envelheceu;
        // estende para ~3,5 s assim que o app confirmar "starting" (evitando falso timeout em Bluetooth HFP).
        var maxTicks = companionKnownOffline ? 20 : 40
        let extendedMaxTicks = 234
        var sawExplicitOffline = false
        var tick = 0
        while tick < maxTicks {
            if Task.isCancelled { return }
            if case .recording(let current) = state, current == requestId {
                return
            }
            if store.companionAckRequestID == requestId {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                isSleepingForBattery = false
                needsCompanionWakeInApp = false
                inlineBaseContext = nil
                insertedLivePreview = ""
                let started = Date()
                recordingStartedAt = started
                store.markActiveRecording(requestId: requestId, startedAt: started.timeIntervalSince1970)
                state = .recording(requestId: requestId)
                startPreviewPolling(config: config, requestId: requestId)
                return
            }
            if store.companionState == "error" {
                pendingLocalStartRequestID = nil
                state = .error(store.companionLastError ?? "Erro no microfone.")
                return
            }
            if store.localControlRequestID != requestId && store.companionState == "offline" {
                sawExplicitOffline = true
                break
            }
            if maxTicks < extendedMaxTicks && isCompanionConfirmingStart(requestId: requestId) {
                isCompanionConnected = true
                isSleepingForBattery = false
                needsCompanionWakeInApp = false
                maxTicks = extendedMaxTicks
            }
            try? await Task.sleep(for: .milliseconds(15))
            tick += 1
        }
        if Task.isCancelled { return }
        guard case .starting = state, pendingLocalStartRequestID == requestId else { return }

        pendingLocalStartRequestID = nil
        store.companionStartingRequestID = nil
        if store.pendingRequestID == requestId {
            store.pendingRequestID = nil
        }
        let targetReqID: String
        if store.localControlRequestID == requestId {
            store.clearLocalControl()
            targetReqID = requestId
        } else if sawExplicitOffline {
            targetReqID = requestId
        } else {
            store.setLocalControl(action: "cancel", requestId: requestId)
            SharedDarwinBridge.post(.localCommand)
            targetReqID = UUID().uuidString
        }
        isCompanionConnected = false

        if allowAppSwitchOnFailure {
            // 1 único toque: abre zspeak://record para religar o background e começar a gravar na hora.
            openCompanionForImmediateRecording(requestId: targetReqID)
            return
        }

        needsCompanionWakeInApp = true
        let autoSleeping = Self.isAutoSleep(store.companionSleepReason)
        isSleepingForBattery = autoSleeping
        state = autoSleeping ? .idle : .error("iOS encerrou o mic — toque em Falar")
    }

    private func sendRemoteStartCommand(config: PairingConfig, requestId: String) async {
        do {
            let response = try await client.sendCommand(config: config, action: "start", requestId: requestId)
            guard !Task.isCancelled else { return }

            if response.ok {
                isMacReachable = true
                isCompanionConnected = true
                inlineBaseContext = nil
                insertedLivePreview = ""
                let started = Date()
                recordingStartedAt = started
                store.markActiveRecording(requestId: requestId, startedAt: started.timeIntervalSince1970)
                state = .recording(requestId: requestId)
                startPreviewPolling(config: config, requestId: requestId)
            } else if response.reason == "companion_offline" {
                isMacReachable = true
                isCompanionConnected = false
                store.pendingRequestID = requestId
                state = .waitingReturn(requestId: requestId)
                if let url = URL(string: "zspeak://record?req=\(requestId)") {
                    onOpenURL(url)
                }
            } else {
                state = .error(response.reason ?? "Não foi possível iniciar a gravação.")
            }
        } catch is CancellationError {
            return
        } catch {
            isMacReachable = false
            state = .error(error.localizedDescription)
        }
    }

    private func stopAndTranscribe(requestId: String) {
        let config = store.load()
        if engineMode == .remote, config == nil {
            state = .unpaired
            return
        }

        previewTask?.cancel()
        previewTask = nil
        localPreviewTask?.cancel()
        localPreviewTask = nil
        recordingStartedAt = nil
        // Captura o documento focado no momento em que o usuário confirma "Parar e colar",
        // protegendo contra hosts iOS que renovam `documentIdentifier` ao expandir a barra do teclado.
        dictationTarget = documentIdentifier?().map { (requestId, $0) }
        let locallyAlive = store.isCompanionLocallyAlive()
        store.pendingRequestID = requestId
        store.setLocalControl(action: "stop", requestId: requestId)
        SharedDarwinBridge.post(.localCommand)
        state = .transcribing(requestId: requestId)
        activeTask?.cancel()
        activeTask = Task {
            do {
                if engineMode == .remote, !locallyAlive, let config {
                    _ = try await client.sendCommand(config: config, action: "stop", requestId: requestId)
                }
                await awaitAndInsertResult(config: config, requestId: requestId, clearPending: true)
            } catch is CancellationError {
                return
            } catch {
                resetInlinePreviewState()
                state = .error(error.localizedDescription)
            }
        }
    }

    private func startPreviewPolling(config: PairingConfig?, requestId: String) {
        previewTask?.cancel()
        previewTask = nil
        if engineMode == .remote, let config, !store.hasLocalHeartbeatBridge {
            previewTask = Task { [weak self] in
                var afterVersion = 0
                while !Task.isCancelled {
                    guard let self else { return }
                    guard case .recording(let activeReqID) = self.state, activeReqID == requestId else {
                        return
                    }
                    do {
                        let preview = try await self.client.waitForPreview(
                            config: config,
                            requestId: requestId,
                            afterVersion: afterVersion,
                            waitSeconds: 5
                        )
                        guard !Task.isCancelled else { return }
                        guard case .recording(let currentReqID) = self.state, currentReqID == requestId else {
                            return
                        }
                        if preview.version > afterVersion {
                            afterVersion = preview.version
                            let trimmed = preview.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty {
                                self.livePreviewText = trimmed
                            }
                        }
                        if preview.finished {
                            return
                        }
                    } catch is CancellationError {
                        return
                    } catch {
                        try? await Task.sleep(for: .milliseconds(350))
                    }
                }
            }
        }

        localPreviewTask?.cancel()
        localPreviewTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard case .recording(let currentReqID) = self.state, currentReqID == requestId else {
                    return
                }
                if self.store.livePreviewRequestID == requestId,
                   let localText = self.store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !localText.isEmpty,
                   localText != self.livePreviewText {
                    self.livePreviewText = localText
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    private func recoverPendingRequest(config: PairingConfig?, requestId: String) async {
        // Resultado já finalizado pelo app no App Group é inserido instantaneamente sem depender da rede.
        if store.completedResultRequestID == requestId, let savedText = store.completedResultText {
            let trimmed = savedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !isKeyboardVisible() {
                return
            }
            let savedLatency = store.completedResultLatencyMs
            let savedSequence = store.lastSequence
            // Limpa o App Group somente após o texto ser efetivamente entregue ao `textDocumentProxy`
            // (protegendo contra bounce de `viewWillDisappear` antes do flush do buffer).
            commitFinalTranscription(
                text: savedText,
                latencyMs: savedLatency,
                sequence: savedSequence,
                requestId: requestId,
                persistToHistory: false,
                allowCrossSessionReturnInsert: true,
                onDelivered: { [weak self] in
                    guard let self else { return }
                    if self.store.pendingRequestID == requestId {
                        self.store.pendingRequestID = nil
                    }
                    if self.store.completedResultRequestID == requestId {
                        self.store.clearCompletedResult()
                    }
                    self.retryStore.clear(ifMatching: requestId)
                    self.refreshPendingRetryState()
                }
            )
            return
        }

        if store.isCompanionLocallyAlive() {
            if store.companionState == "transcribing" {
                dictationTarget = documentIdentifier?().map { (requestId, $0) }
                state = .transcribing(requestId: requestId)
                await awaitAndInsertResult(config: config, requestId: requestId, clearPending: true)
                return
            }
            if store.companionState == "recording" {
                resumeActiveRecording(config: config, requestId: requestId)
                return
            }
        }

        guard engineMode == .remote, let remoteConfig = config else {
            store.pendingRequestID = nil
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .idle
            return
        }

        let ping = try? await client.ping(config: remoteConfig)
        if Task.isCancelled { return }

        if let ping {
            isMacReachable = ping.ok
            hasConfirmedMacOffline = !ping.ok
            if ping.ok {
                store.markMacReachable()
            }
            let effectiveCompanionConnected: Bool
            if store.micActivationMode == .onClick || store.hasLocalHeartbeatBridge {
                effectiveCompanionConnected = store.isCompanionLocallyAlive()
            } else {
                effectiveCompanionConnected = ping.companionConnected || store.isCompanionLocallyAlive()
            }
            isCompanionConnected = effectiveCompanionConnected
            macModelName = ping.modelName

            let companionReallyRecording = ping.companionState == "recording" &&
                (!store.hasLocalHeartbeatBridge || store.isCompanionLocallyAlive())

            if companionReallyRecording {
                resumeActiveRecording(config: remoteConfig, requestId: requestId)
                return
            }

            if !effectiveCompanionConnected {
                if let quickResult = try? await client.waitForResult(config: remoteConfig, requestId: requestId, waitSeconds: 1),
                   !Task.isCancelled,
                   handleResultResponse(quickResult, clearPending: true) {
                    return
                }
                store.pendingRequestID = nil
                resetInlinePreviewState()
                refreshPendingRetryState()
                state = .error(
                    hasPendingRetryAudio
                        ? "Falha ao enviar áudio. Toque em Reenviar."
                        : "Abra o app zspeak para gravar ou ative o modo Sempre pronto."
                )
                return
            }
        }

        state = .transcribing(requestId: requestId)
        await awaitAndInsertResult(config: remoteConfig, requestId: requestId, clearPending: true)
    }

    private func awaitAndInsertResult(
        config: PairingConfig?,
        requestId: String,
        clearPending: Bool
    ) async {
        let isLocalCompanion = engineMode == .local || store.isCompanionLocallyAlive() || store.hasLocalHeartbeatBridge
        localResultTask?.cancel()
        localResultTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                guard case .transcribing(let activeReqID) = self.state, activeReqID == requestId else {
                    return
                }
                if self.consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        defer {
            localResultTask?.cancel()
            localResultTask = nil
        }

        if engineMode == .local || config == nil {
            if await waitForLocalCompanionCompletion(
                isLocalCompanion: isLocalCompanion,
                requestId: requestId,
                clearPending: clearPending
            ) {
                return
            }
            if Task.isCancelled { return }
            if clearPending { store.pendingRequestID = nil }
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .error("Tempo esgotado aguardando transcrição no iPhone.")
            return
        }

        let remoteConfig = config!
        for _ in 0..<2 {
            if Task.isCancelled { return }
            do {
                let result = try await client.waitForResult(config: remoteConfig, requestId: requestId, waitSeconds: 25)
                if Task.isCancelled { return }
                if handleResultResponse(result, clearPending: clearPending) {
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                // Se o companheiro local está tentando reenviar/transcrever em background, aguarda via App Group.
                if await waitForLocalCompanionCompletion(
                    isLocalCompanion: isLocalCompanion,
                    requestId: requestId,
                    clearPending: clearPending
                ) {
                    return
                }
                if Task.isCancelled { return }
                if clearPending { store.pendingRequestID = nil }
                resetInlinePreviewState()
                refreshPendingRetryState()
                state = .error(error.localizedDescription)
                return
            }
        }

        if await waitForLocalCompanionCompletion(
            isLocalCompanion: isLocalCompanion,
            requestId: requestId,
            clearPending: clearPending
        ) {
            return
        }
        if Task.isCancelled { return }
        if clearPending { store.pendingRequestID = nil }
        resetInlinePreviewState()
        refreshPendingRetryState()
        state = .error("Tempo esgotado aguardando transcrição do Mac.")
    }

    private func waitForLocalCompanionCompletion(
        isLocalCompanion: Bool,
        requestId: String,
        clearPending: Bool
    ) async -> Bool {
        // Verifica primeiro se o resultado já está gravado no App Group (mesmo se o companion ficou offline logo em seguida).
        if consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
            return true
        }
        guard isLocalCompanion else {
            return false
        }
        let maxIterations = engineMode == .local ? 250 : 150
        var offlineGraceTicks = 0
        for _ in 0..<maxIterations {
            if Task.isCancelled { return true }
            if consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending) {
                return true
            }
            let companionBusyOrAlive = store.companionState == "transcribing"
                || store.companionState == "recording"
                || store.isCompanionLocallyAlive()
            if companionBusyOrAlive {
                offlineGraceTicks = 0
            } else {
                offlineGraceTicks += 1
                // Pequena carência (~1,8 s) durante a transição de gravação -> transcrição -> resultado.
                if offlineGraceTicks >= 15 {
                    break
                }
            }
            try? await Task.sleep(for: .milliseconds(120))
        }
        if Task.isCancelled { return true }
        return consumeLocalCompletedResult(requestId: requestId, clearPending: clearPending)
    }

    private func handleResultResponse(_ result: RemoteResultResponse, clearPending: Bool) -> Bool {
        if let errorMessage = result.error, !errorMessage.isEmpty {
            if clearPending { store.pendingRequestID = nil }
            store.clearActiveRecording()
            resetInlinePreviewState()
            refreshPendingRetryState()
            state = .error(errorMessage)
            return true
        }

        guard result.ready else {
            return false
        }

        if clearPending { store.pendingRequestID = nil }
        store.clearCompletedResult()
        if let requestId = result.requestId { retryStore.clear(ifMatching: requestId) }
        refreshPendingRetryState()
        commitFinalTranscription(
            text: result.text ?? "",
            latencyMs: result.processingMs,
            sequence: result.sequence,
            requestId: result.requestId,
            durationSeconds: result.durationSeconds
        )
        return true
    }

    private func commitFinalTranscription(
        text rawText: String,
        latencyMs: Int?,
        sequence: Int,
        requestId: String? = nil,
        durationSeconds: Double? = nil,
        persistToHistory: Bool = true,
        allowCrossSessionReturnInsert: Bool = false,
        onDelivered: (@MainActor () -> Void)? = nil
    ) {
        let action = finishAction
        finishAction = .pasteOnly
        recordingStartedAt = nil
        store.clearActiveRecording()

        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            dictationTarget = nil
            resetInlinePreviewState()
            state = idleStateForMode()
            onDelivered?()
            return
        }

        lastText = trimmed
        lastLatencyMs = latencyMs
        store.lastText = trimmed
        store.lastLatencyMs = latencyMs
        store.lastSequence = sequence
        hasHistoryItems = true

        // Só exige confirmação manual quando o usuário trocou explicitamente para outro campo
        // durante a transcrição inline; retornos do app zspeak ou reaberturas colam direto no foco.
        let currentDocumentID = documentIdentifier?()
        let documentExplicitlyChanged: Bool
        if allowCrossSessionReturnInsert || documentIdentifier == nil {
            documentExplicitlyChanged = false
        } else if let target = dictationTarget, target.requestID == requestId {
            documentExplicitlyChanged = (currentDocumentID != nil && target.documentID != currentDocumentID)
        } else {
            documentExplicitlyChanged = false
        }
        dictationTarget = nil
        resetInlinePreviewState()
        if !documentExplicitlyChanged && isKeyboardVisible() {
            insertFormattedText(trimmed, submit: action == .pasteAndSubmit, onDelivered: onDelivered)
            state = idleStateForMode()
        } else {
            state = .readyToInsert(text: trimmed, latencyMs: latencyMs)
            onDelivered?()
        }

        if persistToHistory {
            historyStore.append(
                id: requestId ?? UUID().uuidString,
                text: trimmed,
                durationSeconds: durationSeconds,
                processingMs: latencyMs,
                sourceApp: "iPhone"
            )
        }
    }

    private func insertFormattedText(
        _ rawText: String,
        submit: Bool,
        onDelivered: (@MainActor () -> Void)? = nil
    ) {
        let finalFormatted = LiveInlineTextDiffer.formatForInlineInsert(
            rawText,
            contextBeforeCursor: contextBeforeCursor()
        )
        guard !finalFormatted.isEmpty else {
            onDelivered?()
            return
        }
        let scheduleSubmit: @MainActor () -> Void = { [weak self] in
            guard let self, submit else { return }
            if self.submitDelayMs == 0 {
                self.onSubmitInput()
            } else {
                let delay = self.submitDelayMs
                let targetDocument = self.documentIdentifier?()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(delay))
                    guard let self, self.isKeyboardVisible(),
                          self.documentIdentifier == nil || (targetDocument != nil && self.documentIdentifier?() == targetDocument)
                    else { return }
                    self.onSubmitInput()
                }
            }
        }
        if let onInsertTextDeferred {
            onInsertTextDeferred(finalFormatted) {
                onDelivered?()
                scheduleSubmit()
            }
        } else {
            onInsertText(finalFormatted)
            onDelivered?()
            scheduleSubmit()
        }
    }

    private func applyInlineEdit(_ edit: InlineTextEdit) {
        if edit.deleteCount > 0 {
            for _ in 0..<edit.deleteCount {
                onDeleteBackward()
            }
        }
        if !edit.insertText.isEmpty {
            onInsertText(edit.insertText)
        }
    }

    private func resetInlinePreviewState() {
        insertedLivePreview = ""
        livePreviewText = ""
        inlineBaseContext = nil
        recordingStartedAt = nil
    }

    private func resolvedActiveRequestID() -> String? {
        if let activeFromStore = store.activeRecordingRequestID?.nilIfEmpty {
            return activeFromStore
        }
        if case .recording(let current) = state {
            return current
        }
        if case .transcribing(let current) = state {
            return current
        }
        return store.pendingRequestID?.nilIfEmpty
            ?? store.companionAckRequestID?.nilIfEmpty
    }

    private func resumeActiveRecording(config: PairingConfig?, requestId: String) {
        store.pendingRequestID = nil
        store.clearLocalControl()
        dictationTarget = documentIdentifier?().map { (requestId, $0) }
        inlineBaseContext = nil
        insertedLivePreview = ""
        isCompanionConnected = true
        let restoredStart: Date
        if store.activeRecordingStartedAt > 0 {
            restoredStart = Date(timeIntervalSince1970: store.activeRecordingStartedAt)
        } else if let existing = recordingStartedAt {
            restoredStart = existing
        } else {
            restoredStart = Date()
        }
        recordingStartedAt = restoredStart
        store.markActiveRecording(requestId: requestId, startedAt: restoredStart.timeIntervalSince1970)
        if store.livePreviewRequestID == requestId,
           let savedPreview = store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
           !savedPreview.isEmpty {
            livePreviewText = savedPreview
        }
        state = .recording(requestId: requestId)
        startPreviewPolling(config: config, requestId: requestId)
    }

    private func consumeLocalCompletedResult(
        requestId: String,
        clearPending: Bool,
        allowCrossSessionReturnInsert: Bool = false
    ) -> Bool {
        let shouldClear = clearPending || store.pendingRequestID == requestId
        if store.completedResultRequestID == requestId,
           let savedText = store.completedResultText {
            let trimmed = savedText.trimmingCharacters(in: .whitespacesAndNewlines)
            // Se o teclado estiver oculto quando o texto chegar, preserva o resultado no App Group
            // para colar automaticamente assim que o teclado reaparecer no foco.
            if !trimmed.isEmpty && !isKeyboardVisible() {
                return false
            }
            let savedLatency = store.completedResultLatencyMs
            let savedSequence = store.lastSequence
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            // Cola primeiro no campo ativo (o app companheiro já salvou o histórico) e só limpa o App Group
            // quando o texto for efetivamente entregue ao `textDocumentProxy`.
            commitFinalTranscription(
                text: savedText,
                latencyMs: savedLatency,
                sequence: savedSequence,
                requestId: requestId,
                persistToHistory: false,
                allowCrossSessionReturnInsert: allowCrossSessionReturnInsert,
                onDelivered: { [weak self] in
                    guard let self else { return }
                    if shouldClear && self.store.pendingRequestID == requestId {
                        self.store.pendingRequestID = nil
                    }
                    if self.store.completedResultRequestID == requestId {
                        self.store.clearCompletedResult()
                    }
                    self.retryStore.clear(ifMatching: requestId)
                    self.refreshPendingRetryState()
                }
            )
            return true
        }
        if let meta = retryStore.metadata,
           meta.requestId == requestId,
           let err = meta.errorMessage,
           !err.isEmpty {
            if shouldClear { store.pendingRequestID = nil }
            resetInlinePreviewState()
            refreshPendingRetryState()
            localResultTask?.cancel()
            localResultTask = nil
            activeTask?.cancel()
            activeTask = nil
            state = .error(err)
            return true
        }
        return false
    }

    private func handleDarwinEvent(_ event: SharedDarwinEvent) {
        switch event {
        case .companionStateChanged:
            engineMode = store.transcriptionEngineMode
            isLocalModelInstalled = store.localModelInstalled
            needsModelDownload = (engineMode == .local && !isLocalModelInstalled)
            if engineMode == .local {
                routeBadge = "iPhone"
                isMacReachable = true
                hasConfirmedMacOffline = false
            }
            if let reqID = pendingLocalStartRequestID,
               store.companionAckRequestID == reqID {
                pendingLocalStartRequestID = nil
                isCompanionConnected = true
                if engineMode == .remote {
                    isMacReachable = store.companionMacReachable || store.wasMacRecentlyReachable() || isMacReachable
                    hasConfirmedMacOffline = !isMacReachable && store.hasLocalHeartbeatBridge && !store.companionMacReachable
                }
                if case .starting = state {
                    inlineBaseContext = nil
                    insertedLivePreview = ""
                    let started = Date()
                    recordingStartedAt = started
                    store.markActiveRecording(requestId: reqID, startedAt: started.timeIntervalSince1970)
                    state = .recording(requestId: reqID)
                    startPreviewPolling(config: store.load(), requestId: reqID)
                }
                return
            }
            if store.isCompanionLocallyAlive() {
                isActivatingMic = false
                isCompanionConnected = true
                isSleepingForBattery = false
                needsCompanionWakeInApp = false
                if engineMode == .remote {
                    isMacReachable = store.companionMacReachable || isMacReachable
                    if store.companionMacReachable {
                        hasConfirmedMacOffline = false
                    }
                }
                macModelName = store.companionModelName
                if case .error = state, !hasPendingRetryAudio, store.companionState != "error" {
                    state = .idle
                }
                if store.companionState == "error", case .recording = state {
                    previewTask?.cancel()
                    previewTask = nil
                    localPreviewTask?.cancel()
                    localPreviewTask = nil
                    store.pendingRequestID = nil
                    resetInlinePreviewState()
                    state = .error(store.companionLastError ?? "Erro no microfone.")
                } else if store.companionState == "error", case .starting = state {
                    pendingLocalStartRequestID = nil
                    activeTask?.cancel()
                    activeTask = nil
                    store.pendingRequestID = nil
                    state = .error(store.companionLastError ?? "Erro no microfone.")
                } else if case .transcribing(let reqID) = state,
                          store.completedResultRequestID == reqID,
                          store.completedResultText != nil {
                    _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
                } else if pendingAutoRecordOnWake {
                    pendingAutoRecordOnWake = false
                    if state == .idle,
                       hasOpenAccess,
                       !needsModelDownload,
                       store.autoRecordOnOpen,
                       store.micActivationMode == .alwaysReady {
                        startDictation(allowAppSwitchOnFailure: false)
                    }
                }
            } else if store.companionState == "offline" {
                isCompanionConnected = false
                let autoSleeping = store.hasLocalHeartbeatBridge && Self.isAutoSleep(store.companionSleepReason)
                isSleepingForBattery = autoSleeping
                needsCompanionWakeInApp = autoSleeping
            }
        case .previewUpdated:
            if case .recording(let reqID) = state,
               store.livePreviewRequestID == reqID,
               let text = store.livePreviewText?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                livePreviewText = text
            }
        case .resultReady:
            if case .transcribing(let reqID) = state {
                _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
            } else if case .recording(let reqID) = state {
                _ = consumeLocalCompletedResult(requestId: reqID, clearPending: true)
            } else if case .waitingReturn(let reqID) = state {
                _ = consumeLocalCompletedResult(
                    requestId: reqID,
                    clearPending: true,
                    allowCrossSessionReturnInsert: true
                )
            } else if store.isCompletedResultFresh(),
                      let completedReqID = store.completedResultRequestID?.nilIfEmpty {
                _ = consumeLocalCompletedResult(
                    requestId: completedReqID,
                    clearPending: true,
                    allowCrossSessionReturnInsert: true
                )
            }
        case .localCommand:
            break
        }
    }

    private func refreshPing(config: PairingConfig) async {
        routeBadge = Self.routeBadge(for: config)
        do {
            let ping = try await client.ping(config: config)
            isMacReachable = ping.ok
            hasConfirmedMacOffline = !ping.ok
            if ping.ok {
                store.markMacReachable()
            }
            if store.micActivationMode == .onClick || store.hasLocalHeartbeatBridge {
                isCompanionConnected = store.isCompanionLocallyAlive()
            } else {
                isCompanionConnected = ping.companionConnected || store.isCompanionLocallyAlive()
            }
            macModelName = ping.modelName
        } catch {
            let locallyAlive = store.isCompanionLocallyAlive()
            isMacReachable = false
            hasConfirmedMacOffline = true
            isCompanionConnected = locallyAlive
        }
    }

    private static func isAutoSleep(_ reason: CompanionSleepReason?) -> Bool {
        switch reason {
        case .idleTimeout, .screenLocked, .lowPowerMode:
            return true
        case .manual, .none:
            return false
        }
    }

    private static func routeBadge(for config: PairingConfig?) -> String {
        guard let config else { return "Local" }
        return config.baseURL.lowercased().hasPrefix("https://") ? "VPS TLS" : "Local"
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
