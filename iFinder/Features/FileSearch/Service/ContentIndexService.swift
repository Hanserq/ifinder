import FileIndexing
import Foundation
import SceneSearch

/// Main-app owner of the opt-in persistent SQLite FTS5 content & video scene index.
/// Keeps `content.sqlite` aligned with `FileSearchPolicy`, runs bounded background extraction
/// (text, code, PDF pages, image OCR, and local video scenes via `SceneEngine`), and never
/// downloads models or reads cloud placeholders.
@MainActor
@Observable
final class ContentIndexService {
    struct Status: Codable, Equatable, Sendable {
        var isEnabled = false
        var isRunning = false
        var isPaused = false
        var isIndexingVideo = false
        var waitingForACPower = false
        var waitingForLowPower = false
        var doneCount = 0
        var totalCount = 0
        var remainingCount = 0
        var frameDone = 0
        var frameTotal = 0
        var framesSkipped = 0
        var estimatedRemainingSeconds: Int?
        var currentItemName: String?
        var stats = ContentIndexStats()
        var modelStatus = "No model selected · Vision OCR & FTS5 active"
        var lastError: String?
    }

    private(set) var status = Status()

    @ObservationIgnored private var store: ContentIndexStore?
    @ObservationIgnored private var coordinator: ContentIndexCoordinator?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var powerRetryTask: Task<Void, Never>?
    @ObservationIgnored private var activePolicy: FileSearchPolicy?
    @ObservationIgnored private var isEnabled = false
    @ObservationIgnored private var allowBattery = false
    @ObservationIgnored private var modelPath = ""
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private let databaseURL: URL
    @ObservationIgnored private let sceneEngine = SceneEngine()
    @ObservationIgnored let gemmaEngine = EmbeddingGemmaEngine()
    @ObservationIgnored private var activeWeights: EmbeddingGemmaEngine.WeightPair?
    @ObservationIgnored private let maxVideosPerPass = 5_000

    init(
        databaseURL: URL = AppPaths.applicationSupport()
            .appending(path: "ContentIndex", directoryHint: .isDirectory)
            .appending(path: ContentIndexStore.defaultFileName, directoryHint: .notDirectory)
    ) {
        self.databaseURL = databaseURL
    }

    func apply(enabled: Bool, policy: FileSearchPolicy, modelPath: String, allowBattery: Bool = false) {
        self.modelPath = modelPath
        let batteryChanged = self.allowBattery != allowBattery
        self.allowBattery = allowBattery
        let weights = EmbeddingGemmaEngine.resolveWeights(customFolder: modelPath)
        let weightsChanged = activeWeights != weights
        activeWeights = weights
        status.modelStatus = Self.describeModelStatus(modelPath: modelPath, weights: weights, isLoaded: false)
        let policyChanged = activePolicy != policy
        let enabledChanged = isEnabled != enabled
        isEnabled = enabled
        activePolicy = policy
        status.isEnabled = enabled

        if weightsChanged || !enabled {
            let engine = gemmaEngine
            Task { await engine.unload() }
        }

        guard enabled, !policy.roots.isEmpty else {
            cancelActiveWork()
            if enabledChanged || !enabled || policyChanged {
                let coordinator = self.coordinator
                let store = self.store
                self.coordinator = nil
                self.store = nil
                status.stats = ContentIndexStats()
                status.isRunning = false
                status.isIndexingVideo = false
                status.waitingForACPower = false
                status.waitingForLowPower = false
                status.doneCount = 0
                status.totalCount = 0
                status.remainingCount = 0
                status.frameDone = 0
                status.frameTotal = 0
                status.framesSkipped = 0
                status.estimatedRemainingSeconds = nil
                status.currentItemName = nil
                status.lastError = nil
                Task {
                    await coordinator?.purgeAll()
                    await store?.deleteStore()
                }
            }
            return
        }

        ensureOpen()
        guard let coordinator else { return }
        if policyChanged {
            cancelActiveWork()
            let ticket = revision
            Task { [weak self] in
                await coordinator.applyPolicy(policy)
                guard let self, self.revision == ticket else { return }
                self.status.stats = await coordinator.stats()
                if !self.status.isPaused {
                    self.startPass(policy: policy, ticket: ticket)
                }
            }
        } else if enabledChanged
            || (weightsChanged && weights != nil && !status.isPaused)
            || (batteryChanged && !status.isPaused && scanTask == nil)
        {
            let ticket = revision
            Task { [weak self] in
                await coordinator.loadPersistedPause()
                guard let self, self.revision == ticket else { return }
                let paused = await coordinator.isPaused()
                self.status.isPaused = paused
                self.status.stats = await coordinator.stats()
                if !paused {
                    self.startPass(policy: policy, ticket: ticket)
                }
            }
        }
    }

