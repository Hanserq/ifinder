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

    public let store: ContentIndexStore
    public let configuration: Configuration
    private var paused = false
    private var revision = 0
    private var activePolicy: FileSearchPolicy?

    public init(store: ContentIndexStore, configuration: Configuration = .default) {
        self.store = store
        self.configuration = configuration
    }

    public func isPaused() -> Bool { paused }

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
            try? await store.clear()
            return
        }
        try? await store.setPolicyFingerprint(policy.fingerprint)
        _ = try? await store.purgeOutOfPolicy(policy)
    }

    public func purgeAll() async {
        revision &+= 1
        try? await store.clear()
    }

    public func purgePath(_ path: String, isDirectory: Bool) async {
        revision &+= 1
        if isDirectory {
            try? await store.purgePathPrefix(path)
        } else {
            try? await store.purgeFile(at: path)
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
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled { return .lowPowerMode }
        if info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue { return .thermal }
        if !allowBattery && !isOnACPower() { return .onBattery }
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
        onProgress: (@Sendable (_ done: Int, _ total: Int, _ currentName: String?) -> Void)? = nil
    ) async -> ContentIndexStats {
        let ticket = revision
        activePolicy = policy
        try? await store.setPolicyFingerprint(policy.fingerprint)
        _ = try? await store.purgeOutOfPolicy(policy)
        guard !policy.roots.isEmpty, !paused else { return await stats() }
        if respectThrottle && shouldThrottle(allowBattery: allowBattery) { return await stats() }

        let candidates = discoverCandidates(for: policy, limit: configuration.maxCandidates)
        let total = min(candidates.count, configuration.maxFilesPerPass)
        var processed = 0
        var inspected = 0

        for candidate in candidates {
            if Task.isCancelled || paused || revision != ticket { break }
            if respectThrottle && shouldThrottle(allowBattery: allowBattery) { break }
            if processed >= configuration.maxFilesPerPass { break }
            inspected += 1

            let url = URL(filePath: candidate.path, directoryHint: .notDirectory)
            guard let identity = ContentFileIdentity.read(at: url) else {
                try? await store.recordState(
                    path: candidate.path, identity: nil, rootScope: candidate.rootScope,
                    policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                    state: .skipped, skipReason: .dataless)
                continue
            }

            if (try? await store.relocateIfUnchanged(
                to: candidate.path, identity: identity, rootScope: candidate.rootScope)) == true
            {
                continue
            }

            let needs = (try? await store.needsIndexing(
                path: candidate.path, identity: identity,
                policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version)) ?? true
            guard needs else { continue }

            onProgress?(processed, max(total, processed + 1), url.lastPathComponent)

            // Mark pending first so an interrupted run retries cleanly on next pass.
            try? await store.recordState(
                path: candidate.path, identity: identity, rootScope: candidate.rootScope,
                policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                state: .pending)

            let outcome = await ContentExtractor.extract(
                url: url, identity: identity, configuration: configuration.extractor)
            if Task.isCancelled || revision != ticket { break }

            // Re-verify file identity and active policy before publishing derived chunks.
            guard activePolicy?.fingerprint == policy.fingerprint,
                let after = ContentFileIdentity.read(at: url), after == identity
            else {
                try? await store.purgeFile(at: candidate.path)
                continue
            }

            switch outcome {
            case .extracted(let chunks):
                try? await store.replaceChunks(
                    path: candidate.path, identity: after, rootScope: candidate.rootScope,
                    policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                    chunks: chunks)
            case .skipped(let reason):
                try? await store.recordState(
                    path: candidate.path, identity: after, rootScope: candidate.rootScope,
                    policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                    state: .skipped, skipReason: reason)
            case .failed(let message):
                if message == "cancelled" {
                    try? await store.recordState(
                        path: candidate.path, identity: after, rootScope: candidate.rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        state: .pending)
                } else {
                    try? await store.recordState(
                        path: candidate.path, identity: after, rootScope: candidate.rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        state: .failed, failureReason: message)
                }
            }
            processed += 1
            onProgress?(processed, max(total, processed), nil)
            await Task.yield()
        }
        return await stats()
    }

    public func search(
        query: String,
        policy: FileSearchPolicy,
        limit: Int = 20
    ) async -> [ContentSearchHit] {
        (try? await store.search(query: query, policy: policy, limit: limit)) ?? []
    }

    public func searchVectors(
        queryVector: [Float],
        modelRevision: String,
        preprocessingVersion: Int,
        policy: FileSearchPolicy,
        minimumScore: Double = 0.25,
        limit: Int = 20
    ) async -> [ContentSearchHit] {
        (try? await store.searchVectors(
            queryVector: queryVector,
            modelRevision: modelRevision,
            preprocessingVersion: preprocessingVersion,
            policy: policy,
            minimumScore: minimumScore,
            limit: limit)) ?? []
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
            let listed = lister.walk(rootPath, prior: policy.prior(of: rootPath), policy: policy)
            for (path, child) in listed where !child.isDirectory {
                if Task.isCancelled || paused { break }
                guard !ContentExtractor.isPackagePath(path) else { continue }
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard Self.videoExtensions.contains(url.pathExtension.lowercased()) else { continue }
                guard let identity = ContentFileIdentity.read(at: url) else { continue }
                if await relocateIfUnchanged(to: path, identity: identity, rootScope: rootPath) {
                    continue
                }
                let needsChunks = await needsIndexing(path: path, identity: identity, policy: policy)
                let needsVectors = vectorSpec != nil && !vectorizedPaths.contains(path)
                guard needsChunks || needsVectors else {
                    continue
                }
                found.append(VideoCandidate(path: path, rootScope: rootPath, identity: identity))
                if found.count >= limit { return found }
            }
        }
        return found
    }

    /// Incrementally refreshes modified folders reported by FSEvents and purges deleted files.
    @discardableResult
    public func refreshFolders(
        _ folders: [String],
        policy: FileSearchPolicy,
        maxFiles: Int = 50
    ) async -> ContentIndexStats {
        let ticket = revision
        activePolicy = policy
        guard !policy.roots.isEmpty, !paused, !folders.isEmpty else { return await stats() }
        let fm = FileManager.default
        var processed = 0
        for folder in Set(folders) {
            if Task.isCancelled || paused || revision != ticket || processed >= maxFiles { break }
            guard let rootScope = policy.roots.first(where: { FileSearchScope.contains($0, folder) }),
                let names = try? fm.contentsOfDirectory(atPath: folder)
            else { continue }
            for name in names {
                if Task.isCancelled || paused || revision != ticket || processed >= maxFiles { break }
                if !policy.includesHiddenFiles && name.hasPrefix(".") { continue }
                let path = folder == "/" ? "/" + name : folder + "/" + name
                let excluded = name.withCString { pointer in
                    policy.ignore.excludes(name: pointer, length: name.utf8.count, path: { path })
                }
                if excluded || ContentExtractor.isPackagePath(path) {
                    try? await store.purgePathPrefix(path)
                    continue
                }
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard ContentExtractor.sourceKind(for: url) != nil,
                    let identity = ContentFileIdentity.read(at: url)
                else { continue }
                if await relocateIfUnchanged(to: path, identity: identity, rootScope: rootScope) {
                    continue
                }
                guard await needsIndexing(path: path, identity: identity, policy: policy) else {
                    continue
                }
                try? await store.recordState(
                    path: path, identity: identity, rootScope: rootScope,
                    policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                    state: .pending)
                let outcome = await ContentExtractor.extract(
                    url: url, identity: identity, configuration: configuration.extractor)
                if Task.isCancelled || revision != ticket { break }
                guard activePolicy?.fingerprint == policy.fingerprint,
                    let after = ContentFileIdentity.read(at: url), after == identity
                else {
                    try? await store.purgeFile(at: path)
                    continue
                }
                switch outcome {
                case .extracted(let chunks):
                    try? await store.replaceChunks(
                        path: path, identity: after, rootScope: rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        chunks: chunks)
                case .skipped(let reason):
                    try? await store.recordState(
                        path: path, identity: after, rootScope: rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        state: .skipped, skipReason: reason)
                case .failed(let message):
                    try? await store.recordState(
                        path: path, identity: after, rootScope: rootScope,
                        policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
                        state: message == "cancelled" ? .pending : .failed,
                        failureReason: message == "cancelled" ? nil : message)
                }
                processed += 1
            }
        }
        return await stats()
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
            guard let resolved = realpath(rawRoot, nil) else { continue }
            defer { free(resolved) }
            let rootPath = String(cString: resolved)
            let listed = lister.walk(rootPath, prior: policy.prior(of: rootPath), policy: policy)
            for (path, child) in listed where !child.isDirectory {
                guard !ContentExtractor.isPackagePath(path) else { continue }
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard ContentExtractor.sourceKind(for: url) != nil else { continue }
                candidates.append(Candidate(path: path, rootScope: rootPath))
                if candidates.count >= limit { return candidates }
            }
        }
        return candidates
    }
}
