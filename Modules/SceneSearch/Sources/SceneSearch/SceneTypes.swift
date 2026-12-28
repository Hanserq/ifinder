import CoreGraphics
import Foundation

/// A single indexed time interval from a video asset containing recognized text and visual labels.
public struct SceneRecord: Codable, Sendable, Equatable {
    public let startMS: Int64
    public let endMS: Int64
    public let text: String
    public let labels: [String]
    /// Presentation time of the decoded frame. A bucket can start before the subject appears.
    public let sampleMS: Int64?

    public init(startMS: Int64, endMS: Int64, text: String, labels: [String], sampleMS: Int64? = nil) {
        self.startMS = startMS
        self.endMS = endMS
        self.text = text
        self.labels = labels
        self.sampleMS = sampleMS
    }
}

/// A ranked search hit matching a user's scene query against indexed records.
public struct SceneHit: Sendable, Equatable {
    public let startMS: Int64
    public let endMS: Int64
    public let score: Double
    public let excerpt: String

    public init(startMS: Int64, endMS: Int64, score: Double, excerpt: String) {
        self.startMS = startMS
        self.endMS = endMS
        self.score = score
        self.excerpt = excerpt
    }
}

/// Optional visual embedding produced transiently during indexing when a `SceneEmbeddingModel` is injected.
public struct SceneEmbedding: Codable, Sendable, Equatable {
    public let startMS: Int64
    public let endMS: Int64
    public let sampleMS: Int64?
    public let vector: [Float]

    public init(startMS: Int64, endMS: Int64, vector: [Float], sampleMS: Int64? = nil) {
        self.startMS = startMS
        self.endMS = endMS
        self.sampleMS = sampleMS
        self.vector = vector
    }
}

/// Measured sampling precision metadata produced while indexing a video.
public struct SceneSamplingReport: Codable, Sendable, Equatable {
    /// Video duration in integer milliseconds (floored so intervals remain within duration).
    public let durationMS: Int64
    /// Configured nominal sample interval before bounding by `maxSamples`.
    public let requestedSampleIntervalMS: Int64
    /// Actual sample interval used after applying `maxSamples` bounding.
    public let effectiveSampleIntervalMS: Int64
    /// Number of sampled intervals emitted.
    public let sampleCount: Int
    /// Maximum observed absolute delta between requested frame time and AVFoundation's actual presentation timestamp.
    public let maxPresentationOffsetMS: Int64
    /// Worst-case nominal localization uncertainty (`ceil(effectiveSampleIntervalMS / 2) + maxPresentationOffsetMS`).
    public let estimatedPrecisionMS: Int64
    /// True when `effectiveSampleIntervalMS` was widened above `requestedSampleIntervalMS` to honor `maxSamples`.
    public let wasBoundedByMaxSamples: Bool

    public init(
        durationMS: Int64,
        requestedSampleIntervalMS: Int64,
        effectiveSampleIntervalMS: Int64,
        sampleCount: Int,
        maxPresentationOffsetMS: Int64,
        estimatedPrecisionMS: Int64,
        wasBoundedByMaxSamples: Bool
    ) {
        self.durationMS = durationMS
        self.requestedSampleIntervalMS = requestedSampleIntervalMS
        self.effectiveSampleIntervalMS = effectiveSampleIntervalMS
        self.sampleCount = sampleCount
        self.maxPresentationOffsetMS = maxPresentationOffsetMS
        self.estimatedPrecisionMS = estimatedPrecisionMS
        self.wasBoundedByMaxSamples = wasBoundedByMaxSamples
    }
}

/// Extended indexing result including actual sampling precision and optional embeddings.
public struct SceneIndexResult: Codable, Sendable, Equatable {
    public let records: [SceneRecord]
    public let sampling: SceneSamplingReport
    public let embeddings: [SceneEmbedding]

    public init(
        records: [SceneRecord],
        sampling: SceneSamplingReport,
        embeddings: [SceneEmbedding] = []
    ) {
        self.records = records
        self.sampling = sampling
        self.embeddings = embeddings
    }
}

/// Injectable seam for a future local text and visual embedding model.
///
/// Implementations must run locally without network access and must not retain the `CGImage`
/// passed to `embed(image:)` after the call returns.
public protocol SceneEmbeddingModel: Sendable {
    /// Returns a finite feature vector for a text query or serialized scene summary.
    /// Return an empty array to disable semantic scoring for the input.
    func embed(text: String) async throws -> [Float]

    /// Returns a finite feature vector for an oriented frame during indexing.
    /// Return an empty array when visual embeddings are not supported.
    func embed(image: CGImage) async throws -> [Float]
}

public extension SceneEmbeddingModel {
    func embed(image: CGImage) async throws -> [Float] { [] }
}

