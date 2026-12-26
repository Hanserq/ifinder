import Foundation
import SQLite3

/// Local SQLite FTS5 + normalized Float32 vector store keyed by file identity, policy, and extractor version.
/// Caller controls consent, scheduling, and lifecycle; no network calls or background downloads occur here.
public actor ContentIndexStore {
    public static let schemaVersion: Int32 = 1
    public static let defaultFileName = "content.sqlite"

    private let databaseURL: URL
    private let protectedPrefixes: [String]
    private var db: OpaquePointer?

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(databaseURL: URL, protectedPrefixes: [String] = []) throws {
        self.databaseURL = databaseURL
        self.protectedPrefixes = protectedPrefixes + [databaseURL.deletingLastPathComponent().path]
        try FileManager.default.createDirectory(
            at: databaseURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        self.db = try Self.openAndMigrate(at: databaseURL)
    }

    isolated deinit {
        if let db { sqlite3_close(db) }
    }

    public func close() {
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
        let sql = """
            SELECT device, inode, byte_size, mtime_sec, mtime_nsec, policy_fingerprint,
                   extractor_version, state
            FROM files WHERE canonical_path = ?1;
            """
        let stmt = try Self.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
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

    /// Records file status without replacing existing chunks if the caller is marking a pending/failed state.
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
                resetDerivedContent: state == .skipped || state == .failed)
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

            let insertSQL = """
                INSERT INTO chunks(
                  file_id, source_kind, page_number, line_number, byte_offset, byte_length,
                  start_ms, end_ms, sample_ms, text, excerpt
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11);
                """
            let stmt = try Self.prepare(db, sql: insertSQL)
            defer { sqlite3_finalize(stmt) }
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
        let findSQL = """
            SELECT file_id, canonical_path, byte_size, mtime_sec, mtime_nsec, state
            FROM files WHERE device = ?1 AND inode = ?2;
            """
        let stmt = try Self.prepare(db, sql: findSQL)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, identity.device)
        sqlite3_bind_int64(stmt, 2, Int64(bitPattern: identity.inode))
        guard sqlite3_step(stmt) == SQLITE_ROW else { return false }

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
        else { return false }

        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let clearPath = try Self.prepare(
                db, sql: "DELETE FROM files WHERE canonical_path = ?1 AND file_id != ?2;")
            defer { sqlite3_finalize(clearPath) }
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
            let deleteStmt = try Self.prepare(db, sql: "DELETE FROM vectors WHERE file_id = ?1;")
            defer { sqlite3_finalize(deleteStmt) }
            sqlite3_bind_int64(deleteStmt, 1, fileID)
            guard sqlite3_step(deleteStmt) == SQLITE_DONE else {
                throw Self.lastError(db, context: "delete vectors")
            }

            let insertSQL = """
                INSERT INTO vectors(
                  file_id, source_kind, model_revision, preprocessing_version, dimensions,
                  start_ms, end_ms, sample_ms, vector
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9);
                """
            let stmt = try Self.prepare(db, sql: insertSQL)
            defer { sqlite3_finalize(stmt) }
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

    /// Returns canonical paths of indexed files that already hold at least one vector for the
    /// specified model revision and preprocessing version.
    public func indexedPathsWithVectors(
        modelRevision: String, preprocessingVersion: Int
    ) throws -> Set<String> {
        let db = try requireDB()
        let stmt = try Self.prepare(
            db,
            sql: """
                SELECT DISTINCT f.canonical_path
                FROM vectors v
                JOIN files f ON f.file_id = v.file_id
                WHERE v.model_revision = ?1
                  AND v.preprocessing_version = ?2
                  AND f.state = 'indexed';
                """)
        defer { sqlite3_finalize(stmt) }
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

    public func purgeFile(at path: String) throws {
        let db = try requireDB()
        let stmt = try Self.prepare(db, sql: "DELETE FROM files WHERE canonical_path = ?1;")
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: path)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "purge file")
        }
    }

    public func purgePathPrefix(_ prefix: String) throws {
        let db = try requireDB()
        let normalized = prefix == "/" ? "/" : prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        let slashPrefix = normalized == "/" ? "/" : normalized + "/"
        let stmt = try Self.prepare(
            db,
            sql: "DELETE FROM files WHERE canonical_path = ?1 OR substr(canonical_path, 1, ?2) = ?3;")
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: normalized)
        sqlite3_bind_int(stmt, 2, Int32(slashPrefix.count))
        Self.bindText(stmt, index: 3, value: slashPrefix)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "purge prefix")
        }
    }

    /// Removes any indexed files that are no longer allowed by the active policy or protected prefixes.
    @discardableResult
    public func purgeOutOfPolicy(_ policy: FileSearchPolicy) throws -> Int {
        let db = try requireDB()
        let stmt = try Self.prepare(db, sql: "SELECT file_id, canonical_path FROM files;")
        defer { sqlite3_finalize(stmt) }
        var toDelete: [Int64] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            guard let path = Self.columnText(stmt, 1) else {
                toDelete.append(id)
                continue
            }
            if !allows(path: path, policy: policy) {
                toDelete.append(id)
            }
        }
        guard !toDelete.isEmpty else { return 0 }
        try Self.exec(db, sql: "BEGIN IMMEDIATE;")
        do {
            let deleteStmt = try Self.prepare(db, sql: "DELETE FROM files WHERE file_id = ?1;")
            defer { sqlite3_finalize(deleteStmt) }
            for id in toDelete {
                sqlite3_reset(deleteStmt)
                sqlite3_bind_int64(deleteStmt, 1, id)
                guard sqlite3_step(deleteStmt) == SQLITE_DONE else {
                    throw Self.lastError(db, context: "purge out of policy")
                }
            }
            try Self.exec(db, sql: "COMMIT;")
        } catch {
            try? Self.exec(db, sql: "ROLLBACK;")
            throw error
        }
        return toDelete.count
    }

    /// Full-text FTS5 search with safe tokenization, policy checks, and live file-identity validation.
    public func search(
        query: String,
        policy: FileSearchPolicy,
        limit: Int = 20
    ) throws -> [ContentSearchHit] {
        guard limit > 0, !policy.roots.isEmpty, let ftsQuery = Self.makeFTSQuery(query) else { return [] }
        let db = try requireDB()
        let sql = """
            SELECT f.file_id, f.canonical_path, f.device, f.inode, f.byte_size, f.mtime_sec, f.mtime_nsec,
                   c.source_kind, c.excerpt, c.page_number, c.line_number, c.byte_offset, c.byte_length,
                   c.start_ms, c.end_ms, c.sample_ms, bm25(chunks_fts) AS rank
            FROM chunks_fts
            JOIN chunks c ON c.chunk_id = chunks_fts.rowid
            JOIN files f ON f.file_id = c.file_id
            WHERE chunks_fts MATCH ?1 AND f.state = 'indexed'
            ORDER BY rank ASC, f.canonical_path ASC
            LIMIT ?2;
            """
        let stmt = try Self.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: ftsQuery)
        // Fetch extra rows so deduplication and stale-file filtering can still fill `limit`.
        sqlite3_bind_int(stmt, 2, Int32(min(500, limit * 8)))

        var hits: [ContentSearchHit] = []
        var seenFiles = Set<String>()
        var staleFileIDs: [Int64] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let fileID = sqlite3_column_int64(stmt, 0)
            guard let path = Self.columnText(stmt, 1) else { continue }
            guard allows(path: path, policy: policy) else {
                staleFileIDs.append(fileID)
                continue
            }
            if seenFiles.contains(path) { continue }
            let expected = ContentFileIdentity(
                device: Int32(sqlite3_column_int(stmt, 2)),
                inode: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
                byteSize: sqlite3_column_int64(stmt, 4),
                mtimeSeconds: sqlite3_column_int64(stmt, 5),
                mtimeNanos: sqlite3_column_int64(stmt, 6))
            let url = URL(filePath: path, directoryHint: .notDirectory)
            guard let live = ContentFileIdentity.read(at: url), live == expected else {
                staleFileIDs.append(fileID)
                continue
            }
            seenFiles.insert(path)
            let kind = Self.columnText(stmt, 7).flatMap(ContentSourceKind.init(rawValue:)) ?? .text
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
            hits.append(
                ContentSearchHit(
                    filePath: path,
                    fileName: url.lastPathComponent,
                    sourceKind: kind,
                    excerpt: excerpt,
                    score: min(1.0, max(0.0, score)),
                    location: location,
                    identity: live))
            if hits.count >= limit { break }
        }

        if !staleFileIDs.isEmpty {
            try? deleteFiles(db: db, ids: staleFileIDs)
        }
        return hits
    }

    /// Searches stored normalized visual/text vectors across files for a single query vector.
    /// Filters strictly by `modelRevision`, `preprocessingVersion`, `dimensions`, policy, and live identity.
    public func searchVectors(
        queryVector: [Float],
        modelRevision: String,
        preprocessingVersion: Int,
        policy: FileSearchPolicy,
        minimumScore: Double = 0.25,
        limit: Int = 20
    ) throws -> [ContentSearchHit] {
        guard limit > 0, !policy.roots.isEmpty, let normalizedQuery = Self.normalize(queryVector) else {
            return []
        }
        let db = try requireDB()
        let sql = """
            SELECT f.file_id, f.canonical_path, f.device, f.inode, f.byte_size, f.mtime_sec, f.mtime_nsec,
                   v.source_kind, v.start_ms, v.end_ms, v.sample_ms, v.vector
            FROM vectors v
            JOIN files f ON f.file_id = v.file_id
            WHERE v.model_revision = ?1
              AND v.preprocessing_version = ?2
              AND v.dimensions = ?3
              AND f.state = 'indexed';
            """
        let stmt = try Self.prepare(db, sql: sql)
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: modelRevision)
        sqlite3_bind_int(stmt, 2, Int32(preprocessingVersion))
        sqlite3_bind_int(stmt, 3, Int32(normalizedQuery.count))

        var bestByFile: [String: (ContentSearchHit, Double)] = [:]
        var staleFileIDs: [Int64] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let fileID = sqlite3_column_int64(stmt, 0)
            guard let path = Self.columnText(stmt, 1) else { continue }
            guard allows(path: path, policy: policy) else {
                staleFileIDs.append(fileID)
                continue
            }
            guard let rawPtr = sqlite3_column_blob(stmt, 11) else { continue }
            let byteCount = Int(sqlite3_column_bytes(stmt, 11))
            guard byteCount == normalizedQuery.count * MemoryLayout<Float>.size else { continue }
            let score = Self.dotNormalizedFloat32(query: normalizedQuery, rawBytes: rawPtr)
            guard score.isFinite, score >= minimumScore else { continue }
            if let existing = bestByFile[path], existing.1 >= score { continue }

            let expected = ContentFileIdentity(
                device: Int32(sqlite3_column_int(stmt, 2)),
                inode: UInt64(bitPattern: sqlite3_column_int64(stmt, 3)),
                byteSize: sqlite3_column_int64(stmt, 4),
                mtimeSeconds: sqlite3_column_int64(stmt, 5),
                mtimeNanos: sqlite3_column_int64(stmt, 6))
            let url = URL(filePath: path, directoryHint: .notDirectory)
            guard let live = ContentFileIdentity.read(at: url), live == expected else {
                staleFileIDs.append(fileID)
                continue
            }
            let kind = Self.columnText(stmt, 7).flatMap(ContentSourceKind.init(rawValue:)) ?? .videoSemantic
            let location = ContentMatchLocation(
                startMS: Self.columnOptionalInt64(stmt, 8),
                endMS: Self.columnOptionalInt64(stmt, 9),
                sampleMS: Self.columnOptionalInt64(stmt, 10))
            let clampedScore = min(1.0, max(0.0, score))
            let percent = Int((clampedScore * 100).rounded())
            let excerpt = kind == .videoSemantic ? "\(kind.displayLabel) · \(percent)%" : kind.displayLabel
            let hit = ContentSearchHit(
                filePath: path,
                fileName: url.lastPathComponent,
                sourceKind: kind,
                excerpt: excerpt,
                score: clampedScore,
                location: location,
                identity: live)
            bestByFile[path] = (hit, score)
        }

        if !staleFileIDs.isEmpty {
            try? deleteFiles(db: db, ids: staleFileIDs)
        }
        return bestByFile.values
            .sorted { $0.1 == $1.1 ? $0.0.filePath < $1.0.filePath : $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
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

        let fileStmt = try Self.prepare(
            db, sql: "SELECT state, skip_reason, root_scope, byte_size FROM files;")
        defer { sqlite3_finalize(fileStmt) }
        while sqlite3_step(fileStmt) == SQLITE_ROW {
            let state = Self.columnText(fileStmt, 0) ?? ""
            let reason = Self.columnText(fileStmt, 1).flatMap(ContentSkipReason.init(rawValue:))
            let scope = Self.columnText(fileStmt, 2) ?? ""
            let size = sqlite3_column_int64(fileStmt, 3)
            switch ContentItemState(rawValue: state) {
            case .indexed:
                indexed += 1
                folderBytes[scope, default: 0] += max(0, size)
            case .pending:
                pending += 1
            case .skipped:
                skipped += 1
                if let reason { reasons[reason, default: 0] += 1 }
            case .failed:
                failed += 1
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

    private func allows(path: String, policy: FileSearchPolicy) -> Bool {
        if protectedPrefixes.contains(where: { FileSearchScope.contains($0, path) }) {
            return false
        }
        let resolvedRoots = Self.canonicalRoots(of: policy)
        guard let root = resolvedRoots.first(where: { FileSearchScope.contains($0, path) }) else {
            return false
        }
        let relative = path.dropFirst(root == "/" ? 1 : root.count)
        let parts = relative.split(separator: "/")
        var running = root
        for part in parts {
            let name = String(part)
            if !policy.includesHiddenFiles && name.hasPrefix(".") { return false }
            running = running == "/" ? "/" + name : running + "/" + name
            let currentPath = running
            let excluded = name.withCString { pointer in
                policy.ignore.excludes(name: pointer, length: name.utf8.count, path: { currentPath })
            }
            if excluded { return false }
        }
        return true
    }

    private static func canonicalRoots(of policy: FileSearchPolicy) -> [String] {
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

    private func metaValue(for key: String) throws -> String? {
        let db = try requireDB()
        let stmt = try Self.prepare(db, sql: "SELECT value FROM meta WHERE key = ?1;")
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, index: 1, value: key)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.columnText(stmt, 0)
    }

    private func setMetaValue(_ value: String, for key: String) throws {
        let db = try requireDB()
        let stmt = try Self.prepare(
            db,
            sql: """
                INSERT INTO meta(key, value) VALUES (?1, ?2)
                ON CONFLICT(key) DO UPDATE SET value = excluded.value;
                """)
        defer { sqlite3_finalize(stmt) }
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
            let existingByInode = try Self.prepare(
                db, sql: "SELECT file_id, canonical_path FROM files WHERE device = ?1 AND inode = ?2;")
            defer { sqlite3_finalize(existingByInode) }
            sqlite3_bind_int(existingByInode, 1, identity.device)
            sqlite3_bind_int64(existingByInode, 2, Int64(bitPattern: identity.inode))
            if sqlite3_step(existingByInode) == SQLITE_ROW {
                let id = sqlite3_column_int64(existingByInode, 0)
                let oldPath = Self.columnText(existingByInode, 1)
                if oldPath != path {
                    let dropTarget = try Self.prepare(
                        db, sql: "DELETE FROM files WHERE canonical_path = ?1 AND file_id != ?2;")
                    defer { sqlite3_finalize(dropTarget) }
                    Self.bindText(dropTarget, index: 1, value: path)
                    sqlite3_bind_int64(dropTarget, 2, id)
                    guard sqlite3_step(dropTarget) == SQLITE_DONE else {
                        throw Self.lastError(db, context: "drop colliding path")
                    }
                }
                let update = try Self.prepare(
                    db,
                    sql: """
                        UPDATE files SET canonical_path = ?1, byte_size = ?2, mtime_sec = ?3,
                          mtime_nsec = ?4, policy_fingerprint = ?5, extractor_version = ?6,
                          state = ?7, skip_reason = ?8, failure_reason = ?9, root_scope = ?10,
                          indexed_at = ?11
                        WHERE file_id = ?12;
                        """)
                defer { sqlite3_finalize(update) }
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
                if resetDerivedContent {
                    try deleteChunks(db: db, fileID: id)
                    let delVec = try Self.prepare(db, sql: "DELETE FROM vectors WHERE file_id = ?1;")
                    defer { sqlite3_finalize(delVec) }
                    sqlite3_bind_int64(delVec, 1, id)
                    guard sqlite3_step(delVec) == SQLITE_DONE else {
                        throw Self.lastError(db, context: "reset vectors")
                    }
                }
                return id
            }
        }

        // Different inode or no identity: delete any previous row at this path so cascade clears stale chunks.
        let removeOld = try Self.prepare(db, sql: "DELETE FROM files WHERE canonical_path = ?1;")
        defer { sqlite3_finalize(removeOld) }
        Self.bindText(removeOld, index: 1, value: path)
        guard sqlite3_step(removeOld) == SQLITE_DONE else {
            throw Self.lastError(db, context: "delete overwritten path")
        }

        let insert = try Self.prepare(
            db,
            sql: """
                INSERT INTO files(
                  device, inode, canonical_path, byte_size, mtime_sec, mtime_nsec,
                  policy_fingerprint, extractor_version, state, skip_reason, failure_reason,
                  root_scope, indexed_at
                ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13);
                """)
        defer { sqlite3_finalize(insert) }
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
        let stmt = try Self.prepare(db, sql: "DELETE FROM chunks WHERE file_id = ?1;")
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, fileID)
        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw Self.lastError(db, context: "delete chunks")
        }
    }

    private func deleteFiles(db: OpaquePointer, ids: [Int64]) throws {
        let stmt = try Self.prepare(db, sql: "DELETE FROM files WHERE file_id = ?1;")
        defer { sqlite3_finalize(stmt) }
        for id in Set(ids) {
            sqlite3_reset(stmt)
            sqlite3_bind_int64(stmt, 1, id)
            _ = sqlite3_step(stmt)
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
        sqlite3_busy_timeout(db, 3_000)
        try exec(db, sql: "PRAGMA journal_mode = WAL;")
        try exec(db, sql: "PRAGMA synchronous = NORMAL;")
        try exec(db, sql: "PRAGMA foreign_keys = ON;")

        let versionStmt = try prepare(db, sql: "PRAGMA user_version;")
        defer { sqlite3_finalize(versionStmt) }
        let version: Int32 = sqlite3_step(versionStmt) == SQLITE_ROW ? sqlite3_column_int(versionStmt, 0) : 0
        if version == 0 {
            try exec(db, sql: schemaSQL)
            try exec(db, sql: "PRAGMA user_version = \(schemaVersion);")
        } else if version != schemaVersion {
            // Incompatible future/old schema: reset cleanly so filename search stays unaffected.
            try exec(
                db,
                sql: """
                    DROP TABLE IF EXISTS vectors;
                    DROP TRIGGER IF EXISTS chunks_ai;
                    DROP TRIGGER IF EXISTS chunks_ad;
                    DROP TRIGGER IF EXISTS chunks_au;
                    DROP TABLE IF EXISTS chunks_fts;
                    DROP TABLE IF EXISTS chunks;
                    DROP TABLE IF EXISTS files;
                    DROP TABLE IF EXISTS meta;
                    """)
            try exec(db, sql: schemaSQL)
            try exec(db, sql: "PRAGMA user_version = \(schemaVersion);")
        }
        return db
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

    private static func normalize(_ vector: [Float]) -> [Float]? {
        guard !vector.isEmpty else { return nil }
        var sumSquares = 0.0
        for value in vector {
            guard value.isFinite else { return nil }
            let d = Double(value)
            sumSquares += d * d
        }
        let norm = sumSquares.squareRoot()
        guard norm > 0, norm.isFinite else { return nil }
        return vector.map { Float(Double($0) / norm) }
    }

    private static func encodeFloat32(_ vector: [Float]) -> Data {
        vector.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    private static func dotNormalizedFloat32(query: [Float], rawBytes: UnsafeRawPointer) -> Double {
        var dot = 0.0
        for index in query.indices {
            let value = rawBytes.loadUnaligned(
                fromByteOffset: index * MemoryLayout<Float>.size, as: Float.self)
            dot += Double(query[index]) * Double(value)
        }
        return dot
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
        _ = value.withCString { sqlite3_bind_text(stmt, index, $0, -1, transient) }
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
