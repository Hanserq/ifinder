import Foundation

/// Offline local video scene indexing and search engine backed by AVFoundation and Vision.
public actor SceneEngine {
    public let configuration: SceneEngineConfiguration
    private let embedder: (any SceneEmbeddingModel)?

    public init() {
        self.configuration = .default
        self.embedder = nil
    }

    public init(
        configuration: SceneEngineConfiguration,
        embedder: (any SceneEmbeddingModel)? = nil
    ) {
        self.configuration = configuration
        self.embedder = embedder
    }

    /// Indexes a local video file URL incrementally off the main actor.
    public func index(video: URL) async throws -> [SceneRecord] {
        try await indexDetailed(video: video).records
    }

    /// Indexes a local video file URL and returns records alongside actual sampling precision metadata
    /// and any visual embeddings produced by an injected `SceneEmbeddingModel`.
    public func indexDetailed(
        video: URL,
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ skippedDuplicates: Int) -> Void)? = nil
    ) async throws -> SceneIndexResult {
        try Task.checkCancellation()

        let validated = try await MediaValidator.validateAndLoad(url: video)
        let localConfiguration = self.configuration
        let localEmbedder = self.embedder

        let (frames, report) = try await FrameSampler.sampleFrames(
            for: validated,
            configuration: localConfiguration,
            onProgress: onProgress
        ) { bucket, actualMS, image -> (SceneRecord, SceneEmbedding?) in
            let record: SceneRecord
            if localConfiguration.skipVisionAnalysis {
                record = SceneRecord(
                    startMS: bucket.startMS,
                    endMS: bucket.endMS,
                    text: "",
                    labels: [],
                    sampleMS: actualMS
                )
            } else {
                let recognized = try await VisionFrameAnalyzer.analyze(
                    image: image,
                    configuration: localConfiguration
                )
                record = SceneRecord(
                    startMS: bucket.startMS,
                    endMS: bucket.endMS,
                    text: recognized.text,
                    labels: recognized.labels,
                    sampleMS: actualMS
                )
            }

            let embedding: SceneEmbedding?
            if let localEmbedder {
                let vector = try await localEmbedder.embed(image: image)
                if !vector.isEmpty, vector.allSatisfy(\.isFinite) {
                    embedding = SceneEmbedding(
                        startMS: bucket.startMS,
                        endMS: bucket.endMS,
                        vector: vector,
                        sampleMS: actualMS
                    )
                } else {
                    embedding = nil
                }
            } else {
                embedding = nil
            }
            return (record, embedding)
        }

        var records: [SceneRecord] = []
        records.reserveCapacity(frames.count)
        var embeddings: [SceneEmbedding] = []
        for (record, embedding) in frames {
            records.append(record)
            if let embedding {
                embeddings.append(embedding)
            }
        }

        return SceneIndexResult(
            records: records,
            sampling: report,
            embeddings: embeddings
        )
    }

    /// Ranks indexed scene records against a natural-language query, merging adjacent matching intervals
    /// and keeping disjoint moments separate.
    public func search(_ query: String, in records: [SceneRecord], limit: Int) async throws -> [SceneHit] {
        try await SceneRanker.search(
            query,
            in: records,
            limit: limit,
            configuration: configuration,
            embedder: embedder
        )
    }
}
