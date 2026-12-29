import Foundation
#if canImport(IOKit)
import IOKit.ps
#endif

/// Bounded, cancellable background coordinator that keeps `ContentIndexStore` aligned with
/// the active `FileSearchPolicy`, handles thermal/Low Power Mode backoff, and exposes privacy-safe stats.
public actor ContentIndexCoordinator {
    public struct Configuration: Sendable, Equatable {
        public var extractor: ContentExtractor.Configuration
        public var maxFilesPerPass: Int
        public var maxCandidates: Int

        public static let `default` = Configuration()

        public init(
            extractor: ContentExtractor.Configuration = .default,
            maxFilesPerPass: Int = 500,
            maxCandidates: Int = 20_000
        ) {
            self.extractor = extractor
            self.maxFilesPerPass = max(1, maxFilesPerPass)
            self.maxCandidates = max(1, maxCandidates)
        }
    }

    public struct SystemState: Sendable, Equatable {
        public var isLowPowerModeEnabled: Bool
        public var thermalState: ProcessInfo.ThermalState
        public var isOnACPower: Bool

        public init(
            isLowPowerModeEnabled: Bool = false,
            thermalState: ProcessInfo.ThermalState = .nominal,
            isOnACPower: Bool = true
        ) {
            self.isLowPowerModeEnabled = isLowPowerModeEnabled
            self.thermalState = thermalState
            self.isOnACPower = isOnACPower
        }
    }

    public static let maxQueuedFolders = 4_096

    public let store: ContentIndexStore
    public let configuration: Configuration
    private let systemStateProvider: (@Sendable () -> SystemState)?
    private var paused = false
    private var revision = 0
    private var activePolicy: FileSearchPolicy?
    private var queuedFolders: Set<String> = []
    private var queuedOverflow = false

    public init(
        store: ContentIndexStore,
        configuration: Configuration = .default,
        systemStateProvider: (@Sendable () -> SystemState)? = nil
    ) {
        self.store = store
        self.configuration = configuration
        self.systemStateProvider = systemStateProvider
    }

    public func isPaused() -> Bool { paused }

    public func queuedFolderCount() -> Int { queuedFolders.count }

    public func hasQueuedFolderOverflow() -> Bool { queuedOverflow }

    public func setPaused(_ value: Bool) async {
        paused = value
        try? await store.setPaused(value)
    }

    public func loadPersistedPause() async {
        paused = (try? await store.isPaused()) ?? false
    }

    /// Immediately updates the active policy and purges any stored rows outside it.
    public func applyPolicy(_ policy: FileSearchPolicy?) async {
        revision &+= 1
        activePolicy = policy
        guard let policy else {
            queuedFolders.removeAll()
            queuedOverflow = false
            try? await store.clear()
            return
        }
        if !queuedFolders.isEmpty {
            let roots = ContentIndexStore.canonicalRoots(of: policy)
            queuedFolders = queuedFolders.filter { rawFolder in
                let folder = Self.canonicalFolder(rawFolder)
                return roots.contains(where: { FileSearchScope.contains($0, folder) })
                    || policy.roots.contains(where: { FileSearchScope.contains($0, folder) })
            }
        }
        try? await store.setPolicyFingerprint(policy.fingerprint)
        _ = try? await store.purgeOutOfPolicy(policy)
    }

    public func purgeAll() async {
        revision &+= 1
        queuedFolders.removeAll()
        queuedOverflow = false
        try? await store.clear()
    }

    public func purgePath(_ path: String, isDirectory: Bool) async throws {
        revision &+= 1
        if isDirectory {
            try await store.purgePathPrefix(path)
        } else {
            try await store.purgeFile(at: path)
        }
    }

    public func stats() async -> ContentIndexStats {
        (try? await store.stats()) ?? ContentIndexStats()
    }

    public enum ThrottleReason: String, Sendable, Equatable {
        case lowPowerMode
        case thermal
        case onBattery
    }

    public func isOnACPower() -> Bool {
        #if canImport(IOKit)
            guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                let source = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as String?
            else {
                // Desktop Macs without battery telemetry are treated as AC-powered.
                return true
            }
            return source == kIOPMACPowerKey
        #else
            return true
        #endif
    }

    public func throttleReason(allowBattery: Bool = false) -> ThrottleReason? {
        let state: SystemState
        if let systemStateProvider {
            state = systemStateProvider()
        } else {
            let info = ProcessInfo.processInfo
            state = SystemState(
                isLowPowerModeEnabled: info.isLowPowerModeEnabled,
                thermalState: info.thermalState,
                isOnACPower: isOnACPower())
        }
        if state.isLowPowerModeEnabled { return .lowPowerMode }
        if state.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .thermal }
        if !allowBattery && !state.isOnACPower { return .onBattery }
        return nil
    }

    public func shouldThrottle(allowBattery: Bool = false) -> Bool {
        throttleReason(allowBattery: allowBattery) != nil
    }

    /// Indexes up to `configuration.maxFilesPerPass` files inside `policy.roots`, skipping symlinks,
    /// cloud placeholders, packages, ignored paths, and already-current entries. Resuming after interruption
    /// continues cleanly without creating duplicate rows.
    @discardableResult
    public func indexPass(
        policy: FileSearchPolicy,
        respectThrottle: Bool = true,
        allowBattery: Bool = false,
        embeddingProvider: ContentEmbeddingProvider? = nil,
        processAllBatches: Bool = false,
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ currentName: String?) -> Void)? = nil
    ) async -> ContentIndexStats {
        let ticket = revision
        activePolicy = policy
        try? await store.setPolicyFingerprint(policy.fingerprint)
        _ = try? await store.purgeOutOfPolicy(policy)
        guard !policy.roots.isEmpty, !paused else { return await stats() }
        if respectThrottle && shouldThrottle(allowBattery: allowBattery) { return await stats() }

        let vectorized = await vectorizedPaths(embeddingProvider)
        guard revision == ticket, !Task.isCancelled else { return await stats() }
        let candidates = discoverCandidates(for: policy, limit: processAllBatches ? Int.max : configuration.maxCandidates)
        let total = processAllBatches ? candidates.count : min(candidates.count, configuration.maxFilesPerPass)
        var processed = 0
        var stoppedEarly = false
        for (offset, candidate) in candidates.enumerated() {
            if Task.isCancelled || paused || revision != ticket {
                stoppedEarly = true
                break
            }
            if respectThrottle && shouldThrottle(allowBattery: allowBattery) {
                stoppedEarly = true
                break
            }
            if processed >= configuration.maxFilesPerPass {
                guard processAllBatches else {
                    stoppedEarly = true
                    break
                }
                processed = 0
                await Task.yield()
            }
            if await process(
                candidate, policy: policy, ticket: ticket, provider: embeddingProvider,
                hasVectors: vectorized.contains(candidate.path),
                willExtract: { name in onProgress?(processAllBatches ? offset : processed, total, name) })
            {
                processed += 1
                onProgress?(processAllBatches ? offset + 1 : processed, total, nil)
                await Task.yield()
            }
        }
        if !stoppedEarly && processAllBatches {
            queuedFolders.removeAll()
            queuedOverflow = false
        }
        return await stats()
    }

    private func vectorizedPaths(_ provider: ContentEmbeddingProvider?) async -> Set<String> {
        guard let provider else { return [] }
        return (try? await store.indexedPathsWithVectors(
            modelRevision: provider.modelRevision, preprocessingVersion: provider.preprocessingVersion)) ?? []
    }

    /// One extraction path for first runs, rescans and FSEvents. Text survives an unavailable
    /// model. A photo with no readable words can still have a searchable visual vector.
    private func process(
        _ candidate: Candidate, policy: FileSearchPolicy, ticket: Int,
        provider: ContentEmbeddingProvider?, hasVectors: Bool, willExtract: (String) -> Void
    ) async -> Bool {
        let path = candidate.path
        let url = URL(filePath: path, directoryHint: .notDirectory)
        guard let kind = ContentExtractor.sourceKind(for: url),
            !ContentExtractor.isProtected(path, prefixes: store.protectedPrefixes),
            let identity = ContentFileIdentity.read(at: url)
        else { return false }

        let relocated = await relocateIfUnchanged(to: path, identity: identity, rootScope: candidate.rootScope)
        let needsContent = await needsIndexing(path: path, identity: identity, policy: policy)
        let effectiveHasVectors: Bool
        if let provider, relocated {
            effectiveHasVectors = (try? await store.hasVectors(
                path: path,
                modelRevision: provider.modelRevision,
                preprocessingVersion: provider.preprocessingVersion)) ?? false
        } else {
            effectiveHasVectors = hasVectors
        }
        let needsVectors = provider != nil && !effectiveHasVectors
        guard needsContent || needsVectors, revision == ticket, !Task.isCancelled, !paused else { return false }
        willExtract(url.lastPathComponent)
        if needsContent {
            try? await store.recordState(
                path: path, identity: identity, rootScope: candidate.rootScope,
                policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version, state: .pending)
        }
        let outcome: ContentExtractor.Outcome
        if !needsContent && kind == .imageOCR {
            // Image OCR is already indexed and the embedding provider reads the image directly.
            outcome = .skipped(.empty)
        } else {
            outcome = await ContentExtractor.extract(
                url: url, identity: identity, configuration: configuration.extractor)
        }
        guard !Task.isCancelled, revision == ticket, !paused else { return false }
        var chunks: [ContentChunk] = []
        if case .extracted(let extracted) = outcome { chunks = extracted }
        let permitsVisual = kind == .imageOCR && outcome == .skipped(.empty)
        var embeddings: [ContentEmbeddingRecord] = []
        if let provider, !chunks.isEmpty || permitsVisual {
            embeddings = (try? await provider.generate(url, chunks)) ?? []
        }

        guard !Task.isCancelled, revision == ticket, !paused,
            activePolicy?.fingerprint == policy.fingerprint else { return false }
        guard ContentFileIdentity.read(at: url) == identity else {
            try? await store.purgeFile(at: path)
            return false
        }
        if !chunks.isEmpty || !embeddings.isEmpty {
            do {
                if needsContent && !chunks.isEmpty {
                    try await store.replaceChunks(
                        path: path, identity: identity, rootScope: candidate.rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        chunks: chunks)
                }
                if !embeddings.isEmpty, revision == ticket, !Task.isCancelled {
                    try await store.replaceVectors(
                        path: path, identity: identity, rootScope: candidate.rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        embeddings: embeddings)
                }
            } catch {
                // Leave already-committed text searchable and let the next pass retry the missing vectors.
                return true
            }
        } else if needsContent, case .skipped(let reason) = outcome {
            try? await store.recordState(
                path: path, identity: identity, rootScope: candidate.rootScope,
                policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                state: .skipped, skipReason: reason)
        } else if needsContent, case .failed(let message) = outcome {
            try? await store.recordState(
                path: path, identity: identity, rootScope: candidate.rootScope,
                policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                state: message == "cancelled" ? .pending : .failed,
                failureReason: message == "cancelled" ? nil : message)
        }
        return true
    }

    public func search(
        query: String,
        policy: FileSearchPolicy,
        limit: Int = 20,
        momentsPerVideo: Int = 1,
        kinds: Set<ContentSourceKind>? = nil
    ) async -> [ContentSearchHit] {
        (try? await store.search(
            query: query, policy: policy, limit: limit, momentsPerVideo: momentsPerVideo, kinds: kinds)) ?? []
    }

    public func searchVectors(
        queryVector: [Float],
        modelRevision: String,
        preprocessingVersion: Int,
        policy: FileSearchPolicy,
        minimumScore: Double = 0.25,
        limit: Int = 20,
        momentsPerVideo: Int = 1,
        kinds: Set<ContentSourceKind>? = nil
    ) async -> [ContentSearchHit] {
        (try? await store.searchVectors(
            queryVector: queryVector,
            modelRevision: modelRevision,
            preprocessingVersion: preprocessingVersion,
            policy: policy,
            minimumScore: minimumScore,
            limit: limit, momentsPerVideo: momentsPerVideo, kinds: kinds)) ?? []
    }

    /// Persists visual embeddings into the content store without disturbing existing FTS5 chunks.
    public func persistVideoEmbeddings(
        url: URL,
        expectedIdentity: ContentFileIdentity? = nil,
        rootScope: String,
        policy: FileSearchPolicy,
        embeddings: [ContentEmbeddingRecord]
    ) async -> Bool {
        guard !embeddings.isEmpty, let identity = ContentFileIdentity.read(at: url) else { return false }
        if let expectedIdentity, identity != expectedIdentity { return false }
        guard (try? await store.replaceVectors(
            path: url.path, identity: identity, rootScope: rootScope,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            embeddings: embeddings)) != nil
        else { return false }
        return true
    }

    /// Persists video scene OCR/label chunks into the content store when explicit content indexing is on.
    public func persistVideoChunks(
        url: URL,
        expectedIdentity: ContentFileIdentity? = nil,
        rootScope: String,
        policy: FileSearchPolicy,
        chunks: [ContentChunk]
    ) async -> Bool {
        guard let identity = ContentFileIdentity.read(at: url) else { return false }
        if let expectedIdentity, identity != expectedIdentity { return false }
        guard (try? await store.replaceChunks(
            path: url.path, identity: identity, rootScope: rootScope,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: chunks)) != nil
        else { return false }
        return true
    }

    public func recordVideoState(
        path: String,
        identity: ContentFileIdentity?,
        rootScope: String,
        policy: FileSearchPolicy,
        state: ContentItemState,
        skipReason: ContentSkipReason? = nil,
        failureReason: String? = nil
    ) async {
        try? await store.recordState(
            path: path, identity: identity, rootScope: rootScope,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            state: state, skipReason: skipReason, failureReason: failureReason)
    }

    public func needsIndexing(
        path: String, identity: ContentFileIdentity, policy: FileSearchPolicy
    ) async -> Bool {
        (try? await store.needsIndexing(
            path: path, identity: identity,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version)) ?? true
    }

    public func relocateIfUnchanged(
        to newPath: String, identity: ContentFileIdentity, rootScope: String
    ) async -> Bool {
        (try? await store.relocateIfUnchanged(
            to: newPath, identity: identity, rootScope: rootScope)) ?? false
    }

    public struct VideoCandidate: Sendable, Equatable {
        public let path: String
        public let rootScope: String
        public let identity: ContentFileIdentity
    }

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v"]

    /// Discovers local regular videos inside `policy.roots` that need scene extraction or visual
    /// embeddings for the specified `(modelRevision, preprocessingVersion)`.
    public func discoverPendingVideos(
        for policy: FileSearchPolicy,
        limit: Int = 50,
        requiringVectorsFor vectorSpec: (modelRevision: String, preprocessingVersion: Int)? = nil
    ) async -> [VideoCandidate] {
        guard !policy.roots.isEmpty, !paused, limit > 0 else { return [] }
        let vectorizedPaths: Set<String>
        if let vectorSpec {
            vectorizedPaths =
                (try? await store.indexedPathsWithVectors(
                    modelRevision: vectorSpec.modelRevision,
                    preprocessingVersion: vectorSpec.preprocessingVersion)) ?? []
        } else {
            vectorizedPaths = []
        }
        var found: [VideoCandidate] = []
        let lister = FileIndexCrawler.Lister()
        for rawRoot in policy.roots {
            if Task.isCancelled || paused { break }
            guard let resolved = realpath(rawRoot, nil) else { continue }
            defer { free(resolved) }
            let rootPath = String(cString: resolved)
            guard !ContentExtractor.isProtected(rootPath, prefixes: store.protectedPrefixes) else { continue }
            var stack: [(path: String, prior: Int8)] = [(rootPath, policy.prior(of: rootPath))]
            while let (folder, prior) = stack.popLast() {
                if Task.isCancelled || paused { break }
                var childFolders: [(path: String, prior: Int8)] = []
                var files: [String] = []
                lister.list(folder, prior: prior, policy: policy) { entries, _, name in
                    for entry in entries {
                        let entryName = String(decoding: name(entry), as: UTF8.self)
                        let childPath = FileIndexCrawler.path(folder, entryName)
                        guard !ContentExtractor.isPackagePath(childPath),
                            !ContentExtractor.isProtected(childPath, prefixes: store.protectedPrefixes)
                        else { continue }
                        if entry.isDirectory {
                            childFolders.append((childPath, policy.prior(of: childPath)))
                        } else {
                            let ext = (entryName as NSString).pathExtension.lowercased()
                            if Self.videoExtensions.contains(ext) {
                                files.append(childPath)
                            }
                        }
                    }
                }
                stack.append(contentsOf: childFolders)
                for path in files {
                    if Task.isCancelled || paused { break }
                    let url = URL(filePath: path, directoryHint: .notDirectory)
                    guard let identity = ContentFileIdentity.read(at: url) else { continue }
                    let relocated = await relocateIfUnchanged(to: path, identity: identity, rootScope: rootPath)
                    let needsChunks = await needsIndexing(path: path, identity: identity, policy: policy)
                    let needsVectors: Bool
                    if let vectorSpec {
                        if relocated {
                            needsVectors = !((try? await store.hasVectors(
                                path: path,
                                modelRevision: vectorSpec.modelRevision,
                                preprocessingVersion: vectorSpec.preprocessingVersion)) ?? false)
                        } else {
                            needsVectors = !vectorizedPaths.contains(path)
                        }
                    } else {
                        needsVectors = false
                    }
                    guard needsChunks || needsVectors else { continue }
                    found.append(VideoCandidate(path: path, rootScope: rootPath, identity: identity))
                    if found.count >= limit { return found }
                }
            }
        }
        return found
    }

    /// Incrementally refreshes modified folders reported by FSEvents and purges deleted files.
    /// When paused, change events are retained in a bounded queue until resumed.
    @discardableResult
    public func refreshFolders(
        _ folders: [String],
        policy: FileSearchPolicy,
        maxFiles: Int = 50,
        embeddingProvider: ContentEmbeddingProvider? = nil,
        respectThrottle: Bool = true,
        allowBattery: Bool = false
    ) async -> ContentIndexStats {
        let ticket = revision
        activePolicy = policy
        guard !policy.roots.isEmpty else { return await stats() }
        if paused || (respectThrottle && shouldThrottle(allowBattery: allowBattery)) {
            enqueueFolders(folders)
            return await stats()
        }
        var batch = Set(folders)
        if !queuedFolders.isEmpty {
            batch.formUnion(queuedFolders)
            queuedFolders.removeAll()
        }
        guard !batch.isEmpty else { return await stats() }
        let canonicalRoots = ContentIndexStore.canonicalRoots(of: policy)
        let vectorized = await vectorizedPaths(embeddingProvider)
        var processed = 0
        var unprocessed = Set<String>()
        for rawFolder in batch {
            let folder = Self.canonicalFolder(rawFolder)
            if Task.isCancelled || paused || revision != ticket
                || (respectThrottle && shouldThrottle(allowBattery: allowBattery))
            {
                unprocessed.insert(folder)
                continue
            }
            if processed >= maxFiles {
                unprocessed.insert(folder)
                continue
            }
            guard let rootScope = canonicalRoots.first(where: { FileSearchScope.contains($0, folder) }),
                !ContentExtractor.isProtected(folder, prefixes: store.protectedPrefixes),
                !ContentExtractor.isPackagePath(folder)
            else { continue }
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder) else {
                // Folder was deleted or became unreadable: purge any stored entries beneath it.
                if !FileManager.default.fileExists(atPath: folder) {
                    try? await store.purgePathPrefix(folder)
                }
                continue
            }
            let liveNames = Set(names)
            if let existingChildren = try? await store.indexedPaths(inFolder: folder) {
                for existingPath in existingChildren {
                    let name = URL(filePath: existingPath, directoryHint: .notDirectory).lastPathComponent
                    if !liveNames.contains(name) {
                        try? await store.purgeFile(at: existingPath)
                    } else if !(await store.isAllowed(path: existingPath, policy: policy)) {
                        try? await store.purgeFile(at: existingPath)
                    }
                }
            }
            for name in names {
                if Task.isCancelled || paused || revision != ticket || processed >= maxFiles
                    || (respectThrottle && shouldThrottle(allowBattery: allowBattery))
                {
                    unprocessed.insert(folder)
                    break
                }
                let path = folder == "/" ? "/" + name : folder + "/" + name
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard ContentExtractor.sourceKind(for: url) != nil,
                    await store.isAllowed(path: path, policy: policy)
                else { continue }
                if await process(
                    Candidate(path: path, rootScope: rootScope), policy: policy, ticket: ticket,
                    provider: embeddingProvider, hasVectors: vectorized.contains(path), willExtract: { _ in })
                {
                    processed += 1
                }
            }
        }
        if !unprocessed.isEmpty {
            enqueueFolders(unprocessed)
        }
        return await stats()
    }

    private static func canonicalFolder(_ rawFolder: String) -> String {
        let trimmed = rawFolder == "/" ? "/" : rawFolder.hasSuffix("/") ? String(rawFolder.dropLast()) : rawFolder
        guard let resolved = realpath(trimmed, nil) else { return trimmed }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private func enqueueFolders<S: Sequence>(_ folders: S) where S.Element == String {
        for raw in folders where !raw.isEmpty {
            let folder = Self.canonicalFolder(raw)
            if queuedFolders.contains(folder) { continue }
            if queuedFolders.count >= Self.maxQueuedFolders {
                queuedOverflow = true
                return
            }
            queuedFolders.insert(folder)
        }
    }

    private struct Candidate: Sendable {
        let path: String
        let rootScope: String
    }

    private func discoverCandidates(for policy: FileSearchPolicy, limit: Int) -> [Candidate] {
        var candidates: [Candidate] = []
        candidates.reserveCapacity(min(256, limit))
        let lister = FileIndexCrawler.Lister()
        for rawRoot in policy.roots {
            if Task.isCancelled { return [] }
            guard let resolved = realpath(rawRoot, nil) else { continue }
            defer { free(resolved) }
            let rootPath = String(cString: resolved)
            guard !ContentExtractor.isProtected(rootPath, prefixes: store.protectedPrefixes) else { continue }
            var stack: [(path: String, prior: Int8)] = [(rootPath, policy.prior(of: rootPath))]
            while let (folder, prior) = stack.popLast() {
                if Task.isCancelled { return [] }
                var childFolders: [(path: String, prior: Int8)] = []
                var hitLimit = false
                lister.list(folder, prior: prior, policy: policy) { entries, _, name in
                    for entry in entries {
                        let entryName = String(decoding: name(entry), as: UTF8.self)
                        let childPath = FileIndexCrawler.path(folder, entryName)
                        guard !ContentExtractor.isPackagePath(childPath),
                            !ContentExtractor.isProtected(childPath, prefixes: store.protectedPrefixes)
                        else { continue }
                        if entry.isDirectory {
                            childFolders.append((childPath, policy.prior(of: childPath)))
                        } else {
                            let url = URL(filePath: childPath, directoryHint: .notDirectory)
                            guard ContentExtractor.sourceKind(for: url) != nil else { continue }
                            candidates.append(Candidate(path: childPath, rootScope: rootPath))
                            if candidates.count >= limit {
                                hitLimit = true
                                return
                            }
                        }
                    }
                }
                if hitLimit { return candidates }
                stack.append(contentsOf: childFolders)
            }
        }
        return candidates
    }
}
