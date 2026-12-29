import AppKit
import CoreGraphics
import Foundation
import ScreenCaptureKit
import Vision

/// Output produced by recognizing text in an image or captured screen region.
struct OCRResult: Equatable, Sendable {
    let text: String
    let detectedAsCode: Bool
    let lineCount: Int
}

enum ScreenOCRError: Error, Equatable, Sendable {
    case permissionDenied
    case invalidRegion
    case captureFailed(String)
    case recognitionFailed(String)
    case noTextFound

    var message: String {
        switch self {
        case .permissionDenied:
            "Allow Screen Recording in System Settings to capture text."
        case .invalidRegion:
            "Select a larger screen region to capture text."
        case .captureFailed(let reason):
            reason.isEmpty ? "Screen capture failed." : "Screen capture failed: \(reason)"
        case .recognitionFailed(let reason):
            reason.isEmpty ? "Text recognition failed." : "Text recognition failed: \(reason)"
        case .noTextFound:
            "No text found in selected region."
        }
    }
}

/// Captures a screen region via ScreenCaptureKit, runs Vision OCR with smart code/prose mode,
/// and copies the reconstructed plain text to the clipboard.
@MainActor
@Observable
final class ScreenOCRService {
    nonisolated static let entryID = "util:ocr:capture"
    nonisolated static let minimumRegionSize: CGFloat = 8

    private nonisolated static let autoQueries: Set<String> = [
        "ocr", "screen ocr", "capture ocr", "scan text"
    ]
    private nonisolated static let codeQueries: Set<String> = ["ocr code"]
    private nonisolated static let proseQueries: Set<String> = ["ocr text", "ocr prose"]
    private nonisolated static let placeholderURL = URL(string: "ifinder://screen-ocr")!

    private(set) var isCapturing = false

    @ObservationIgnored private let showMessage: @MainActor (String, DialogTone) -> Void
    @ObservationIgnored private let copyText: @MainActor (String) -> Bool

    init(
        showMessage: @escaping @MainActor (String, DialogTone) -> Void = { _, _ in },
        copyText: @escaping @MainActor (String) -> Bool = { Paster.copyPlainText($0) }
    ) {
        self.showMessage = showMessage
        self.copyText = copyText
    }

    // MARK: - Launcher Matching

    nonisolated static func matches(_ rawQuery: String) -> Bool {
        let normalized = normalizeQuery(rawQuery)
        return autoQueries.contains(normalized)
            || codeQueries.contains(normalized)
            || proseQueries.contains(normalized)
    }

    nonisolated static func mode(for rawQuery: String) -> OCRMode {
        let normalized = normalizeQuery(rawQuery)
        if codeQueries.contains(normalized) { return .code }
        if proseQueries.contains(normalized) { return .prose }
        return .auto
    }

    nonisolated static func entries(for rawQuery: String) -> [AppEntry] {
        guard matches(rawQuery) else { return [] }
        let selectedMode = mode(for: rawQuery)
        let subtitle: String
        switch selectedMode {
        case .auto: subtitle = "Select region to OCR · Auto (Code / Text)"
        case .code: subtitle = "Select region to OCR · Code (preserves indent)"
        case .prose: subtitle = "Select region to OCR · Text (language correction)"
        }
        return [
            AppEntry(
                id: entryID,
                name: String(localized: "Capture Text from Screen"),
                url: placeholderURL,
                bundleID: nil,
                kind: .command,
                subtitle: subtitle,
                keywords: ["ocr", "screen ocr", "capture ocr", "scan text"],
                iconOverride: .tile(symbol: "text.viewfinder", tint: .blue))
        ]
    }

    private nonisolated static func normalizeQuery(_ rawQuery: String) -> String {
        rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Permissions

    var hasPermission: Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    func requestPermissionIfNeeded() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        return CGRequestScreenCaptureAccess()
    }

    func reportPermissionMissing(prompted: Bool = false) {
        if prompted {
            showMessage(
                String(localized: "Grant Screen Recording access and relaunch if needed."),
                .neutral)
        } else {
            showMessage(ScreenOCRError.permissionDenied.message, .danger)
        }
    }

    // MARK: - Coordinate Conversion

    /// Converts a global AppKit `NSScreen` rect (bottom-left origin on primary display)
    /// into a CoreGraphics / ScreenCaptureKit display rect (top-left origin on primary display).
    nonisolated static func cgRectFromAppKit(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        let standardized = rect.standardized
        return CGRect(
            x: standardized.minX,
            y: primaryScreenHeight - standardized.maxY,
            width: standardized.width,
            height: standardized.height)
    }

    static func cgRectFromAppKit(_ rect: CGRect) -> CGRect {
        let primaryHeight = NSScreen.primary?.frame.height
            ?? CGDisplayBounds(CGMainDisplayID()).height
        return cgRectFromAppKit(rect, primaryScreenHeight: primaryHeight)
    }

    // MARK: - Capture & Recognize

