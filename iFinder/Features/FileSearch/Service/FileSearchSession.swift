import FileIndexing
import Foundation

@MainActor
@Observable
final class FileSearchSession {
    typealias SearchOperation = @Sendable (String, FileSearchFilter) async -> [FileSearchResult]

    enum State: Equatable {
        case idle
        case searching
        case ready
    }

    let batch = FileBatchSelection<URL>()
    private(set) var results: [FileSearchResult] = []
    private(set) var state: State = .idle
    /// The published search: the filter belongs to it, so narrowing re-runs the same words.
    private var request: Request?
    private(set) var revision = 0
    @ObservationIgnored private var pending: (request: Request, revision: Int)?
    @ObservationIgnored private var workerTask: Task<Void, Never>?
    @ObservationIgnored private var runningTask: Task<Void, Never>?
    @ObservationIgnored private var runningGeneration = 0
    @ObservationIgnored private var workerGeneration = 0
    @ObservationIgnored private let searchOperation: SearchOperation
    /// Kept across closes, so the blank screen opens on its rows instead of on nothing.
    @ObservationIgnored private var recent: [FileSearchResult]?
    @ObservationIgnored private var recentStamp = 0

    private struct Request: Equatable {
        static let recent = Request(query: "", filter: .all)

        let query: String
        let filter: FileSearchFilter
    }

    /// No debounce: a search costs milliseconds, and the worker already runs only the newest.
    init(
        index: FileIndex,
        videos: VideoSceneCatalog? = nil,
        contentSearch: (@Sendable (String, FileSearchFilter) async -> [FileSearchResult])? = nil,
        recentHistory: (@MainActor (FileSearchFilter) -> [FileSearchResult])? = nil,
        projectDirs: (@MainActor () -> [String])? = nil
    ) {
        searchOperation = { query, filter in
            let (effectiveQuery, effectiveFilter) = FileSearchQuery.applyingTypeHint(
                query, explicitFilter: filter)
            guard !effectiveQuery.isEmpty else {
                if let recentHistory {
                    return await recentHistory(effectiveFilter)
                }
                return await Task.detached(priority: .userInitiated) {
                    index.recent(filter: effectiveFilter)
                }.value
            }
            let names = await Task.detached(priority: .userInitiated) {
                guard let prepared = FileSearchQuery.prepare(effectiveQuery) else {
                    return [FileSearchResult]()
                }
                return index.search(prepared, filter: effectiveFilter)
            }.value
            guard !Task.isCancelled else { return [] }
            var merged = names
            if let projectDirs, (effectiveFilter == .all || effectiveFilter == .folders) {
                let dirs = await projectDirs()
                guard !Task.isCancelled else { return [] }
                let terms = effectiveQuery.lowercased().split(whereSeparator: \.isWhitespace).map(String.init)
                if !terms.isEmpty {
                    let home = FileManager.default.homeDirectoryForCurrentUser
                    let fm = FileManager.default
                    let matchedDirs: [FileSearchResult] = dirs.compactMap { path in
                        let url = URL(filePath: path, directoryHint: .isDirectory)
                        let name = url.lastPathComponent.lowercased()
                        guard terms.allSatisfy({ name.contains($0) }), fm.fileExists(atPath: path) else {
                            return nil
                        }
                        return FileSearchResult(url: url, isDirectory: true, homeDirectory: home)
                    }
                    if !matchedDirs.isEmpty {
                        let existing = Set(matchedDirs.map(\.id))
                        merged = matchedDirs + merged.filter { !existing.contains($0.id) }
                    }
                }
            }
            guard !Task.isCancelled else { return [] }
            if let contentSearch, !effectiveQuery.contains("/"), effectiveQuery != "~" {
                let contentHits = await contentSearch(effectiveQuery, effectiveFilter)
                guard !Task.isCancelled else { return [] }
                if !contentHits.isEmpty {
                    let existing = Set(contentHits.map(\.id))
                    var base = merged.filter { !existing.contains($0.id) }
                    base.insert(contentsOf: contentHits, at: min(2, base.count))
                    merged = Array(base.prefix(200))
                }
            }
            guard !Task.isCancelled, let videos else { return merged }
            return await videos.merging(merged, query: effectiveQuery, filter: effectiveFilter)
        }
    }

