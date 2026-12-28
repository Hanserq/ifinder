import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import VideoToolbox

struct SampleBucket: Sendable, Equatable {
    let startMS: Int64
    let endMS: Int64
    let requestedMS: Int64
}

struct SamplePlan: Sendable, Equatable {
    let buckets: [SampleBucket]
    let effectiveSampleIntervalMS: Int64
    let wasBoundedByMaxSamples: Bool
}

enum FrameSampler {
    /// Builds contiguous, non-overlapping, end-exclusive buckets covering `[0, durationMS)`.
    /// The final bucket captures any trailing partial interval.
    static func makeSamplePlan(
        durationMS: Int64,
        requestedIntervalMS: Int64,
        maxSamples: Int,
        videoStartMS: Int64 = 0,
        videoEndMS: Int64? = nil
    ) -> SamplePlan {
        let clampedRequested = max(1, requestedIntervalMS)
        let clampedMaxSamples = max(1, maxSamples)

        let rawCount = (durationMS + clampedRequested - 1) / clampedRequested
        let wasBounded = rawCount > Int64(clampedMaxSamples)
        let effectiveInterval: Int64
        if wasBounded {
            effectiveInterval = (durationMS + Int64(clampedMaxSamples) - 1) / Int64(clampedMaxSamples)
        } else {
            effectiveInterval = clampedRequested
        }

        let safeVideoStart = max(0, min(videoStartMS, max(0, durationMS - 1)))
        let safeVideoEnd = max(safeVideoStart + 1, min(videoEndMS ?? durationMS, durationMS))

        var buckets: [SampleBucket] = []
        var cursor: Int64 = 0
        while cursor < durationMS {
            let next = min(cursor + effectiveInterval, durationMS)
            guard next > cursor else { break }

            let midpoint = cursor + (next - cursor) / 2
            let requested = min(max(midpoint, safeVideoStart), safeVideoEnd - 1)
            buckets.append(SampleBucket(startMS: cursor, endMS: next, requestedMS: requested))
            cursor = next
        }

        return SamplePlan(
            buckets: buckets,
            effectiveSampleIntervalMS: effectiveInterval,
            wasBoundedByMaxSamples: wasBounded
        )
    }

    private final class GeneratorCanceller: @unchecked Sendable {
        private let lock = NSLock()
        private weak var generator: AVAssetImageGenerator?

        func attach(_ generator: AVAssetImageGenerator) {
            lock.lock()
            self.generator = generator
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            let current = generator
            lock.unlock()
            current?.cancelAllCGImageGeneration()
        }
    }

    private final class SequentialReader: @unchecked Sendable {
        let reader: AVAssetReader
        let output: AVAssetReaderTrackOutput
        let orientation: CGImagePropertyOrientation
        let ciContext: CIContext?
        private let lock = NSLock()

        init(
            reader: AVAssetReader,
            output: AVAssetReaderTrackOutput,
            orientation: CGImagePropertyOrientation
        ) {
            self.reader = reader
            self.output = output
            self.orientation = orientation
            self.ciContext = orientation == .up ? nil : CIContext(options: [.cacheIntermediates: false])
        }

        func cancel() {
            lock.lock()
            reader.cancelReading()
            lock.unlock()
        }

        /// Advances sequentially in display order until a frame reaches `targetMS`.
        /// Intermediate frames are discarded without allocating a `CGImage`.
        func nextFrame(atOrAfter targetMS: Int64) -> (image: CGImage, actualMS: Int64)? {
            while let sample = output.copyNextSampleBuffer() {
                let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                let seconds = CMTimeGetSeconds(pts)
                let ms = (seconds.isFinite && seconds >= 0) ? Int64((seconds * 1_000.0).rounded()) : targetMS
                if ms < targetMS {
                    continue
                }
                guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
                if let image = makeCGImage(from: pixelBuffer) {
                    return (image, ms)
                }
            }
            return nil
        }

