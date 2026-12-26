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

    private(set) var results: [FileSearchResult] = []
    private(set) var state: State = .idle
    /// The published search: the filter belongs to it, so narrowing re-runs the same words.
    private var request: Request?
    private var revision = 0
    @ObservationIgnored private var pending: (request: Request, revision: Int)?
    @ObservationIgnored private var workerTask: Task<Void, Never>?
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
            var merged = names
            if let projectDirs, (effectiveFilter == .all || effectiveFilter == .folders) {
                let dirs = await projectDirs()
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
            if let contentSearch, !effectiveQuery.contains("/"), effectiveQuery != "~" {
                let contentHits = await contentSearch(effectiveQuery, effectiveFilter)
                if !contentHits.isEmpty {
                    let existing = Set(contentHits.map(\.id))
                    var base = merged.filter { !existing.contains($0.id) }
                    base.insert(contentsOf: contentHits, at: min(2, base.count))
                    merged = Array(base.prefix(200))
                }
            }
            guard let videos else { return merged }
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
        guard request != nil else { return }
        revision &+= 1
        pending = nil
        request = nil
        results = []
        state = .idle
    }

    /// A trashed row names a file that is gone, so it leaves the published results with it.
    func remove(_ result: FileSearchResult) {
        results.removeAll { $0.id == result.id }
        recent?.removeAll { $0.id == result.id }
    }

    private func enqueue(_ request: Request) -> Task<Void, Never> {
        revision &+= 1
        self.request = request
        state = .searching
        pending = (request, revision)
        if let workerTask { return workerTask }
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runWorker()
        }
        workerTask = task
        return task
    }

    private func runWorker() async {
        while let next = pending {
            pending = nil
            let found = await run(next.request)
            guard revision == next.revision, request == next.request else { continue }
            if results != found { results = found }
            state = .ready
        }
        workerTask = nil
    }

    /// Recent's rows are kept whoever asked; stamped, so a late finisher never replaces newer rows.
    private func run(_ request: Request) async -> [FileSearchResult] {
        guard request == .recent else { return await searchOperation(request.query, request.filter) }
        recentStamp &+= 1
        let stamp = recentStamp
        let found = await searchOperation(request.query, request.filter)
        if stamp == recentStamp { recent = found }
        return found
    }
}
