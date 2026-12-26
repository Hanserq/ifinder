import Foundation
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(PDFKit)
import PDFKit
#endif
#if canImport(Vision)
import Vision
#endif

/// Bounded local content extraction for text, code, PDF pages, and optional Vision OCR on images/scans.
/// Never reads cloud placeholders, symlinks, binaries, or files outside configured byte/page limits.
public enum ContentExtractor {
    public static let version = 1

    public struct Configuration: Sendable, Equatable {
        public var maxTextBytes: Int64
        public var maxPDFPages: Int
        public var maxImageDimension: Int
        public var maxLinesPerChunk: Int
        public var maxChunkCharacters: Int
        public var enableOCR: Bool
        public var minimumOCRConfidence: Float

        public static let `default` = Configuration()

        public init(
            maxTextBytes: Int64 = 2 * 1024 * 1024,
            maxPDFPages: Int = 500,
            maxImageDimension: Int = 1_280,
            maxLinesPerChunk: Int = 40,
            maxChunkCharacters: Int = 2_000,
            enableOCR: Bool = true,
            minimumOCRConfidence: Float = 0.30
        ) {
            self.maxTextBytes = max(1_024, maxTextBytes)
            self.maxPDFPages = max(1, maxPDFPages)
            self.maxImageDimension = max(128, maxImageDimension)
            self.maxLinesPerChunk = max(1, maxLinesPerChunk)
            self.maxChunkCharacters = max(128, maxChunkCharacters)
            self.enableOCR = enableOCR
            self.minimumOCRConfidence = min(1, max(0, minimumOCRConfidence))
        }
    }

    public enum Outcome: Sendable, Equatable {
        case extracted([ContentChunk])
        case skipped(ContentSkipReason)
        case failed(String)
    }

