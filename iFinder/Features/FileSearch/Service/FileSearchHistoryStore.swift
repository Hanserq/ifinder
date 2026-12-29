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
    private var policy: FileSearchPolicy?

    func restrict(to newPolicy: FileSearchPolicy?) {
        policy = newPolicy
        guard let newPolicy, !newPolicy.roots.isEmpty else { clear(); return }
        let count = entries.count
        entries.removeAll {
            !newPolicy.allowsHistory(at: $0.path) || $0.excerpt != nil
        }
        if count != entries.count { save() }
    }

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
        // History only stores the file identity. Private snippets and query-specific matches
        // must not survive in a second plain-text database.
        guard policy?.allowsHistory(at: result.id) == true else { return }
        pruneExpired(now: now)
        entries.removeAll { $0.path == result.id }
        let entry = Entry(
            path: result.id,
            isDirectory: result.isDirectory,
            lastUsedAt: now,
            startMS: nil, excerpt: nil, source: nil, pageNumber: nil, lineNumber: nil)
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
            guard policy?.allowsHistory(at: entry.path) == true, fm.fileExists(atPath: entry.path),
                fm.isReadableFile(atPath: entry.path), entry.excerpt == nil else { continue }
            kept.append(entry)
            let url = URL(filePath: entry.path, directoryHint: entry.isDirectory ? .isDirectory : .notDirectory)
            let result = FileSearchResult(url: url, isDirectory: entry.isDirectory, homeDirectory: homeDirectory)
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
        guard !path.isEmpty else { return }
        var base = path
        while base.count > 1 && base.hasSuffix("/") { base.removeLast() }
        let normalized = base == "/" ? "/" : base + "/"
        let before = entries.count
        entries.removeAll { $0.path == base || $0.path.hasPrefix(normalized) }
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