    @discardableResult
    func captureAndRecognize(
        rect cgRect: CGRect, mode: OCRMode = .auto, excludeOwnWindows: Bool = true
    ) async -> Result<OCRResult, ScreenOCRError> {
        guard !isCapturing else {
            return .failure(.captureFailed("Capture already in progress."))
        }
        isCapturing = true
        defer { isCapturing = false }

        guard hasPermission else {
            showMessage(ScreenOCRError.permissionDenied.message, .danger)
            return .failure(.permissionDenied)
        }

        let targetRect = cgRect.standardized
        guard Self.isFinite(targetRect),
            targetRect.width >= Self.minimumRegionSize,
            targetRect.height >= Self.minimumRegionSize
        else {
            showMessage(ScreenOCRError.invalidRegion.message, .danger)
            return .failure(.invalidRegion)
        }

        do {
            let image = try await Self.captureImage(
                in: targetRect, excludeOwnWindows: excludeOwnWindows)
            try Task.checkCancellation()
            let result = try await recognizeText(in: image, mode: mode)
            try Task.checkCancellation()
            guard !result.text.isEmpty else {
                showMessage(ScreenOCRError.noTextFound.message, .neutral)
                return .failure(.noTextFound)
            }
            guard copyText(result.text) else {
                let error = ScreenOCRError.captureFailed("Couldn’t copy recognized text.")
                showMessage(error.message, .danger)
                return .failure(error)
            }
            let kind = result.detectedAsCode ? "code" : "text"
            let lines = result.lineCount == 1 ? "1 line" : "\(result.lineCount) lines"
            showMessage("Copied \(kind) (\(lines))", .success)
            return .success(result)
        } catch is CancellationError {
            return .failure(.captureFailed("Cancelled"))
        } catch let error as ScreenOCRError {
            showMessage(error.message, .danger)
            return .failure(error)
        } catch {
            let wrapped = ScreenOCRError.captureFailed(error.localizedDescription)
            showMessage(wrapped.message, .danger)
            return .failure(wrapped)
        }
    }

    /// Runs Vision OCR directly on any `CGImage` without touching Screen Recording permissions.
    func recognizeText(in cgImage: CGImage, mode: OCRMode = .auto) async throws -> OCRResult {
        try await Self.performRecognition(in: cgImage, mode: mode)
    }

    nonisolated static func performRecognition(
        in cgImage: CGImage, mode: OCRMode = .auto
    ) async throws -> OCRResult {
        try await Task.detached(priority: .userInitiated) {
            switch mode {
            case .code:
                let pass = try recognizeBoxes(in: cgImage, usesLanguageCorrection: false)
                let built = OCRFormatting.reconstruct(from: pass.boxes, mode: .code)
                return OCRResult(
                    text: built.text, detectedAsCode: built.detectedAsCode, lineCount: built.lineCount)

            case .prose:
                let pass = try recognizeBoxes(in: cgImage, usesLanguageCorrection: true)
                let built = OCRFormatting.reconstruct(from: pass.boxes, mode: .prose)
                return OCRResult(
                    text: built.text, detectedAsCode: built.detectedAsCode, lineCount: built.lineCount)

            case .auto:
                // Pass 1 disables language correction to keep symbols, casing, and syntax exact.
                let pass1 = try recognizeBoxes(in: cgImage, usesLanguageCorrection: false)
                let built1 = OCRFormatting.reconstruct(from: pass1.boxes, mode: .auto)
                guard !built1.text.isEmpty else {
                    return OCRResult(text: "", detectedAsCode: false, lineCount: 0)
                }
                if built1.detectedAsCode {
                    return OCRResult(
                        text: built1.text, detectedAsCode: true, lineCount: built1.lineCount)
                }
                guard !Task.isCancelled else { throw CancellationError() }
                // Pass 2 runs with language correction when pass 1 looks like prose.
                if let pass2 = try? recognizeBoxes(in: cgImage, usesLanguageCorrection: true),
                    !pass2.boxes.isEmpty
                {
                    let built2 = OCRFormatting.reconstruct(from: pass2.boxes, mode: .prose)
                    if !built2.text.isEmpty && pass2.averageConfidence >= pass1.averageConfidence - 0.15 {
                        return OCRResult(
                            text: built2.text, detectedAsCode: false, lineCount: built2.lineCount)
                    }
                }
                return OCRResult(
                    text: built1.text, detectedAsCode: false, lineCount: built1.lineCount)
            }
        }.value
    }

    // MARK: - Private Helpers

    private struct VisionPass: Sendable {
        let boxes: [OCRLineBox]
        let averageConfidence: Float
    }

    private nonisolated static func recognizeBoxes(
        in cgImage: CGImage, usesLanguageCorrection: Bool
    ) throws -> VisionPass {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = usesLanguageCorrection

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw ScreenOCRError.recognitionFailed(error.localizedDescription)
        }

        let observations = request.results ?? []
        var boxes: [OCRLineBox] = []
        boxes.reserveCapacity(observations.count)
        var confidenceSum: Float = 0

