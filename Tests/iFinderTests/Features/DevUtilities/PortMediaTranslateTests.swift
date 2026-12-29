import CoreGraphics
import Foundation
import ImageIO
import PDFKit
import Testing
import UniformTypeIdentifiers

@testable import iFinder

@MainActor
struct PortMediaTranslateTests {
    // MARK: - E16: PortManagerService

    @Test func portQueryMatchingRejectsOrdinaryWords() {
        for accepted in ["port", "ports", "PORT", "port 3000", "port 80", "kill port 8080", "kill port"] {
            #expect(PortManagerService.matches(accepted), "Expected match for \(accepted)")
        }
        for rejected in [
            "portal", "portfolio", "portrait", "export", "report", "support", "import",
            "portability", "port abc", "port 0", "port 70000", "port 123456",
            "kill portal", "kill port abc", "kill port 0", "airport", ""
        ] {
            #expect(!PortManagerService.matches(rejected), "Expected rejection for \(rejected)")
        }
    }

    @Test func parseLsofHandlesIPv4IPv6WildcardDedupSortAndSafety() {
        let sample = """
            p4200
            cnode
            f10
            PTCP
            n*:8080
            f11
            PTCP
            n*:8080
            f12
            PUDP
            n*:5353
            f13
            PTCP
            n[::1]:3000
            p9001
            cGoogle\\x20Chrome
            f20
            PTCP
            n127.0.0.1:80
            p1
            claunchd
            f5
            PTCP
            n127.0.0.1:5000
            p0
            ckernel_task
            f1
            PTCP
            n*:4000
            p777
            cWindowServer
            f3
            PTCP
            n127.0.0.1:3000
            p555
            ciFinder
            f7
            PTCP
            n127.0.0.1:9000
            p310
            cpython3
            f8
            PTCP
            n127.0.0.1:8080
            """
        let entries = PortManagerService.parseLsofFieldOutput(sample, selfPID: 555)
        #expect(entries.count == 8)

        // Sorted ascending by port, then process name.
        #expect(entries.map(\.port) == [80, 3000, 3000, 4000, 5000, 8080, 8080, 9000])
        #expect(entries[0].processName == "Google Chrome")
        #expect(entries[0].address == "127.0.0.1:80")
        #expect(entries[0].isSafeToKill)

        #expect(entries[1].processName == "node")
        #expect(entries[1].address == "[::1]:3000")
        #expect(entries[1].isSafeToKill)

        #expect(entries[2].processName == "WindowServer")
        #expect(!entries[2].isSafeToKill)

        #expect(entries[3].processName == "kernel_task")
        #expect(!entries[3].isSafeToKill)

        #expect(entries[4].processName == "launchd")
        #expect(!entries[4].isSafeToKill)

        // Port 8080 sorted by process name: node before python3; duplicate *:8080 removed.
        #expect(entries[5].processName == "node")
        #expect(entries[5].address == "*:8080")
        #expect(entries[6].processName == "python3")
        #expect(entries[6].address == "127.0.0.1:8080")

        // Self PID protected.
        #expect(entries[7].pid == 555)
        #expect(!entries[7].isSafeToKill)

        // Filter prefers exact match for `port 80`, exact-only for `kill port 80`.
        let port80 = PortManagerService.PortQuery(portFilter: 80, isKillIntent: false)
        #expect(PortManagerService.filter(entries, query: port80).map(\.port) == [80])
        let prefix80 = PortManagerService.PortQuery(portFilter: 808, isKillIntent: false)
        #expect(PortManagerService.filter(entries, query: prefix80).map(\.port) == [8080, 8080])
        let killPrefix = PortManagerService.PortQuery(portFilter: 808, isKillIntent: true)
        #expect(PortManagerService.filter(entries, query: killPrefix).isEmpty)
    }

    @Test func staleListenerCannotAuthorizeTermination() {
        var original = PortEntry(
            port: 1234, pid: 456, processName: "example", address: "*:1234",
            isSafeToKill: true, startedAtMicroseconds: 99)
        #expect(original.stillListening(in: [original], instanceStart: 99))
        #expect(!original.stillListening(in: [], instanceStart: 99))
        #expect(!original.stillListening(in: [original], instanceStart: 100))
        var replacement = original
        replacement.startedAtMicroseconds = 100
        #expect(!original.stillListening(in: [replacement], instanceStart: 99))
        original.startedAtMicroseconds = nil
        #expect(!original.stillListening(in: [original], instanceStart: 99))
    }

