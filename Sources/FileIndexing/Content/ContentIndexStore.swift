import Accelerate
import Foundation
import SQLite3

/// Local SQLite FTS5 + normalized Float32 vector store keyed by file identity, policy, and extractor version.
/// Caller controls consent, scheduling, and lifecycle; no network calls or background downloads occur here.
public actor ContentIndexStore {
    public static let schemaVersion: Int32 = 2
    public static let defaultFileName = "content.sqlite"

    private enum StatementKey: Hashable {
        case metaGet
        case metaSet
        case needsIndexing
        case findByInode
        case findByInodeWithMeta
        case dropCollidingPath
        case updateFileByInode
        case deleteFileByPath
        case deleteFileByID
        case insertFile
        case deleteChunksByFile
        case insertChunk
        case deleteVectorsByFile
        case insertVector
        case hasVectors
        case indexedPathsWithVectors
        case searchFTS
        case searchVectors
        case statsGrouped
    }

    private let databaseURL: URL
    nonisolated let protectedPrefixes: [String]
    private var db: OpaquePointer?
    private var statements: [StatementKey: OpaquePointer] = [:]

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL, protectedPrefixes: [String] = []) throws {
        self.databaseURL = databaseURL
        self.protectedPrefixes = protectedPrefixes + [databaseURL.deletingLastPathComponent().path]
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.db = try Self.openAndMigrate(at: databaseURL)
    }

    isolated deinit {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        statements.removeAll()
        if let db { sqlite3_close(db) }
    }

    public func close() {
        for stmt in statements.values { sqlite3_finalize(stmt) }
        statements.removeAll()
        guard let db else { return }
        sqlite3_close(db)
        self.db = nil
    }

    public func deleteStore() {
        close()
        let fm = FileManager.default
        let base = databaseURL.path
        for path in [base, base + "-wal", base + "-shm"] {
            try? fm.removeItem(atPath: path)
        }
    }

    public func clear() throws {
        let db = try requireDB()
        try Self.exec(
            db,
            sql: """
                BEGIN IMMEDIATE;
                DELETE FROM vectors;
                DELETE FROM chunks;
                DELETE FROM files;
                COMMIT;
                """)
        try? Self.exec(db, sql: "PRAGMA wal_checkpoint(TRUNCATE);")
    }

    public func policyFingerprint() throws -> UInt64? {
        guard let raw = try metaValue(for: "policy_fingerprint") else { return nil }
        return UInt64(raw)
    }

    public func setPolicyFingerprint(_ fingerprint: UInt64) throws {
        try setMetaValue(String(fingerprint), for: "policy_fingerprint")
    }

    public func isPaused() throws -> Bool {
        (try metaValue(for: "paused")) == "1"
    }

    public func setPaused(_ paused: Bool) throws {
        try setMetaValue(paused ? "1" : "0", for: "paused")
    }

    /// Returns true if the file needs extraction (new, modified, pending/interrupted, or policy/extractor changed).
    public func needsIndexing(
        path: String,
        identity: ContentFileIdentity,
        policyFingerprint: UInt64,
        extractorVersion: Int
    ) throws -> Bool {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .needsIndexing,
            sql: """
                SELECT device, inode, byte_size, mtime_sec, mtime_nsec, policy_fingerprint,
                       extractor_version, state
                FROM files WHERE canonical_path = ?1;
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: path)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return true }

        let state = Self.columnText(stmt, 7) ?? ""
        if state == ContentItemState.pending.rawValue { return true }
        let storedDevice = Int32(sqlite3_column_int(stmt, 0))
        let storedInode = UInt64(bitPattern: sqlite3_column_int64(stmt, 1))
        let storedSize = sqlite3_column_int64(stmt, 2)
        let storedSec = sqlite3_column_int64(stmt, 3)
        let storedNsec = sqlite3_column_int64(stmt, 4)
        let storedFingerprint = UInt64(bitPattern: sqlite3_column_int64(stmt, 5))
        let storedVersion = Int(sqlite3_column_int(stmt, 6))
        return storedDevice != identity.device
            || storedInode != identity.inode
            || storedSize != identity.byteSize
            || storedSec != identity.mtimeSeconds
            || storedNsec != identity.mtimeNanos
            || storedFingerprint != policyFingerprint
            || storedVersion != extractorVersion
    }

    /// Starting a new extraction invalidates both old text and old vectors. Partial writes from
    /// a previous run must never attach to a different revision of the same inode.
    public func recordState(
        path: String,
        identity: ContentFileIdentity?,
        rootScope: String,
        policyFingerprint: UInt64,
        extractorVersion: Int,
        state: ContentItemState,
        skipReason: ContentSkipReason? = nil,
        failureReason: String? = nil
    ) throws {
        let db = try requireDB()
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let fileID = try upsertFileRow(
                db: db,
                path: path,
                identity: identity,
                rootScope: rootScope,
                policyFingerprint: policyFingerprint,
                extractorVersion: extractorVersion,
                state: state,
                skipReason: skipReason,
                failureReason: failureReason,
                resetDerivedContent: state != .indexed)
            _ = fileID
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Atomically replaces all extracted chunks for a file. Handles rename via `(device, inode)` match
    /// and prevents duplicates on overwrite or resumed interrupted jobs.
    public func replaceChunks(
        path: String,
        identity: ContentFileIdentity,
        rootScope: String,
        policyFingerprint: UInt64,
        extractorVersion: Int,
        chunks: [ContentChunk]
    ) throws {
        let db = try requireDB()
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let fileID = try upsertFileRow(
                db: db,
                path: path,
                identity: identity,
                rootScope: rootScope,
                policyFingerprint: policyFingerprint,
                extractorVersion: extractorVersion,
                state: .indexed,
                skipReason: nil,
                failureReason: nil,
                resetDerivedContent: false)
            try deleteChunks(db: db, fileID: fileID)

            let stmt = try cachedStatement(
                db, key: .insertChunk,
                sql: """
                    INSERT INTO chunks(
                      file_id, source_kind, page_number, line_number, byte_offset, byte_length,
                      start_ms, end_ms, sample_ms, text, excerpt
                    ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);
                    """)
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            for chunk in chunks {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, fileID)
                Self.bindText(stmt, index: 2, value: chunk.sourceKind.rawValue)
                Self.bindOptionalInt(stmt, index: 3, value: chunk.location.pageNumber)
                Self.bindOptionalInt(stmt, index: 4, value: chunk.location.lineNumber)
                Self.bindOptionalInt64(stmt, index: 5, value: chunk.location.byteOffset)
                Self.bindOptionalInt64(stmt, index: 6, value: chunk.location.byteLength)
                Self.bindOptionalInt64(stmt, index: 7, value: chunk.location.startMS)
                Self.bindOptionalInt64(stmt, index: 8, value: chunk.location.endMS)
                Self.bindOptionalInt64(stmt, index: 9, value: chunk.location.sampleMS)
                Self.bindText(stmt, index: 10, value: chunk.text)
                Self.bindText(stmt, index: 11, value: chunk.excerpt)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw Self.lastError(db, context: "insert chunk")
                }
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Reconciles a renamed file sharing `(device, inode)` and identical size/mtime without re-extracting.
    @discardableResult
    public func relocateIfUnchanged(
        to newPath: String,
        identity: ContentFileIdentity,
        rootScope: String
    ) throws -> Bool {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .findByInodeWithMeta,
            sql: """
                SELECT file_id, canonical_path, byte_size, mtime_sec, mtime_nsec, state
                FROM files WHERE device = ?1 AND inode = ?2;
                """)
        let match: (fileID: Int64, oldPath: String?)? = {
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            sqlite3_bind_int(stmt, 1, identity.device)
            sqlite3_bind_int64(stmt, 2, Int64(bitPattern: identity.inode))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            let fileID = sqlite3_column_int64(stmt, 0)
            let oldPath = Self.columnText(stmt, 1)
            let size = sqlite3_column_int64(stmt, 2)
            let sec = sqlite3_column_int64(stmt, 3)
            let nsec = sqlite3_column_int64(stmt, 4)
            let state = Self.columnText(stmt, 5)
            guard oldPath != newPath,
                size == identity.byteSize,
                sec == identity.mtimeSeconds,
                nsec == identity.mtimeNanos,
                state == ContentItemState.indexed.rawValue
            else { return nil }
            return (fileID, oldPath)
        }()
        guard let match else { return false }
        let fileID = match.fileID

        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let clearPath = try cachedStatement(
                db, key: .dropCollidingPath,
                sql: "DELETE FROM files WHERE canonical_path = ?1 AND file_id != ?2;")
            defer { sqlite3_reset(clearPath); sqlite3_clear_bindings(clearPath) }
            Self.bindText(clearPath, index: 1, value: newPath)
            sqlite3_bind_int64(clearPath, 2, fileID)
            guard sqlite3_step(clearPath) == SQLITE_DONE else {
                throw Self.lastError(db, context: "clear rename target")
            }

            let update = try Self.prepare(
                db, sql: "UPDATE files SET canonical_path = ?1, root_scope = ?2 WHERE file_id = ?3;")
            defer { sqlite3_finalize(update) }
            Self.bindText(update, index: 1, value: newPath)
            Self.bindText(update, index: 2, value: rootScope)
            sqlite3_bind_int64(update, 3, fileID)
            guard sqlite3_step(update) == SQLITE_DONE else {
                throw Self.lastError(db, context: "relocate file")
            }
            try Self.exec(db, sql: "COMMIT;")
            return true
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    /// Replaces all stored vectors for a file atomically, L2-normalizing each finite Float32 vector.
    public func replaceVectors(
        path: String,
        identity: ContentFileIdentity,
        rootScope: String,
        policyFingerprint: UInt64,
        extractorVersion: Int,
        embeddings: [ContentEmbeddingRecord]
    ) throws {
        let db = try requireDB()
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let fileID = try upsertFileRow(
                db: db,
                path: path,
                identity: identity,
                rootScope: rootScope,
                policyFingerprint: policyFingerprint,
                extractorVersion: extractorVersion,
                state: .indexed,
                skipReason: nil,
                failureReason: nil,
                resetDerivedContent: false)
            try deleteVectors(db: db, fileID: fileID)

            let stmt = try cachedStatement(
                db, key: .insertVector,
                sql: """
                    INSERT INTO vectors(
                      file_id, source_kind, model_revision, preprocessing_version, dimensions,
                      start_ms, end_ms, sample_ms, vector, page_number, line_number, excerpt
                    ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12);
                    """)
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            for entry in embeddings {
                guard let normalized = Self.normalize(entry.vector) else {
                    throw ContentIndexError.invalidVector
                }
                let blob = Self.encodeFloat32(normalized)
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_int64(stmt, 1, fileID)
                Self.bindText(stmt, index: 2, value: entry.sourceKind.rawValue)
                Self.bindText(stmt, index: 3, value: entry.modelRevision)
                sqlite3_bind_int(stmt, 4, Int32(entry.preprocessingVersion))
                sqlite3_bind_int(stmt, 5, Int32(normalized.count))
                Self.bindOptionalInt64(stmt, index: 6, value: entry.location.startMS)
                Self.bindOptionalInt64(stmt, index: 7, value: entry.location.endMS)
                Self.bindOptionalInt64(stmt, index: 8, value: entry.location.sampleMS)
                _ = blob.withUnsafeBytes { raw in
                    sqlite3_bind_blob(stmt, 9, raw.baseAddress, Int32(raw.count), Self.transient)
                }
                Self.bindOptionalInt(stmt, index: 10, value: entry.location.pageNumber)
                Self.bindOptionalInt(stmt, index: 11, value: entry.location.lineNumber)
                Self.bindOptionalText(stmt, index: 12, value: entry.excerpt)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw Self.lastError(db, context: "insert vector")
                }
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    public func invalidateVectors(exceptModelRevision modelRevision: String, preprocessingVersion: Int)
        throws
    {
        let db = try requireDB()
        let stmt = try Self.prepare(
            db,
            sql: "DELETE FROM vectors WHERE model_revision != ?1 OR preprocessing_version != ?2;")
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: modelRevision)
        sqlite3_bind_int(stmt, 2, Int32(preprocessingVersion))
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "invalidate vectors")
        }
    }

    public func hasVectors(
        path: String, modelRevision: String, preprocessingVersion: Int
    ) throws -> Bool {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .hasVectors,
            sql: """
                SELECT 1
                FROM files f
                JOIN vectors v ON v.file_id = f.file_id
                WHERE f.canonical_path = ?1
                  AND f.state = 'indexed'
                  AND v.model_revision = ?2
                  AND v.preprocessing_version = ?3
                LIMIT 1;
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: path)
        Self.bindText(stmt, index: 2, value: modelRevision)
        sqlite3_bind_int(stmt, 3, Int32(preprocessingVersion))
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// Returns canonical paths of indexed files that already hold at least one vector for the
    /// specified model revision and preprocessing version.
    public func indexedPathsWithVectors(
        modelRevision: String, preprocessingVersion: Int
    ) throws -> Set<String> {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .indexedPathsWithVectors,
            sql: """
                SELECT DISTINCT f.canonical_path
                FROM vectors v
                JOIN files f ON f.file_id = v.file_id
                WHERE v.model_revision = ?1
                  AND v.preprocessing_version = ?2
                  AND f.state = 'indexed';
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: modelRevision)
        sqlite3_bind_int(stmt, 2, Int32(preprocessingVersion))
        var paths = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let path = Self.columnText(stmt, 0) {
                paths.insert(path)
            }
        }
        return paths
    }

    /// Returns stored direct-child paths inside `folder` via a B-tree range scan on `canonical_path`.
    public func indexedPaths(inFolder folder: String) throws -> [String] {
        guard !folder.isEmpty else { return [] }
        let db = try requireDB()
        let normalized = folder == "/" ? "/" : folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        let slashPrefix = normalized == "/" ? "/" : normalized + "/"
        // '/' is ASCII 0x2F and '0' is 0x30, so [slashPrefix, upperBound) matches all descendants via index.
        let upperBound = normalized == "/" ? "0" : normalized + "0"
        let stmt = try Self.prepare(
            db,
            sql: "SELECT canonical_path FROM files WHERE canonical_path >= ?1 AND canonical_path < ?2;")
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: slashPrefix)
        Self.bindText(stmt, index: 2, value: upperBound)
        var results: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let path = Self.columnText(stmt, 0) else { continue }
            let remainder = path.dropFirst(slashPrefix.count)
            if !remainder.isEmpty && !remainder.contains("/") {
                results.append(path)
            }
        }
        return results
    }

    public func purgeFile(at path: String) throws {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .deleteFileByPath,
            sql: "DELETE FROM files WHERE canonical_path = ?1;")
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: path)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "purge file")
        }
    }

    public func purgePathPrefix(_ prefix: String) throws {
        guard !prefix.isEmpty else { return }
        let db = try requireDB()
        var normalized = prefix
        while normalized.count > 1 && normalized.hasSuffix("/") { normalized.removeLast() }
        let slashPrefix = normalized == "/" ? "/" : normalized + "/"
        // '/' is ASCII 0x2F and '0' is 0x30, enabling a UNIQUE-index range delete instead of a full scan.
        let upperBound = normalized == "/" ? "0" : normalized + "0"
        let stmt = try Self.prepare(
            db,
            sql: """
                DELETE FROM files
                WHERE canonical_path = ?1 OR (canonical_path >= ?2 AND canonical_path < ?3);
                """)
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: normalized)
        Self.bindText(stmt, index: 2, value: slashPrefix)
        Self.bindText(stmt, index: 3, value: upperBound)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "purge prefix")
        }
    }

    /// Removes any indexed files that are no longer allowed by the active policy or protected prefixes.
    @discardableResult
    public func purgeOutOfPolicy(_ policy: FileSearchPolicy) throws -> Int {
        let db = try requireDB()
        let stmt = try Self.prepare(db, sql: "SELECT file_id, canonical_path, extractor_version FROM files;")
        defer { sqlite3_finalize(stmt) }
        let roots = Self.canonicalRoots(of: policy)
        var toDelete: [Int64] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            guard let path = Self.columnText(stmt, 1) else {
                toDelete.append(id)
                continue
            }
            if Int(sqlite3_column_int(stmt, 2)) != ContentExtractor.version
                || !allows(path: path, policy: policy, roots: roots)
            {
                toDelete.append(id)
            }
        }
        guard !toDelete.isEmpty else { return 0 }
        try deleteFiles(db: db, ids: toDelete)
        return toDelete.count
    }

    /// Full-text FTS5 search with safe tokenization, policy checks, and live file-identity validation.
    public func search(
        query: String,
        policy: FileSearchPolicy,
        limit: Int = 20,
        momentsPerVideo: Int = 1,
        kinds: Set<ContentSourceKind>? = nil
    ) throws -> [ContentSearchHit] {
        guard limit > 0, !policy.roots.isEmpty, let ftsQuery = Self.makeFTSQuery(query) else { return [] }
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .searchFTS,
            sql: """
                SELECT f.file_id, f.canonical_path, f.device, f.inode, f.byte_size, f.mtime_sec, f.mtime_nsec,
                       c.source_kind, c.excerpt, c.page_number, c.line_number, c.byte_offset, c.byte_length,
                       c.start_ms, c.end_ms, c.sample_ms, bm25(chunks_fts) AS rank
                FROM chunks_fts
                JOIN chunks c ON c.chunk_id = chunks_fts.rowid
                JOIN files f ON f.file_id = c.file_id
                WHERE chunks_fts MATCH ?1 AND f.state = 'indexed'
                ORDER BY rank ASC, f.canonical_path ASC, c.sample_ms ASC, c.chunk_id ASC
                LIMIT ?2;
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: ftsQuery)
        // Fetch extra rows so deduplication and stale-file filtering can still fill `limit`.
        sqlite3_bind_int(stmt, 2, Int32(min(500, limit) * min(64, max(8, momentsPerVideo))))

        let roots = Self.canonicalRoots(of: policy)
        var matches = Matches(momentsPerVideo: momentsPerVideo)
        var staleFileIDs: Set<Int64> = []
        var validated: [Int64: (identity: ContentFileIdentity, fileName: String)] = [:]

        while sqlite3_step(stmt) == SQLITE_ROW {
            try Task.checkCancellation()
            let fileID = sqlite3_column_int64(stmt, 0)
            guard !staleFileIDs.contains(fileID) else { continue }
            guard let path = Self.columnText(stmt, 1) else { continue }
            if matches.isFull(path) { continue }
            let kind = Self.columnText(stmt, 7).flatMap(ContentSourceKind.init(rawValue:)) ?? .text
            if let kinds, !kinds.contains(kind) { continue }
            let verified: (identity: ContentFileIdentity, fileName: String)
            if let cached = validated[fileID] {
                verified = cached
            } else {
                guard allows(path: path, policy: policy, roots: roots) else {
                    staleFileIDs.insert(fileID)
                    continue
                }
                let expected = ContentFileIdentity(
                    device: Int32(sqlite3_column_int(stmt, 2)),
                    inode: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
                    byteSize: sqlite3_column_int64(stmt, 4),
                    mtimeSeconds: sqlite3_column_int64(stmt, 5),
                    mtimeNanos: sqlite3_column_int64(stmt, 6))
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard let live = ContentFileIdentity.read(at: url), live == expected else {
                    staleFileIDs.insert(fileID)
                    continue
                }
                let entry = (live, url.lastPathComponent)
                validated[fileID] = entry
                verified = entry
            }
            let excerpt = Self.columnText(stmt, 8) ?? ""
            let location = ContentMatchLocation(
                pageNumber: Self.columnOptionalInt(stmt, 9),
                lineNumber: Self.columnOptionalInt(stmt, 10),
                byteOffset: Self.columnOptionalInt64(stmt, 11),
                byteLength: Self.columnOptionalInt64(stmt, 12),
                startMS: Self.columnOptionalInt64(stmt, 13),
                endMS: Self.columnOptionalInt64(stmt, 14),
                sampleMS: Self.columnOptionalInt64(stmt, 15))
            // SQLite bm25() is lower-is-better (often negative). Map monotonically into (0, 1].
            let bm25 = sqlite3_column_double(stmt, 16)
            let score = 1.0 / (1.0 + exp(bm25))
            matches.add(
                ContentSearchHit(
                    filePath: path,
                    fileName: verified.fileName,
                    sourceKind: kind,
                    excerpt: excerpt,
                    score: min(1.0, max(0.0, score)),
                    location: location,
                    identity: verified.identity))
            if momentsPerVideo <= 1, matches.files.count >= limit { break }
        }

        if !staleFileIDs.isEmpty {
            try? deleteFiles(db: db, ids: Array(staleFileIDs))
        }
        return matches.results(limit: limit)
    }

    /// Searches stored normalized visual/text vectors across files for a single query vector.
    /// Filters strictly by `modelRevision`, `preprocessingVersion`, `dimensions`, policy, and live identity.
    public func searchVectors(
        queryVector: [Float],
        modelRevision: String,
        preprocessingVersion: Int,
        policy: FileSearchPolicy,
        minimumScore: Double = 0.25,
        limit: Int = 20,
        momentsPerVideo: Int = 1,
        kinds: Set<ContentSourceKind>? = nil
    ) throws -> [ContentSearchHit] {
        guard limit > 0, !policy.roots.isEmpty, let normalizedQuery = Self.normalize(queryVector) else {
            return []
        }
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .searchVectors,
            sql: """
                SELECT f.file_id, f.canonical_path, f.device, f.inode, f.byte_size, f.mtime_sec, f.mtime_nsec,
                       v.source_kind, v.start_ms, v.end_ms, v.sample_ms, v.vector, v.page_number, v.line_number, v.excerpt
                FROM vectors v
                JOIN files f ON f.file_id = v.file_id
                WHERE v.model_revision = ?1
                  AND v.preprocessing_version = ?2
                  AND v.dimensions = ?3
                  AND f.state = 'indexed';
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: modelRevision)
        sqlite3_bind_int(stmt, 2, Int32(preprocessingVersion))
        sqlite3_bind_int(stmt, 3, Int32(normalizedQuery.count))

        let roots = Self.canonicalRoots(of: policy)
        var matches = Matches(momentsPerVideo: momentsPerVideo)
        var staleFileIDs: Set<Int64> = []
        var validated: [Int64: (identity: ContentFileIdentity, fileName: String)] = [:]

        while sqlite3_step(stmt) == SQLITE_ROW {
            try Task.checkCancellation()
            let fileID = sqlite3_column_int64(stmt, 0)
            guard !staleFileIDs.contains(fileID) else { continue }
            guard let rawPtr = sqlite3_column_blob(stmt, 11) else { continue }
            let byteCount = Int(sqlite3_column_bytes(stmt, 11))
            guard byteCount == normalizedQuery.count * MemoryLayout<Float>.size else { continue }
            let score = Self.dotNormalizedFloat32(query: normalizedQuery, rawBytes: rawPtr)
            guard score.isFinite, score >= minimumScore else { continue }
            guard let path = Self.columnText(stmt, 1) else { continue }
            let kind = Self.columnText(stmt, 7).flatMap(ContentSourceKind.init(rawValue:)) ?? .videoSemantic
            if let kinds, !kinds.contains(kind) { continue }
            if momentsPerVideo <= 1, let current = matches.files[path]?.first, current.hit.score >= score { continue }

            let verified: (identity: ContentFileIdentity, fileName: String)
            if let cached = validated[fileID] {
                verified = cached
            } else {
                let expected = ContentFileIdentity(
                    device: Int32(sqlite3_column_int(stmt, 2)),
                    inode: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
                    byteSize: sqlite3_column_int64(stmt, 4),
                    mtimeSeconds: sqlite3_column_int64(stmt, 5),
                    mtimeNanos: sqlite3_column_int64(stmt, 6))
                let url = URL(filePath: path, directoryHint: .notDirectory)
                guard allows(path: path, policy: policy, roots: roots),
                    ContentFileIdentity.read(at: url) == expected else {
                    staleFileIDs.insert(fileID)
                    continue
                }
                let entry = (expected, url.lastPathComponent)
                validated[fileID] = entry
                verified = entry
            }
            let location = ContentMatchLocation(
                pageNumber: Self.columnOptionalInt(stmt, 12),
                lineNumber: Self.columnOptionalInt(stmt, 13),
                startMS: Self.columnOptionalInt64(stmt, 8),
                endMS: Self.columnOptionalInt64(stmt, 9),
                sampleMS: Self.columnOptionalInt64(stmt, 10))
            let clampedScore = min(1.0, max(0.0, score))
            let percent = Int((clampedScore * 100).rounded())
            let excerpt = Self.columnText(stmt, 14) ?? "\(kind.displayLabel) · \(percent)%"
            let hit = ContentSearchHit(
                filePath: path,
                fileName: verified.fileName,
                sourceKind: kind,
                excerpt: excerpt,
                score: clampedScore,
                location: location,
                identity: verified.identity)
            matches.add(hit)
        }

        if !staleFileIDs.isEmpty {
            try? deleteFiles(db: db, ids: Array(staleFileIDs))
        }
        return matches.results(limit: limit)
    }

    /// Rank files once and retain the best decoded frame for each disjoint matching time
    /// interval. The default API still emits one row per file. Additional moments follow it.
    private struct Matches {
        struct Interval {
            var hit: ContentSearchHit
            var start: Int64
            var end: Int64
        }

        let momentsPerVideo: Int
        var files: [String: [Interval]] = [:]

        func isFull(_ path: String) -> Bool {
            guard let group = files[path], let best = group.first else { return false }
            return best.hit.location.startMS == nil || group.count >= max(1, momentsPerVideo)
        }

        mutating func add(_ hit: ContentSearchHit) {
            let path = hit.filePath
            var entries = files[path] ?? []
            let loc = hit.location
            let bound = loc.startMS == nil ? 1 : max(1, momentsPerVideo)
            var entry = Interval(hit: hit, start: loc.startMS ?? 0, end: loc.endMS ?? loc.startMS ?? 0)
            // Group neighboring samples of a continuous scene, including identical timestamps
            // from the OCR and label portions of the same frame.
            if bound > 1 {
                for index in entries.indices.reversed() {
                    let existing = entries[index]
                    if existing.start > entry.end || existing.end < entry.start { continue }
                    if Self.better(existing.hit, entry.hit) { entry.hit = existing.hit }
                    entry.start = min(entry.start, existing.start)
                    entry.end = max(entry.end, existing.end)
                    entries.remove(at: index)
                }
            }
            let offset = entries.firstIndex { Self.better(entry.hit, $0.hit) } ?? entries.count
            if offset < bound { entries.insert(entry, at: offset) }
            if entries.count > bound { entries.removeLast() }
            files[path] = entries
        }

        static func better(_ lhs: ContentSearchHit, _ rhs: ContentSearchHit) -> Bool {
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.filePath != rhs.filePath { return lhs.filePath < rhs.filePath }
            return (lhs.location.preferredVideoMS ?? 0) < (rhs.location.preferredVideoMS ?? 0)
        }

        func results(limit: Int) -> [ContentSearchHit] {
            files.values.compactMap { $0.first?.hit }
                .sorted(by: Self.better)
                .prefix(limit)
                .flatMap { (files[$0.filePath] ?? []).map(\.hit) }
        }
    }

    /// Privacy-safe aggregate metrics; never includes extracted text or file contents.
    public func stats() throws -> ContentIndexStats {
        let db = try requireDB()
        var indexed = 0
        var pending = 0
        var skipped = 0
        var failed = 0
        var reasons: [ContentSkipReason: Int] = [:]
        var folderBytes: [String: Int64] = [:]

        let fileStmt = try cachedStatement(
            db, key: .statsGrouped,
            sql: """
                SELECT state, skip_reason, root_scope, COUNT(*),
                       SUM(CASE WHEN byte_size > 0 THEN byte_size ELSE 0 END)
                FROM files
                GROUP BY state, skip_reason, root_scope;
                """)
        defer { sqlite3_reset(fileStmt); sqlite3_clear_bindings(fileStmt) }
        while sqlite3_step(fileStmt) == SQLITE_ROW {
            let state = Self.columnText(fileStmt, 0) ?? ""
            let reason = Self.columnText(fileStmt, 1).flatMap(ContentSkipReason.init(rawValue:))
            let scope = Self.columnText(fileStmt, 2) ?? ""
            let count = Int(sqlite3_column_int64(fileStmt, 3))
            let bytes = sqlite3_column_int64(fileStmt, 4)
            switch ContentItemState(rawValue: state) {
            case .indexed:
                indexed += count
                folderBytes[scope, default: 0] += max(0, bytes)
            case .pending:
                pending += count
            case .skipped:
                skipped += count
                if let reason { reasons[reason, default: 0] += count }
            case .failed:
                failed += count
            case nil:
                break
            }
        }
        let chunkCount = try scalarInt(db: db, sql: "SELECT COUNT(*) FROM chunks;")
        let vectorCount = try scalarInt(db: db, sql: "SELECT COUNT(*) FROM vectors;")
        let dbBytes = Self.fileSize(databaseURL.path)
            + Self.fileSize(databaseURL.path + "-wal")
            + Self.fileSize(databaseURL.path + "-shm")
        return ContentIndexStats(
            indexedCount: indexed,
            pendingCount: pending,
            skippedCount: skipped,
            failedCount: failed,
            chunkCount: chunkCount,
            vectorCount: vectorCount,
            databaseBytes: dbBytes,
            folderBytes: folderBytes,
            skipReasons: reasons)
    }

    // MARK: - Policy & Helpers

    func isAllowed(path: String, policy: FileSearchPolicy) -> Bool {
        allows(path: path, policy: policy, roots: Self.canonicalRoots(of: policy))
    }

    private func allows(path: String, policy: FileSearchPolicy, roots: [String]) -> Bool {
        if ContentExtractor.isProtected(path, prefixes: protectedPrefixes) || ContentExtractor.isPackagePath(path) {
            return false
        }
        guard let root = roots.first(where: { FileSearchScope.contains($0, path) }) else {
            return false
        }
        let rootName = URL(filePath: root, directoryHint: .isDirectory).lastPathComponent
        if FileIndexCrawler.isNoIndexDirectoryName(rootName) || FileIndexCrawler.hasNoIndexMarker(at: root) {
            return false
        }
        let relative = path.dropFirst(root == "/" ? 1 : root.count)
        let parts = relative.split(separator: "/")
        var running = root
        for (index, part) in parts.enumerated() {
            let name = String(part)
            if !policy.includesHiddenFiles && name.hasPrefix(".") { return false }
            running = running == "/" ? "/" + name : running + "/" + name
            let currentPath = running
            let isAncestor = index < parts.count - 1
            if isAncestor,
                FileIndexCrawler.isNoIndexDirectoryName(name) || FileIndexCrawler.hasNoIndexMarker(at: currentPath)
            {
                return false
            }
            let excluded = name.withCString { pointer in
                policy.ignore.excludes(name: pointer, length: name.utf8.count, path: { currentPath })
            }
            if excluded { return false }
        }
        return true
    }

    static func canonicalRoots(of policy: FileSearchPolicy) -> [String] {
        policy.roots.map { root in
            guard let resolved = realpath(root, nil) else { return root }
            defer { free(resolved) }
            return String(cString: resolved)
        }
    }

    private func requireDB() throws -> OpaquePointer {
        guard let db else { throw ContentIndexError.openFailed("Content index database is closed") }
        return db
    }

    private func cachedStatement(_ db: OpaquePointer, key: StatementKey, sql: String) throws -> OpaquePointer {
        if let existing = statements[key] {
            sqlite3_reset(existing)
            sqlite3_clear_bindings(existing)
            return existing
        }
        let prepared = try Self.prepare(db, sql: sql)
        statements[key] = prepared
        return prepared
    }

    private func metaValue(for key: String) throws -> String? {
        let db = try requireDB()
        let stmt = try cachedStatement(db, key: .metaGet, sql: "SELECT value FROM meta WHERE key = ?1;")
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.columnText(stmt, 0)
    }

    private func setMetaValue(_ value: String, for key: String) throws {
        let db = try requireDB()
        let stmt = try cachedStatement(
            db, key: .metaSet,
            sql: """
                INSERT INTO meta(key, value) VALUES (?1, ?2)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """)
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        Self.bindText(stmt, index: 1, value: key)
        Self.bindText(stmt, index: 2, value: value)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "set meta")
        }
    }

    private func upsertFileRow(
        db: OpaquePointer,
        path: String,
        identity: ContentFileIdentity?,
        rootScope: String,
        policyFingerprint: UInt64,
        extractorVersion: Int,
        state: ContentItemState,
        skipReason: ContentSkipReason?,
        failureReason: String?,
        resetDerivedContent: Bool
    ) throws -> Int64 {
        let device = identity?.device ?? 0
        let inode = identity?.inode ?? 0
        let byteSize = identity?.byteSize ?? 0
        let sec = identity?.mtimeSeconds ?? 0
        let nsec = identity?.mtimeNanos ?? 0
        let now = Date().timeIntervalSince1970

        if let identity {
            let existingByInode = try cachedStatement(
                db, key: .findByInode,
                sql: "SELECT file_id, canonical_path, byte_size, mtime_sec, mtime_nsec FROM files WHERE device = ?1 AND inode = ?2;")
            let existing: (id: Int64, oldPath: String?, identityChanged: Bool)? = {
                defer { sqlite3_reset(existingByInode); sqlite3_clear_bindings(existingByInode) }
                sqlite3_bind_int(existingByInode, 1, identity.device)
                sqlite3_bind_int64(existingByInode, 2, Int64(bitPattern: identity.inode))
                guard sqlite3_step(existingByInode) == SQLITE_ROW else { return nil }
                let id = sqlite3_column_int64(existingByInode, 0)
                let oldPath = Self.columnText(existingByInode, 1)
                let changed = sqlite3_column_int64(existingByInode, 2) != byteSize
                    || sqlite3_column_int64(existingByInode, 3) != sec
                    || sqlite3_column_int64(existingByInode, 4) != nsec
                return (id, oldPath, changed)
            }()
            if let existing {
                let id = existing.id
                if existing.oldPath != path {
                    let dropTarget = try cachedStatement(
                        db, key: .dropCollidingPath,
                        sql: "DELETE FROM files WHERE canonical_path = ?1 AND file_id != ?2;")
                    defer { sqlite3_reset(dropTarget); sqlite3_clear_bindings(dropTarget) }
                    Self.bindText(dropTarget, index: 1, value: path)
                    sqlite3_bind_int64(dropTarget, 2, id)
                    guard sqlite3_step(dropTarget) == SQLITE_DONE else {
                        throw Self.lastError(db, context: "drop colliding path")
                    }
                }
                let update = try cachedStatement(
                    db, key: .updateFileByInode,
                    sql: """
                        UPDATE files SET canonical_path = ?1, byte_size = ?2, mtime_sec = ?3,
                          mtime_nsec = ?4, policy_fingerprint = ?5, extractor_version = ?6,
                          state = ?7, skip_reason = ?8, failure_reason = ?9, root_scope = ?10,
                          indexed_at = ?11
                        WHERE file_id = ?12;
                        """)
                defer { sqlite3_reset(update); sqlite3_clear_bindings(update) }
                Self.bindText(update, index: 1, value: path)
                sqlite3_bind_int64(update, 2, byteSize)
                sqlite3_bind_int64(update, 3, sec)
                sqlite3_bind_int64(update, 4, nsec)
                sqlite3_bind_int64(update, 5, Int64(bitPattern: policyFingerprint))
                sqlite3_bind_int(update, 6, Int32(extractorVersion))
                Self.bindText(update, index: 7, value: state.rawValue)
                Self.bindOptionalText(update, index: 8, value: skipReason?.rawValue)
                Self.bindOptionalText(update, index: 9, value: failureReason)
                Self.bindText(update, index: 10, value: rootScope)
                sqlite3_bind_double(update, 11, now)
                sqlite3_bind_int64(update, 12, id)
                guard sqlite3_step(update) == SQLITE_DONE else {
                    throw Self.lastError(db, context: "update file by inode")
                }
                if resetDerivedContent || existing.identityChanged {
                    try deleteChunks(db: db, fileID: id)
                    try deleteVectors(db: db, fileID: id)
                }
                return id
            }
        }

        // Different inode or no identity: delete any previous row at this path so cascade clears stale chunks.
        let removeOld = try cachedStatement(
            db, key: .deleteFileByPath, sql: "DELETE FROM files WHERE canonical_path = ?1;")
        do {
            defer { sqlite3_reset(removeOld); sqlite3_clear_bindings(removeOld) }
            Self.bindText(removeOld, index: 1, value: path)
            guard sqlite3_step(removeOld) == SQLITE_DONE else {
                throw Self.lastError(db, context: "delete overwritten path")
            }
        }

        let insert = try cachedStatement(
            db, key: .insertFile,
            sql: """
                INSERT INTO files(
                  device, inode, canonical_path, byte_size, mtime_sec, mtime_nsec,
                  policy_fingerprint, extractor_version, state, skip_reason, failure_reason,
                  root_scope, indexed_at
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);
                """)
        defer { sqlite3_reset(insert); sqlite3_clear_bindings(insert) }
        sqlite3_bind_int(insert, 1, device)
        sqlite3_bind_int64(insert, 2, Int64(bitPattern: inode))
        Self.bindText(insert, index: 3, value: path)
        sqlite3_bind_int64(insert, 4, byteSize)
        sqlite3_bind_int64(insert, 5, sec)
        sqlite3_bind_int64(insert, 6, nsec)
        sqlite3_bind_int64(insert, 7, Int64(bitPattern: policyFingerprint))
        sqlite3_bind_int(insert, 8, Int32(extractorVersion))
        Self.bindText(insert, index: 9, value: state.rawValue)
        Self.bindOptionalText(insert, index: 10, value: skipReason?.rawValue)
        Self.bindOptionalText(insert, index: 11, value: failureReason)
        Self.bindText(insert, index: 12, value: rootScope)
        sqlite3_bind_double(insert, 13, now)
        guard sqlite3_step(insert) == SQLITE_DONE else {
            throw Self.lastError(db, context: "insert file")
        }
        return sqlite3_last_insert_rowid(db)
    }

    private func deleteChunks(db: OpaquePointer, fileID: Int64) throws {
        let stmt = try cachedStatement(
            db, key: .deleteChunksByFile, sql: "DELETE FROM chunks WHERE file_id = ?1;")
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "delete chunks")
        }
    }

    private func deleteVectors(db: OpaquePointer, fileID: Int64) throws {
        let stmt = try cachedStatement(
            db, key: .deleteVectorsByFile, sql: "DELETE FROM vectors WHERE file_id = ?1;")
        defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "delete vectors")
        }
    }

    private func deleteFiles(db: OpaquePointer, ids: [Int64]) throws {
        let unique = Set(ids)
        guard !unique.isEmpty else { return }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let stmt = try cachedStatement(
                db, key: .deleteFileByID, sql: "DELETE FROM files WHERE file_id = ?1;")
            defer { sqlite3_reset(stmt); sqlite3_clear_bindings(stmt) }
            for id in unique {
                sqlite3_reset(stmt)
                sqlite3_bind_int64(stmt, 1, id)
                guard sqlite3_step(stmt) == SQLITE_DONE else {
                    throw Self.lastError(db, context: "delete file")
                }
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
    }

    private func scalarInt(db: OpaquePointer, sql: String) throws -> Int {
        let stmt = try Self.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    // MARK: - SQLite Setup & Schema

    private static func openAndMigrate(at url: URL) throws -> OpaquePointer {
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &pointer, flags, nil) == SQLITE_OK, let db = pointer else {
            let message = pointer.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let pointer { sqlite3_close(pointer) }
            throw ContentIndexError.openFailed(message)
        }
        var ready = false
        defer { if !ready { sqlite3_close(db) } }
        sqlite3_busy_timeout(db, 3_000)
        try exec(db, sql: "PRAGMA journal_mode = WAL;")
        try exec(db, sql: "PRAGMA synchronous = NORMAL;")
        try exec(db, sql: "PRAGMA temp_store = MEMORY;")
        try exec(db, sql: "PRAGMA cache_size = -8192;")
        try exec(db, sql: "PRAGMA foreign_keys = ON;")

        let versionStmt = try prepare(db, sql: "PRAGMA user_version;")
        let version: Int32 = {
            defer { sqlite3_finalize(versionStmt) }
            return sqlite3_step(versionStmt) == SQLITE_ROW ? sqlite3_column_int(versionStmt, 0) : 0
        }()
        if version == 0 {
            try exec(db, sql: "BEGIN IMMEDIATE;")
            do {
                try exec(db, sql: schemaSQL)
                try exec(db, sql: "PRAGMA user_version = \(schemaVersion);")
                try exec(db, sql: "COMMIT;")
            } catch {
                try? exec(db, sql: "ROLLBACK;")
                throw error
            }
        } else if version == 1 {
            // Existing v1 databases store the three video timestamps. Upgrade transactionally
            // while tolerating partially migrated columns, missing indexes/triggers, or missing/desynced FTS.
            try exec(db, sql: "BEGIN IMMEDIATE;")
            do {
                try exec(db, sql: schemaSQL)
                let vectorCols = tableColumns(db, name: "vectors")
                if !vectorCols.contains("page_number") {
                    try exec(db, sql: "ALTER TABLE vectors ADD COLUMN page_number INTEGER;")
                }
                if !vectorCols.contains("line_number") {
                    try exec(db, sql: "ALTER TABLE vectors ADD COLUMN line_number INTEGER;")
                }
                if !vectorCols.contains("excerpt") {
                    try exec(db, sql: "ALTER TABLE vectors ADD COLUMN excerpt TEXT;")
                }
                // FTS5 integrity-check can return SQLITE_OK on an empty external-content table.
                try exec(db, sql: "INSERT INTO chunks_fts(chunks_fts) VALUES('rebuild');")
                try exec(db, sql: "PRAGMA user_version = \(schemaVersion);")
                try exec(db, sql: "COMMIT;")
            } catch {
                try? exec(db, sql: "ROLLBACK;")
                throw error
            }
        } else if version != schemaVersion {
            throw ContentIndexError.openFailed("The content index was created by a newer version of iFinder.")
        }
        ready = true
        return db
    }

    private static func tableExists(_ db: OpaquePointer, name: String) -> Bool {
        guard let stmt = try? prepare(db, sql: "SELECT 1 FROM sqlite_master WHERE name = ?1 LIMIT 1;") else {
            return false
        }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: name)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    private static func tableColumns(_ db: OpaquePointer, name: String) -> Set<String> {
        guard let stmt = try? prepare(db, sql: "PRAGMA table_info(\(name));") else { return [] }
        defer { sqlite3_finalize(stmt) }
        var cols = Set<String>()
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let col = columnText(stmt, 1) { cols.insert(col) }
        }
        return cols
    }

    private static let schemaSQL = """
        CREATE TABLE IF NOT EXISTS meta(
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS files(
          file_id INTEGER PRIMARY KEY AUTOINCREMENT,
          device INTEGER NOT NULL,
          inode INTEGER NOT NULL,
          canonical_path TEXT NOT NULL UNIQUE,
          byte_size INTEGER NOT NULL,
          mtime_sec INTEGER NOT NULL,
          mtime_nsec INTEGER NOT NULL,
          policy_fingerprint INTEGER NOT NULL,
          extractor_version INTEGER NOT NULL,
          state TEXT NOT NULL,
          skip_reason TEXT,
          failure_reason TEXT,
          root_scope TEXT NOT NULL,
          indexed_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS files_identity_idx ON files(device, inode);
        CREATE INDEX IF NOT EXISTS files_state_idx ON files(state);
        CREATE INDEX IF NOT EXISTS files_scope_idx ON files(root_scope);
        CREATE TABLE IF NOT EXISTS chunks(
          chunk_id INTEGER PRIMARY KEY AUTOINCREMENT,
          file_id INTEGER NOT NULL REFERENCES files(file_id) ON DELETE CASCADE,
          source_kind TEXT NOT NULL,
          page_number INTEGER,
          line_number INTEGER,
          byte_offset INTEGER,
          byte_length INTEGER,
          start_ms INTEGER,
          end_ms INTEGER,
          sample_ms INTEGER,
          text TEXT NOT NULL,
          excerpt TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS chunks_file_idx ON chunks(file_id);
        CREATE VIRTUAL TABLE IF NOT EXISTS chunks_fts USING fts5(
          text, content='chunks', content_rowid='chunk_id',
          tokenize='unicode61 remove_diacritics 2'
        );
        CREATE TRIGGER IF NOT EXISTS chunks_ai AFTER INSERT ON chunks BEGIN
          INSERT INTO chunks_fts(rowid, text) VALUES(new.chunk_id, new.text);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_ad AFTER DELETE ON chunks BEGIN
          INSERT INTO chunks_fts(chunks_fts, rowid, text) VALUES('delete', old.chunk_id, old.text);
        END;
        CREATE TRIGGER IF NOT EXISTS chunks_au AFTER UPDATE OF chunk_id, text ON chunks BEGIN
          INSERT INTO chunks_fts(chunks_fts, rowid, text) VALUES('delete', old.chunk_id, old.text);
          INSERT INTO chunks_fts(rowid, text) VALUES(new.chunk_id, new.text);
        END;
        CREATE TABLE IF NOT EXISTS vectors(
          vector_id INTEGER PRIMARY KEY AUTOINCREMENT,
          file_id INTEGER NOT NULL REFERENCES files(file_id) ON DELETE CASCADE,
          source_kind TEXT NOT NULL,
          model_revision TEXT NOT NULL,
          preprocessing_version INTEGER NOT NULL,
          dimensions INTEGER NOT NULL,
          start_ms INTEGER,
          end_ms INTEGER,
          sample_ms INTEGER,
          page_number INTEGER,
          line_number INTEGER,
          excerpt TEXT,
          vector BLOB NOT NULL
        );
        CREATE INDEX IF NOT EXISTS vectors_model_idx
          ON vectors(model_revision, preprocessing_version, dimensions);
        CREATE INDEX IF NOT EXISTS vectors_file_idx ON vectors(file_id);
        """

    private static func makeFTSQuery(_ raw: String) -> String? {
        let tokens = raw.split { !$0.isLetter && !$0.isNumber }.map { String($0) }
        guard !tokens.isEmpty else { return nil }
        return tokens.prefix(12).map { token in
            let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
            return token.count >= 3 ? "\"\(escaped)\"*" : "\"\(escaped)\""
        }.joined(separator: " AND ")
    }

    static func normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        let length = vDSP_Length(vector.count)
        return withUnsafeTemporaryAllocation(of: Double.self, capacity: vector.count) { scratch in
            let values = scratch.baseAddress!
            vDSP_vspdp(vector, 1, values, 1, length)
            var sum = 0.0
            vDSP_svesqD(values, 1, &sum, length)
            // Every non-finite input produces a non-finite sum of squares.
            guard sum.isFinite, sum > 0 else { return nil }
            var norm = sum.squareRoot()
            vDSP_vsdivD(values, 1, &norm, values, 1, length)
            return [Float](unsafeUninitializedCapacity: vector.count) { result, count in
                vDSP_vdpsp(values, 1, result.baseAddress!, 1, length)
                count = vector.count
            }
        }
    }

    private static func encodeFloat32(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func dotNormalizedFloat32(query: [Float], rawBytes: UnsafeRawPointer) -> Double {
        guard Int(bitPattern: rawBytes).isMultiple(of: MemoryLayout<Float>.alignment) else {
            var dot = 0.0
            for index in query.indices {
                let value = rawBytes.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
                dot += Double(query[index]) * Double(value)
            }
            return dot
        }
        var result: Float = 0
        vDSP_dotpr(query, 1, rawBytes.assumingMemoryBound(to: Float.self), 1, &result, vDSP_Length(query.count))
        return Double(result)
    }

    private static func fileSize(_ path: String) -> Int64 {
        var info = stat()
        guard lstat(path, &info) == 0 else { return 0 }
        return max(0, info.st_size)
    }

    private static func exec(_ db: OpaquePointer, sql: String) throws {
        var errorMessage: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        guard status == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errorMessage)
            throw ContentIndexError.sqlFailed(message)
        }
    }

    private static func prepare(_ db: OpaquePointer, sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw lastError(db, context: "prepare")
        }
        return stmt
    }

    private static func lastError(_ db: OpaquePointer, context: String) -> ContentIndexError {
        .sqlFailed("\(context): \(String(cString: sqlite3_errmsg(db)))")
    }

    private static func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        _ = value.withCString { sqlite3_bind_text(stmt, index, $0, Int32(value.utf8.count), transient) }
    }

    private static func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value { bindText(stmt, index: index, value: value) } else { sqlite3_bind_null(stmt, index) }
    }

    private static func bindOptionalInt(_ stmt: OpaquePointer, index: Int32, value: Int?) {
        if let value { sqlite3_bind_int(stmt, index, Int32(value)) } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func bindOptionalInt64(_ stmt: OpaquePointer, index: Int32, value: Int64?) {
        if let value { sqlite3_bind_int64(stmt, index, value) } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private static func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard let ptr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: ptr)
    }

    private static func columnOptionalInt(_ stmt: OpaquePointer, _ index: Int32) -> Int? {
        sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, index))
    }

    private static func columnOptionalInt64(_ stmt: OpaquePointer, _ index: Int32) -> Int64? {
        sqlite3_column_type(stmt, index) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, index)
    }
}