    func scanNow() {
        guard isEnabled, let policy = activePolicy, !policy.roots.isEmpty else { return }
        ensureOpen()
        cancelActiveWork()
        status.isPaused = false
        status.lastError = nil
        let ticket = revision
        Task { [weak self] in
            guard let self, let coordinator = self.coordinator else { return }
            await coordinator.setPaused(false)
            guard self.revision == ticket else { return }
            self.startPass(policy: policy, ticket: ticket)
        }
    }

    func setPaused(_ paused: Bool) {
        guard let coordinator else {
            status.isPaused = paused
            return
        }
        status.isPaused = paused
        if paused { cancelActiveWork() }
        let ticket = revision
        Task { [weak self] in
            await coordinator.setPaused(paused)
            guard let self, self.revision == ticket else { return }
            self.status.stats = await coordinator.stats()
            if !paused, self.isEnabled, let policy = self.activePolicy, !policy.roots.isEmpty {
                self.startPass(policy: policy, ticket: ticket)
            }
        }
    }

    func clearIndex() {
        cancelActiveWork()
        status.lastError = nil
        guard let coordinator else {
            status.stats = ContentIndexStats()
            return
        }
        let ticket = revision
        Task { [weak self] in
            await coordinator.purgeAll()
            guard let self, self.revision == ticket else { return }
            self.status.stats = await coordinator.stats()
        }
    }

    func purgePath(_ path: String, isDirectory: Bool) {
        guard let coordinator else { return }
        let ticket = revision
        Task { [weak self] in
            await coordinator.purgePath(path, isDirectory: isDirectory)
            guard let self, self.revision == ticket else { return }
            self.status.stats = await coordinator.stats()
        }
    }

    func refreshFolders(_ folders: [String]) {
        guard isEnabled, !status.isPaused, let policy = activePolicy, !policy.roots.isEmpty,
            let coordinator, scanTask == nil, !folders.isEmpty
        else { return }
        let ticket = revision
        Task { [weak self] in
            let updated = await coordinator.refreshFolders(folders, policy: policy)
            guard let self, self.revision == ticket else { return }
            self.status.stats = updated
        }
    }

    func search(query: String, filter: FileSearchFilter) async -> [FileSearchResult] {
        guard isEnabled, let policy = activePolicy, !policy.roots.isEmpty,
            let coordinator
        else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !trimmed.contains("/"), trimmed != "~" else { return [] }
        let home = FileManager.default.homeDirectoryForCurrentUser

        var semanticHits: [ContentSearchHit] = []
        if (filter == .all || filter == .video),
            let weights = activeWeights ?? EmbeddingGemmaEngine.resolveWeights(customFolder: modelPath),
            status.stats.vectorCount > 0
        {
            if let queryVector = try? await gemmaEngine.embedQuery(trimmed, weights: weights),
                !Task.isCancelled
            {
                let raw = await coordinator.searchVectors(
                    queryVector: queryVector,
                    modelRevision: EmbeddingGemmaEngine.modelRevision,
                    preprocessingVersion: EmbeddingGemmaEngine.preprocessingVersion,
                    policy: policy,
                    minimumScore: 0.55,
                    limit: 40)
                if let topScore = raw.first?.score {
                    let cutoff = max(0.55, topScore - 0.08)
                    semanticHits = raw.filter { $0.score >= cutoff }
                }
                status.modelStatus = Self.describeModelStatus(
                    modelPath: modelPath, weights: weights, isLoaded: true)
            }
        }

        let lexicalHits = await coordinator.search(query: trimmed, policy: policy, limit: 25)
        var combined: [ContentSearchHit] = []
        var seen = Set<String>()
        for hit in semanticHits + lexicalHits {
            guard Self.accepts(sourceKind: hit.sourceKind, filter: filter) else { continue }
            guard seen.insert(hit.filePath).inserted else { continue }
            combined.append(hit)
            if combined.count >= 40 { break }
        }
        return combined.map { hit in
            let url = URL(filePath: hit.filePath, directoryHint: .notDirectory)
            var result = FileSearchResult(url: url, isDirectory: false, homeDirectory: home)
            result.moment = FileSearchResult.Moment(
                startMS: hit.location.preferredVideoMS ?? 0,
                excerpt: hit.excerpt,
                source: hit.sourceKind.displayLabel,
                pageNumber: hit.location.pageNumber,
                lineNumber: hit.location.lineNumber)
            return result
        }
    }