        for observation in observations {
            guard let candidate = observation.topCandidates(1).first else { continue }
            let box = OCRLineBox(text: candidate.string, boundingBox: observation.boundingBox)
            boxes.append(box)
            confidenceSum += candidate.confidence
        }
        let averageConfidence = boxes.isEmpty ? 0 : confidenceSum / Float(boxes.count)
        return VisionPass(boxes: boxes, averageConfidence: averageConfidence)
    }

    private nonisolated static func captureImage(
        in cgRect: CGRect, excludeOwnWindows: Bool = true
    ) async throws -> CGImage {
        if #available(macOS 15.2, *) {
            if excludeOwnWindows {
                return try await captureImageExcludingOwnWindows(in: cgRect)
            }
            return try await withCheckedThrowingContinuation { continuation in
                SCScreenshotManager.captureImage(in: cgRect) { image, error in
                    if let error {
                        continuation.resume(
                            throwing: ScreenOCRError.captureFailed(error.localizedDescription))
                    } else if let image {
                        continuation.resume(returning: image)
                    } else {
                        continuation.resume(
                            throwing: ScreenOCRError.captureFailed("Display returned an empty image."))
                    }
                }
            }
        }
        throw ScreenOCRError.captureFailed("Requires macOS 15.2 or later.")
    }

    @available(macOS 15.2, *)
    private nonisolated static func captureImageExcludingOwnWindows(
        in cgRect: CGRect
    ) async throws -> CGImage {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownWindows = content.windows.filter { $0.owningApplication?.processID == ownPID }
        let intersecting = content.displays.filter { $0.frame.intersects(cgRect) }
        guard !intersecting.isEmpty else {
            throw ScreenOCRError.invalidRegion
        }
        if intersecting.count == 1, let display = intersecting.first {
            let clipped = cgRect.intersection(display.frame)
            guard clipped.width >= minimumRegionSize, clipped.height >= minimumRegionSize else {
                throw ScreenOCRError.invalidRegion
            }
            return try await captureDisplayRegion(display, clipped: clipped, excluding: ownWindows)
        }
        var slices: [(image: CGImage, clipped: CGRect, scale: CGFloat)] = []
        var maxScale: CGFloat = 1
        for display in intersecting {
            try Task.checkCancellation()
            let clipped = cgRect.intersection(display.frame)
            guard clipped.width >= 1, clipped.height >= 1 else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
            let rawScale = CGFloat(filter.pointPixelScale.isFinite ? filter.pointPixelScale : 1)
            let scale = max(1, rawScale)
            maxScale = max(maxScale, scale)
            let slice = try await captureFilteredRegion(
                filter: filter, displayFrame: display.frame, clipped: clipped, scale: scale)
            slices.append((slice, clipped, scale))
        }
        guard !slices.isEmpty else {
            throw ScreenOCRError.invalidRegion
        }
        let canvasWidth = max(1, Int((cgRect.width * maxScale).rounded()))
        let canvasHeight = max(1, Int((cgRect.height * maxScale).rounded()))
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
            let context = CGContext(
                data: nil,
                width: canvasWidth,
                height: canvasHeight,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else {
            throw ScreenOCRError.captureFailed("Could not allocate capture canvas.")
        }
        for slice in slices {
            let dest = CGRect(
                x: (slice.clipped.minX - cgRect.minX) * maxScale,
                y: (cgRect.maxY - slice.clipped.maxY) * maxScale,
                width: slice.clipped.width * maxScale,
                height: slice.clipped.height * maxScale)
            context.draw(slice.image, in: dest)
        }
        guard let composite = context.makeImage() else {
            throw ScreenOCRError.captureFailed("Could not finalize capture image.")
        }
        return composite
    }

    @available(macOS 15.2, *)
    private nonisolated static func captureDisplayRegion(
        _ display: SCDisplay, clipped: CGRect, excluding ownWindows: [SCWindow]
    ) async throws -> CGImage {
        let filter = SCContentFilter(display: display, excludingWindows: ownWindows)
        let rawScale = CGFloat(filter.pointPixelScale.isFinite ? filter.pointPixelScale : 1)
        return try await captureFilteredRegion(
            filter: filter, displayFrame: display.frame, clipped: clipped, scale: max(1, rawScale))
    }

    @available(macOS 15.2, *)
    private nonisolated static func captureFilteredRegion(
        filter: SCContentFilter, displayFrame: CGRect, clipped: CGRect, scale: CGFloat
    ) async throws -> CGImage {
        let config = SCStreamConfiguration()
        config.sourceRect = CGRect(
            x: clipped.minX - displayFrame.minX,
            y: clipped.minY - displayFrame.minY,
            width: clipped.width,
            height: clipped.height)
        config.width = max(1, Int((clipped.width * scale).rounded()))
        config.height = max(1, Int((clipped.height * scale).rounded()))
        config.showsCursor = false
        config.scalesToFit = true
        return try await withCheckedThrowingContinuation { continuation in
            SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config
            ) { image, error in
                if let error {
                    continuation.resume(
                        throwing: ScreenOCRError.captureFailed(error.localizedDescription))
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(
                        throwing: ScreenOCRError.captureFailed("Display returned an empty image."))
                }
            }
        }
    }

    private nonisolated static func isFinite(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
    }
}
