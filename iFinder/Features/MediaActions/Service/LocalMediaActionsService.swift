import AppKit
import CoreGraphics
import Darwin
import FileIndexing
import Foundation
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// Purely local, non-destructive `ImageIO` + `PDFKit` quick actions.
/// Zero uploads and never overwrites original files.
@MainActor
@Observable
final class LocalMediaActionsService {
    nonisolated static let entryIDPrefix = "util:media:"

    enum ImageOutputFormat: String, CaseIterable, Sendable {
        case png
        case jpeg
        case heic
        case tiff
        case webp

        var fileExtension: String {
            switch self {
            case .png: "png"
            case .jpeg: "jpg"
            case .heic: "heic"
            case .tiff: "tiff"
            case .webp: "webp"
            }
        }

        var utType: UTType {
            switch self {
            case .png: .png
            case .jpeg: .jpeg
            case .heic: .heic
            case .tiff: .tiff
            case .webp: .webP
            }
        }

        var displayName: String {
            switch self {
            case .png: "PNG"
            case .jpeg: "JPEG"
            case .heic: "HEIC"
            case .tiff: "TIFF"
            case .webp: "WebP"
            }
        }

        var isLossy: Bool {
            switch self {
            case .jpeg, .heic, .webp: true
            case .png, .tiff: false
            }
        }

        var isSupportedForWriting: Bool {
            Self.supportedWriteTypeIdentifiers().contains(utType.identifier)
        }

        static func supportedWriteTypeIdentifiers() -> Set<String> {
            Set((CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? [])
        }

        static func from(alias: String) -> ImageOutputFormat? {
            switch alias.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "png": .png
            case "jpg", "jpeg": .jpeg
            case "heic": .heic
            case "tiff": .tiff
            case "webp": .webp
            default: nil
            }
        }
    }

    enum MediaActionError: LocalizedError, Equatable, Sendable {
        case fileNotFound(String)
        case unreadableImage
        case unsupportedFormat(String)
        case invalidDimension(Int)
        case invalidQuality(Double)
        case encodingFailed
        case writeFailed
        case noPDFsSelected
        case unreadablePDF(String)
        case emptyPDF(String)
        case pdfWriteFailed
        case partialSplit(Int)
        case finderUnavailable

        var errorDescription: String? {
            switch self {
            case .fileNotFound(let name): "File not found: \(name)."
            case .unreadableImage: "Couldn’t decode the image."
            case .unsupportedFormat(let format): "\(format) export isn’t supported on this Mac."
            case .invalidDimension(let dim): "Invalid target pixel dimension: \(dim)."
            case .invalidQuality(let quality): "Quality must be between 0.0 and 1.0 (got \(quality))."
            case .encodingFailed: "Couldn’t encode the output image."
            case .writeFailed: "Couldn’t write the output file."
            case .noPDFsSelected: "Select at least one PDF file."
            case .unreadablePDF(let name): "Couldn’t open PDF: \(name)."
            case .emptyPDF(let name): "PDF has no pages: \(name)."
            case .pdfWriteFailed: "Couldn’t write the PDF output."
            case .partialSplit(let count): "Saved \(count) pages before the export stopped."
            case .finderUnavailable: "Check Finder access in System Settings › Privacy & Security › Automation."
            }
        }
    }

    enum MediaQuery: Equatable, Sendable {
        case imageMenu
        case imageCompress
        case imageResize(maxPixelDimension: Int?)
        case imageStrip
        case imageConvert(ImageOutputFormat)
        case pdfMenu
        case pdfMerge
        case pdfSplit
    }

    nonisolated static let maxResizeDimension = 16_384
    /// Bounds decoded image dimensions and memory when no resize target is supplied.
    nonisolated static let maxImageEdge = 16_384
    nonisolated static let maxImagePixels: Int64 = 100_000_000

    private nonisolated static let placeholderURL = URL(string: "ifinder://media-action")!
    private nonisolated static let defaultResizePresets = [2048, 1280, 800]

    private(set) var isRunning = false
    @ObservationIgnored private var runningTask: Task<Void, Never>?

    // MARK: - Eligibility & Unique Output Paths

