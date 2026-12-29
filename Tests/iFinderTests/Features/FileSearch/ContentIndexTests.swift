import CoreGraphics
import CoreText
import CryptoKit
import Darwin
import Foundation
import SQLite3
import Testing

@testable import FileIndexing
@testable import iFinder

@Suite("Persistent content index")
struct ContentIndexTests {
    @Test func acceleratedNormalizationRejectsInvalidVectorsAndPreservesDirection() throws {
        for bad: [Float] in [[], [0, 0], [.nan, 1], [1, .infinity], [-.infinity]] {
            #expect(ContentIndexStore.normalize(bad) == nil)
        }
        for v: [Float] in [[.leastNonzeroMagnitude], [.greatestFiniteMagnitude, 1], [3, -4],
                           (0..<769).map { Float($0 % 17 - 8) }] {
            let expectedNorm = v.reduce(0.0) { $0 + Double($1) * Double($1) }.squareRoot()
            let result = try #require(ContentIndexStore.normalize(v))
            #expect(result.count == v.count)
            #expect(zip(result, v).allSatisfy { abs($0 - Float(Double($1) / expectedNorm)) < 0.000001 })
        }
    }


    @Test func vaultPurgeReportsUnavailableIndex() async throws {
        let root = try Self.makeTempDir("purge-failure")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ContentIndexStore(databaseURL: root.appending(path: "index.sqlite"))
        let coordinator = ContentIndexCoordinator(store: store)
        await store.close()
        for directory in [true, false] {
            await #expect(throws: ContentIndexError.self) {
                try await coordinator.purgePath(root.path, isDirectory: directory)
            }
        }
    }

    @Test func damagedModelBytesAreRejectedBeforeLoading() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let text = root.appending(path: EmbeddingGemmaEngine.textFileName)
        let vision = root.appending(path: EmbeddingGemmaEngine.mmprojFileName)
        let spec = EmbeddingModelID.FileSpec(
            filename: text.lastPathComponent, url: text, expectedBytes: 3,
            expectedSHA256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(try await !spec.matches(text))
        try Data("abc".utf8).write(to: text)
        #expect(try await spec.matches(text))
        try Data("abd".utf8).write(to: text)
        #expect(try await !spec.matches(text))
        try Data("ab".utf8).write(to: text)
        #expect(try await !spec.matches(text))
        let pair = EmbeddingGemmaEngine.WeightPair(textURL: text, mmprojURL: vision)
        await #expect(throws: EmbeddingGemmaEngine.WeightError.self) {
            try await pair.validate(for: .multimodal)
        }
    }

    private static func canonical(_ url: URL) throws -> URL {
        let values = try url.resourceValues(forKeys: [.canonicalPathKey])
        return URL(filePath: try #require(values.canonicalPath), directoryHint: .isDirectory)
    }

    private static func makeTempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "ifinder-\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try canonical(url)
    }

    @Test func persistsAcrossReopenHandlesRenameAndInvalidatesOverwriteAndPolicy() async throws {
        let root = try Self.makeTempDir("content-persist")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appending(path: "ContentIndex", directoryHint: .isDirectory)
        let dbURL = storage.appending(path: ContentIndexStore.defaultFileName)
        let folder = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Note: temporary directories sit under /private/var/folders, which default ignore rules skip.
        let policy = FileSearchPolicy(
            scopes: [folder.path],
            ignorePatterns: ["node_modules", ".git"],
            includesHiddenFiles: false,
            homeDirectory: root)

        let note = folder.appending(path: "tokyo-notes.md")
        try Data("Line one\nTransfer at Tokyo Station platform 4\n".utf8).write(to: note)
        let identity = try #require(ContentFileIdentity.read(at: note))
        let outcome = await ContentExtractor.extract(url: note, identity: identity)
        guard case .extracted(let chunks) = outcome else {
            Issue.record("Expected extracted chunks, got \(outcome)")
            return
        }
        #expect(chunks.first?.location.lineNumber == 1)

        // Write and close, then reopen a fresh store instance (simulates app restart).
        let store1 = try ContentIndexStore(databaseURL: dbURL)
        try await store1.replaceChunks(
            path: note.path, identity: identity, rootScope: folder.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: chunks)
        await store1.close()

        let store2 = try ContentIndexStore(databaseURL: dbURL)
        let found = try await store2.search(query: "tokyo station", policy: policy)
        #expect(found.count == 1)
        #expect(found.first?.filePath == note.path)
        #expect(found.first?.sourceKind == .text)

        // Rename preserves inode, size, and mtime — relocateIfUnchanged keeps chunks without re-extracting.
        let renamed = folder.appending(path: "travel-log.md")
        try FileManager.default.moveItem(at: note, to: renamed)
        let movedIdentity = try #require(ContentFileIdentity.read(at: renamed))
        let relocated = try await store2.relocateIfUnchanged(
            to: renamed.path, identity: movedIdentity, rootScope: folder.path)
        #expect(relocated)
        let afterRename = try await store2.search(query: "tokyo station", policy: policy)
        #expect(afterRename.map(\.filePath) == [renamed.path])

        // Re-indexing the same file produces zero duplicate chunks.
        try await store2.replaceChunks(
            path: renamed.path, identity: movedIdentity, rootScope: folder.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: chunks)
        #expect(try await store2.stats().chunkCount == chunks.count)

        // Atomic overwrite changes inode — old phrase immediately disappears on live search.
        try Data("Completely different Kyoto river notes\n".utf8).write(to: renamed, options: .atomic)
        let staleSearch = try await store2.search(query: "tokyo station", policy: policy)
        #expect(staleSearch.isEmpty)

        // Excluded path (node_modules) never returns content hits even if inserted before policy change.
        let depDir = folder.appending(path: "node_modules/pkg", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: depDir, withIntermediateDirectories: true)
        let depFile = depDir.appending(path: "readme.md")
        try Data("Tokyo Station hidden inside dependency".utf8).write(to: depFile)
        let depIdentity = try #require(ContentFileIdentity.read(at: depFile))
        try await store2.replaceChunks(
            path: depFile.path, identity: depIdentity, rootScope: folder.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: [ContentChunk(sourceKind: .text, text: "Tokyo Station hidden inside dependency")])
        #expect(try await store2.search(query: "tokyo station", policy: policy).isEmpty)

        // Disabling scope purges all stored records immediately.
        let emptyPolicy = FileSearchPolicy(
            scopes: [], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        _ = try await store2.purgeOutOfPolicy(emptyPolicy)
        #expect(try await store2.stats().indexedCount == 0)
        await store2.deleteStore()
    }

    @Test func vectorSearchMatchesNormalizedEmbeddingAndRespectsModelRevision() async throws {
        let root = try Self.makeTempDir("content-vectors")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        let folder = root.appending(path: "Media", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let policy = FileSearchPolicy(
            scopes: [folder.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)

        let movie = folder.appending(path: "clip.mp4")
        try Data("synthetic video bytes".utf8).write(to: movie)
        let id = try #require(ContentFileIdentity.read(at: movie))
        let store = try ContentIndexStore(databaseURL: dbURL)
        try await store.replaceVectors(
            path: movie.path, identity: id, rootScope: folder.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            embeddings: [
                ContentEmbeddingRecord(
                    sourceKind: .videoSemantic,
                    modelRevision: "embeddinggemma-2-ref1",
                    preprocessingVersion: 1,
                    vector: [3, 4, 0],
                    location: ContentMatchLocation(startMS: 12_000, endMS: 14_000, sampleMS: 12_500))
            ])

        // Query matches semantic vector even with no lexical overlap.
        let hits = try await store.searchVectors(
            queryVector: [0.6, 0.8, 0.0],
            modelRevision: "embeddinggemma-2-ref1",
            preprocessingVersion: 1,
            policy: policy,
            minimumScore: 0.9)
        #expect(hits.count == 1)
        #expect(hits.first?.sourceKind == .videoSemantic)
        #expect(hits.first?.location.preferredVideoMS == 12_500)
        #expect(hits.first?.excerpt == "Visual match · 100%")
        let indexed = try await store.indexedPathsWithVectors(
            modelRevision: "embeddinggemma-2-ref1", preprocessingVersion: 1)
        #expect(indexed == [movie.path])

        // Mismatched model revision yields zero hits and invalidation removes incompatible vectors.
        let wrongModel = try await store.searchVectors(
            queryVector: [0.6, 0.8, 0.0],
            modelRevision: "embeddinggemma-2-ref2",
            preprocessingVersion: 1,
            policy: policy)
        #expect(wrongModel.isEmpty)
        try await store.invalidateVectors(
            exceptModelRevision: "embeddinggemma-2-ref2", preprocessingVersion: 1)
        #expect(try await store.stats().vectorCount == 0)
        await store.deleteStore()
    }

    @Test func coordinatorIndexesTextAndPDFSkipsCodeAndResumesWithoutDuplicates() async throws {
        let root = try Self.makeTempDir("content-coordinator")
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        let scope = root.appending(path: "Workspace", directoryHint: .isDirectory)
        let dep = scope.appending(path: "node_modules/lib", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dep, withIntermediateDirectories: true)

        let textFile = scope.appending(path: "notes.txt")
        let codeFile = scope.appending(path: "route.swift")
        let pdfFile = scope.appending(path: "handbook.pdf")
        let excludedFile = dep.appending(path: "secret.txt")
        try Data("Evening itinerary via Tokyo Station\n".utf8).write(to: textFile)
        try Data("let station = \"Shinjuku Platform\"\n".utf8).write(to: codeFile)
        try Self.writeTwoPagePDF(
            to: pdfFile,
            pages: ["Overview page one", "Departure gate Tokyo Station Express"])
        try Data("Tokyo Station inside node_modules\n".utf8).write(to: excludedFile)

        let policy = FileSearchPolicy(
            scopes: [scope.path],
            ignorePatterns: ["node_modules", ".git"],
            includesHiddenFiles: false,
            homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: dbURL)
        let coordinator = ContentIndexCoordinator(store: store)

        // Pause prevents extraction work until resumed.
        await coordinator.setPaused(true)
        let pausedStats = await coordinator.indexPass(policy: policy, respectThrottle: false)
        #expect(pausedStats.indexedCount == 0)

        await coordinator.setPaused(false)
        let stats1 = await coordinator.indexPass(policy: policy, respectThrottle: false)
        #expect(stats1.indexedCount == 2)
        #expect(ContentExtractor.sourceKind(for: codeFile) == nil)
        #expect(stats1.databaseBytes > 0)
        #expect(stats1.folderBytes[scope.path, default: 0] > 0)

        // Running a second pass produces zero duplicate chunks.
        let stats2 = await coordinator.indexPass(policy: policy, respectThrottle: false)
        #expect(stats2.chunkCount == stats1.chunkCount)

        let tokyoHits = await coordinator.search(query: "tokyo station", policy: policy)
        #expect(Set(tokyoHits.map(\.fileName)) == Set(["notes.txt", "handbook.pdf"]))
        let pdfHit = try #require(tokyoHits.first { $0.fileName == "handbook.pdf" })
        #expect(pdfHit.sourceKind == .pdfPage)
        #expect(pdfHit.location.pageNumber == 2)

        let codeHits = await coordinator.search(query: "Shinjuku", policy: policy)
        #expect(codeHits.isEmpty)

        // Reopen confirms offline persistence, and clearing drops everything.
        await store.close()
        let reopened = try ContentIndexStore(databaseURL: dbURL)
        let afterReopen = try await reopened.search(query: "tokyo station", policy: policy)
        #expect(afterReopen.count == 2)
        try await reopened.clear()
        #expect(try await reopened.stats().indexedCount == 0)
        await reopened.deleteStore()
    }

    private static func writeTwoPagePDF(to url: URL, pages: [String]) throws {
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        guard let consumer = CGDataConsumer(url: url as CFURL),
            let context = CGContext(consumer: consumer, mediaBox: &box, nil)
        else {
            Issue.record("Failed to create PDF context")
            return
        }
        let font = CTFontCreateWithName("Helvetica" as CFString, 16, nil)
        for text in pages {
            context.beginPDFPage(nil)
            let attrs: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attrs))
            context.textPosition = CGPoint(x: 24, y: 120)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
    }

    @Test func streamingVerifyRejectsTamperViaCtimeAndCachesOnlyMatchingStamp() async throws {
        let root = try Self.makeTempDir("model-verify")
        defer { try? FileManager.default.removeItem(at: root) }
        let textURL = root.appending(path: EmbeddingGemmaEngine.textFileName)
        let visionURL = root.appending(path: EmbeddingGemmaEngine.mmprojFileName)
        let payload = Data(repeating: 0x41, count: 300_000) // > 256 KiB buffer to exercise multi-chunk loop.
        let expectedHex = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        let bigURL = root.appending(path: "big.gguf")
        try payload.write(to: bigURL)
        let bigSpec = EmbeddingModelID.FileSpec(
            filename: bigURL.lastPathComponent, url: bigURL, expectedBytes: Int64(payload.count),
            expectedSHA256: expectedHex)
        let bigResult = try await bigSpec.verify(bigURL, cachedStamp: nil)
        #expect(bigResult.didHash)
        let bigWarm = try await bigSpec.verify(bigURL, cachedStamp: bigResult.stamp)
        #expect(!bigWarm.didHash)
        let abcSpec = EmbeddingModelID.FileSpec(
            filename: textURL.lastPathComponent, url: textURL, expectedBytes: 3,
            expectedSHA256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")

        // Missing file reports .missingFile cleanly.
        await #expect(throws: EmbeddingModelID.VerificationFailure.missingFile(textURL.lastPathComponent)) {
            _ = try await abcSpec.verify(textURL)
        }

        try Data("ab".utf8).write(to: textURL)
        await #expect(
            throws: EmbeddingModelID.VerificationFailure.sizeMismatch(
                fileName: textURL.lastPathComponent, actual: 2, expected: 3))
        {
            _ = try await abcSpec.verify(textURL)
        }

        // Valid write hashes once; matching warm stamp skips re-hash.
        try Data("abc".utf8).write(to: textURL)
        let first = try await abcSpec.verify(textURL, cachedStamp: nil)
        #expect(first.didHash)
        let second = try await abcSpec.verify(textURL, cachedStamp: first.stamp)
        #expect(!second.didHash)
        #expect(second.stamp == first.stamp)

        // Same-size tamper with forged original mtime must still invalidate via ctime and reject.
        let originalDate = try #require(
            try FileManager.default.attributesOfItem(atPath: textURL.path)[.modificationDate] as? Date)
        usleep(10_000)
        try Data("abd".utf8).write(to: textURL)
        try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: textURL.path)
        await #expect(throws: EmbeddingModelID.VerificationFailure.checksumMismatch(textURL.lastPathComponent)) {
            _ = try await abcSpec.verify(textURL, cachedStamp: first.stamp)
        }
        #expect(try await !abcSpec.matches(textURL))

        // WeightPair surfaces specific missing/size errors and ModelError messages stay readable.
        let pair = EmbeddingGemmaEngine.WeightPair(textURL: root.appending(path: "missing.gguf"), mmprojURL: visionURL)
        await #expect(throws: EmbeddingGemmaEngine.WeightError.self) {
            try await pair.validate(for: .textOnly)
        }
        let checksumDesc = EmbeddingModelManager.ModelError.checksumMismatch("test.gguf").errorDescription ?? ""
        #expect(checksumDesc.contains("SHA-256"))
        let httpDesc = EmbeddingModelManager.ModelError.httpStatus(statusCode: 404, fileName: "test.gguf").errorDescription ?? ""
        #expect(httpDesc.contains("404"))
    }

    @Test func oldV1SchemaMigratesToV2PreservingFTSVectorsAndPausePreference() async throws {
        let root = try Self.makeTempDir("content-v1-migrate")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let note = docs.appending(path: "legacy.txt")
        try Data("Legacy harbor lighthouse notes\n".utf8).write(to: note)
        let id = try #require(ContentFileIdentity.read(at: note))
        let policy = FileSearchPolicy(
            scopes: [docs.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)

        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Create a raw v1 schema WITHOUT page_number/line_number/excerpt and WITHOUT chunks_fts table.
        var rawDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let db = try #require(rawDB)
        let v1SQL = """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            INSERT INTO meta(key, value) VALUES('paused', '1');
            CREATE TABLE files(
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
            CREATE TABLE chunks(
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
            CREATE TABLE vectors(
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
            INSERT INTO files(
              device, inode, canonical_path, byte_size, mtime_sec, mtime_nsec,
              policy_fingerprint, extractor_version, state, root_scope, indexed_at
            ) VALUES (
              \(id.device), \(Int64(bitPattern: id.inode)), '\(note.path)', \(id.byteSize),
              \(id.mtimeSeconds), \(id.mtimeNanos), \(Int64(bitPattern: policy.fingerprint)),
              \(ContentExtractor.version), 'indexed', '\(docs.path)', 1.0
            );
            INSERT INTO chunks(file_id, source_kind, line_number, text, excerpt)
            VALUES (1, 'text', 1, 'Legacy harbor lighthouse notes', 'Legacy harbor lighthouse notes');
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(db, v1SQL, nil, nil, nil) == SQLITE_OK)
        let vec: [Float] = [0.6, 0.8]
        var insertStmt: OpaquePointer?
        let insSQL = """
            INSERT INTO vectors(
              file_id, source_kind, model_revision, preprocessing_version, dimensions, start_ms, end_ms, sample_ms, vector
            ) VALUES (1, 'video_semantic', 'legacy-model', 1, 2, 1000, 2000, 1500, ?1);
            """
        #expect(sqlite3_prepare_v2(db, insSQL, -1, &insertStmt, nil) == SQLITE_OK)
        let blob = vec.withUnsafeBufferPointer { Data(buffer: $0) }
        _ = blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(insertStmt, 1, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(insertStmt) == SQLITE_DONE)
        sqlite3_finalize(insertStmt)
        sqlite3_close(db)

        // Opening upgrades to v2, preserves pause flag, rebuilds missing chunks_fts, and keeps vectors.
        let store = try ContentIndexStore(databaseURL: dbURL)
        #expect(try await store.isPaused())
        let stats = try await store.stats()
        #expect(stats.indexedCount == 1)
        #expect(stats.chunkCount == 1)
        #expect(stats.vectorCount == 1)
        let ftsHits = try await store.search(query: "lighthouse", policy: policy)
        #expect(ftsHits.count == 1)
        #expect(ftsHits.first?.filePath == note.path)
        let vecHits = try await store.searchVectors(
            queryVector: [0.6, 0.8], modelRevision: "legacy-model", preprocessingVersion: 1,
            policy: policy, minimumScore: 0.99)
        #expect(vecHits.count == 1)
        #expect(vecHits.first?.excerpt == "Visual match · 100%")
        await store.close()

        // Confirm user_version advanced to 2 and a newer schema version fails closed.
        var checkDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &checkDB, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        let verDB = try #require(checkDB)
        var verStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(verDB, "PRAGMA user_version;", -1, &verStmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(verStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(verStmt, 0) == ContentIndexStore.schemaVersion)
        sqlite3_finalize(verStmt)
        #expect(sqlite3_exec(verDB, "PRAGMA user_version = 99;", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(verDB)
        #expect(throws: ContentIndexError.self) {
            _ = try ContentIndexStore(databaseURL: dbURL)
        }
        try? FileManager.default.removeItem(at: dbURL)
    }

    @Test func statsPrefixPurgeDirectChildrenAndInodeChangeStayAccurate() async throws {
        let root = try Self.makeTempDir("content-stats")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Docs", directoryHint: .isDirectory)
        let sub = docs.appending(path: "Sub", directoryHint: .isDirectory)
        let sibling = root.appending(path: "Docs2", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        let policy = FileSearchPolicy(
            scopes: [docs.path, sibling.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: root.appending(path: "ContentIndex/content.sqlite"))

        func writeFile(_ url: URL, _ content: String) throws -> ContentFileIdentity {
            try Data(content.utf8).write(to: url)
            return try #require(ContentFileIdentity.read(at: url))
        }

        let aURL = docs.appending(path: "a.txt")
        let aID = try writeFile(aURL, "alpha document bytes")
        let nestedURL = sub.appending(path: "nested.txt")
        let nestedID = try writeFile(nestedURL, "nested bytes")
        let sibURL = sibling.appending(path: "sib.txt")
        let sibID = try writeFile(sibURL, "sibling bytes")
        let emptyURL = docs.appending(path: "empty.txt")
        let emptyID = try writeFile(emptyURL, "")
        let bigURL = docs.appending(path: "big.txt")
        let bigID = try writeFile(bigURL, "x")
        let pendURL = docs.appending(path: "pend.txt")
        let pendID = try writeFile(pendURL, "p")
        let failURL = docs.appending(path: "bad.pdf")
        let failID = try writeFile(failURL, "b")

        try await store.replaceChunks(
            path: aURL.path, identity: aID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: [ContentChunk(sourceKind: .text, text: "alpha document bytes")])
        try await store.replaceVectors(
            path: aURL.path, identity: aID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            embeddings: [ContentEmbeddingRecord(
                sourceKind: .text, modelRevision: "m1", preprocessingVersion: 1, vector: [1, 0])])
        try await store.replaceChunks(
            path: nestedURL.path, identity: nestedID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: [ContentChunk(sourceKind: .text, text: "nested bytes")])
        try await store.replaceChunks(
            path: sibURL.path, identity: sibID, rootScope: sibling.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: [ContentChunk(sourceKind: .text, text: "sibling bytes")])
        try await store.recordState(
            path: emptyURL.path, identity: emptyID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            state: .skipped, skipReason: .empty)
        try await store.recordState(
            path: bigURL.path, identity: bigID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            state: .skipped, skipReason: .tooLarge)
        try await store.recordState(
            path: pendURL.path, identity: pendID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            state: .pending)
        try await store.recordState(
            path: failURL.path, identity: failID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            state: .failed, failureReason: "corrupt")

        let stats = try await store.stats()
        #expect(stats.indexedCount == 3)
        #expect(stats.pendingCount == 1)
        #expect(stats.skippedCount == 2)
        #expect(stats.failedCount == 1)
        #expect(stats.skipReasons == [.empty: 1, .tooLarge: 1])
        #expect(stats.chunkCount == 3)
        #expect(stats.vectorCount == 1)
        #expect(stats.folderBytes[docs.path] == aID.byteSize + nestedID.byteSize)
        #expect(stats.folderBytes[sibling.path] == sibID.byteSize)
        #expect(stats.databaseBytes > 0)

        // Direct children query excludes nested and sibling directories.
        let direct = Set(try await store.indexedPaths(inFolder: docs.path))
        #expect(direct == Set([aURL.path, emptyURL.path, bigURL.path, pendURL.path, failURL.path]))

        // In-place overwrite on same inode clears stale vectors attached to old revision.
        let handle = try FileHandle(forWritingTo: aURL)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(" updated".utf8))
        try handle.close()
        let updatedAID = try #require(ContentFileIdentity.read(at: aURL))
        try await store.replaceChunks(
            path: aURL.path, identity: updatedAID, rootScope: docs.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            chunks: [ContentChunk(sourceKind: .text, text: "alpha document bytes updated")])
        #expect(try await !store.hasVectors(path: aURL.path, modelRevision: "m1", preprocessingVersion: 1))

        // Empty prefix purge is a safe no-op; purging /Docs leaves /Docs2 intact.
        try await store.purgePathPrefix("")
        #expect(try await store.stats().indexedCount == 3)
        try await store.purgePathPrefix(docs.path)
        let afterPurge = try await store.stats()
        #expect(afterPurge.indexedCount == 1)
        #expect(afterPurge.folderBytes[sibling.path] == sibID.byteSize)
        #expect(afterPurge.folderBytes[docs.path] == nil)
        await store.deleteStore()
    }

    @Test func coordinatorQueuesPausedChangesPurgesDeletedAndRespectsBackoff() async throws {
        let root = try Self.makeTempDir("content-queue-power")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let keepURL = scope.appending(path: "keep.txt")
        let dropURL = scope.appending(path: "drop.txt")
        try Data("Original harbor message".utf8).write(to: keepURL)
        try Data("Temporary dock memo".utf8).write(to: dropURL)
        let policy = FileSearchPolicy(
            scopes: [scope.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: root.appending(path: "ContentIndex/content.sqlite"))

        final class Box: @unchecked Sendable {
            var state = ContentIndexCoordinator.SystemState(isLowPowerModeEnabled: true, thermalState: .nominal, isOnACPower: true)
        }
        let box = Box()
        let coordinator = ContentIndexCoordinator(store: store, systemStateProvider: { box.state })

        // Low power, serious thermal, and battery-only throttle cleanly.
        #expect(await coordinator.throttleReason(allowBattery: false) == .lowPowerMode)
        let throttled = await coordinator.indexPass(policy: policy, respectThrottle: true)
        #expect(throttled.indexedCount == 0)
        _ = await coordinator.refreshFolders([scope.path], policy: policy, respectThrottle: true)
        #expect(await coordinator.queuedFolderCount() == 1)

        box.state = .init(isLowPowerModeEnabled: false, thermalState: .serious, isOnACPower: true)
        #expect(await coordinator.throttleReason(allowBattery: true) == .thermal)
        _ = await coordinator.refreshFolders([], policy: policy, respectThrottle: true, allowBattery: true)
        #expect(await coordinator.queuedFolderCount() == 1)

        box.state = .init(isLowPowerModeEnabled: false, thermalState: .nominal, isOnACPower: false)
        #expect(await coordinator.throttleReason(allowBattery: false) == .onBattery)
        #expect(await coordinator.throttleReason(allowBattery: true) == nil)

        // AC recovery indexes both files.
        box.state = .init(isLowPowerModeEnabled: false, thermalState: .nominal, isOnACPower: true)
        let initial = await coordinator.indexPass(policy: policy, respectThrottle: true)
        #expect(initial.indexedCount == 2)

        // Pause, queue change event, delete one file and rewrite the other.
        await coordinator.setPaused(true)
        try FileManager.default.removeItem(at: dropURL)
        try Data("Updated lantern message".utf8).write(to: keepURL, options: .atomic)
        _ = await coordinator.refreshFolders([scope.path + "/"], policy: policy)
        #expect(await coordinator.queuedFolderCount() == 1)
        #expect(await coordinator.stats().indexedCount == 2)

        // Resume drains queue, purges deleted file, and refreshes modified file.
        await coordinator.setPaused(false)
        let afterResume = await coordinator.refreshFolders([], policy: policy)
        #expect(await coordinator.queuedFolderCount() == 0)
        #expect(afterResume.indexedCount == 1)
        #expect(await coordinator.search(query: "dock memo", policy: policy).isEmpty)
        #expect(await coordinator.search(query: "lantern", policy: policy).count == 1)

        // Clearing policy drops any queued events.
        await coordinator.setPaused(true)
        _ = await coordinator.refreshFolders([scope.path], policy: policy)
        #expect(await coordinator.queuedFolderCount() == 1)
        await coordinator.applyPolicy(nil)
        #expect(await coordinator.queuedFolderCount() == 0)
        await store.deleteStore()
    }

    @Test func coordinatorVectorBackfillHandlesRenamedFileWithoutDuplicateChunks() async throws {
        let root = try Self.makeTempDir("content-backfill")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let original = scope.appending(path: "first.txt")
        let renamed = scope.appending(path: "second.txt")
        try Data("Mountain pass field report".utf8).write(to: original)
        let policy = FileSearchPolicy(
            scopes: [scope.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: root.appending(path: "ContentIndex/content.sqlite"))
        let coordinator = ContentIndexCoordinator(store: store)

        let noVecStats = await coordinator.indexPass(policy: policy, respectThrottle: false)
        #expect(noVecStats.indexedCount == 1)
        #expect(noVecStats.chunkCount == 1)
        #expect(noVecStats.vectorCount == 0)

        try FileManager.default.moveItem(at: original, to: renamed)
        let provider = ContentEmbeddingProvider(modelRevision: "test-v1", preprocessingVersion: 1) { _, chunks in
            chunks.map { chunk in
                ContentEmbeddingRecord(
                    sourceKind: chunk.sourceKind, modelRevision: "test-v1", preprocessingVersion: 1,
                    vector: [0.6, 0.8], location: chunk.location, excerpt: chunk.excerpt)
            }
        }
        let backfilled = await coordinator.indexPass(
            policy: policy, respectThrottle: false, embeddingProvider: provider)
        #expect(backfilled.indexedCount == 1)
        #expect(backfilled.chunkCount == 1)
        #expect(backfilled.vectorCount == 1)
        #expect(try await store.hasVectors(path: renamed.path, modelRevision: "test-v1", preprocessingVersion: 1))
        await store.deleteStore()
    }

    @Test func extractorBoundsHugeSingleLineAndMatchesExcerptSemantics() {
        let config = ContentExtractor.Configuration(maxLinesPerChunk: 40, maxChunkCharacters: 1_000)
        let words = (0..<600).map { "token\($0)" }.joined(separator: " ")
        let chunks = ContentExtractor.chunkText(words, kind: .text, configuration: config)
        #expect(chunks.count > 1)
        for chunk in chunks {
            #expect(chunk.text.count <= 1_001)
        }
        let reassembled = chunks.map(\.text).joined()
        #expect(reassembled == words)

        // Unbroken line with no spaces also splits cleanly without dropping characters.
        let solid = String(repeating: "é", count: 2_500)
        let solidChunks = ContentExtractor.chunkText(solid, kind: .text, configuration: config)
        #expect(solidChunks.count == 3)
        #expect(solidChunks.map(\.text).joined() == solid)
        #expect(solidChunks[0].location.byteOffset == 0)
        #expect(solidChunks[1].location.byteOffset == Int64(solidChunks[0].text.utf8.count))

        // makeExcerpt matches whitespace-collapsing semantics including short bounds and unicode.
        let samples: [(String, Int, String)] = [
            ("", 10, ""),
            ("   \n\t  ", 10, ""),
            ("  hello   world\nagain ", 40, "hello world again"),
            ("hello world", 5, "hell…"),
            ("hello   ", 5, "hello"),
            ("a  b", 3, "a b"),
            ("a  b", 2, "a…"),
            ("ab", 1, "a…"),
            ("abc", 0, "")
        ]
        for (input, maxLen, expected) in samples {
            #expect(ContentChunk.makeExcerpt(from: input, maxLength: maxLen) == expected)
        }
    }

    @Test func v1MigrationRebuildsDesyncedFTSAndPreservesSkipStats() async throws {
        let root = try Self.makeTempDir("content-v1-desync")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let note = docs.appending(path: "island.txt")
        try Data("Archipelago ferry schedule\n".utf8).write(to: note)
        let id = try #require(ContentFileIdentity.read(at: note))
        let policy = FileSearchPolicy(
            scopes: [docs.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)

        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        try FileManager.default.createDirectory(
            at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        var rawDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK)
        let db = try #require(rawDB)
        // Partially migrated v1 DB: vectors already has page_number (missing line_number/excerpt),
        // and chunks_fts exists but is missing row 1 (desynced external-content FTS5 table).
        let v1SQL = """
            CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE files(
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
            CREATE TABLE chunks(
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
            CREATE VIRTUAL TABLE chunks_fts USING fts5(
              text, content='chunks', content_rowid='chunk_id',
              tokenize='unicode61 remove_diacritics 2'
            );
            CREATE TABLE vectors(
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
              vector BLOB NOT NULL
            );
            INSERT INTO files(
              device, inode, canonical_path, byte_size, mtime_sec, mtime_nsec,
              policy_fingerprint, extractor_version, state, skip_reason, failure_reason, root_scope, indexed_at
            ) VALUES
              (\(id.device), \(Int64(bitPattern: id.inode)), '\(note.path)', \(id.byteSize),
               \(id.mtimeSeconds), \(id.mtimeNanos), \(Int64(bitPattern: policy.fingerprint)),
               \(ContentExtractor.version), 'indexed', NULL, NULL, '\(docs.path)', 1.0),
              (0, 1001, '\(docs.appending(path: "blob.bin").path)', 10, 0, 0,
               \(Int64(bitPattern: policy.fingerprint)), \(ContentExtractor.version), 'skipped', 'binary', NULL, '\(docs.path)', 1.0),
              (0, 1002, '\(docs.appending(path: "huge.pdf").path)', 99, 0, 0,
               \(Int64(bitPattern: policy.fingerprint)), \(ContentExtractor.version), 'skipped', 'too_large', NULL, '\(docs.path)', 1.0),
              (0, 1003, '\(docs.appending(path: "broken.pdf").path)', 5, 0, 0,
               \(Int64(bitPattern: policy.fingerprint)), \(ContentExtractor.version), 'failed', NULL, 'parse error', '\(docs.path)', 1.0);
            INSERT INTO chunks(file_id, source_kind, line_number, text, excerpt)
            VALUES (1, 'text', 1, 'Archipelago ferry schedule', 'Archipelago ferry schedule');
            PRAGMA user_version = 1;
            """
        #expect(sqlite3_exec(db, v1SQL, nil, nil, nil) == SQLITE_OK)
        let vec: [Float] = [1, 0]
        var insertStmt: OpaquePointer?
        let insSQL = """
            INSERT INTO vectors(
              file_id, source_kind, model_revision, preprocessing_version, dimensions, page_number, vector
            ) VALUES (1, 'image_semantic', 'v1-model', 1, 2, 1, ?1);
            """
        #expect(sqlite3_prepare_v2(db, insSQL, -1, &insertStmt, nil) == SQLITE_OK)
        let blob = vec.withUnsafeBufferPointer { Data(buffer: $0) }
        _ = blob.withUnsafeBytes { raw in
            sqlite3_bind_blob(insertStmt, 1, raw.baseAddress, Int32(raw.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(insertStmt) == SQLITE_DONE)
        sqlite3_finalize(insertStmt)
        sqlite3_close(db)

        let store = try ContentIndexStore(databaseURL: dbURL)
        let stats = try await store.stats()
        #expect(stats.indexedCount == 1)
        #expect(stats.skippedCount == 2)
        #expect(stats.failedCount == 1)
        #expect(stats.chunkCount == 1)
        #expect(stats.vectorCount == 1)
        #expect(stats.skipReasons == [.binary: 1, .tooLarge: 1])
        #expect(stats.folderBytes[docs.path] == id.byteSize)

        let hits = try await store.search(query: "archipelago", policy: policy)
        #expect(hits.map(\.filePath) == [note.path])
        let vecHits = try await store.searchVectors(
            queryVector: [1, 0], modelRevision: "v1-model", preprocessingVersion: 1,
            policy: policy, minimumScore: 0.99)
        #expect(vecHits.map(\.filePath) == [note.path])
        await store.close()

        var checkDB: OpaquePointer?
        #expect(sqlite3_open_v2(dbURL.path, &checkDB, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        let verDB = try #require(checkDB)
        defer { sqlite3_close(verDB) }
        var verStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(verDB, "PRAGMA user_version;", -1, &verStmt, nil) == SQLITE_OK)
        #expect(sqlite3_step(verStmt) == SQLITE_ROW)
        #expect(sqlite3_column_int(verStmt, 0) == ContentIndexStore.schemaVersion)
        sqlite3_finalize(verStmt)
        var colStmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(verDB, "PRAGMA table_info(vectors);", -1, &colStmt, nil) == SQLITE_OK)
        var columns = Set<String>()
        while sqlite3_step(colStmt) == SQLITE_ROW {
            if let ptr = sqlite3_column_text(colStmt, 1) { columns.insert(String(cString: ptr)) }
        }
        sqlite3_finalize(colStmt)
        #expect(columns.isSuperset(of: ["page_number", "line_number", "excerpt"]))
        try? FileManager.default.removeItem(at: dbURL)
    }

    @Test func pausedPolicyChangePreservesAllowedQueueAndDeduplicatesOnResume() async throws {
        let root = try Self.makeTempDir("content-paused-policy")
        defer { try? FileManager.default.removeItem(at: root) }
        let scopeA = root.appending(path: "Docs", directoryHint: .isDirectory)
        let scopeB = root.appending(path: "DocsExtra", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scopeA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: scopeB, withIntermediateDirectories: true)

        let alpha = scopeA.appending(path: "alpha.txt")
        let beta = scopeB.appending(path: "beta.txt")
        let gamma = scopeA.appending(path: "gamma.txt")
        try Data("Initial alpha ledger\n".utf8).write(to: alpha)
        try Data("Removed beta memo\n".utf8).write(to: beta)

        let policyAB = FileSearchPolicy(
            scopes: [scopeA.path, scopeB.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let policyA = FileSearchPolicy(
            scopes: [scopeA.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: root.appending(path: "ContentIndex/content.sqlite"))
        let coordinator = ContentIndexCoordinator(store: store)

        let initial = await coordinator.indexPass(policy: policyAB, respectThrottle: false)
        #expect(initial.indexedCount == 2)

        await coordinator.setPaused(true)
        try Data("Updated alpha compass\n".utf8).write(to: alpha, options: .atomic)
        try Data("New gamma harbor\n".utf8).write(to: gamma)
        _ = await coordinator.refreshFolders([scopeA.path, scopeA.path, scopeB.path], policy: policyAB)
        #expect(await coordinator.queuedFolderCount() == 2)

        // Dropping DocsExtra while paused purges DocsExtra rows and queued event, keeping Docs queued.
        await coordinator.applyPolicy(policyA)
        #expect(await coordinator.queuedFolderCount() == 1)
        let midStats = await coordinator.stats()
        #expect(midStats.indexedCount == 1)
        #expect(midStats.folderBytes[scopeB.path] == nil)

        await coordinator.setPaused(false)
        let resumed = await coordinator.refreshFolders([], policy: policyA, respectThrottle: false)
        #expect(await coordinator.queuedFolderCount() == 0)
        #expect(resumed.indexedCount == 2)
        #expect(resumed.chunkCount == 2)
        #expect(await coordinator.search(query: "compass", policy: policyA).map(\.filePath) == [alpha.path])
        #expect(await coordinator.search(query: "gamma harbor", policy: policyA).map(\.filePath) == [gamma.path])
        #expect(await coordinator.search(query: "beta memo", policy: policyAB).isEmpty)
        await store.deleteStore()
    }

    @Test func missingModelAndCrossVersionVectorsPreserveLexicalSearch() async throws {
        let root = try Self.makeTempDir("content-missing-model")
        defer { try? FileManager.default.removeItem(at: root) }
        let scope = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: scope, withIntermediateDirectories: true)
        let notes = scope.appending(path: "notes.txt")
        let clip = scope.appending(path: "clip.txt")
        try Data("Celestial observatory log\n".utf8).write(to: notes)
        try Data("Coastal fog report\n".utf8).write(to: clip)

        let policy = FileSearchPolicy(
            scopes: [scope.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
        let store = try ContentIndexStore(databaseURL: root.appending(path: "ContentIndex/content.sqlite"))
        let coordinator = ContentIndexCoordinator(store: store)

        // Failing provider simulates missing model weights; lexical indexing & search stay intact.
        let missingProvider = ContentEmbeddingProvider(modelRevision: "emb-rev1", preprocessingVersion: 2) { _, _ in
            throw EmbeddingGemmaEngine.WeightError.missingFile(EmbeddingGemmaEngine.textFileName)
        }
        let indexed = await coordinator.indexPass(
            policy: policy, respectThrottle: false, embeddingProvider: missingProvider)
        #expect(indexed.indexedCount == 2)
        #expect(indexed.chunkCount == 2)
        #expect(indexed.vectorCount == 0)
        #expect(await coordinator.search(query: "observatory", policy: policy).map(\.filePath) == [notes.path])

        // Attach incompatible preprocessing versions under the same modelRevision.
        let notesID = try #require(ContentFileIdentity.read(at: notes))
        let clipID = try #require(ContentFileIdentity.read(at: clip))
        try await store.replaceVectors(
            path: notes.path, identity: notesID, rootScope: scope.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            embeddings: [ContentEmbeddingRecord(
                sourceKind: .text, modelRevision: "emb-rev1", preprocessingVersion: 1, vector: [1, 0])])
        try await store.replaceVectors(
            path: clip.path, identity: clipID, rootScope: scope.path,
            policyFingerprint: policy.fingerprint, extractorVersion: ContentExtractor.version,
            embeddings: [ContentEmbeddingRecord(
                sourceKind: .text, modelRevision: "emb-rev1", preprocessingVersion: 2, vector: [0, 1])])

        #expect(try await store.indexedPathsWithVectors(modelRevision: "emb-rev1", preprocessingVersion: 2) == [clip.path])
        #expect(try await !store.hasVectors(path: notes.path, modelRevision: "emb-rev1", preprocessingVersion: 2))
        #expect(try await store.searchVectors(
            queryVector: [1, 0], modelRevision: "emb-rev1", preprocessingVersion: 2,
            policy: policy, minimumScore: 0.5).isEmpty)

        // Invalidating older preprocessingVersion drops only incompatible vectors; FTS chunks survive.
        try await store.invalidateVectors(exceptModelRevision: "emb-rev1", preprocessingVersion: 2)
        let afterPreproc = try await store.stats()
        #expect(afterPreproc.vectorCount == 1)
        #expect(afterPreproc.chunkCount == 2)
        #expect(try await !store.hasVectors(path: notes.path, modelRevision: "emb-rev1", preprocessingVersion: 1))
        #expect(try await store.hasVectors(path: clip.path, modelRevision: "emb-rev1", preprocessingVersion: 2))
        #expect(await coordinator.search(query: "observatory", policy: policy).map(\.filePath) == [notes.path])

        // Invalidating older modelRevision removes remaining vector while keeping lexical search intact.
        try await store.invalidateVectors(exceptModelRevision: "emb-rev2", preprocessingVersion: 2)
        let afterRev = try await store.stats()
        #expect(afterRev.vectorCount == 0)
        #expect(afterRev.chunkCount == 2)
        #expect(await coordinator.search(query: "coastal fog", policy: policy).map(\.filePath) == [clip.path])
        await store.deleteStore()
    }

    @MainActor
    @Test func purgePathRetriesReportsFailureReportsUnavailableAndCancelsOnClear() async throws {
        let root = try Self.makeTempDir("content-purge-retry")
        defer { try? FileManager.default.removeItem(at: root) }
        let docs = root.appending(path: "Docs", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let policy = FileSearchPolicy(
            scopes: [docs.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)

        // Closed store forces all 3 purgePath attempts to fail and set status.lastError.
        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        let store = try ContentIndexStore(databaseURL: dbURL)
        let service = ContentIndexService(
            databaseURL: dbURL, store: store, purgeRetryDelay: .milliseconds(10))
        await store.close()
        service.purgePath(docs.appending(path: "secret.txt").path, isDirectory: false)
        #expect(service.status.lastError == nil)
        try await Task.sleep(for: .milliseconds(120))
        #expect(service.status.lastError?.contains("Couldn’t remove vaulted content from search") == true)

        // clearIndex() cancels in-flight retry tasks so stale failures do not surface afterward.
        let cancelDBURL = root.appending(path: "ContentIndexCancel/content.sqlite")
        let cancelStore = try ContentIndexStore(databaseURL: cancelDBURL)
        let cancelService = ContentIndexService(
            databaseURL: cancelDBURL, store: cancelStore, purgeRetryDelay: .milliseconds(50))
        await cancelStore.close()
        cancelService.purgePath(docs.appending(path: "secret2.txt").path, isDirectory: false)
        cancelService.clearIndex()
        try await Task.sleep(for: .milliseconds(250))
        #expect(cancelService.status.lastError == nil)

        // When coordinator is nil while enabled (invalid DB path), purgePath surfaces unavailable error.
        let badDBDir = root.appending(path: "BadDB", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: badDBDir, withIntermediateDirectories: true)
        let unavailableService = ContentIndexService(databaseURL: badDBDir)
        unavailableService.apply(enabled: true, policy: policy, modelPath: "")
        unavailableService.purgePath(docs.appending(path: "secret3.txt").path, isDirectory: false)
        #expect(unavailableService.status.lastError?.contains("unavailable") == true)
        await store.deleteStore()
        await cancelStore.deleteStore()
    }

    @Test func skipsNoIndexDirectoriesAndMetadataNeverIndexFolders() async throws {
        let root = try Self.makeTempDir("content-noindex")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let docs = root.appending(path: "Docs", directoryHint: .isDirectory)
        let markedDir = docs.appending(path: "PrivateScratch", directoryHint: .isDirectory)
        let markedNested = markedDir.appending(path: "Nested", directoryHint: .isDirectory)
        let noIndexDir = docs.appending(path: "Archive.noindex", directoryHint: .isDirectory)
        try fm.createDirectory(at: markedNested, withIntermediateDirectories: true)
        try fm.createDirectory(at: noIndexDir, withIntermediateDirectories: true)

        let keepFile = docs.appending(path: "keep.txt")
        let markerFile = markedDir.appending(path: ".metadata_never_index")
        let markedFile = markedDir.appending(path: "secret.txt")
        let markedNestedFile = markedNested.appending(path: "nested.txt")
        let noIndexFile = noIndexDir.appending(path: "ignored.txt")
        try Data("alpha searchable".utf8).write(to: keepFile)
        try Data().write(to: markerFile)
        try Data("alpha markedsecret".utf8).write(to: markedFile)
        try Data("alpha nestedsecret".utf8).write(to: markedNestedFile)
        try Data("alpha noindexsecret".utf8).write(to: noIndexFile)

        let policy = FileSearchPolicy(
            scopes: [docs.path], ignorePatterns: [], includesHiddenFiles: true, homeDirectory: root)
        let crawl = try #require(FileIndexCrawler.Crawl(policy: policy).run(workers: 2))
        let crawledNames = Set(crawl.listings.flatMap { listing in
            listing.entries.map { listing.name(of: $0) }
        })
        #expect(crawledNames.contains("keep.txt"))
        #expect(!crawledNames.contains("Archive.noindex"))
        #expect(!crawledNames.contains("ignored.txt"))
        #expect(!crawledNames.contains("secret.txt"))
        #expect(!crawledNames.contains("nested.txt"))

        let dbURL = root.appending(path: "ContentIndex/content.sqlite")
        let store = try ContentIndexStore(databaseURL: dbURL)
        let coordinator = ContentIndexCoordinator(store: store)
        await coordinator.indexPass(policy: policy, respectThrottle: false)
        await coordinator.refreshFolders([markedDir.path, noIndexDir.path], policy: policy, respectThrottle: false)
        let hits = await coordinator.search(query: "alpha", policy: policy)
        #expect(hits.map(\.filePath) == [keepFile.path])
        #expect(await store.isAllowed(path: keepFile.path, policy: policy))
        #expect(await !store.isAllowed(path: markedFile.path, policy: policy))
        #expect(await !store.isAllowed(path: markedNestedFile.path, policy: policy))
        #expect(await !store.isAllowed(path: noIndexFile.path, policy: policy))
        await store.deleteStore()
    }
}