        private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
            if orientation == .up {
                var cgImage: CGImage?
                if VTCreateCGImageFromCVPixelBuffer(pixelBuffer, options: nil, imageOut: &cgImage) == noErr,
                    let cgImage
                {
                    return cgImage
                }
            }
            let context = ciContext ?? CIContext(options: [.cacheIntermediates: false])
            var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
            if orientation != .up {
                ciImage = ciImage.oriented(orientation)
            }
            return context.createCGImage(ciImage, from: ciImage.extent)
        }
    }

    private struct FrameFingerprint {
        private static let side = 16
        private static let count = side * side
        private static let graySpace = CGColorSpaceCreateDeviceGray()
        let bytes: [UInt8]

        static func compute(for image: CGImage) -> FrameFingerprint? {
            var buffer = [UInt8](repeating: 0, count: count)
            let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
                guard let ptr = raw.baseAddress,
                    let ctx = CGContext(
                        data: ptr, width: side, height: side, bitsPerComponent: 8,
                        bytesPerRow: side, space: graySpace, bitmapInfo: 0)
                else { return false }
                ctx.interpolationQuality = .low
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
                return true
            }
            return ok ? FrameFingerprint(bytes: buffer) : nil
        }

        /// Returns true when the frame looks nearly frozen (mean diff < 4.5% and peak diff < 24%),
        /// tolerating minor compression noise/cursor flicker while keeping cuts and new subjects.
        func isNearDuplicate(of previous: FrameFingerprint) -> Bool {
            var sumDiff = 0
            var maxDiff = 0
            for i in 0..<Self.count {
                let d = abs(Int(bytes[i]) - Int(previous.bytes[i]))
                sumDiff += d
                if d > maxDiff { maxDiff = d }
            }
            let meanDiff = Double(sumDiff) / Double(Self.count * 255)
            let peakDiff = Double(maxDiff) / 255.0
            return meanDiff < 0.045 && peakDiff < 0.24
        }
    }

    /// Streams oriented `CGImage` frames one at a time without retaining pixel buffers across iterations.
    static func sampleFrames<Output: Sendable>(
        for validated: ValidatedAsset,
        configuration: SceneEngineConfiguration,
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ skippedDuplicates: Int) -> Void)? = nil,
        consumer: @Sendable (SampleBucket, Int64, CGImage) async throws -> Output
    ) async throws -> (outputs: [Output], report: SceneSamplingReport) {
        let rawVideoStart = CMTimeGetSeconds(validated.videoTimeRange.start) * 1_000.0
        let rawVideoEnd = CMTimeGetSeconds(CMTimeRangeGetEnd(validated.videoTimeRange)) * 1_000.0
        let videoStartMS = rawVideoStart.isFinite ? Int64(max(0, rawVideoStart.rounded(.down))) : 0
        let videoEndMS = rawVideoEnd.isFinite ? Int64(min(Double(validated.durationMS), max(0, rawVideoEnd.rounded(.down)))) : validated.durationMS

        let plan = makeSamplePlan(
            durationMS: validated.durationMS,
            requestedIntervalMS: configuration.sampleIntervalMS,
            maxSamples: configuration.maxSamples,
            videoStartMS: videoStartMS,
            videoEndMS: max(videoStartMS + 1, videoEndMS)
        )

        guard !plan.buckets.isEmpty else {
            throw SceneSearchError.invalidDuration("No sample intervals could be constructed.")
        }

        // For short clips (< 3s between samples), single-pass sequential decoding avoids GOP re-seeks.
        // For normal/long videos (>= 3s between samples), keyframe-tolerant seeking jumps straight to each window.
        if configuration.useFastDecoding && plan.effectiveSampleIntervalMS < 3_000 {
            if let sequential = try await sampleFramesSequentially(
                for: validated, plan: plan, configuration: configuration,
                onProgress: onProgress, consumer: consumer)
            {
                return sequential
            }
        }

        return try await sampleFramesWithGenerator(
            for: validated, plan: plan, configuration: configuration,
            onProgress: onProgress, consumer: consumer)
    }

    private static func sampleFramesSequentially<Output: Sendable>(
        for validated: ValidatedAsset,
        plan: SamplePlan,
        configuration: SceneEngineConfiguration,
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ skippedDuplicates: Int) -> Void)?,
        consumer: @Sendable (SampleBucket, Int64, CGImage) async throws -> Output
    ) async throws -> (outputs: [Output], report: SceneSamplingReport)? {
        let asset = validated.asset
        guard let track = (try? await asset.loadTracks(withMediaType: .video))?.first,
            let naturalSize = try? await track.load(.naturalSize),
            let preferredTransform = try? await track.load(.preferredTransform),
            naturalSize.width > 0, naturalSize.height > 0
        else { return nil }

        let maxDim = CGFloat(configuration.maxFrameDimension)
        let longest = max(naturalSize.width, naturalSize.height)
        let scale = min(1.0, maxDim / longest)
        let scaledW = max(2, Int((naturalSize.width * scale / 2).rounded()) * 2)
        let scaledH = max(2, Int((naturalSize.height * scale / 2).rounded()) * 2)

        guard let reader = try? AVAssetReader(asset: asset) else { return nil }
        let outputSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: scaledW,
            kCVPixelBufferHeightKey as String: scaledH
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }

        let box = SequentialReader(
            reader: reader, output: output, orientation: exifOrientation(for: preferredTransform))
        let buckets = plan.buckets
        let total = buckets.count
        let dedup = configuration.skipDuplicateFrames

        let (outputs, maxOffsetMS) = try await withTaskCancellationHandler {
            var localOutputs: [Output] = []
            localOutputs.reserveCapacity(total)
            var localMaxOffsetMS: Int64 = 0
            var lastKept: FrameFingerprint?
            var skipped = 0
            var index = 0

            while index < total {
                try Task.checkCancellation()
                let bucket = buckets[index]
                let targetMS = bucket.requestedMS

                let frame = await withCheckedContinuation { (cont: CheckedContinuation<(image: CGImage, actualMS: Int64)?, Never>) in
                    DispatchQueue.global(qos: .userInitiated).async {
                        cont.resume(returning: box.nextFrame(atOrAfter: targetMS))
                    }
                }
                try Task.checkCancellation()
                guard let frame else { break }

                let offset = abs(frame.actualMS - targetMS)
                if offset > localMaxOffsetMS { localMaxOffsetMS = offset }

                let isDuplicate: Bool
                if dedup, let fp = FrameFingerprint.compute(for: frame.image) {
                    if let lastKept, fp.isNearDuplicate(of: lastKept) {
                        isDuplicate = true
                    } else {
                        lastKept = fp
                        isDuplicate = false
                    }
                } else {
                    isDuplicate = false
                }

                if isDuplicate {
                    skipped += 1
                } else {
                    localOutputs.append(try await consumer(bucket, frame.actualMS, frame.image))
                }

                index += 1
                while index < total && buckets[index].endMS <= frame.actualMS {
                    skipped += 1
                    index += 1
                }
                onProgress?(min(index, total), total, skipped)
            }

            box.cancel()
            return (localOutputs, localMaxOffsetMS)
        } onCancel: {
            box.cancel()
        }

        try Task.checkCancellation()
        guard !outputs.isEmpty else { return nil }
        return (outputs, makeReport(durationMS: validated.durationMS, plan: plan, configuration: configuration, sampleCount: outputs.count, maxOffsetMS: maxOffsetMS))
    }

    private static func sampleFramesWithGenerator<Output: Sendable>(
        for validated: ValidatedAsset,
        plan: SamplePlan,
        configuration: SceneEngineConfiguration,
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ skippedDuplicates: Int) -> Void)?,
        consumer: @Sendable (SampleBucket, Int64, CGImage) async throws -> Output
    ) async throws -> (outputs: [Output], report: SceneSamplingReport) {
        let asset = validated.asset
        let maxFrameDimension = configuration.maxFrameDimension
        let buckets = plan.buckets
        let total = buckets.count
        let dedup = configuration.skipDuplicateFrames
        let toleranceMS: Int64 = configuration.useFastDecoding
            ? min(2_000, max(250, plan.effectiveSampleIntervalMS / 3))
            : 0
        let canceller = GeneratorCanceller()

        let (outputs, maxOffsetMS) = try await withTaskCancellationHandler {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(
                width: maxFrameDimension,
                height: maxFrameDimension
            )
            let tolerance = CMTime(value: toleranceMS, timescale: 1_000)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            canceller.attach(generator)

            var localMaxOffsetMS: Int64 = 0
            var localOutputs: [Output] = []
            localOutputs.reserveCapacity(total)
            var lastKept: FrameFingerprint?
            var skipped = 0

            for (index, bucket) in buckets.enumerated() {
                try Task.checkCancellation()
                let requestedTime = CMTime(value: bucket.requestedMS, timescale: 1_000)

                let generated: (image: CGImage, actualTime: CMTime)
                do {
                    generated = try await generator.image(at: requestedTime)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    try Task.checkCancellation()
                    let nsError = error as NSError
                    if nsError.domain == AVFoundationErrorDomain &&
                        nsError.code == AVError.Code.operationCancelled.rawValue {
                        throw CancellationError()
                    }
                    throw SceneSearchError.frameExtractionFailed(String(describing: error))
                }

                try Task.checkCancellation()

                let actualSeconds = CMTimeGetSeconds(generated.actualTime)
                let actualMS: Int64
                if actualSeconds.isFinite && actualSeconds >= 0 {
                    actualMS = Int64((actualSeconds * 1_000.0).rounded())
                } else {
                    actualMS = bucket.requestedMS
                }
                let offset = abs(actualMS - bucket.requestedMS)
                if offset > localMaxOffsetMS {
                    localMaxOffsetMS = offset
                }

                let isDuplicate: Bool
                if dedup, let fp = FrameFingerprint.compute(for: generated.image) {
                    if let lastKept, fp.isNearDuplicate(of: lastKept) {
                        isDuplicate = true
                    } else {
                        lastKept = fp
                        isDuplicate = false
                    }
                } else {
                    isDuplicate = false
                }

                if isDuplicate {
                    skipped += 1
                } else {
                    // Consume and release `generated.image` before decoding the next frame.
                    localOutputs.append(try await consumer(bucket, actualMS, generated.image))
                }
                onProgress?(index + 1, total, skipped)
            }

            return (localOutputs, localMaxOffsetMS)
        } onCancel: {
            canceller.cancel()
        }

        try Task.checkCancellation()

        guard !outputs.isEmpty else {
            throw SceneSearchError.frameExtractionFailed("No frames could be extracted from the video.")
        }

        return (outputs, makeReport(durationMS: validated.durationMS, plan: plan, configuration: configuration, sampleCount: outputs.count, maxOffsetMS: maxOffsetMS))
    }

    private static func makeReport(
        durationMS: Int64,
        plan: SamplePlan,
        configuration: SceneEngineConfiguration,
        sampleCount: Int,
        maxOffsetMS: Int64
    ) -> SceneSamplingReport {
        let halfBucket = (plan.effectiveSampleIntervalMS + 1) / 2
        return SceneSamplingReport(
            durationMS: durationMS,
            requestedSampleIntervalMS: configuration.sampleIntervalMS,
            effectiveSampleIntervalMS: plan.effectiveSampleIntervalMS,
            sampleCount: sampleCount,
            maxPresentationOffsetMS: maxOffsetMS,
            estimatedPrecisionMS: halfBucket + maxOffsetMS,
            wasBoundedByMaxSamples: plan.wasBoundedByMaxSamples
        )
    }

    private static func exifOrientation(for t: CGAffineTransform) -> CGImagePropertyOrientation {
        if abs(t.b - 1.0) < 0.01 && abs(t.c + 1.0) < 0.01 { return .right }
        if abs(t.b + 1.0) < 0.01 && abs(t.c - 1.0) < 0.01 { return .left }
        if abs(t.a + 1.0) < 0.01 && abs(t.d + 1.0) < 0.01 { return .down }
        return .up
    }
}
