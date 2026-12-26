import CoreGraphics
import Foundation
import GemmaEmbed
import SceneSearch

/// In-process Apple Silicon Metal runtime for EmbeddingGemma 2 (GGUF weights).
/// Uses text-only mode (~310 MB, no vision projector) for search queries against already-indexed
/// video frame vectors, loads the full text + vision model (~865 MB) only while indexing videos,
/// and automatically unloads after 5 minutes of inactivity.
actor EmbeddingGemmaEngine {
    static let modelRevision = EmbeddingModelID.embeddingGemma2.rawValue
    static let preprocessingVersion = 2
    static let maxImageTokens = 128
    static let textFileName = "embeddinggemma-2-Q8_0.gguf"
    static let mmprojFileName = "mmproj-embeddinggemma-2-Q8_0.gguf"
    static let idleTimeoutSeconds: UInt64 = 5 * 60

    enum LoadedMode: Equatable, Sendable {
        case textOnly
        case multimodal
    }

    struct WeightPair: Equatable, Sendable {
        let textURL: URL
        let mmprojURL: URL

        var folderName: String { textURL.deletingLastPathComponent().lastPathComponent }
    }

    private var model: EmbeddingModel?
    private var loadedWeights: WeightPair?
    private var loadedMode: LoadedMode?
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
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        model = nil
        loadedWeights = nil
        loadedMode = nil

        let loaded = try await EmbeddingModel.load(
            from: weights.textURL,
            options: LoadOptions(
                autotune: false,
                computeFileHash: false,
                imageEncoder: mode == .multimodal ? weights.mmprojURL : nil))
        model = loaded
        loadedWeights = weights
        loadedMode = mode
        return loaded
    }

    func unload() {
        idleGeneration &+= 1
        idleUnloadTask?.cancel()
        idleUnloadTask = nil
        model = nil
        loadedWeights = nil
        loadedMode = nil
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
        try await engine.embedImage(image, weights: weights)
    }
}