/// Tuning parameters for local frame sampling, Vision filtering, and ranking.
public struct SceneEngineConfiguration: Sendable, Equatable {
    /// Target interval between consecutive sampled frames in milliseconds.
    public let sampleIntervalMS: Int64
    /// Upper bound on frames sampled per video to cap CPU, latency, and record count.
    public let maxSamples: Int
    /// Maximum pixel dimension (width or height) requested from AVFoundation per frame.
    public let maxFrameDimension: Int
    /// Minimum Vision text observation confidence in `0...1`.
    public let minimumTextConfidence: Float
    /// Minimum Vision image classification confidence in `0...1`.
    public let minimumLabelConfidence: Float
    /// Maximum number of visual labels retained per sampled frame.
    public let maxLabelsPerFrame: Int
    /// Maximum excerpt length in characters returned on `SceneHit`.
    public let maxExcerptLength: Int
    /// Weight applied to normalized embedding similarity when a `SceneEmbeddingModel` is injected (`0...1`).
    public let embeddingWeight: Double
    /// Minimum normalized embedding similarity required to keep a record with zero lexical overlap.
    public let minimumSemanticScore: Double
    /// Skips Vision OCR and image classification when a visual embedding model handles retrieval.
    public let skipVisionAnalysis: Bool
    /// Skips near-identical consecutive frames (paused/static/fade shots) via a fast 16x16 luma grid.
    public let skipDuplicateFrames: Bool
    /// Uses sequential `AVAssetReader` decoding for short clips and keyframe-tolerant seeking for long videos.
    public let useFastDecoding: Bool

    public static let `default` = SceneEngineConfiguration()

    /// Fast persistent budget matching 0.2.0 speed when EmbeddingGemma 2 Metal GPU runs:
    /// 3s buckets capped at 240 frames at 512 px, skipping redundant Vision OCR/labels.
    public static let persistentIndex = SceneEngineConfiguration(
        sampleIntervalMS: 3_000, maxSamples: 240, maxFrameDimension: 512,
        skipVisionAnalysis: true, skipDuplicateFrames: true, useFastDecoding: true)

    /// Vision-only fallback when no multimodal embedding model is loaded.
    public static let persistentVisionFallback = SceneEngineConfiguration(
        sampleIntervalMS: 3_000, maxSamples: 240, maxFrameDimension: 768,
        skipVisionAnalysis: false, skipDuplicateFrames: true, useFastDecoding: true)

    /// High-precision preset for short clips (<= 30s) so title cards and brief UI cues stay searchable.
    public static let persistentShortClip = SceneEngineConfiguration(
        sampleIntervalMS: 1_000, maxSamples: 30, maxFrameDimension: 512,
        skipVisionAnalysis: false, skipDuplicateFrames: true, useFastDecoding: true)

    public init(
        sampleIntervalMS: Int64 = 1_000,
        maxSamples: Int = 1_800,
        maxFrameDimension: Int = 1_280,
        minimumTextConfidence: Float = 0.30,
        minimumLabelConfidence: Float = 0.25,
        maxLabelsPerFrame: Int = 8,
        maxExcerptLength: Int = 160,
        embeddingWeight: Double = 0.45,
        minimumSemanticScore: Double = 0.50,
        skipVisionAnalysis: Bool = false,
        skipDuplicateFrames: Bool = false,
        useFastDecoding: Bool = false
    ) {
        self.sampleIntervalMS = max(100, sampleIntervalMS)
        self.maxSamples = max(1, maxSamples)
        self.maxFrameDimension = max(64, maxFrameDimension)
        self.minimumTextConfidence = min(1, max(0, minimumTextConfidence))
        self.minimumLabelConfidence = min(1, max(0, minimumLabelConfidence))
        self.maxLabelsPerFrame = max(0, maxLabelsPerFrame)
        self.maxExcerptLength = max(24, maxExcerptLength)
        self.embeddingWeight = min(1, max(0, embeddingWeight))
        self.minimumSemanticScore = min(1, max(0, minimumSemanticScore))
        self.skipVisionAnalysis = skipVisionAnalysis
        self.skipDuplicateFrames = skipDuplicateFrames
        self.useFastDecoding = useFastDecoding
    }
}

/// Errors thrown by `SceneEngine` when validating or processing local media.
public enum SceneSearchError: Error, Sendable, Equatable {
    case nonFileURL(String)
    case nonLocalMedia(String)
    case playlistNotSupported(String)
    case unreadableFile(String)
    case protectedContentNotSupported(String)
    case externalReferenceNotSupported(String)
    case noVideoTrack(String)
    case invalidDuration(String)
    case frameExtractionFailed(String)
    case recognitionFailed(String)
}