    @Test func criticalProcessNamesProtected() {
        for name in [
            "kernel_task", "launchd", "WindowServer", "loginwindow",
            "mDNSResponder", "configd", "UserEventAgent"
        ] {
            #expect(!PortManagerService.isSafeToKill(pid: 9999, processName: name, selfPID: 1234))
        }
    }

    // MARK: - E17: LocalMediaActionsService

    @Test func mediaQueryMatchingRejectsOrdinaryWords() {
        for accepted in [
            "img", "img compress", "img resize", "img resize 1280", "img resize 800px",
            "img strip", "img to png", "img to jpg", "img to jpeg", "img to heic",
            "img to tiff", "img to webp", "pdf", "pdf merge", "pdf split"
        ] {
            #expect(LocalMediaActionsService.matches(accepted), "Expected match for \(accepted)")
        }
        for rejected in [
            "image", "imgui", "pdflib", "imgfoo", "pdfview",
            "img to bmp", "img resize 0", "img resize abc", "pdf rotate", ""
        ] {
            #expect(!LocalMediaActionsService.matches(rejected), "Expected rejection for \(rejected)")
        }
    }

    @Test func imageActionsAreNonDestructiveAndCorrect() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pngURL = dir.appending(path: "sample.png")
        try writeSyntheticImage(to: pngURL, width: 200, height: 100, type: .png, properties: [:])
        #expect(LocalMediaActionsService.canProcessImage(pngURL))
        #expect(!LocalMediaActionsService.canProcessPDF(pngURL))

        // Compress PNG -> JPEG sibling; repeated run produces unique -2 sibling.
        let compressed1 = try LocalMediaActionsService.compressImage(at: pngURL, quality: 0.6)
        let compressed2 = try LocalMediaActionsService.compressImage(at: pngURL, quality: 0.6)
        #expect(compressed1 != pngURL)
        #expect(compressed1 != compressed2)
        #expect(compressed1.pathExtension.lowercased() == "jpg")
        #expect(compressed2.lastPathComponent.contains("-2"))
        #expect(FileManager.default.fileExists(atPath: pngURL.path))
        #expect(try imageDimensions(at: compressed1) == (200, 100))

        // Resize preserves aspect ratio and never upscales.
        let downscaled = try LocalMediaActionsService.resizeImage(at: pngURL, maxPixelDimension: 100)
        #expect(downscaled != pngURL)
        #expect(try imageDimensions(at: downscaled) == (100, 50))
        let notUpscaled = try LocalMediaActionsService.resizeImage(at: pngURL, maxPixelDimension: 500)
        #expect(try imageDimensions(at: notUpscaled) == (200, 100))

        // Convert PNG -> JPEG (and HEIC if supported by this macOS build).
        let jpegURL = try LocalMediaActionsService.convertImage(at: pngURL, to: .jpeg, quality: 0.85)
        #expect(jpegURL.pathExtension.lowercased() == "jpg")
        #expect(try imageDimensions(at: jpegURL) == (200, 100))
        if LocalMediaActionsService.ImageOutputFormat.heic.isSupportedForWriting {
            let heicURL = try LocalMediaActionsService.convertImage(at: pngURL, to: .heic, quality: 0.85)
            #expect(heicURL.pathExtension.lowercased() == "heic")
            #expect(try imageDimensions(at: heicURL) == (200, 100))
            let heicSource = try #require(CGImageSourceCreateWithURL(heicURL as CFURL, nil))
            #expect(CGImageSourceGetType(heicSource) as String? == UTType.heic.identifier)
            #expect(CGImageSourceGetCount(heicSource) == 1)
        }