    private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "rst", "org", "rtf", "csv", "tsv", "log"
    ]

    private static let codeExtensions: Set<String> = [
        "swift", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "json", "yaml", "yml",
        "toml", "ini", "cfg", "conf", "html", "htm", "css", "scss", "xml", "sql",
        "sh", "zsh", "bash", "fish", "rs", "go", "c", "h", "cc", "cpp", "hpp",
        "m", "mm", "java", "kt", "rb", "php", "lua", "zig", "makefile", "dockerfile"
    ]

    private static let imageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "webp", "tiff", "tif", "gif", "bmp"
    ]

    private static let packageExtensions: Set<String> = [
        "app", "appex", "framework", "bundle", "plugin", "kext", "xpc",
        "photoslibrary", "xcodeproj", "xcworkspace", "playground"
    ]

    public static func sourceKind(for url: URL) -> ContentSourceKind? {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return .pdfPage }
        if textExtensions.contains(ext) { return .text }
        if imageExtensions.contains(ext) { return .imageOCR }
        // Source/config files are intentionally excluded from content indexing;
        // add coding repository folders under Settings ▸ File Search ▸ Coding Repositories.
        if codeExtensions.contains(ext) { return nil }
        return nil
    }

    public static func isPackagePath(_ path: String) -> Bool {
        path.split(separator: "/").contains { component in
            guard let dot = component.lastIndex(of: ".") else { return false }
            return packageExtensions.contains(component[component.index(after: dot)...].lowercased())
        }
    }

    public static func extract(
        url: URL,
        identity: ContentFileIdentity,
        configuration: Configuration = .default
    ) async -> Outcome {
        if isPackagePath(url.path) { return .skipped(.package) }
        guard let kind = sourceKind(for: url) else { return .skipped(.unsupportedType) }
        if Task.isCancelled { return .failed("cancelled") }

        switch kind {
        case .text, .code:
            return extractText(url: url, kind: kind, identity: identity, configuration: configuration)
        case .pdfPage:
            return await extractPDF(url: url, identity: identity, configuration: configuration)
        case .imageOCR:
            guard configuration.enableOCR else { return .skipped(.unsupportedType) }
            return await extractImageOCR(url: url, configuration: configuration)
        default:
            return .skipped(.unsupportedType)
        }
    }

    private static func extractText(
        url: URL,
        kind: ContentSourceKind,
        identity: ContentFileIdentity,
        configuration: Configuration
    ) -> Outcome {
        guard identity.byteSize > 0 else { return .skipped(.empty) }
        guard identity.byteSize <= configuration.maxTextBytes else { return .skipped(.tooLarge) }
        return ContentFileIdentity.withoutMaterializing {
            guard let handle = try? FileHandle(forReadingFrom: url) else {
                return .skipped(.unreadable)
            }
            defer { try? handle.close() }
            let probeCount = min(8_192, Int(identity.byteSize))
            guard let probe = try? handle.read(upToCount: probeCount) else {
                return .skipped(.unreadable)
            }
            if probe.contains(0) { return .skipped(.binary) }
            var data = Data()
            if Int64(probe.count) >= identity.byteSize {
                data = probe
            } else {
                guard let remainder = try? handle.readToEnd() else {
                    return .skipped(.unreadable)
                }
                data.reserveCapacity(probe.count + remainder.count)
                data.append(probe)
                data.append(remainder)
                if data.contains(0) { return .skipped(.binary) }
            }
            let text = String(decoding: data, as: UTF8.self)
            let chunks = chunkText(text, kind: kind, configuration: configuration)
            return chunks.isEmpty ? .skipped(.empty) : .extracted(chunks)
        }
    }

    static func chunkText(
        _ text: String,
        kind: ContentSourceKind,
        configuration: Configuration
    ) -> [ContentChunk] {
        var chunks: [ContentChunk] = []
        var buffer: [String] = []
        var chunkStartLine = 1
        var chunkStartByte: Int64 = 0
        var chunkBytes: Int64 = 0
        var chunkChars = 0
        var currentLine = 1
        var currentByte: Int64 = 0

        func flush() {
            let joined = buffer.joined(separator: "\n")
            let trimmed = joined.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                chunks.append(
                    ContentChunk(
                        sourceKind: kind,
                        text: joined,
                        excerpt: ContentChunk.makeExcerpt(from: trimmed),
                        location: ContentMatchLocation(
                            lineNumber: chunkStartLine,
                            byteOffset: chunkStartByte,
                            byteLength: chunkBytes)))
            }
            buffer.removeAll(keepingCapacity: true)
            chunkChars = 0
            chunkBytes = 0
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for line in lines {
            let lineStr = String(line)
            let lineByteLen = Int64(lineStr.utf8.count + 1)
            if !buffer.isEmpty,
                buffer.count >= configuration.maxLinesPerChunk
                    || chunkChars + lineStr.count > configuration.maxChunkCharacters
            {
                flush()
            }
            if buffer.isEmpty {
                chunkStartLine = currentLine
                chunkStartByte = currentByte
            }
            buffer.append(lineStr)
            chunkChars += lineStr.count + 1
            chunkBytes += lineByteLen
            currentLine += 1
            currentByte += lineByteLen
        }
        flush()
        return chunks
    }

    private static func extractPDF(
        url: URL,
        identity: ContentFileIdentity,
        configuration: Configuration
    ) async -> Outcome {
        #if canImport(PDFKit)
        guard identity.byteSize > 0 else { return .skipped(.empty) }
        return await Task.detached(priority: .utility) { () -> Outcome in
            ContentFileIdentity.withoutMaterializing {
                guard let document = PDFDocument(url: url) else {
                    return .failed("PDF could not be opened")
                }
                if document.isLocked { return .skipped(.protectedMedia) }
                let pageCount = min(document.pageCount, configuration.maxPDFPages)
                var chunks: [ContentChunk] = []
                for index in 0..<pageCount {
                    if Task.isCancelled { return .failed("cancelled") }
                    guard let page = document.page(at: index) else { continue }
                    let rawText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let finalText: String
                    if !rawText.isEmpty {
                        finalText = rawText
                    } else if configuration.enableOCR,
                        let cgImage = renderPDFPage(page, maxDimension: configuration.maxImageDimension)
                    {
                        finalText = recognizeText(
                            in: cgImage, minimumConfidence: configuration.minimumOCRConfidence)
                    } else {
                        continue
                    }
                    guard !finalText.isEmpty else { continue }
                    chunks.append(
                        ContentChunk(
                            sourceKind: .pdfPage,
                            text: finalText,
                            excerpt: ContentChunk.makeExcerpt(from: finalText),
                            location: ContentMatchLocation(pageNumber: index + 1)))
                }
                return chunks.isEmpty ? .skipped(.empty) : .extracted(chunks)
            }
        }.value
        #else
        return .skipped(.unsupportedType)
        #endif
    }

    private static func extractImageOCR(
        url: URL,
        configuration: Configuration
    ) async -> Outcome {
        #if canImport(ImageIO) && canImport(Vision)
        return await Task.detached(priority: .utility) { () -> Outcome in
            ContentFileIdentity.withoutMaterializing {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    return .skipped(.unreadable)
                }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: configuration.maxImageDimension,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                else { return .skipped(.unreadable) }
                let text = recognizeText(
                    in: cgImage, minimumConfidence: configuration.minimumOCRConfidence)
                guard !text.isEmpty else { return .skipped(.empty) }
                return .extracted([
                    ContentChunk(
                        sourceKind: .imageOCR,
                        text: text,
                        excerpt: ContentChunk.makeExcerpt(from: text))
                ])
            }
        }.value
        #else
        return .skipped(.unsupportedType)
        #endif
    }

    #if canImport(PDFKit)
    private static func renderPDFPage(_ page: PDFPage, maxDimension: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        let largest = max(bounds.width, bounds.height)
        guard largest > 0 else { return nil }
        let scale = min(2.0, CGFloat(maxDimension) / largest)
        let width = max(1, Int((bounds.width * scale).rounded(.up)))
        let height = max(1, Int((bounds.height * scale).rounded(.up)))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .mediaBox, to: context)
        return context.makeImage()
    }
    #endif

    #if canImport(Vision)
    private static func recognizeText(in image: CGImage, minimumConfidence: Float) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil, let observations = request.results else {
            return ""
        }
        var seen = Set<String>()
        var lines: [String] = []
        for observation in observations {
            guard let candidate = observation.topCandidates(1).first,
                candidate.confidence >= minimumConfidence
            else { continue }
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            let folded = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if !trimmed.isEmpty, seen.insert(folded).inserted {
                lines.append(trimmed)
            }
        }
        return lines.joined(separator: "\n")
    }
    #endif
}