    private func ensureOpen() {
        if coordinator != nil { return }
        do {
            let opened = try ContentIndexStore(databaseURL: databaseURL)
            store = opened
            coordinator = ContentIndexCoordinator(store: opened)
            status.lastError = nil
        } catch {
            status.lastError = "Couldn't open content index database."
        }
    }

    private func cancelActiveWork() {
        revision &+= 1
        scanTask?.cancel()
        scanTask = nil
        powerRetryTask?.cancel()
        powerRetryTask = nil
        status.isRunning = false
        status.isIndexingVideo = false
        status.waitingForACPower = false
        status.waitingForLowPower = false
        status.currentItemName = nil
        status.estimatedRemainingSeconds = nil
    }

    private func schedulePowerRetry(policy: FileSearchPolicy, ticket: Int) {
        powerRetryTask?.cancel()
        powerRetryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.revision == ticket, self.isEnabled, !self.status.isPaused,
                    self.scanTask == nil
                else { return }
                self.startPass(policy: policy, ticket: ticket)
            }
        }
    }

    private func startPass(policy: FileSearchPolicy, ticket: Int) {
        guard let coordinator, isEnabled, !status.isPaused else { return }
        powerRetryTask?.cancel()
        powerRetryTask = nil
        status.waitingForACPower = false
        status.waitingForLowPower = false
        status.doneCount = 0
        status.totalCount = 0
        status.remainingCount = 0
        status.estimatedRemainingSeconds = nil
        status.isRunning = true
        status.lastError = nil
        let allowBattery = self.allowBattery
        let weights = activeWeights ?? EmbeddingGemmaEngine.resolveWeights(customFolder: modelPath)
        activeWeights = weights
        let vectorSpec: (modelRevision: String, preprocessingVersion: Int)? = weights.map { _ in
            (EmbeddingGemmaEngine.modelRevision, EmbeddingGemmaEngine.preprocessingVersion)
        }
        scanTask = Task { [weak self, sceneEngine, gemmaEngine] in
            var stoppedForPower = false
            defer {
                Task { @MainActor [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.scanTask = nil
                    self.status.isRunning = false
                    self.status.isIndexingVideo = false
                    self.status.currentItemName = nil
                    if !stoppedForPower {
                        self.status.estimatedRemainingSeconds = nil
                    }
                }
            }

            if let reason = await coordinator.throttleReason(allowBattery: allowBattery) {
                stoppedForPower = true
                await MainActor.run { [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.status.waitingForACPower = (reason == .onBattery)
                    self.status.waitingForLowPower = (reason == .lowPowerMode)
                    self.schedulePowerRetry(policy: policy, ticket: ticket)
                }
                return
            }

            let fileStart = Date()
            let fileStats = await coordinator.indexPass(
                policy: policy,
                allowBattery: allowBattery,
                onProgress: { [weak self] done, total, currentName in
                    let elapsed = Date().timeIntervalSince(fileStart)
                    let remaining = max(0, total - done)
                    let eta: Int? = done >= 1 && remaining > 0
                        ? max(1, Int((elapsed / Double(done) * Double(remaining)).rounded()))
                        : nil
                    Task { @MainActor [weak self] in
                        guard let self, self.revision == ticket else { return }
                        self.status.isIndexingVideo = false
                        self.status.doneCount = done
                        self.status.totalCount = total
                        self.status.remainingCount = remaining
                        self.status.estimatedRemainingSeconds = eta
                        if let currentName { self.status.currentItemName = currentName }
                    }
                })
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, self.revision == ticket else { return }
                self.status.stats = fileStats
            }

            if let reason = await coordinator.throttleReason(allowBattery: allowBattery) {
                stoppedForPower = true
                await MainActor.run { [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.status.waitingForACPower = (reason == .onBattery)
                    self.status.waitingForLowPower = (reason == .lowPowerMode)
                    self.schedulePowerRetry(policy: policy, ticket: ticket)
                }
                return
            }

            let videos = await coordinator.discoverPendingVideos(
                for: policy,
                limit: self?.maxVideosPerPass ?? 5_000,
                requiringVectorsFor: vectorSpec)
            guard !videos.isEmpty else {
                await MainActor.run { [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.status.remainingCount = 0
                    self.status.estimatedRemainingSeconds = nil
                }
                return
            }

            let totalVideos = videos.count
            await MainActor.run { [weak self] in
                guard let self, self.revision == ticket else { return }
                self.status.doneCount = 0
                self.status.totalCount = totalVideos
                self.status.remainingCount = totalVideos
                self.status.estimatedRemainingSeconds = nil
            }

            let activeEngine: SceneEngine
            if let weights {
                await MainActor.run { [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.status.currentItemName = "Loading EmbeddingGemma 2 (Metal GPU)…"
                    self.status.modelStatus = "Loading EmbeddingGemma 2 (Metal GPU)…"
                }
                do {
                    _ = try await gemmaEngine.ensureLoaded(weights: weights)
                    await MainActor.run { [weak self] in
                        guard let self, self.revision == ticket else { return }
                        self.status.modelStatus = Self.describeModelStatus(
                            modelPath: self.modelPath, weights: weights, isLoaded: true)
                    }
                    let embedder = GemmaSceneEmbedder(engine: gemmaEngine, weights: weights)
                    activeEngine = SceneEngine(
                        configuration: SceneEngineConfiguration(
                            sampleIntervalMS: 3_000,
                            maxSamples: 240,
                            maxFrameDimension: 512,
                            skipVisionAnalysis: true,
                            skipDuplicateFrames: true,
                            useFastDecoding: true),
                        embedder: embedder)
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.revision == ticket else { return }
                        self.status.lastError = "EmbeddingGemma 2 failed to load: \(error.localizedDescription)"
                        self.status.modelStatus = Self.describeModelStatus(
                            modelPath: self.modelPath, weights: weights, isLoaded: false)
                    }
                    activeEngine = sceneEngine
                }
            } else {
                activeEngine = sceneEngine
            }

            let videoStart = Date()
            var completedVideos = 0
            for video in videos {
                if Task.isCancelled { break }
                let isPaused = await coordinator.isPaused()
                if isPaused { break }
                if let reason = await coordinator.throttleReason(allowBattery: allowBattery) {
                    stoppedForPower = true
                    await MainActor.run { [weak self] in
                        guard let self, self.revision == ticket else { return }
                        self.status.waitingForACPower = (reason == .onBattery)
                        self.status.waitingForLowPower = (reason == .lowPowerMode)
                        self.schedulePowerRetry(policy: policy, ticket: ticket)
                    }
                    break
                }
                let stillCurrent = await MainActor.run { [weak self] () -> Bool in
                    guard let self, self.revision == ticket, self.isEnabled, !self.status.isPaused,
                        self.activePolicy?.fingerprint == policy.fingerprint
                    else { return false }
                    self.status.isIndexingVideo = true
                    self.status.frameDone = 0
                    self.status.frameTotal = 0
                    self.status.framesSkipped = 0
                    self.status.currentItemName = URL(filePath: video.path).lastPathComponent
                    return true
                }
                guard stillCurrent else { break }

                let url = URL(filePath: video.path, directoryHint: .notDirectory)
                await coordinator.recordVideoState(
                    path: video.path, identity: video.identity, rootScope: video.rootScope,
                    policy: policy, state: .pending)
                do {
                    let detailed = try await activeEngine.indexDetailed(video: url) { [weak self] done, total, skipped in
                        Task { @MainActor [weak self] in
                            guard let self, self.revision == ticket else { return }
                            self.status.frameDone = done
                            self.status.frameTotal = total
                            self.status.framesSkipped = skipped
                        }
                    }
                    if Task.isCancelled { break }
                    let chunks = Self.chunks(from: detailed.records)
                    let embeddings = Self.embeddingRecords(from: detailed)
                    if chunks.isEmpty && embeddings.isEmpty {
                        await coordinator.recordVideoState(
                            path: video.path, identity: video.identity, rootScope: video.rootScope,
                            policy: policy, state: .skipped, skipReason: .empty)
                    } else {
                        if !chunks.isEmpty {
                            _ = await coordinator.persistVideoChunks(
                                url: url, expectedIdentity: video.identity,
                                rootScope: video.rootScope, policy: policy, chunks: chunks)
                        }
                        if !embeddings.isEmpty {
                            _ = await coordinator.persistVideoEmbeddings(
                                url: url, expectedIdentity: video.identity,
                                rootScope: video.rootScope, policy: policy, embeddings: embeddings)
                        }
                    }
                } catch is CancellationError {
                    await coordinator.recordVideoState(
                        path: video.path, identity: video.identity, rootScope: video.rootScope,
                        policy: policy, state: .pending)
                    break
                } catch {
                    await coordinator.recordVideoState(
                        path: video.path, identity: video.identity, rootScope: video.rootScope,
                        policy: policy, state: .failed, failureReason: String(describing: error))
                }
                completedVideos += 1
                let remainingVideos = max(0, totalVideos - completedVideos)
                let elapsed = Date().timeIntervalSince(videoStart)
                let eta: Int? = remainingVideos > 0
                    ? max(1, Int((elapsed / Double(completedVideos) * Double(remainingVideos)).rounded()))
                    : nil
                let updated = await coordinator.stats()
                await MainActor.run { [weak self] in
                    guard let self, self.revision == ticket else { return }
                    self.status.stats = updated
                    self.status.doneCount = completedVideos
                    self.status.totalCount = totalVideos
                    self.status.remainingCount = remainingVideos
                    self.status.frameDone = 0
                    self.status.frameTotal = 0
                    self.status.framesSkipped = 0
                    self.status.estimatedRemainingSeconds = eta
                }
                await Task.yield()
            }
        }
    }

    private nonisolated static func embeddingRecords(
        from result: SceneIndexResult
    ) -> [ContentEmbeddingRecord] {
        result.embeddings.map { entry in
            ContentEmbeddingRecord(
                sourceKind: .videoSemantic,
                modelRevision: EmbeddingGemmaEngine.modelRevision,
                preprocessingVersion: EmbeddingGemmaEngine.preprocessingVersion,
                vector: entry.vector,
                location: ContentMatchLocation(
                    startMS: entry.startMS,
                    endMS: entry.endMS,
                    sampleMS: entry.sampleMS ?? entry.startMS))
        }
    }

    private nonisolated static func chunks(from records: [SceneRecord]) -> [ContentChunk] {
        var chunks: [ContentChunk] = []
        chunks.reserveCapacity(records.count)
        for record in records {
            let location = ContentMatchLocation(
                startMS: record.startMS,
                endMS: record.endMS,
                sampleMS: record.sampleMS ?? record.startMS)
            let trimmedText = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedText.isEmpty {
                chunks.append(
                    ContentChunk(
                        sourceKind: .videoOCR,
                        text: trimmedText,
                        excerpt: ContentChunk.makeExcerpt(from: trimmedText),
                        location: location))
            }
            if !record.labels.isEmpty {
                let readable = record.labels
                    .map { $0.replacingOccurrences(of: "_", with: " ") }
                    .joined(separator: ", ")
                if !readable.isEmpty {
                    chunks.append(
                        ContentChunk(
                            sourceKind: .videoLabel,
                            text: readable,
                            excerpt: ContentChunk.makeExcerpt(from: readable),
                            location: location))
                }
            }
        }
        return chunks
    }

    private nonisolated static func accepts(sourceKind: ContentSourceKind, filter: FileSearchFilter) -> Bool {
        switch filter {
        case .all: true
        case .documents: sourceKind == .text || sourceKind == .code || sourceKind == .pdfPage
        case .images: sourceKind == .imageOCR
        case .video:
            sourceKind == .videoOCR || sourceKind == .videoLabel || sourceKind == .videoSemantic
                || sourceKind == .transcript
        case .audio: sourceKind == .transcript
        case .folders, .archives: false
        }
    }

    private static func describeModelStatus(
        modelPath: String,
        weights: EmbeddingGemmaEngine.WeightPair?,
        isLoaded: Bool
    ) -> String {
        if let weights {
            let state = isLoaded ? "active (Metal GPU)" : "ready (loads on scan/search)"
            return "EmbeddingGemma 2 \(state) · \(weights.folderName)"
        }
        let trimmed = modelPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "Download EmbeddingGemma 2 below for visual video search · Vision OCR & FTS5 active"
        }
        return "EmbeddingGemma 2 GGUF + mmproj not found in folder · Vision OCR & FTS5 active"
    }
}