        // Strip EXIF/GPS/TIFF/IPTC metadata while baking EXIF orientation 6 (120x60 -> 60x120).
        let metaURL = dir.appending(path: "with-meta.jpg")
        let metaProps: [CFString: Any] = [
            kCGImagePropertyOrientation: 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifUserComment: "secret-note"],
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.7749,
                kCGImagePropertyGPSLongitude: 122.4194
            ],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCKeywords: ["private"]],
            kCGImagePropertyTIFFDictionary: [
                kCGImagePropertyTIFFMake: "TestCam",
                kCGImagePropertyTIFFModel: "ModelX"
            ]
        ]
        try writeSyntheticImage(to: metaURL, width: 120, height: 60, type: .jpeg, properties: metaProps)

        let cleanURL = try LocalMediaActionsService.stripMetadata(at: metaURL)
        #expect(cleanURL != metaURL)
        #expect(cleanURL.lastPathComponent.contains("-clean"))

        let cleanSource = try #require(CGImageSourceCreateWithURL(cleanURL as CFURL, nil))
        let cleanProps = (CGImageSourceCopyPropertiesAtIndex(cleanSource, 0, nil) as? [CFString: Any]) ?? [:]
        let exif = cleanProps[kCGImagePropertyExifDictionary] as? [CFString: Any]
        #expect(exif?[kCGImagePropertyExifUserComment] == nil)
        // ImageIO synthesizes ColorSpace / PixelXDimension / PixelYDimension on JPEG save.
        let allowedExifKeys: Set<String> = [
            kCGImagePropertyExifColorSpace as String,
            kCGImagePropertyExifPixelXDimension as String,
            kCGImagePropertyExifPixelYDimension as String
        ]
        if let exif {
            #expect(Set(exif.keys.map { $0 as String }).isSubset(of: allowedExifKeys))
        }
        #expect(cleanProps[kCGImagePropertyGPSDictionary] == nil)
        #expect(cleanProps[kCGImagePropertyIPTCDictionary] == nil)
        let tiff = cleanProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        #expect(tiff?[kCGImagePropertyTIFFMake] == nil)
        #expect(tiff?[kCGImagePropertyTIFFModel] == nil)
        #expect(try imageDimensions(at: cleanURL) == (60, 120))
    }

    @Test func publishingDoesNotOverwriteAnOutputCreatedDuringEncoding() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = LocalMediaActionsService.uniqueOutputURL(baseName: "result", in: dir, ext: "png")
        let staged = dir.appending(path: "stage.png")
        try Data([1]).write(to: staged)
        try Data([2]).write(to: destination)
        #expect(throws: LocalMediaActionsService.MediaActionError.writeFailed) {
            try LocalMediaActionsService.publish(staged, to: destination)
        }
        #expect(try Data(contentsOf: destination) == Data([2]))
        #expect(try Data(contentsOf: staged) == Data([1]))
    }

    @Test func pdfMergeAndSplitPreservePageCountsAndContents() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pdfA = dir.appending(path: "alpha.pdf")
        let pdfB = dir.appending(path: "beta.pdf")
        try writeSyntheticPDF(to: pdfA, pageWidths: [200])
        try writeSyntheticPDF(to: pdfB, pageWidths: [300, 400])
        #expect(LocalMediaActionsService.canProcessPDF(pdfA))
        #expect(!LocalMediaActionsService.canProcessImage(pdfA))

        let merged1 = try LocalMediaActionsService.mergePDFs([pdfA, pdfB], outputDirectory: dir)
        let merged2 = try LocalMediaActionsService.mergePDFs([pdfA, pdfB], outputDirectory: dir)
        #expect(merged1 != merged2)
        #expect(merged1.lastPathComponent == "merged.pdf")
        #expect(merged2.lastPathComponent == "merged-2.pdf")

        let mergedDoc = try #require(PDFDocument(url: merged1))
        #expect(mergedDoc.pageCount == 3)

        let splitDir = dir.appending(path: "split")
        try FileManager.default.createDirectory(at: splitDir, withIntermediateDirectories: true)
        let pages = try LocalMediaActionsService.splitPDF(at: merged1, outputDirectory: splitDir)
        #expect(pages.count == 3)

        let expectedWidths: [CGFloat] = [200, 300, 400]
        for (pageURL, expectedWidth) in zip(pages, expectedWidths) {
            let doc = try #require(PDFDocument(url: pageURL))
            #expect(doc.pageCount == 1)
            let width = try #require(doc.page(at: 0)).bounds(for: .mediaBox).width
            #expect(abs(width - expectedWidth) < 0.5)
        }
    }

    @Test func pdfMergeAndSplitRejectCorruptMissingAndEmptyPagePDFs() throws {
        let dir = try makeTempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let outDir = dir.appending(path: "out")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let validPDF = dir.appending(path: "valid.pdf")
        try writeSyntheticPDF(to: validPDF, pageWidths: [200])

        let corruptPDF = dir.appending(path: "corrupt.pdf")
        try Data("not a valid pdf payload".utf8).write(to: corruptPDF)

        let missingPDF = dir.appending(path: "missing.pdf")

        // Minimal PDF with a page tree that claims 1 page while supplying no page objects.
        let missingPagePDF = dir.appending(path: "missing-page.pdf")
        let missingPageBytes = """
            %PDF-1.4
            1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj
            2 0 obj << /Type /Pages /Kids [] /Count 1 >> endobj
            xref
            0 3
            0000000000 65535 f 
            0000000009 00000 n 
            0000000058 00000 n 
            trailer << /Size 3 /Root 1 0 R >>
            startxref
            110
            %%EOF
            """
        try Data(missingPageBytes.utf8).write(to: missingPagePDF)

        #expect(throws: LocalMediaActionsService.MediaActionError.noPDFsSelected) {
            _ = try LocalMediaActionsService.mergePDFs([], outputDirectory: outDir)
        }
        #expect(throws: LocalMediaActionsService.MediaActionError.unreadablePDF("corrupt.pdf")) {
            _ = try LocalMediaActionsService.mergePDFs([validPDF, corruptPDF], outputDirectory: outDir)
        }
        #expect(throws: LocalMediaActionsService.MediaActionError.unreadablePDF("corrupt.pdf")) {
            _ = try LocalMediaActionsService.splitPDF(at: corruptPDF, outputDirectory: outDir)
        }
        #expect(throws: LocalMediaActionsService.MediaActionError.fileNotFound("missing.pdf")) {
            _ = try LocalMediaActionsService.mergePDFs([validPDF, missingPDF], outputDirectory: outDir)
        }
        #expect(throws: LocalMediaActionsService.MediaActionError.fileNotFound("missing.pdf")) {
            _ = try LocalMediaActionsService.splitPDF(at: missingPDF, outputDirectory: outDir)
        }

        let mergeError = #expect(throws: LocalMediaActionsService.MediaActionError.self) {
            _ = try LocalMediaActionsService.mergePDFs([validPDF, missingPagePDF], outputDirectory: outDir)
        }
        #expect(
            mergeError == .unreadablePDF("missing-page.pdf")
                || mergeError == .emptyPDF("missing-page.pdf"))
        let splitError = #expect(throws: LocalMediaActionsService.MediaActionError.self) {
            _ = try LocalMediaActionsService.splitPDF(at: missingPagePDF, outputDirectory: outDir)
        }
        #expect(
            splitError == .unreadablePDF("missing-page.pdf")
                || splitError == .emptyPDF("missing-page.pdf"))

        let produced = try FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: nil)
        #expect(produced.isEmpty)
    }

    // MARK: - E18: OfflineTranslateService

    @Test func translateParseSupportsCodesAliasesPairsAndRejectsOrdinaryWords() {
        let es = OfflineTranslateService.parse("tr es hello world")
        #expect(es == .init(sourceCode: nil, targetCode: "es", text: "hello world"))

        let spanish = OfflineTranslateService.parse("tr spanish hello")
        #expect(spanish == .init(sourceCode: nil, targetCode: "es", text: "hello"))

        let hindi = OfflineTranslateService.parse("tr hi good morning")
        #expect(hindi == .init(sourceCode: nil, targetCode: "hi", text: "good morning"))

        let pair = OfflineTranslateService.parse("tr en-ja thank you")
        #expect(pair == .init(sourceCode: "en", targetCode: "ja", text: "thank you"))

        let jpToEn = OfflineTranslateService.parse("tr ja-en ありがとう")
        #expect(jpToEn == .init(sourceCode: "ja", targetCode: "en", text: "ありがとう"))

        let aliasPair = OfflineTranslateService.parse("tr japanese-french konnichiwa")
        #expect(aliasPair == .init(sourceCode: "ja", targetCode: "fr", text: "konnichiwa"))

        let turkish = OfflineTranslateService.parse("tr tr hello")
        #expect(turkish == .init(sourceCode: nil, targetCode: "tr", text: "hello"))

        for rejected in [
            "tr", "tr   ", "try", "true", "tree", "track", "trim", "trash", "train", "travel",
            "tr es", "tr es   ", "tr xyz hello", "tr en-xyz hello", "tr xyz-en hello",
            "tr en-es-fr hi", "tr es " + String(repeating: "a", count: OfflineTranslateService.maxInputBytes + 1)
        ] {
            #expect(OfflineTranslateService.parse(rejected) == nil, "Expected rejection for \(rejected)")
        }
    }

    @Test func translateServiceUsesInjectedTranslatorWithoutLanguagePacks() async throws {
        let barrier = TranslationBarrier()
        let service = OfflineTranslateService(
            debounce: .zero,
            translator: { request in
                if request.text == "newer" {
                    await barrier.markStarted()
                    await barrier.waitUntilReleased()
                    return .translated(
                        text: "nuevo",
                        sourceCode: request.sourceCode ?? "en",
                        targetCode: request.targetCode)
                }
                return .translated(
                    text: "hola",
                    sourceCode: request.sourceCode ?? "en",
                    targetCode: request.targetCode)
            })
        service.update(query: "tr es hello", enabled: true)
        await service.translateTask?.value
        let rows = service.entries(for: "tr es hello")
        #expect(rows.count == 1)
        #expect(rows[0].id == OfflineTranslateService.resultEntryID)
        #expect(rows[0].name == "hola")

        // A -> B -> A: wait until B actually enters the translator before cancelling it.
        service.update(query: "tr es newer", enabled: true)
        let stale = service.translateTask
        await barrier.waitUntilStarted()
        service.update(query: "tr es hello", enabled: true)
        await barrier.release()
        await stale?.value
        #expect(service.lastRequest?.text == "hello")
        #expect(!service.isTranslating)
        let revertedRows = service.entries(for: "tr es hello")
        #expect(revertedRows.count == 1)
        #expect(revertedRows[0].id == OfflineTranslateService.resultEntryID)
        #expect(revertedRows[0].name == "hola")

        service.update(query: "try this", enabled: true)
        #expect(service.entries(for: "try this").isEmpty)
    }

    // MARK: - Helpers

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "ifinder-pmt-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func writeSyntheticImage(
        to url: URL,
        width: Int,
        height: Int,
        type: UTType,
        properties: [CFString: Any]
    ) throws {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.15, green: 0.45, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.95, green: 0.75, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: width / 4, y: height / 4, width: width / 2, height: height / 2))
        let image = try #require(context.makeImage())

        let destination = try #require(
            CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, properties.isEmpty ? nil : properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
    }

    private func imageDimensions(at url: URL) throws -> (Int, Int) {
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let props = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        let width = try #require((props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue)
        let height = try #require((props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue)
        return (width, height)
    }

    private func writeSyntheticPDF(to url: URL, pageWidths: [CGFloat]) throws {
        var initialBox = CGRect(x: 0, y: 0, width: pageWidths.first ?? 200, height: 300)
        let context = try #require(CGContext(url as CFURL, mediaBox: &initialBox, nil))
        for width in pageWidths {
            let box = CGRect(x: 0, y: 0, width: width, height: 300)
            let boxData = withUnsafeBytes(of: box) { Data($0) }
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: boxData]
            context.beginPDFPage(pageInfo as CFDictionary)
            context.setFillColor(CGColor(red: 0.2, green: 0.3, blue: 0.6, alpha: 1))
            context.fill(CGRect(x: 10, y: 10, width: width - 20, height: 100))
            context.endPDFPage()
        }
        context.closePDF()
    }
}

private actor TranslationBarrier {
    private var started = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    func waitUntilReleased() async {
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }
}
