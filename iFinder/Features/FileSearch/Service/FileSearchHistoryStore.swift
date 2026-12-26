import FileIndexing
import Foundation

/// Persists files the user actively opened, previewed, revealed, or copied from File Search
/// for the last 3 days (72 hours). Older entries are automatically pruned.
@MainActor
final class FileSearchHistoryStore {
    struct Entry: Codable, Equatable, Sendable {
        let path: String
        let isDirectory: Bool
        let lastUsedAt: Date
        let startMS: Int64?
        let excerpt: String?
        let source: String?
        let pageNumber: Int?
        let lineNumber: Int?
    }

    static let retention: TimeInterval = 3 * 24 * 60 * 60
    static let maxEntries = 50

    private let storageURL: URL
    private var entries: [Entry] = []

    init(
        storageURL: URL = AppPaths.applicationSupport()
            .appending(path: "FileSearch", directoryHint: .isDirectory)
            .appending(path: "recent-history.json", directoryHint: .notDirectory)
    ) {
        self.storageURL = storageURL
        load()
    }

    var isEmpty: Bool {
        pruneExpired()
        return entries.isEmpty
    }

    func record(_ result: FileSearchResult, now: Date = Date()) {
        pruneExpired(now: now)
        entries.removeAll { $0.path == result.id }
        let entry = Entry(
            path: result.id,
            isDirectory: result.isDirectory,
            lastUsedAt: now,
            startMS: result.moment?.isVideoMoment == true ? result.moment?.startMS : nil,
            excerpt: result.moment?.excerpt,
            source: result.moment?.source,
            pageNumber: result.moment?.pageNumber,
            lineNumber: result.moment?.lineNumber)
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries = Array(entries.prefix(Self.maxEntries))
        }
        save()
    }

    func recent(
        filter: FileSearchFilter = .all,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        now: Date = Date()
    ) -> [FileSearchResult] {
        let didPrune = pruneExpired(now: now)
        let fm = FileManager.default
        var results: [FileSearchResult] = []
        var kept: [Entry] = []
        for entry in entries {
            guard fm.fileExists(atPath: entry.path) else { continue }
            kept.append(entry)
            let url = URL(filePath: entry.path, directoryHint: entry.isDirectory ? .isDirectory : .notDirectory)
            var result = FileSearchResult(url: url, isDirectory: entry.isDirectory, homeDirectory: homeDirectory)
            if let excerpt = entry.excerpt {
                result.moment = FileSearchResult.Moment(
                    startMS: entry.startMS ?? 0,
                    excerpt: excerpt,
                    source: entry.source,
                    pageNumber: entry.pageNumber,
                    lineNumber: entry.lineNumber)
            }
            if filter.accepts(result) {
                results.append(result)
            }
        }
        if didPrune || kept.count != entries.count {
            entries = kept
            save()
        }
        return results
    }

    func remove(path: String) {
        let before = entries.count
        entries.removeAll { $0.path == path }
        if entries.count != before { save() }
    }

    func removePrefix(path: String) {
        let normalized = path.hasSuffix("/") ? path : path + "/"
        let before = entries.count
        entries.removeAll { $0.path == path || $0.path.hasPrefix(normalized) }
        if entries.count != before { save() }
    }

    func clear() {
        entries.removeAll()
        try? FileManager.default.removeItem(at: storageURL)
    }

    @discardableResult
    private func pruneExpired(now: Date = Date()) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.retention)
        let before = entries.count
        entries.removeAll { $0.lastUsedAt < cutoff }
        return entries.count != before
    }

    private func load() {
        guard let data = try? Data(contentsOf: storageURL),
            let decoded = try? JSONDecoder().decode([Entry].self, from: data)
        else {
            entries = []
            return
        }
        entries = decoded
        if pruneExpired() { save() }
    }

    private func save() {
        try? FileManager.default.createDirectory(
            at: storageURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? data.write(to: storageURL, options: .atomic)
    }
}
