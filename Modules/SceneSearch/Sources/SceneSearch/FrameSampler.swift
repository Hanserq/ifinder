import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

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

    /// Streams oriented `CGImage` frames one at a time without retaining pixel buffers across iterations.
    static func sampleFrames<Output: Sendable>(
        for validated: ValidatedAsset,
        configuration: SceneEngineConfiguration,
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

        let asset = validated.asset
        let maxFrameDimension = configuration.maxFrameDimension
        let buckets = plan.buckets
        let canceller = GeneratorCanceller()

        let (outputs, maxOffsetMS) = try await withTaskCancellationHandler {
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(
                width: maxFrameDimension,
                height: maxFrameDimension
            )
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            canceller.attach(generator)

            var localMaxOffsetMS: Int64 = 0
            var localOutputs: [Output] = []
            localOutputs.reserveCapacity(buckets.count)

            for bucket in buckets {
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

                // Consume and release `generated.image` before decoding the next frame.
                localOutputs.append(try await consumer(bucket, actualMS, generated.image))
            }

            return (localOutputs, localMaxOffsetMS)
        } onCancel: {
            canceller.cancel()
        }

        try Task.checkCancellation()

        guard !outputs.isEmpty else {
            throw SceneSearchError.frameExtractionFailed("No frames could be extracted from the video.")
        }

        let halfBucket = (plan.effectiveSampleIntervalMS + 1) / 2
        let report = SceneSamplingReport(
            durationMS: validated.durationMS,
            requestedSampleIntervalMS: configuration.sampleIntervalMS,
            effectiveSampleIntervalMS: plan.effectiveSampleIntervalMS,
            sampleCount: outputs.count,
            maxPresentationOffsetMS: maxOffsetMS,
            estimatedPrecisionMS: halfBucket + maxOffsetMS,
            wasBoundedByMaxSamples: plan.wasBoundedByMaxSamples
        )
        return (outputs, report)
    }
}
