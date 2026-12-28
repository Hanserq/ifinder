import CoreGraphics
import FileIndexing
import ImageIO
import Foundation
import GemmaEmbed
import SceneSearch

/// In-process Apple Silicon Metal runtime for EmbeddingGemma 2 (GGUF weights).
/// Uses text-only mode (~310 MB, no vision projector) for search queries against already-indexed
/// vectors, loads the full text + vision model (~865 MB) only while indexing images or videos,
/// and automatically unloads after 5 minutes of inactivity.
actor EmbeddingGemmaEngine {
    static let modelRevision = EmbeddingModelID.embeddingGemma2.rawValue
    static let preprocessingVersion = 3
    static let maxImageTokens = 128
    static let textFileName = "embeddinggemma-2-Q8_0.gguf"
    static let mmprojFileName = "mmproj-embeddinggemma-2-Q8_0.gguf"
    static let idleTimeoutSeconds: UInt64 = 5 * 60

    enum LoadedMode: Equatable, Sendable {
        case textOnly
        case multimodal
    }

    enum WeightError: LocalizedError, Equatable {
        case invalidCheckpoint
        case missingFile(String)
        case sizeMismatch(fileName: String, actual: Int64, expected: Int64)
        case checksumMismatch(String)

        var errorDescription: String? {
            switch self {
            case .invalidCheckpoint:
                "The local model does not match the supported EmbeddingGemma 2 revision. Check the model folder or download it again."
            case .missingFile(let fileName):
                "Model file \"\(fileName)\" is missing from the model folder. Download it again or choose a folder with both model files."
            case .sizeMismatch(let fileName, let actual, let expected):
                "Model file \"\(fileName)\" appears incomplete or modified (\(actual) bytes on disk, expected \(expected)). Download it again."
            case .checksumMismatch(let fileName):
                "Model file \"\(fileName)\" failed SHA-256 integrity verification. Download it again."
            }
        }
    }

    struct WeightPair: Equatable, Sendable {
        let textURL: URL
        let mmprojURL: URL

        var folderName: String { textURL.deletingLastPathComponent().lastPathComponent }

        /// Validates the bytes that will actually be mapped with full streaming SHA-256 verification.
        func validate(for mode: LoadedMode) async throws {
            _ = try await validateAndStamp(for: mode, cachedStamps: [:])
        }

        /// Validates required weights using a tight streaming SHA-256 buffer.
        /// May skip re-hashing ONLY when a warm in-memory session stamp matches `(dev, ino, size, mtime, ctime)`.
        func validateAndStamp(
            for mode: LoadedMode,
            cachedStamps: [URL: EmbeddingModelID.FileStamp]
        ) async throws -> (stamps: [URL: EmbeddingModelID.FileStamp], hashedCount: Int) {
            let specs = EmbeddingModelID.embeddingGemma2.files
            var stamps: [URL: EmbeddingModelID.FileStamp] = [:]
            var hashedCount = 0
            func verify(_ url: URL, named name: String) async throws {
                guard let spec = specs.first(where: { $0.filename == name }) else {
                    throw WeightError.invalidCheckpoint
                }
                do {
                    let result = try await spec.verify(url, cachedStamp: cachedStamps[url])
                    stamps[url] = result.stamp
                    if result.didHash { hashedCount += 1 }
                } catch let failure as EmbeddingModelID.VerificationFailure {
                    switch failure {
                    case .missingFile(let file): throw WeightError.missingFile(file)
                    case .sizeMismatch(let file, let actual, let expected):
                        throw WeightError.sizeMismatch(fileName: file, actual: actual, expected: expected)
                    case .checksumMismatch(let file): throw WeightError.checksumMismatch(file)
                    case .unreadable: throw WeightError.invalidCheckpoint
                    }
                }
                try Task.checkCancellation()
            }
            try await verify(textURL, named: EmbeddingGemmaEngine.textFileName)
            if mode == .multimodal {
                try await verify(mmprojURL, named: EmbeddingGemmaEngine.mmprojFileName)
            }
            return (stamps, hashedCount)
        }
    }

    private struct LoadResult {
        let model: EmbeddingModel
        let stamps: [URL: EmbeddingModelID.FileStamp]
        let hashedCount: Int
    }

    private var model: EmbeddingModel?
    private var loadedWeights: WeightPair?
    private var loadedMode: LoadedMode?
    /// Strictly in-memory stamps tied to the currently loaded model instance.
    /// Cleared on unload, idle timeout, weight change, or load failure; never persisted to disk.
    private var verifiedStamps: [URL: EmbeddingModelID.FileStamp] = [:]
    internal private(set) var verificationHashCount = 0
    private struct Loading {
        let id = UUID()
        let weights: WeightPair
        let mode: LoadedMode
        let task: Task<LoadResult, Error>
    }
    private var loading: Loading?
    private var idleGeneration: UInt64 = 0
    private var idleUnloadTask: Task<Void, Never>?

    /// Resolves usable EmbeddingGemma 2 weights from an explicit folder or the app's managed Models directory.
    nonisolated static func resolveWeights(customFolder: String) -> WeightPair? {
        let fm = FileManager.default
        let candidates: [URL] = {
            var list: [URL] = []
            let trimmed = customFolder.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                list.append(URL(filePath: trimmed, directoryHint: .isDirectory))
            }
            list.append(
                AppPaths.applicationSupport()
                    .appending(path: "Models", directoryHint: .isDirectory)
                    .appending(path: EmbeddingModelID.embeddingGemma2.rawValue, directoryHint: .isDirectory))
            return list
        }()

        for folder in candidates {
            let textURL = folder.appending(path: textFileName)
            let mmprojURL = folder.appending(path: mmprojFileName)
            if fm.isReadableFile(atPath: textURL.path), fm.isReadableFile(atPath: mmprojURL.path),
                let textSize = (try? fm.attributesOfItem(atPath: textURL.path)[.size] as? Int64), textSize > 0,
                let projSize = (try? fm.attributesOfItem(atPath: mmprojURL.path)[.size] as? Int64), projSize > 0
            {
                return WeightPair(textURL: textURL, mmprojURL: mmprojURL)
            }
        }
        return nil
    }

    var isLoaded: Bool { model != nil }

    func loadedPair() -> WeightPair? { loadedWeights }

    func currentMode() -> LoadedMode? { loadedMode }

    /// Ensures the requested mode is loaded. `.textOnly` reuses an already-loaded `.multimodal`
    /// instance so active scans never trigger reloads.
    func ensureLoaded(weights: WeightPair, mode: LoadedMode = .multimodal) async throws -> EmbeddingModel {
        defer { scheduleIdleUnload() }
        if let model, loadedWeights == weights {
            if mode == .textOnly || loadedMode == .multimodal {
                return model
            }
        }
        // Only reuse verified stamps when upgrading the currently loaded instance in-memory.
        let reusableStamps = (model != nil && loadedWeights == weights) ? verifiedStamps : [:]
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        model = nil
        loadedWeights = nil
        loadedMode = nil
        verifiedStamps.removeAll()

        try Task.checkCancellation()
        // Concurrent search and scan requests share a load. A later unload must not allow
        // the finished load to repopulate the engine with disabled or obsolete weights.
        if let inFlight = loading {
            let result = try await inFlight.task.value
            try Task.checkCancellation()
            if loading?.id == inFlight.id {
                model = result.model
                loadedWeights = inFlight.weights
                loadedMode = inFlight.mode
                verifiedStamps = result.stamps
                verificationHashCount += result.hashedCount
                loading = nil
            }
            if inFlight.weights == weights && (mode == .textOnly || inFlight.mode == .multimodal) {
                return result.model
            }
            return try await ensureLoaded(weights: weights, mode: mode)
        }
        let request = Loading(weights: weights, mode: mode, task: Task {
            let validation = try await weights.validateAndStamp(for: mode, cachedStamps: reusableStamps)
            let loaded = try await EmbeddingModel.load(
                from: weights.textURL,
                options: LoadOptions(
                    autotune: false,
                    computeFileHash: false,
                    imageEncoder: mode == .multimodal ? weights.mmprojURL : nil))
            try Task.checkCancellation()
            return LoadResult(
                model: loaded, stamps: validation.stamps, hashedCount: validation.hashedCount)
        })
        loading = request
        defer { if loading?.id == request.id { loading = nil } }
        let result = try await request.task.value
        if loading?.id == request.id {
            model = result.model
            loadedWeights = weights
            loadedMode = mode
            verifiedStamps = result.stamps
            verificationHashCount += result.hashedCount
        }
        try Task.checkCancellation()
        return result.model
    }

    func unload() {
        loading?.task.cancel()
        loading = nil
        idleGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        model = nil
        loadedWeights = nil
        loadedMode = nil
        verifiedStamps.removeAll()
    }

    /// Uses text-only mode (~310 MB, no vision tower) so cold queries reload fast while still
    /// matching all saved 768-D video frame vectors in SQLite.
    func embedQuery(_ query: String, weights: WeightPair) async throws -> [Float] {
        let active = try await ensureLoaded(weights: weights, mode: .textOnly)
        let embedding = try await active.embed(
            query,
            options: EmbedOptions(task: .query, dimensions: 768, normalise: true))
        scheduleIdleUnload()
        return embedding.vector
    }

    /// Upgrades to multimodal (text + vision `mmproj`) while extracting new video frame vectors.
    func embedImage(_ image: CGImage, weights: WeightPair) async throws -> [Float] {
        let active = try await ensureLoaded(weights: weights, mode: .multimodal)
        let embedding = try await active.embed(
            image: .cgImage(image),
            options: ImageEmbedOptions(
                dimensions: 768,
                normalise: true,
                maxImageTokens: Self.maxImageTokens))
        scheduleIdleUnload()
        return embedding.vector
    }

    /// Model-free extraction remains in FileIndexing. Only the app supplies local inference.
    nonisolated func contentProvider(weights: WeightPair) -> ContentEmbeddingProvider {
        ContentEmbeddingProvider(
            modelRevision: Self.modelRevision,
            preprocessingVersion: Self.preprocessingVersion
        ) { [self] url, chunks in
            try await embedContent(at: url, chunks: chunks, weights: weights)
        }
    }

    private func embedContent(
        at url: URL, chunks: [ContentChunk], weights: WeightPair
    ) async throws -> [ContentEmbeddingRecord] {
        try Task.checkCancellation()
        if ContentExtractor.sourceKind(for: url) == .imageOCR {
            let image = ContentFileIdentity.withoutMaterializing { () -> CGImage? in
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 768,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            }
            guard let image else { return [] }
            let vector = try await embedImage(image, weights: weights)
            return [ContentEmbeddingRecord(
                sourceKind: .imageSemantic, modelRevision: Self.modelRevision,
                preprocessingVersion: Self.preprocessingVersion, vector: vector)]
        }

        guard !chunks.isEmpty else { return [] }
        let active = try await ensureLoaded(weights: weights, mode: .textOnly)
        defer { scheduleIdleUnload() }
        var result: [ContentEmbeddingRecord] = []
        // Preserve each page/line location. Small batches allow interactive queries to interleave
        // with indexing and prevent a large document from monopolizing the GPU queue.
        for start in stride(from: 0, to: chunks.count, by: 4) {
            try Task.checkCancellation()
            let batch = chunks[start..<min(start + 4, chunks.count)]
            let outputs = try await active.embed(
                batch.map { String($0.text.prefix(4_096)) },
                options: EmbedOptions(task: .document, maxTokens: 1_024, dimensions: 768, normalise: true))
            for (chunk, embedding) in zip(batch, outputs) {
                result.append(ContentEmbeddingRecord(
                    sourceKind: chunk.sourceKind, modelRevision: Self.modelRevision,
                    preprocessingVersion: Self.preprocessingVersion, vector: embedding.vector,
                    location: chunk.location, excerpt: chunk.excerpt))
            }
        }
        return result
    }

    private func scheduleIdleUnload() {
        idleGeneration &+= 1
        let ticket = idleGeneration
        idleUnloadTask?.cancel()
        idleUnloadTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleTimeoutSeconds))
            guard !Task.isCancelled else { return }
            await self?.unloadIfUnchanged(ticket: ticket)
        }
    }

    private func unloadIfUnchanged(ticket: UInt64) {
        guard idleGeneration == ticket else { return }
        idleUnloadTask = nil
        model = nil
        loadedWeights = nil
        loadedMode = nil
        verifiedStamps.removeAll()
    }
}

/// Bridges `EmbeddingGemmaEngine` into `SceneEngine` so video frames are embedded in the same
/// Metal-accelerated pass as Vision OCR and classification labels.
struct GemmaSceneEmbedder: SceneEmbeddingModel {
    let engine: EmbeddingGemmaEngine
    let weights: EmbeddingGemmaEngine.WeightPair

    func embed(text: String) async throws -> [Float] {
        // Text summaries are indexed by SQLite FTS5; avoid redundant per-frame text encoding here.
        []
    }

    func embed(image: CGImage) async throws -> [Float] {
        do {
            return try await engine.embedImage(image, weights: weights)
        } catch {
            try Task.checkCancellation()
            // An individual model failure must not discard readable OCR for the entire movie.
            return []
        }
    }
}