    private nonisolated static let knownImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "heic", "heif", "tiff", "tif", "webp", "gif", "bmp"
    ]

    nonisolated static func canProcessImage(_ url: URL) -> Bool {
        guard isRegularLocalFile(url) else { return false }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if knownImageExtensions.contains(ext) {
            return true
        }
        guard let type = UTType(filenameExtension: ext), type.conforms(to: .image) else {
            return false
        }
        let readable = Set((CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [])
        return readable.contains(type.identifier)
    }

    nonisolated static func canProcessPDF(_ url: URL) -> Bool {
        guard isRegularLocalFile(url) else { return false }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        if ext == "pdf" { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return type.conforms(to: .pdf)
    }

    nonisolated static func uniqueOutputURL(near sourceURL: URL, suffix: String, ext: String) -> URL {
        let baseName = sourceURL.deletingPathExtension().lastPathComponent
        let directory = sourceURL.deletingLastPathComponent()
        let cleanedExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return uniqueOutputURL(
            baseName: suffix.isEmpty ? baseName : "\(baseName)-\(suffix)",
            in: directory,
            ext: cleanedExt)
    }

    private nonisolated static func pathExists(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        return errno != ENOENT
    }

    nonisolated static func uniqueOutputURL(baseName: String, in directory: URL, ext: String) -> URL {
        let cleanedExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let first = directory.appending(path: "\(baseName).\(cleanedExt)")
        if !pathExists(first) {
            return first
        }
        for index in 2...10_000 {
            let candidate = directory.appending(path: "\(baseName)-\(index).\(cleanedExt)")
            if !pathExists(candidate) {
                return candidate
            }
        }
        return directory.appending(path: "\(baseName)-\(UUID().uuidString).\(cleanedExt)")
    }

    /// Encode away from the final path. Only publish complete files, with no replacement
    /// even if a second operation takes the proposed name while the encoder is running.
    private nonisolated static func withStagingDirectory<T>(
        in directory: URL, _ body: (URL) throws -> T
    ) throws -> T {
        let staging = directory.appending(path: ".ifinder-media-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: staging) }
        return try body(staging)
    }

    nonisolated static func publish(_ staged: URL, to destination: URL) throws {
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw MediaActionError.writeFailed
        }
    }

    private nonisolated static func stagePDF(_ document: PDFDocument, to url: URL) throws {
        guard document.write(to: url),
            PDFDocument(url: url)?.pageCount == document.pageCount
        else { throw MediaActionError.pdfWriteFailed }
    }

    // MARK: - Image Operations (Pure ImageIO + CoreGraphics)

    nonisolated static func compressImage(at url: URL, quality: Double = 0.72) throws -> URL {
        guard (0.0...1.0).contains(quality), quality.isFinite else {
            throw MediaActionError.invalidQuality(quality)
        }
        let source = try openImageSource(at: url)
        let format = compressionOutputFormat(for: source)
        guard format.isSupportedForWriting else {
            throw MediaActionError.unsupportedFormat(format.displayName)
        }
        let image = try loadUprightImage(from: source, maxPixelDimension: nil)
        let outputURL = uniqueOutputURL(near: url, suffix: "compressed", ext: format.fileExtension)
        try writeImage(image, to: outputURL, format: format, quality: quality)
        return outputURL
    }

    nonisolated static func convertImage(
        at url: URL,
        to format: ImageOutputFormat,
        quality: Double = 0.85
    ) throws -> URL {
        guard (0.0...1.0).contains(quality), quality.isFinite else {
            throw MediaActionError.invalidQuality(quality)
        }
        guard format.isSupportedForWriting else {
            throw MediaActionError.unsupportedFormat(format.displayName)
        }
        let source = try openImageSource(at: url)
        let image = try loadUprightImage(from: source, maxPixelDimension: nil)
        let outputURL = uniqueOutputURL(near: url, suffix: "converted", ext: format.fileExtension)
        try writeImage(image, to: outputURL, format: format, quality: quality)
        return outputURL
    }

    nonisolated static func resizeImage(at url: URL, maxPixelDimension: Int) throws -> URL {
        guard maxPixelDimension >= 1, maxPixelDimension <= Self.maxResizeDimension else {
            throw MediaActionError.invalidDimension(maxPixelDimension)
        }
        let source = try openImageSource(at: url)
        let format = preferredOutputFormat(for: source)
        guard format.isSupportedForWriting else {
            throw MediaActionError.unsupportedFormat(format.displayName)
        }
        let image = try loadUprightImage(from: source, maxPixelDimension: maxPixelDimension)
        let outputURL = uniqueOutputURL(
            near: url, suffix: "\(maxPixelDimension)px", ext: format.fileExtension)
        try writeImage(image, to: outputURL, format: format, quality: 0.88)
        return outputURL
    }

    /// Re-encodes pixel data with orientation baked in, omitting EXIF/GPS/TIFF/IPTC dictionaries.
    nonisolated static func stripMetadata(at url: URL) throws -> URL {
        let source = try openImageSource(at: url)
        let format = preferredOutputFormat(for: source)
        guard format.isSupportedForWriting else {
            throw MediaActionError.unsupportedFormat(format.displayName)
        }
        let image = try loadUprightImage(from: source, maxPixelDimension: nil)
        let outputURL = uniqueOutputURL(near: url, suffix: "clean", ext: format.fileExtension)
        try writeImage(image, to: outputURL, format: format, quality: 0.92)
        return outputURL
    }

    // MARK: - PDF Operations (Pure PDFKit)

    nonisolated static func mergePDFs(_ urls: [URL], outputDirectory: URL? = nil) throws -> URL {
        guard !urls.isEmpty else { throw MediaActionError.noPDFsSelected }
        let merged = PDFDocument()
        var expectedTotalPages = 0
        for url in urls {
            try validateInputFile(url, unreadableError: .unreadablePDF(url.lastPathComponent))
            guard let document = PDFDocument(url: url) else {
                throw MediaActionError.unreadablePDF(url.lastPathComponent)
            }
            guard document.pageCount > 0 else {
                throw MediaActionError.emptyPDF(url.lastPathComponent)
            }
            expectedTotalPages += document.pageCount
            for pageIndex in 0..<document.pageCount {
                guard let original = document.page(at: pageIndex) else {
                    throw MediaActionError.unreadablePDF(url.lastPathComponent)
                }
                let page = (original.copy() as? PDFPage) ?? original
                merged.insert(page, at: merged.pageCount)
            }
        }
        guard merged.pageCount > 0 else {
            throw MediaActionError.emptyPDF(urls[0].lastPathComponent)
        }
        guard merged.pageCount == expectedTotalPages else {
            throw MediaActionError.pdfWriteFailed
        }
        let directory = outputDirectory ?? urls[0].deletingLastPathComponent()
        guard !isProtectedPath(directory) else { throw MediaActionError.pdfWriteFailed }
        let outputURL = uniqueOutputURL(baseName: "merged", in: directory, ext: "pdf")
        try withStagingDirectory(in: directory) { staging in
            let staged = staging.appending(path: "merged.pdf")
            try stagePDF(merged, to: staged)
            guard PDFDocument(url: staged)?.pageCount == expectedTotalPages else {
                throw MediaActionError.pdfWriteFailed
            }
            try publish(staged, to: outputURL)
        }
        return outputURL
    }

    nonisolated static func splitPDF(at url: URL, outputDirectory: URL? = nil) throws -> [URL] {
        try validateInputFile(url, unreadableError: .unreadablePDF(url.lastPathComponent))
        guard let document = PDFDocument(url: url) else {
            throw MediaActionError.unreadablePDF(url.lastPathComponent)
        }
        guard document.pageCount > 0 else {
            throw MediaActionError.emptyPDF(url.lastPathComponent)
        }
        let baseName = url.deletingPathExtension().lastPathComponent
        let directory = outputDirectory ?? url.deletingLastPathComponent()
        guard !isProtectedPath(directory) else { throw MediaActionError.pdfWriteFailed }
        return try withStagingDirectory(in: directory) { staging in
            var pages: [(staged: URL, destination: URL)] = []
            for pageIndex in 0..<document.pageCount {
                try autoreleasepool {
                    guard let original = document.page(at: pageIndex) else {
                        throw MediaActionError.unreadablePDF(url.lastPathComponent)
                    }
                    let page = (original.copy() as? PDFPage) ?? original
                    let single = PDFDocument()
                    single.insert(page, at: 0)
                    let outputURL = uniqueOutputURL(
                        baseName: "\(baseName)-page-\(pageIndex + 1)", in: directory, ext: "pdf")
                    let staged = staging.appending(path: "\(pageIndex).pdf")
                    try stagePDF(single, to: staged)
                    pages.append((staged, outputURL))
                }
            }
            // Never roll back by deleting a public path. Another writer could now own it.
            for (index, page) in pages.enumerated() {
                do {
                    try publish(page.staged, to: page.destination)
                } catch {
                    if index == 0 { throw error }
                    throw MediaActionError.partialSplit(index)
                }
            }
            return pages.map { $0.destination }
        }
    }

    // MARK: - Finder Selection

    /// Keep Automation waits outside the UI process. JSON preserves filenames with newlines.
    nonisolated static func finderSelectionURLs() async throws -> [URL] {
        let source = """
            const finder = Application("Finder");
            JSON.stringify(finder.running() ? finder.selection().map(item => item.url()) : []);
            """
        guard let result = try? await ToolRunner.run(
            URL(filePath: "/usr/bin/osascript"), ["-l", "JavaScript", "-e", source], timeout: 30),
            result.succeeded,
            let urls = try? JSONDecoder().decode([URL].self, from: Data(result.output.utf8))
        else { throw MediaActionError.finderUnavailable }
        return urls.filter(\.isFileURL)
    }

    // MARK: - Launcher Query Matching & Entries

    nonisolated static func matches(_ rawQuery: String) -> Bool {
        parseQuery(rawQuery) != nil
    }

    nonisolated static func parseQuery(_ rawQuery: String) -> MediaQuery? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()

        if lower == "img" { return .imageMenu }
        if lower == "img compress" { return .imageCompress }
        if lower == "img strip" { return .imageStrip }
        if lower == "img resize" { return .imageResize(maxPixelDimension: nil) }
        if lower.hasPrefix("img resize ") {
            let raw = lower.dropFirst("img resize ".count).trimmingCharacters(in: .whitespaces)
            let stripped = raw.hasSuffix("px") ? String(raw.dropLast(2)) : raw
            guard !stripped.isEmpty,
                stripped.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
                let dim = Int(stripped),
                (1...Self.maxResizeDimension).contains(dim)
            else { return nil }
            return .imageResize(maxPixelDimension: dim)
        }
        if lower.hasPrefix("img to ") {
            let alias = String(lower.dropFirst("img to ".count)).trimmingCharacters(in: .whitespaces)
            guard let format = ImageOutputFormat.from(alias: alias) else { return nil }
            return .imageConvert(format)
        }
        if lower == "pdf" { return .pdfMenu }
        if lower == "pdf merge" { return .pdfMerge }
        if lower == "pdf split" { return .pdfSplit }
        return nil
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let query = Self.parseQuery(rawQuery) else { return [] }
        switch query {
        case .imageMenu:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:compress",
                    name: "Compress Selected Images",
                    subtitle: "Shrink Finder selection locally · non-destructive",
                    symbol: "arrow.down.right.and.arrow.up.left",
                    tint: .purple),
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:resize:1280",
                    name: "Resize Selected Images (1280 px)",
                    subtitle: "Keep aspect ratio · never upscales · non-destructive",
                    symbol: "arrow.up.left.and.arrow.down.right",
                    tint: .purple),
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:strip",
                    name: "Strip Image Metadata",
                    subtitle: "Remove EXIF/GPS/TIFF/IPTC locally · keeps orientation",
                    symbol: "eye.slash",
                    tint: .indigo),
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:to:png",
                    name: "Convert Selected Images to PNG",
                    subtitle: "Save lossless PNG siblings in Finder",
                    symbol: "photo",
                    tint: .blue),
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:to:jpeg",
                    name: "Convert Selected Images to JPEG",
                    subtitle: "Save JPEG siblings in Finder",
                    symbol: "photo",
                    tint: .blue)
            ]
        case .imageCompress:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:compress",
                    name: "Compress Selected Images",
                    subtitle: "Quality 72% · saves sibling copy · never overwrites",
                    symbol: "arrow.down.right.and.arrow.up.left",
                    tint: .purple)
            ]
        case .imageResize(let maxDimension):
            let dimensions = maxDimension.map { [$0] } ?? Self.defaultResizePresets
            return dimensions.map { dim in
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:resize:\(dim)",
                    name: "Resize Selected Images to \(dim) px",
                    subtitle: "Longest edge max \(dim) px · never upscales",
                    symbol: "arrow.up.left.and.arrow.down.right",
                    tint: .purple)
            }
        case .imageStrip:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:strip",
                    name: "Strip Metadata from Selected Images",
                    subtitle: "Removes EXIF, GPS, TIFF, and IPTC locally",
                    symbol: "eye.slash",
                    tint: .indigo)
            ]
        case .imageConvert(let format):
            let subtitle = format.isSupportedForWriting
                ? "Convert Finder selection to \(format.displayName) · non-destructive"
                : "\(format.displayName) export isn’t supported on this Mac"
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)img:to:\(format.rawValue)",
                    name: "Convert Selected Images to \(format.displayName)",
                    subtitle: subtitle,
                    symbol: "photo",
                    tint: format.isSupportedForWriting ? .blue : .gray)
            ]
        case .pdfMenu:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)pdf:merge",
                    name: "Merge Selected PDFs",
                    subtitle: "Combine Finder selection into merged.pdf",
                    symbol: "doc.on.doc",
                    tint: .red),
                mediaEntry(
                    id: "\(Self.entryIDPrefix)pdf:split",
                    name: "Split Selected PDF into Pages",
                    subtitle: "Write one PDF per page as sibling files",
                    symbol: "scissors",
                    tint: .red)
            ]
        case .pdfMerge:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)pdf:merge",
                    name: "Merge Selected PDFs",
                    subtitle: "Combine Finder selection into merged.pdf",
                    symbol: "doc.on.doc",
                    tint: .red)
            ]
        case .pdfSplit:
            return [
                mediaEntry(
                    id: "\(Self.entryIDPrefix)pdf:split",
                    name: "Split Selected PDF into Pages",
                    subtitle: "Write one PDF per page as sibling files",
                    symbol: "scissors",
                    tint: .red)
            ]
        }
    }

    func actionTitle(for entry: AppEntry) -> String {
        entry.id.hasPrefix("\(Self.entryIDPrefix)pdf:")
            ? String(localized: "Run PDF Action")
            : String(localized: "Run Image Action")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        let actionID = String(entry.id.dropFirst(Self.entryIDPrefix.count))
        core.paletteCoordinator.hidePalette(restoreFocus: true)
        guard !isRunning else {
            core.showMessage("Another media action is already running", tone: .danger)
            return
        }
        isRunning = true
        runningTask = Task { [weak self] in
            defer {
                self?.isRunning = false
                self?.runningTask = nil
            }
            do {
                let selection = try await Self.finderSelectionURLs()
                await Self.runAction(actionID, selection: selection, core: core)
            } catch {
                core.showMessage(error.localizedDescription, tone: .danger)
            }
        }
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        guard entry.id.hasPrefix(Self.entryIDPrefix) else { return nil }
        return PopoverMenuContent(
            header: entry.name,
            items: [
                PopoverMenuItem(
                    title: actionTitle(for: entry),
                    systemImage: "play.fill",
                    shortcut: "↵"
                ) {
                    self.activate(entry, core: core)
                }
            ])
    }

    private func mediaEntry(
        id: String, name: String, subtitle: String, symbol: String, tint: IconTint
    ) -> AppEntry {
        AppEntry(
            id: id,
            name: name,
            url: Self.placeholderURL,
            bundleID: nil,
            kind: .command,
            subtitle: subtitle,
            iconOverride: .tile(symbol: symbol, tint: tint))
    }

    private static func runAction(_ actionID: String, selection: [URL], core: AppCore) async {
        if actionID.hasPrefix("img:") {
            let images = selection.filter(canProcessImage)
            guard !images.isEmpty else {
                core.showMessage("Select one or more images in Finder first", tone: .danger)
                return
            }
            let outcome: Result<[URL], Error> = await Task.detached(priority: .userInitiated) {
                do {
                    var outputs: [URL] = []
                    for url in images {
                        if actionID == "img:compress" {
                            outputs.append(try compressImage(at: url))
                        } else if actionID == "img:strip" {
                            outputs.append(try stripMetadata(at: url))
                        } else if actionID.hasPrefix("img:resize:"),
                            let dim = Int(actionID.dropFirst("img:resize:".count))
                        {
                            outputs.append(try resizeImage(at: url, maxPixelDimension: dim))
                        } else if actionID.hasPrefix("img:to:"),
                            let format = ImageOutputFormat.from(
                                alias: String(actionID.dropFirst("img:to:".count)))
                        {
                            outputs.append(try convertImage(at: url, to: format))
                        }
                    }
                    return .success(outputs)
                } catch {
                    return .failure(error)
                }
            }.value
            switch outcome {
            case .success(let outputs):
                NSWorkspace.shared.activateFileViewerSelecting(outputs)
                let label = outputs.count == 1
                    ? "Saved \(outputs[0].lastPathComponent)"
                    : "Saved \(outputs.count) files"
                core.showMessage(label)
            case .failure(let error):
                core.showMessage(error.localizedDescription, tone: .danger)
            }
            return
        }

        let pdfs = selection.filter(canProcessPDF)
        if actionID == "pdf:merge" {
            guard pdfs.count >= 2 else {
                core.showMessage("Select at least 2 PDFs in Finder to merge", tone: .danger)
                return
            }
            let outcome: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
                Result { try mergePDFs(pdfs) }
            }.value
            switch outcome {
            case .success(let output):
                NSWorkspace.shared.activateFileViewerSelecting([output])
                core.showMessage("Merged \(pdfs.count) PDFs → \(output.lastPathComponent)")
            case .failure(let error):
                core.showMessage(error.localizedDescription, tone: .danger)
            }
        } else if actionID == "pdf:split" {
            guard let pdf = pdfs.first else {
                core.showMessage("Select a PDF in Finder to split", tone: .danger)
                return
            }
            let outcome: Result<[URL], Error> = await Task.detached(priority: .userInitiated) {
                Result { try splitPDF(at: pdf) }
            }.value
            switch outcome {
            case .success(let outputs):
                NSWorkspace.shared.activateFileViewerSelecting(outputs)
                core.showMessage("Split into \(outputs.count) PDF pages")
            case .failure(let error):
                core.showMessage(error.localizedDescription, tone: .danger)
            }
        }
    }

    // MARK: - Private ImageIO Helpers

    private nonisolated static func isProtectedPath(_ url: URL) -> Bool {
        if FileSearchPolicy.isInternalStorage(url.path) { return true }
        let resolved = url.resolvingSymlinksInPath()
        if FileSearchPolicy.isInternalStorage(resolved.path) { return true }
        if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            let bundleID = Bundle.main.bundleIdentifier ?? "local.hanser.ifinder"
            let vaultRoot = appSupport
                .appendingPathComponent(bundleID, isDirectory: true)
                .appendingPathComponent("PrivateVault", isDirectory: true)
            if PrivateVaultStorage.contains(vaultRoot, resolved)
                || PrivateVaultStorage.contains(resolved, vaultRoot)
            {
                return true
            }
        }
        return false
    }

    private nonisolated static func isRegularLocalFile(_ url: URL) -> Bool {
        guard url.isFileURL, url.host?.isEmpty != false,
            !url.path.isEmpty, !url.path.utf8.contains(0),
            !isProtectedPath(url)
        else { return false }
        var info = stat()
        guard lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == S_IFREG,
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { return false }
        return true
    }

    private nonisolated static func validateInputFile(
        _ url: URL, unreadableError: MediaActionError
    ) throws {
        guard url.isFileURL, url.host?.isEmpty != false,
            !url.path.isEmpty, !url.path.utf8.contains(0),
            !isProtectedPath(url)
        else { throw unreadableError }
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT {
                throw MediaActionError.fileNotFound(url.lastPathComponent)
            }
            throw unreadableError
        }
        guard info.st_mode & S_IFMT == S_IFREG,
            info.st_flags & UInt32(SF_DATALESS) == 0
        else { throw unreadableError }
    }

    private nonisolated static func openImageSource(at url: URL) throws -> CGImageSource {
        try validateInputFile(url, unreadableError: .unreadableImage)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            CGImageSourceGetCount(source) > 0
        else {
            throw MediaActionError.unreadableImage
        }
        return source
    }

    private nonisolated static func compressionOutputFormat(for source: CGImageSource) -> ImageOutputFormat {
        if let typeID = CGImageSourceGetType(source) as String?,
            let format = ImageOutputFormat.allCases.first(where: { $0.utType.identifier == typeID }),
            format.isLossy,
            format.isSupportedForWriting
        {
            return format
        }
        return .jpeg
    }

    private nonisolated static func preferredOutputFormat(for source: CGImageSource) -> ImageOutputFormat {
        if let typeID = CGImageSourceGetType(source) as String?,
            let format = ImageOutputFormat.allCases.first(where: { $0.utType.identifier == typeID }),
            format.isSupportedForWriting
        {
            return format
        }
        return .png
    }

    /// Loads pixels with EXIF orientation baked in and optionally downscales without ever upscaling.
    private nonisolated static func loadUprightImage(
        from source: CGImageSource,
        maxPixelDimension: Int?
    ) throws -> CGImage {
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let rawWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value ?? 1
        let swapsAxes = (5...8).contains(orientation)
        let orientedWidth = swapsAxes ? rawHeight : rawWidth
        let orientedHeight = swapsAxes ? rawWidth : rawHeight
        let longestEdge = max(orientedWidth, orientedHeight)

        if maxPixelDimension == nil, orientedWidth > 0, orientedHeight > 0 {
            guard longestEdge <= Self.maxImageEdge,
                Int64(orientedWidth) * Int64(orientedHeight) <= Self.maxImagePixels
            else {
                throw MediaActionError.unreadableImage
            }
        }

        if longestEdge > 0 {
            let effectiveMax = maxPixelDimension.map { min(longestEdge, $0) } ?? longestEdge
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: effectiveMax,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return thumbnail
            }
        }

        guard let fallback = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw MediaActionError.unreadableImage
        }
        if maxPixelDimension == nil {
            let fallbackLongest = max(fallback.width, fallback.height)
            guard fallbackLongest <= Self.maxImageEdge,
                Int64(fallback.width) * Int64(fallback.height) <= Self.maxImagePixels
            else {
                throw MediaActionError.unreadableImage
            }
        }
        if let maxPixelDimension, max(fallback.width, fallback.height) > maxPixelDimension {
            let scale = Double(maxPixelDimension) / Double(max(fallback.width, fallback.height))
            let targetWidth = max(1, Int((Double(fallback.width) * scale).rounded()))
            let targetHeight = max(1, Int((Double(fallback.height) * scale).rounded()))
            guard let scaled = redraw(fallback, width: targetWidth, height: targetHeight) else {
                throw MediaActionError.unreadableImage
            }
            return scaled
        }
        return fallback
    }

    private nonisolated static func redraw(_ image: CGImage, width: Int, height: Int) -> CGImage? {
        let colorSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let targetColorSpace = colorSpace.model == .rgb ? colorSpace : CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: targetColorSpace,
            bitmapInfo: bitmapInfo)
        else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    private nonisolated static func writeImage(
        _ image: CGImage,
        to outputURL: URL,
        format: ImageOutputFormat,
        quality: Double
    ) throws {
        try withStagingDirectory(in: outputURL.deletingLastPathComponent()) { staging in
            let staged = staging.appending(path: "image." + format.fileExtension)
            try encodeImage(image, to: staged, format: format, quality: quality)
            try publish(staged, to: outputURL)
        }
    }

    private nonisolated static func encodeImage(
        _ image: CGImage, to outputURL: URL, format: ImageOutputFormat, quality: Double
    ) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            outputURL as CFURL,
            format.utType.identifier as CFString,
            1,
            nil)
        else {
            throw MediaActionError.encodingFailed
        }
        var properties: [CFString: Any] = [:]
        if format.isLossy {
            properties[kCGImageDestinationLossyCompressionQuality] = quality
        }
        if format == .jpeg {
            properties[kCGImageDestinationBackgroundColor] = CGColor(gray: 1, alpha: 1)
        }
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw MediaActionError.writeFailed
        }
    }
}
