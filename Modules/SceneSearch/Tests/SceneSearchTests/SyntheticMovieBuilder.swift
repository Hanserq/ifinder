import AVFoundation
import CoreGraphics
import CoreMedia
import CoreText
import CoreVideo
import Foundation

struct SyntheticSceneSpec: Sendable {
    let durationMS: Int64
    let backgroundRGB: (CGFloat, CGFloat, CGFloat)
    let title: String
}

enum SyntheticMovieBuilder {
    static func writeMovie(
        scenes: [SyntheticSceneSpec],
        width: Int = 640,
        height: Int = 360,
        fps: Int32 = 10,
        trackTransform: CGAffineTransform = .identity,
        prerotateQuarterTurnsCCWInBuffer: Int = 0
    ) async throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SceneSearchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let outputURL = directory.appendingPathComponent("synthetic.mp4")

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: 1_500_000,
                AVVideoMaxKeyFrameIntervalKey: Int(fps)
            ]
        ]

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        input.expectsMediaDataInRealTime = false
        input.transform = trackTransform

        let pixelAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: pixelAttributes
        )

        guard writer.canAdd(input) else {
            throw NSError(domain: "SyntheticMovieBuilder", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot add video writer input"])
        }
        writer.add(input)

        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "SyntheticMovieBuilder", code: 2, userInfo: [NSLocalizedDescriptionKey: "startWriting failed"])
        }
        writer.startSession(atSourceTime: .zero)

        let frameDuration = CMTime(value: 1, timescale: fps)
        var frameIndex: Int64 = 0

        for scene in scenes {
            let frameCount = max(1, Int((Double(scene.durationMS) / 1_000.0 * Double(fps)).rounded()))
            guard let pixelBuffer = try makeScenePixelBuffer(
                pool: adaptor.pixelBufferPool,
                width: width,
                height: height,
                scene: scene,
                prerotateQuarterTurnsCCW: prerotateQuarterTurnsCCWInBuffer
            ) else {
                throw NSError(domain: "SyntheticMovieBuilder", code: 3, userInfo: [NSLocalizedDescriptionKey: "Failed to render scene pixel buffer"])
            }

            for _ in 0..<frameCount {
                while !input.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                }
                let presentationTime = CMTimeMultiply(frameDuration, multiplier: Int32(frameIndex))
                guard adaptor.append(pixelBuffer, withPresentationTime: presentationTime) else {
                    throw writer.error ?? NSError(domain: "SyntheticMovieBuilder", code: 4, userInfo: [NSLocalizedDescriptionKey: "append pixel buffer failed"])
                }
                frameIndex += 1
            }
        }

        input.markAsFinished()
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw writer.error ?? NSError(domain: "SyntheticMovieBuilder", code: 5, userInfo: [NSLocalizedDescriptionKey: "finishWriting ended with status \(writer.status.rawValue)"])
        }

        return outputURL
    }

    static func cleanup(_ fileURL: URL) {
        let directory = fileURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
    }

    private static func makeScenePixelBuffer(
        pool: CVPixelBufferPool?,
        width: Int,
        height: Int,
        scene: SyntheticSceneSpec,
        prerotateQuarterTurnsCCW: Int
    ) throws -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let status: CVReturn
        if let pool {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        } else {
            let attrs: [String: Any] = [
                kCVPixelBufferCGImageCompatibilityKey as String: true,
                kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
            ]
            status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                attrs as CFDictionary,
                &buffer
            )
        }

        guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            return nil
        }

        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        guard let context = CGContext(
            data: baseAddress,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        // Fill solid background color for high-contrast OCR.
        context.setFillColor(
            red: scene.backgroundRGB.0,
            green: scene.backgroundRGB.1,
            blue: scene.backgroundRGB.2,
            alpha: 1.0
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        context.saveGState()
        let canvasWidth: CGFloat
        let canvasHeight: CGFloat
        if prerotateQuarterTurnsCCW % 4 == 1 {
            // Rotate +90 deg in CGContext (Y-up) so a +90 deg CW AVAssetWriterInput.transform makes it upright.
            context.translateBy(x: CGFloat(width), y: 0)
            context.rotate(by: .pi / 2)
            canvasWidth = CGFloat(height)
            canvasHeight = CGFloat(width)
        } else {
            canvasWidth = CGFloat(width)
            canvasHeight = CGFloat(height)
        }

        // Draw crisp centered white title using CoreText (no AppKit dependency).
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 42, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1.0, alpha: 1.0)
        ]
        let attributed = NSAttributedString(string: scene.title, attributes: attributes)
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let textWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        let originX = (canvasWidth - textWidth) / 2
        let originY = (canvasHeight - (ascent + descent)) / 2 + descent

        context.textPosition = CGPoint(x: originX, y: originY)
        CTLineDraw(line, context)
        context.restoreGState()

        return pixelBuffer
    }
}
