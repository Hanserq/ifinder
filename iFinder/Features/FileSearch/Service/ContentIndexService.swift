import AVFoundation
import FileIndexing
import Foundation
import os
import SceneSearch

/// Main-app owner of the opt-in persistent SQLite FTS5 content & video scene index.
/// Keeps `content.sqlite` aligned with `FileSearchPolicy`, runs bounded background extraction
/// (text, PDF pages, image OCR, and local video scenes via `SceneEngine`), and never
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
    @ObservationIgnored private var deletionTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var purgeTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingFolders = Set<String>()
    @ObservationIgnored private var powerRetryTask: Task<Void, Never>?
    @ObservationIgnored private var activePolicy: FileSearchPolicy?
    @ObservationIgnored private var isEnabled = false
    @ObservationIgnored private var allowBattery = false
    @ObservationIgnored private var modelPath = ""
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private let databaseURL: URL
    @ObservationIgnored private let purgeRetryDelay: Duration
    @ObservationIgnored private let sceneEngine = SceneEngine(configuration: .persistentVisionFallback)
    @ObservationIgnored let gemmaEngine = EmbeddingGemmaEngine()
    @ObservationIgnored private var activeWeights: EmbeddingGemmaEngine.WeightPair?
    @ObservationIgnored private let maxVideosPerPass = 5_000

    init(
        databaseURL: URL = AppPaths.applicationSupport()
            .appending(path: "ContentIndex", directoryHint: .isDirectory)
            .appending(path: ContentIndexStore.defaultFileName, directoryHint: .notDirectory),
        store: ContentIndexStore? = nil,
        purgeRetryDelay: Duration = .milliseconds(250)
    ) {
        self.databaseURL = databaseURL
        self.purgeRetryDelay = purgeRetryDelay
        if let store {
            self.store = store
            self.coordinator = ContentIndexCoordinator(store: store)
        }
    }

    func apply(enabled: Bool, policy: FileSearchPolicy, modelPath: String, allowBattery: Bool = false) {
        // A rapid disable/re-enable must wait until the previous store has finished removal.
        if let deletionTask, enabled, !policy.roots.isEmpty {
            revision &+= 1
            let ticket = revision
            Task { [weak self] in
                await deletionTask.value
                guard let self, self.revision == ticket else { return }
                self.deletionTask = nil
                self.apply(enabled: enabled, policy: policy, modelPath: modelPath, allowBattery: allowBattery)
            }
            return
        }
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
                cancelPurgeTasks()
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
                if let store {
                    deletionTask = Task {
                        await coordinator?.purgeAll()
                        await store.deleteStore()
                    }
                }
            }
            return
        }

        ensureOpen()
        guard let coordinator else { return }
        if policyChanged || enabledChanged || weightsChanged || batteryChanged {
            cancelActiveWork()
            let ticket = revision
            Task { [weak self] in
                await coordinator.applyPolicy(policy)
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
        if paused { cancelActiveWork(clearPendingFolders: false) }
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
        cancelPurgeTasks()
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
        guard let coordinator else {
            if isEnabled || FileManager.default.fileExists(atPath: databaseURL.path) {
                status.lastError =
                    "Couldn’t remove vaulted content from search because the content index is unavailable. Clear the content index in Settings."
            }
            return
        }
        let taskID = UUID()
        let ticket = revision
        let baseDelay = purgeRetryDelay
        let task = Task { [weak self] in
            defer { self?.purgeTasks.removeValue(forKey: taskID) }
            // Retry a transient writer conflict even if a scan or pause changes the revision.
            // A replacement store must never receive a stale removal request.
            for attempt in 0...2 {
                guard let self, self.coordinator === coordinator, !Task.isCancelled else { return }
                do {
                    try await coordinator.purgePath(path, isDirectory: isDirectory)
                    let stats = await coordinator.stats()
                    guard self.coordinator === coordinator, !Task.isCancelled, self.revision == ticket else { return }
                    self.status.stats = stats
                    return
                } catch {
                    guard attempt < 2 else {
                        if self.coordinator === coordinator, !Task.isCancelled {
                            self.status.lastError = "Couldn’t remove vaulted content from search. Clear the content index in Settings."
                        }
                        return
                    }
                    do {
                        try await Task.sleep(for: baseDelay * (attempt + 1))
                    } catch {
                        return
                    }
                }
            }
        }
        purgeTasks[taskID] = task
    }

    private func cancelPurgeTasks() {
        for task in purgeTasks.values { task.cancel() }
        purgeTasks.removeAll()
    }

    func refreshFolders(_ folders: [String]) {
        guard isEnabled, !folders.isEmpty else { return }
        // Retain change events while paused (bounded) so resume picks up modified/deleted paths.
        for folder in folders where !folder.isEmpty && pendingFolders.count < ContentIndexCoordinator.maxQueuedFolders {
            pendingFolders.insert(folder)
        }
        guard !status.isPaused else { return }
        scheduleRefresh()
    }

    private func scheduleRefresh() {
        guard scanTask == nil, !pendingFolders.isEmpty, let policy = activePolicy, !policy.roots.isEmpty,
            let coordinator, !status.isPaused else { return }
        refreshTask?.cancel()
        let ticket = revision
        refreshTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(750))
            guard let self, !Task.isCancelled, self.revision == ticket, self.scanTask == nil else { return }
            if await coordinator.shouldThrottle(allowBattery: self.allowBattery) {
                self.schedulePowerRetry(policy: policy, ticket: ticket)
                return
            }
            guard !Task.isCancelled, self.revision == ticket else { return }
            let folders = Array(self.pendingFolders)
            self.pendingFolders.removeAll()
            let provider = self.activeWeights.map { self.gemmaEngine.contentProvider(weights: $0) }
            let updated = await coordinator.refreshFolders(
                folders, policy: policy, maxFiles: .max, embeddingProvider: provider,
                respectThrottle: true, allowBattery: self.allowBattery)
            guard !Task.isCancelled, self.revision == ticket else { return }
            self.status.stats = updated
            // Directory-level FSEvents can cover newly added subfolders and videos.
            // Coalesce them into one change-aware pass after the cheap direct refresh.
            self.startPass(policy: policy, ticket: ticket)
        }
    }

    func search(query: String, filter: FileSearchFilter) async -> [FileSearchResult] {
        guard isEnabled, let policy = activePolicy, !policy.roots.isEmpty, let coordinator else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2, !trimmed.contains("/"), trimmed != "~" else { return [] }
        let kinds = Self.acceptedKinds(for: filter)
        guard !kinds.isEmpty else { return [] }
        let ticket = revision
        let lexicalHits = await coordinator.search(
            query: trimmed, policy: policy, limit: 40, momentsPerVideo: 9, kinds: kinds)
        guard !Task.isCancelled, ticket == revision else { return [] }
        var semanticHits: [ContentSearchHit] = []
        if let weights = activeWeights, status.stats.vectorCount > 0, trimmed.count >= 3 {
            do {
                let queryVector = try await gemmaEngine.embedQuery(trimmed, weights: weights)
                guard !Task.isCancelled, ticket == revision else { return [] }
                let raw = await coordinator.searchVectors(
                    queryVector: queryVector,
                    modelRevision: EmbeddingGemmaEngine.modelRevision,
                    preprocessingVersion: EmbeddingGemmaEngine.preprocessingVersion,
                    policy: policy,
                    minimumScore: 0.63,
                    limit: 40,
                    momentsPerVideo: 9,
                    kinds: kinds)
                guard !Task.isCancelled, ticket == revision else { return [] }
                semanticHits = Self.filteredSemanticHits(raw, hasLexicalMatch: !lexicalHits.isEmpty)
                status.modelStatus = Self.describeModelStatus(
                    modelPath: modelPath, weights: weights, isLoaded: true)
            } catch is CancellationError {
                return []
            } catch let error as EmbeddingGemmaEngine.WeightError {
                status.lastError = error.localizedDescription
                status.modelStatus = "EmbeddingGemma 2 verification failed · Vision OCR & FTS5 active"
            } catch {
                status.modelStatus = Self.describeModelStatus(
                    modelPath: modelPath, weights: weights, isLoaded: false)
            }
        }
        guard !Task.isCancelled, ticket == revision, isEnabled else { return [] }
        return Self.mergedResults(lexical: lexicalHits, semantic: semanticHits)
    }

    /// Cosine scores are similarities, not calibrated probabilities. A weak nearest neighbor
    /// is not evidence of a match. Preserve literal hits ahead of every model-only result.
    nonisolated static func filteredSemanticHits(
        _ hits: [ContentSearchHit], hasLexicalMatch: Bool
    ) -> [ContentSearchHit] {
        let floor = hasLexicalMatch ? 0.70 : 0.63
        let best = hits.map(\.score).max() ?? 0
        let cutoff = max(floor, best - 0.09)
        return hits.filter { $0.score >= cutoff }
    }

    nonisolated static func mergedResults(
        lexical: [ContentSearchHit], semantic: [ContentSearchHit]
    ) -> [FileSearchResult] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        var order: [String] = []
        var grouped: [String: [ContentSearchHit]] = [:]
        for hit in lexical + semantic {
            if let existing = grouped[hit.filePath], let first = existing.first {
                guard hit.identity == first.identity,
                    let timestamp = hit.location.preferredVideoMS,
                    existing.count < 9,
                    !existing.contains(where: {
                        guard let time = $0.location.preferredVideoMS else { return true }
                        return abs(time - timestamp) <= 1_000
                    })
                else { continue }
            } else {
                guard order.count < 40 else { continue }
                order.append(hit.filePath)
            }
            grouped[hit.filePath, default: []].append(hit)
        }
        return order.compactMap { path in
            guard let hits = grouped[path] else { return nil }
            let url = URL(filePath: path, directoryHint: .notDirectory)
            var result = FileSearchResult(url: url, isDirectory: false, homeDirectory: home)
            let moments = hits.map { hit in
                FileSearchResult.Moment(
                    startMS: hit.location.preferredVideoMS ?? 0, excerpt: hit.excerpt,
                    source: hit.sourceKind.displayLabel, pageNumber: hit.location.pageNumber,
                    lineNumber: hit.location.lineNumber)
            }
            result.moment = moments.first
            result.additionalMoments = moments.dropFirst().sorted { $0.startMS < $1.startMS }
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

    private func cancelActiveWork(clearPendingFolders: Bool = true) {
        revision &+= 1
        scanTask?.cancel()
        scanTask = nil
        powerRetryTask?.cancel()
        powerRetryTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        if clearPendingFolders { pendingFolders.removeAll() }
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
        guard let coordinator, revision == ticket, isEnabled, !status.isPaused, scanTask == nil else { return }
        pendingFolders.removeAll()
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
                    if !stoppedForPower { self.scheduleRefresh() }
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
            let lastEmitTime = OSAllocatedUnfairLock<CFAbsoluteTime>(initialState: 0)
            let fileStats = await coordinator.indexPass(
                policy: policy,
                allowBattery: allowBattery,
                embeddingProvider: weights.map { gemmaEngine.contentProvider(weights: $0) },
                processAllBatches: true,
                onProgress: { [weak self] done, total, currentName in
                    let now = CFAbsoluteTimeGetCurrent()
                    let shouldEmit = lastEmitTime.withLock { previous in
                        if done <= 1 || done >= total || now - previous >= 0.1 {
                            previous = now
                            return true
                        }
                        return false
                    }
                    guard shouldEmit else { return }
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
            let shortClipEngine: SceneEngine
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
                    activeEngine = SceneEngine(configuration: .persistentIndex, embedder: embedder)
                    shortClipEngine = SceneEngine(configuration: .persistentShortClip, embedder: embedder)
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.revision == ticket else { return }
                        self.status.lastError = "EmbeddingGemma 2 failed to load: \(error.localizedDescription)"
                        self.status.modelStatus = Self.describeModelStatus(
                            modelPath: self.modelPath, weights: weights, isLoaded: false)
                    }
                    activeEngine = sceneEngine
                    shortClipEngine = SceneEngine(configuration: .persistentShortClip)
                }
            } else {
                activeEngine = sceneEngine
                shortClipEngine = SceneEngine(configuration: .persistentShortClip)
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
                    let durationAsset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
                    let durationSeconds = (try? await durationAsset.load(.duration)).map(CMTimeGetSeconds) ?? .infinity
                    let isShortClip = durationSeconds.isFinite && durationSeconds > 0 && durationSeconds <= 30
                    let engineForVideo = isShortClip ? shortClipEngine : activeEngine
                    let detailed = try await engineForVideo.indexDetailed(video: url) { [weak self] done, total, skipped in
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

    private nonisolated static func acceptedKinds(for filter: FileSearchFilter) -> Set<ContentSourceKind> {
        switch filter {
        case .all: [.text, .pdfPage, .imageOCR, .imageSemantic, .videoOCR, .videoLabel, .videoSemantic, .transcript]
        case .documents: [.text, .pdfPage]
        case .images: [.imageOCR, .imageSemantic]
        case .video: [.videoOCR, .videoLabel, .videoSemantic, .transcript]
        case .audio: [.transcript]
        case .folders, .archives: []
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
            return "Download EmbeddingGemma 2 for semantic search · Vision OCR & FTS5 active"
        }
        return "EmbeddingGemma 2 GGUF + mmproj not found in folder · Vision OCR & FTS5 active"
    }
}
