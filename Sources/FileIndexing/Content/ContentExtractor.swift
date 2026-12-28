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

/// Bounded local content extraction for text, PDF pages, and optional Vision OCR on images/scans.
/// Never reads cloud placeholders, symlinks, binaries, or files outside configured byte/page limits.
public enum ContentExtractor {
    public static let version = 2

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

    /// Stays excluded even when the user removes a default filename ignore rule or
    /// selects the vault directory directly as a scope.
    static func isProtected(_ path: String, prefixes: [String]) -> Bool {
        if prefixes.contains(where: { FileSearchScope.contains($0, path) }) { return true }
        return FileSearchPolicy.isInternalStorage(path)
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
            let maxTotal = configuration.maxTextBytes
            guard let remainingLimit = Int(exactly: maxTotal - Int64(probe.count)) else {
                return .skipped(.tooLarge)
            }
            var data = Data()
            if Int64(probe.count) >= identity.byteSize && remainingLimit == 0 {
                data = probe
            } else if Int64(probe.count) >= identity.byteSize {
                // Verify the file didn't grow past maxTextBytes after stat.
                let extra = try? handle.read(upToCount: remainingLimit + 1)
                if let extra, !extra.isEmpty {
                    if extra.count > remainingLimit { return .skipped(.tooLarge) }
                    if extra.contains(0) { return .skipped(.binary) }
                    data.reserveCapacity(probe.count + extra.count)
                    data.append(probe)
                    data.append(extra)
                } else {
                    data = probe
                }
            } else {
                guard let remainder = try? handle.read(upToCount: remainingLimit + 1) else {
                    return .skipped(.unreadable)
                }
                if remainder.count > remainingLimit { return .skipped(.tooLarge) }
                if remainder.contains(0) { return .skipped(.binary) }
                data.reserveCapacity(probe.count + remainder.count)
                data.append(probe)
                data.append(remainder)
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
        let maxLines = max(1, configuration.maxLinesPerChunk)
        let maxChars = max(1, configuration.maxChunkCharacters)
        var chunks: [ContentChunk] = []
        var buffer: [Substring] = []
        buffer.reserveCapacity(min(maxLines, 64))
        var chunkStartLine = 1
        var chunkStartByte: Int64 = 0
        var chunkBytes: Int64 = 0
        var chunkChars = 0
        var currentLine = 1
        var currentByte: Int64 = 0

        func flush() {
            guard !buffer.isEmpty else { return }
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

        func appendSegment(_ segment: Substring, lineNumber: Int, byteOffset: Int64, trailingNewline: Bool) {
            let segmentChars = segment.count
            let segmentBytes = Int64(segment.utf8.count) &+ (trailingNewline ? 1 : 0)
            let addedChars = segmentChars > Int.max - 1 ? Int.max : segmentChars + 1
            if !buffer.isEmpty,
                buffer.count >= maxLines || addedChars > maxChars - chunkChars
            {
                flush()
            }
            if buffer.isEmpty {
                chunkStartLine = lineNumber
                chunkStartByte = byteOffset
            }
            buffer.append(segment)
            chunkChars = addedChars > Int.max - chunkChars ? Int.max : chunkChars + addedChars
            chunkBytes = segmentBytes > Int64.max - chunkBytes ? Int64.max : chunkBytes + segmentBytes
        }

        func emitLine(_ line: Substring, hasNewline: Bool) {
            var remaining = line
            var segmentOffset = currentByte
            let lineCharCount = remaining.count
            if lineCharCount <= maxChars {
                appendSegment(remaining, lineNumber: currentLine, byteOffset: segmentOffset, trailingNewline: hasNewline)
                let step = Int64(remaining.utf8.count) &+ (hasNewline ? 1 : 0)
                currentByte = step > Int64.max - currentByte ? Int64.max : currentByte + step
                currentLine += 1
                return
            }
            // Split oversized single lines so one minified/log line cannot create a multi-MB chunk.
            while !remaining.isEmpty {
                let sliceEnd: String.Index
                var count = 0
                var cursor = remaining.startIndex
                var lastWhitespace: String.Index?
                let preferredMinBreak = maxChars / 2
                while cursor < remaining.endIndex && count < maxChars {
                    if remaining[cursor].isWhitespace && count >= preferredMinBreak {
                        lastWhitespace = cursor
                    }
                    cursor = remaining.index(after: cursor)
                    count += 1
                }
                if cursor < remaining.endIndex, let ws = lastWhitespace {
                    sliceEnd = remaining.index(after: ws)
                } else {
                    sliceEnd = cursor
                }
                let piece = remaining[..<sliceEnd]
                let isLastPiece = sliceEnd == remaining.endIndex
                appendSegment(
                    piece,
                    lineNumber: currentLine,
                    byteOffset: segmentOffset,
                    trailingNewline: isLastPiece && hasNewline)
                if !isLastPiece { flush() }
                let pieceBytes = Int64(piece.utf8.count) &+ (isLastPiece && hasNewline ? 1 : 0)
                segmentOffset = pieceBytes > Int64.max - segmentOffset ? Int64.max : segmentOffset + pieceBytes
                remaining = remaining[sliceEnd...]
            }
            currentByte = segmentOffset
            currentLine += 1
        }

        var index = text.startIndex
        while index < text.endIndex {
            if let newline = text[index...].firstIndex(of: "\n") {
                emitLine(text[index..<newline], hasNewline: true)
                index = text.index(after: newline)
            } else {
                emitLine(text[index...], hasNewline: false)
                break
            }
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
        return ContentFileIdentity.withoutMaterializing {
            guard let document = PDFDocument(url: url) else {
                return .failed("PDF could not be opened")
            }
            if document.isLocked { return .skipped(.protectedMedia) }
            let pageCount = min(document.pageCount, configuration.maxPDFPages)
            var chunks: [ContentChunk] = []
            for index in 0..<pageCount {
                if Task.isCancelled { return .failed("cancelled") }
                let pageText: String? = autoreleasepool {
                    guard let page = document.page(at: index) else { return nil }
                    let rawText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !rawText.isEmpty { return rawText }
                    guard configuration.enableOCR,
                        let cgImage = renderPDFPage(page, maxDimension: configuration.maxImageDimension)
                    else { return nil }
                    let recognized = recognizeText(
                        in: cgImage, minimumConfidence: configuration.minimumOCRConfidence)
                    return recognized.isEmpty ? nil : recognized
                }
                guard let finalText = pageText, !finalText.isEmpty else { continue }
                chunks.append(
                    ContentChunk(
                        sourceKind: .pdfPage,
                        text: finalText,
                        excerpt: ContentChunk.makeExcerpt(from: finalText),
                        location: ContentMatchLocation(pageNumber: index + 1)))
            }
            return chunks.isEmpty ? .skipped(.empty) : .extracted(chunks)
        }
        #else
        return .skipped(.unsupportedType)
        #endif
    }

    private static func extractImageOCR(
        url: URL,
        configuration: Configuration
    ) async -> Outcome {
        #if canImport(ImageIO) && canImport(Vision)
        return ContentFileIdentity.withoutMaterializing {
            autoreleasepool {
                if Task.isCancelled { return .failed("cancelled") }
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
        }
        #else
        return .skipped(.unsupportedType)
        #endif
    }

    #if canImport(PDFKit)
    private static func renderPDFPage(_ page: PDFPage, maxDimension: Int) -> CGImage? {
        let bounds = page.bounds(for: .mediaBox)
        guard bounds.width.isFinite, bounds.height.isFinite, bounds.width > 0, bounds.height > 0 else {
            return nil
        }
        let largest = max(bounds.width, bounds.height)
        guard largest.isFinite, largest > 0 else { return nil }
        let scale = min(2.0, CGFloat(maxDimension) / largest)
        guard scale.isFinite, scale > 0 else { return nil }
        let scaledWidth = bounds.width * scale
        let scaledHeight = bounds.height * scale
        guard scaledWidth.isFinite, scaledHeight.isFinite,
            scaledWidth <= CGFloat(maxDimension) + 1, scaledHeight <= CGFloat(maxDimension) + 1
        else { return nil }
        let width = max(1, Int(scaledWidth.rounded(.up)))
        let height = max(1, Int(scaledHeight.rounded(.up)))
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
