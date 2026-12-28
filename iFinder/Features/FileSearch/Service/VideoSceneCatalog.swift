import FileIndexing
import Foundation
import SceneSearch

/// A deliberately session-only index. No frames, labels or OCR text go to disk.
@MainActor
final class VideoSceneCatalog {
    typealias Extract = @Sendable (URL) async throws -> [SceneRecord]

    enum Failure: Error { case inaccessible, changed, empty, capacity }

    private struct Stamp: Equatable, Sendable {
        let inode: UInt64
        let device: Int32
        let bytes: Int64
        let seconds: Int
        let nanos: Int

        @concurrent static func read(_ url: URL) async -> Self? {
            var info = stat()
            guard url.isFileURL, lstat(url.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG,
                info.st_flags & UInt32(SF_DATALESS) == 0,
                (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) == url.path
            else { return nil }
            return Self(inode: info.st_ino, device: info.st_dev, bytes: info.st_size,
                seconds: info.st_mtimespec.tv_sec, nanos: info.st_mtimespec.tv_nsec)
        }
    }

    private struct Entry {
        let file: FileSearchResult
        let stamp: Stamp
        let records: [SceneRecord]
    }

    private var entries = [String: Entry]()
    private var revision = 0
    private let extract: Extract
    private let ranker = SceneEngine()
    private let files: FileIndex

    init(files: FileIndex, extract: @escaping Extract = { try await SceneEngine().index(video: $0) }) {
        self.files = files
        self.extract = extract
    }

    func contains(_ file: FileSearchResult) -> Bool { entries[file.id] != nil }

    func allows(_ file: FileSearchResult) -> Bool {
        !file.isDirectory && ["mp4", "mov", "m4v"].contains(file.url.pathExtension.lowercased())
            && files.containsFile(at: file.id)
    }

    func clear() {
        revision &+= 1
        entries.removeAll()
    }

    func forget(_ file: FileSearchResult) {
        revision &+= 1
        entries[file.id] = nil
    }

    func forgetPath(_ path: String, isDirectory: Bool) {
        revision &+= 1
        if isDirectory {
            let prefix = path.hasSuffix("/") ? path : path + "/"
            entries = entries.filter { key, _ in key != path && !key.hasPrefix(prefix) }
        } else {
            entries[path] = nil
        }
    }

    func add(_ file: FileSearchResult) async throws {
        let ticket = revision
        guard allows(file), let before = await Stamp.read(file.url) else { throw Failure.inaccessible }
        guard entries.count < 20 || contains(file) else { throw Failure.capacity }
        try Task.checkCancellation()
        guard ticket == revision else { throw CancellationError() }
        let records = try await extract(file.url)
        let after = await Stamp.read(file.url)
        try Task.checkCancellation()
        guard ticket == revision else { throw CancellationError() }
        guard before == after, allows(file) else { throw Failure.changed }
        guard records.contains(where: { !$0.text.isEmpty || !$0.labels.isEmpty }) else { throw Failure.empty }
        var base = file
        base.moment = nil
        base.additionalMoments = []
        entries[file.id] = Entry(file: base, stamp: before, records: records)
    }

    func isCurrent(_ file: FileSearchResult) async -> Bool {
        guard let entry = entries[file.id] else { return false }
        let current = await Stamp.read(file.url)
        return allows(file) && entry.stamp == current && entries[file.id]?.stamp == current
    }

    func merging(_ names: [FileSearchResult], query: String, filter: FileSearchFilter) async
        -> [FileSearchResult]
    {
        guard !entries.isEmpty, filter == .all || filter == .video,
            !query.isEmpty, !query.contains("/"), query != "~" else { return names }
        let ticket = revision
        var ranked: [(FileSearchResult, Double)] = []
        for entry in entries.values {
            guard ticket == revision, !Task.isCancelled else { return names }
            guard let hits = try? await ranker.search(query, in: entry.records, limit: 9),
                let hit = hits.first,
                await isCurrent(entry.file) else { continue }
            var result = entry.file
            let sample = entry.records.first { $0.startMS == hit.startMS }?.sampleMS
            result.moment = .init(
                startMS: sample ?? hit.startMS,
                excerpt: hit.excerpt,
                source: String(localized: "Scene match"))
            result.additionalMoments = hits.dropFirst().map { other in
                FileSearchResult.Moment(
                    startMS: entry.records.first { $0.startMS == other.startMS }?.sampleMS ?? other.startMS,
                    excerpt: other.excerpt, source: String(localized: "Scene match"))
            }.sorted { $0.startMS < $1.startMS }
            ranked.append((result, hit.score))
        }
        guard ticket == revision, !ranked.isEmpty else { return names }
        ranked.sort { $0.1 == $1.1 ? $0.0.id < $1.0.id : $0.1 > $1.1 }
        let matched = Set(ranked.map { $0.0.id })
        var results = names.filter { !matched.contains($0.id) }
        results.insert(contentsOf: ranked.map { $0.0 }, at: min(2, results.count))
        return Array(results.prefix(200))
    }
}
