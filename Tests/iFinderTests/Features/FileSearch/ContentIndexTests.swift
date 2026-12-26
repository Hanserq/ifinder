import CoreGraphics
import CoreText
import Foundation
import Testing

@testable import FileIndexing

@Suite("Persistent content index")
struct ContentIndexTests {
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

    @Test func coordinatorIndexesTextCodeAndPDFRespectsPauseAndResumesWithoutDuplicates() async throws {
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
        #expect(stats1.indexedCount == 3)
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
        #expect(codeHits.first?.fileName == "route.swift")
        #expect(codeHits.first?.sourceKind == .code)
        #expect(codeHits.first?.location.lineNumber == 1)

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
}