    init(searchOperation: @escaping SearchOperation) {
        self.searchOperation = searchOperation
    }

    /// An empty query is a request too: the blank screen lists what changed recently.
    @discardableResult
    func search(_ rawQuery: String, filter: FileSearchFilter = .all) -> Task<Void, Never>? {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = Request(query: query, filter: filter)
        guard request != self.request else { return nil }
        batch.cancel()
        let task = enqueue(request)
        if request == .recent, let recent {
            results = recent
            state = .ready
        }
        return task
    }

    /// Re-runs the published request; Recent's kept rows follow even behind a typed query.
    @discardableResult
    func refresh(clearResults: Bool = false) -> Task<Void, Never> {
        if clearResults {
            recentStamp &+= 1
            recent = nil
            results = []
        }
        guard let request else { return refreshRecent() }
        let search = enqueue(request)
        guard request != .recent else { return search }
        let recents = refreshRecent()
        return Task {
            await search.value
            await recents.value
        }
    }

    /// Only the kept rows move, so a list on screen never shifts under the pointer.
    @discardableResult
    func refreshRecent() -> Task<Void, Never> {
        Task { [weak self] in
            _ = await self?.run(.recent)
        }
    }

    /// Idle already means no results and nothing that can publish, so it notifies no observer.
    func cancel() {
        batch.cancel()
        guard request != nil || workerTask != nil else { return }
        revision &+= 1
        workerGeneration &+= 1
        pending = nil
        request = nil
        workerTask?.cancel()
        workerTask = nil
        runningTask?.cancel()
        results = []
        state = .idle
    }

    /// A trashed row names a file that is gone, so it leaves the published results with it.
    func remove(_ result: FileSearchResult) {
        let path = result.id
        let matches: (FileSearchResult) -> Bool = {
            $0.id == path || (result.isDirectory && $0.id.hasPrefix(path + "/"))
        }
        results.removeAll(where: matches)
        recent?.removeAll(where: matches)
    }

    private func enqueue(_ request: Request) -> Task<Void, Never> {
        revision &+= 1
        self.request = request
        state = .searching
        pending = (request, revision)
        let previousWorker = workerTask
        let activeRun = runningTask
        previousWorker?.cancel()
        activeRun?.cancel()
        workerGeneration &+= 1
        let generation = workerGeneration
        let task = Task { [weak self] in
            if let activeRun { await activeRun.value }
            guard let self else { return }
            await self.runWorker(generation: generation)
        }
        workerTask = task
        return task
    }

    private func runWorker(generation: Int) async {
        guard !Task.isCancelled, workerGeneration == generation else { return }
        runningTask = workerTask
        runningGeneration = generation
        defer {
            if workerGeneration == generation {
                workerTask = nil
            }
            if runningGeneration == generation {
                runningTask = nil
            }
        }
        while !Task.isCancelled, workerGeneration == generation, let next = pending {
            pending = nil
            let found = await run(next.request)
            guard !Task.isCancelled, workerGeneration == generation,
                revision == next.revision, request == next.request
            else { continue }
            if results != found { results = found }
            state = .ready
        }
    }

    /// Recent's rows are kept whoever asked; stamped, so a late finisher never replaces newer rows.
    private func run(_ request: Request) async -> [FileSearchResult] {
        guard request == .recent else { return await searchOperation(request.query, request.filter) }
        recentStamp &+= 1
        let stamp = recentStamp
        let found = await searchOperation(request.query, request.filter)
        if !Task.isCancelled, stamp == recentStamp { recent = found }
        return found
    }
}
