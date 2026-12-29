import Foundation
import Testing

@testable import FileIndexing
@testable import iFinder

extension FileSearchSuite {
    @Suite("Session", .timeLimit(.minutes(1)))
    @MainActor
    struct FileSearchSessionTests {
        @Test func hiddenRestoreTreesNeverBecomeSearchOrScanRoots() throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            let policy = FileSearchPolicy(
                scopes: [root.path], ignorePatterns: [], includesHiddenFiles: true, homeDirectory: root)
            for name in ["PrivateVault", "ContentIndex", ".ifinder-restore-" + UUID().uuidString] {
                let folder = root.appending(path: name + "/nested")
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let image = folder.appending(path: "private.jpg")
                try Data([1]).write(to: image)
                let direct = FileSearchPolicy(
                    scopes: [folder.path], ignorePatterns: [], includesHiddenFiles: true, homeDirectory: root)
                #expect(direct.roots.isEmpty)
                #expect(!policy.allowsHistory(at: image.path))
                #expect(NSFWContentScanner.discoverMedia(in: folder).isEmpty)
                #expect(name.withCString { policy.ignore.excludes(name: $0, length: name.utf8.count, path: { folder.path }) })
            }
            let ordinary = root.appending(path: "ordinary.jpg")
            try Data([2]).write(to: ordinary)
            let canonical = try #require(ordinary.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            #expect(NSFWContentScanner.discoverMedia(in: root).map(\.url.path) == [canonical])
        }

        @Test func recentFilesRequireCurrentScopeAndNeverPersistExcerpts() throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
            defer { try? fm.removeItem(at: root) }
            let a = root.appending(path: "A")
            let b = root.appending(path: "B")
            try fm.createDirectory(at: a, withIntermediateDirectories: true)
            try fm.createDirectory(at: b, withIntermediateDirectories: true)
            let file = a.appending(path: "note.txt")
            try Data([1]).write(to: file)
            let url = root.appending(path: "recent.json")
            let first = FileSearchPolicy(
                scopes: [a.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
            let next = FileSearchPolicy(
                scopes: [b.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
            let history = FileSearchHistoryStore(storageURL: url)
            history.restrict(to: first)
            var hit = FileSearchResult(url: file, isDirectory: false, homeDirectory: root)
            hit.moment = .init(startMS: 0, excerpt: "never save this", source: "Text", lineNumber: 1)
            history.record(hit)
            #expect(history.recent().count == 1)
            #expect(try !String(contentsOf: url, encoding: .utf8).contains("never save this"))
            let reopened = FileSearchHistoryStore(storageURL: url)
            reopened.restrict(to: first)
            #expect(reopened.recent().first?.id == file.path)
            reopened.restrict(to: next)
            #expect(reopened.recent().isEmpty)
            reopened.restrict(to: first)
            #expect(reopened.recent().isEmpty)
            reopened.record(hit)
            reopened.removePrefix(path: a.path)
            #expect(reopened.recent().isEmpty)
        }

        @Test func exactRootCanPublishBeforeThereIsAnIndexSnapshot() async throws {
            let index = FileIndex()
            let policy = FileSearchPolicy(
                scopes: [], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: URL(filePath: "/"))
            index.replace(with: nil, policy: policy)
            let session = FileSearchSession(index: index)
            let search = try #require(session.search("/"))
            await search.value

            #expect(session.state == .ready)
            #expect(session.results.map(\.id) == ["/"])
        }

        @Test func anAccessChangeWithdrawsVisibleAndCachedRowsBeforeTheRefresh() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            await session.search("")?.value
            try #require(!session.results.isEmpty)
            let refresh = session.refresh(clearResults: true)
            #expect(session.results.isEmpty)
            session.cancel()
            let recent = session.search("")
            #expect(session.results.isEmpty)
            await recent?.value
            await refresh.value
            #expect(session.results.first?.name == "recent 2")
        }

        @Test func aRunningSearchKeepsOnlyTheNewestPendingQuery() async throws {
            let paused = PausedSearch()
            defer { paused.resume() }
            let log = SearchLog(pausing: ["a": paused])
            let session = FileSearchSession(searchOperation: log.search)
            let first = try #require(session.search("a"))
            await paused.waitForStart()
            session.search("an")
            let newest = try #require(session.search("annual"))
            paused.resume()
            await first.value
            await newest.value

            #expect(await log.calls == ["a", "annual"])
            #expect(session.state == .ready)
            #expect(session.results.first?.name == "annual")
        }

        @Test func aSupersedingSearchWaitsForTheWorker() async throws {
            let paused = PausedSearch()
            defer { paused.resume() }
            let log = SearchLog(pausing: ["first": paused])
            let session = FileSearchSession(searchOperation: log.search)
            let first = try #require(session.search("first"))
            await paused.waitForStart()
            let second = try #require(session.search("second"))
            paused.resume()
            await first.value
            await second.value

            #expect(await log.calls == ["first", "second"])
            #expect(await log.maximumActive == 1)
            #expect(session.state == .ready)
            #expect(session.results.first?.name == "second")
        }

        @Test func cancelDropsPendingWorkAndDiscardsTheRunningResult() async throws {
            let paused = PausedSearch()
            defer { paused.resume() }
            let log = SearchLog(pausing: ["running": paused])
            let session = FileSearchSession(searchOperation: log.search)
            let running = try #require(session.search("running"))
            await paused.waitForStart()
            session.search("queued")
            session.cancel()
            paused.resume()
            await running.value

            #expect(await log.calls == ["running"])
            #expect(session.state == .idle)
            #expect(session.results.isEmpty)
        }

        @Test func cancelIsIdempotentAndTheSameQueryCanRunAgain() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            session.cancel()
            #expect(session.state == .idle)
            #expect(session.results.isEmpty)

            let first = try #require(session.search("report"))
            await first.value
            #expect(session.state == .ready)
            #expect(session.results.first?.name == "report")
            session.cancel()
            session.cancel()
            #expect(session.state == .idle)
            #expect(session.results.isEmpty)

            let second = try #require(session.search("report"))
            await second.value
            #expect(session.state == .ready)
            #expect(session.results.first?.name == "report")
            #expect(await log.calls == ["report", "report"])
        }

        @Test func refreshReloadsRecentsAndRerunsTheVisibleQuery() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            await session.refresh().value
            let search = try #require(session.search("report"))
            await search.value
            #expect(session.state == .ready)
            await session.refresh().value
            #expect(session.state == .ready)

            #expect(await log.calls.sorted() == ["", "", "report", "report"])
        }

        @Test func aLateRecentRefreshNeverReplacesANewerOne() async throws {
            let older = PausedSearch()
            defer { older.resume() }
            let log = SearchLog(pausing: ["": older])
            let session = FileSearchSession(searchOperation: log.search)
            let search = try #require(session.search("report"))
            await search.value
            let delayed = session.refresh()
            await older.waitForStart()
            await session.refreshRecent().value
            older.resume()
            await delayed.value

            session.cancel()
            let recents = try #require(session.search(""))
            #expect(session.results.first?.name == "recent 2")
            await recents.value
        }

        @Test func aTypedQueryAndARecentRefreshNeverWaitForEachOther() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            let search = try #require(session.search("report"))
            await search.value
            let rerun = PausedSearch()
            let recents = PausedSearch()
            defer {
                rerun.resume()
                recents.resume()
            }
            await log.pause("report", with: rerun)
            await log.pause("", with: recents)
            let refresh = session.refresh()
            await rerun.waitForStart()
            await recents.waitForStart()
            let typed = try #require(session.search("reports"))
            rerun.resume()
            await typed.value
            #expect(session.results.first?.name == "reports")

            recents.resume()
            await refresh.value
            #expect(session.results.first?.name == "reports")
        }

        @Test func keptRecentsOpenImmediatelyEvenAfterCancel() async throws {
            let paused = PausedSearch()
            defer { paused.resume() }
            let log = SearchLog(pausing: ["report": paused])
            let session = FileSearchSession(searchOperation: log.search)
            await session.refresh().value

            let first = try #require(session.search(""))
            #expect(session.state == .ready)
            #expect(!session.results.isEmpty)
            await first.value
            session.cancel()

            let reopened = try #require(session.search(""))
            #expect(!session.results.isEmpty)
            let typed = try #require(session.search("report"))
            await paused.waitForStart()
            #expect(session.results.first?.name != "report")
            paused.resume()
            await reopened.value
            await typed.value
        }

        @Test func refreshingRecentsLeavesTheOpenResultsAlone() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            let search = try #require(session.search("report"))
            await search.value
            #expect(session.state == .ready)

            await session.refreshRecent().value
            #expect(session.results.first?.name == "report")
            session.cancel()
            let recents = try #require(session.search(""))
            #expect(!session.results.isEmpty)
            await recents.value
        }

        @Test func aBlankQueryRequestsRecentsBeforeTheTypedQuery() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            let blank = try #require(session.search(""))
            await blank.value
            #expect(session.state == .ready)
            let typed = try #require(session.search("report"))
            await typed.value
            #expect(session.state == .ready)
            #expect(session.results.first?.name == "report")
            #expect(await log.calls == ["", "report"])
        }

        @Test func changingOnlyTheFilterRerunsTheQueryOnce() async throws {
            let log = SearchLog()
            let session = FileSearchSession(searchOperation: log.search)
            let all = try #require(session.search("report"))
            await all.value
            #expect(session.state == .ready)
            let images = try #require(session.search("report", filter: .images))
            await images.value
            #expect(session.state == .ready)

            let repeated = session.search("report", filter: .images)
            await repeated?.value
            #expect(await log.calls == ["report", "report [Images]"])
        }

        @Test func wholeFolderPurgePreservesPrefixSharingSibling() async throws {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "ifinder-purge-" + UUID().uuidString, directoryHint: .isDirectory)
            try fm.createDirectory(at: root, withIntermediateDirectories: true)
            let canonical = try #require(root.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath)
            let canonicalRoot = URL(filePath: canonical, directoryHint: .isDirectory)
            defer { try? fm.removeItem(at: root) }

            let foo = root.appending(path: "foo", directoryHint: .isDirectory)
            let sub = foo.appending(path: "sub", directoryHint: .isDirectory)
            let fooBar = root.appending(path: "foo-bar", directoryHint: .isDirectory)
            try fm.createDirectory(at: sub, withIntermediateDirectories: true)
            try fm.createDirectory(at: fooBar, withIntermediateDirectories: true)

            let insideFile = foo.appending(path: "inside.txt")
            let deepFile = sub.appending(path: "deep.txt")
            let siblingFile = fooBar.appending(path: "sibling.txt")
            try Data("sharedterm inside foo".utf8).write(to: insideFile)
            try Data("sharedterm deep in foo".utf8).write(to: deepFile)
            try Data("sharedterm inside foo-bar".utf8).write(to: siblingFile)

            let combined = FileSearchPolicy(
                scopes: [foo.path, fooBar.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
            let onlySibling = FileSearchPolicy(
                scopes: [fooBar.path], ignorePatterns: [], includesHiddenFiles: false, homeDirectory: root)
            #expect(combined.allowsHistory(at: insideFile.path))
            #expect(combined.allowsHistory(at: deepFile.path))
            #expect(combined.allowsHistory(at: siblingFile.path))
            #expect(!onlySibling.allowsHistory(at: foo.path))
            #expect(!onlySibling.allowsHistory(at: insideFile.path))
            #expect(!onlySibling.allowsHistory(at: deepFile.path))
            #expect(onlySibling.allowsHistory(at: siblingFile.path))

            let historyURL = root.appending(path: "recent.json")
            let history = FileSearchHistoryStore(storageURL: historyURL)
            history.restrict(to: combined)
            for file in [foo, insideFile, deepFile, siblingFile] {
                history.record(FileSearchResult(url: file, isDirectory: file == foo, homeDirectory: root))
            }
            history.removePrefix(path: foo.path + "/")
            #expect(history.recent().map(\.id) == [siblingFile.path])
            let reopened = FileSearchHistoryStore(storageURL: historyURL)
            reopened.restrict(to: combined)
            #expect(reopened.recent().map(\.id) == [siblingFile.path])

            let cFoo = canonicalRoot.appending(path: "foo", directoryHint: .isDirectory)
            let cSub = cFoo.appending(path: "sub", directoryHint: .isDirectory)
            let cFooBar = canonicalRoot.appending(path: "foo-bar", directoryHint: .isDirectory)
            let cInside = cFoo.appending(path: "inside.txt")
            let cDeep = cSub.appending(path: "deep.txt")
            let cSibling = cFooBar.appending(path: "sibling.txt")
            let store = try ContentIndexStore(databaseURL: canonicalRoot.appending(path: "ContentIndex/content.sqlite"))
            let insideID = try #require(ContentFileIdentity.read(at: cInside))
            let deepID = try #require(ContentFileIdentity.read(at: cDeep))
            let siblingID = try #require(ContentFileIdentity.read(at: cSibling))
            try await store.replaceChunks(
                path: cInside.path, identity: insideID, rootScope: cFoo.path,
                policyFingerprint: combined.fingerprint, extractorVersion: ContentExtractor.version,
                chunks: [ContentChunk(sourceKind: .text, text: "sharedterm inside foo")])
            try await store.replaceChunks(
                path: cDeep.path, identity: deepID, rootScope: cFoo.path,
                policyFingerprint: combined.fingerprint, extractorVersion: ContentExtractor.version,
                chunks: [ContentChunk(sourceKind: .text, text: "sharedterm deep in foo")])
            try await store.replaceChunks(
                path: cSibling.path, identity: siblingID, rootScope: cFooBar.path,
                policyFingerprint: combined.fingerprint, extractorVersion: ContentExtractor.version,
                chunks: [ContentChunk(sourceKind: .text, text: "sharedterm inside foo-bar")])

            try await store.purgePathPrefix(cFoo.path + "//")
            let stats = try await store.stats()
            #expect(stats.indexedCount == 1)
            #expect(stats.folderBytes[cFoo.path] == nil)
            #expect(stats.folderBytes[cFooBar.path] == siblingID.byteSize)
            #expect(try await store.search(query: "sharedterm", policy: combined).map(\.filePath) == [cSibling.path])
            await store.deleteStore()
        }

        @Test func momentSelectionPreservesDistinctTimestamps() {
            let home = URL(filePath: "/Users/test", directoryHint: .isDirectory)
            var result = FileSearchResult(
                url: home.appending(path: "trip.mp4"), isDirectory: false, homeDirectory: home)
            let m1 = FileSearchResult.Moment(
                startMS: 12_000, excerpt: "station sign", source: ContentSourceKind.videoOCR.displayLabel)
            let m2 = FileSearchResult.Moment(
                startMS: 3_000, excerpt: "ticket gate", source: ContentSourceKind.videoLabel.displayLabel)
            let m3 = FileSearchResult.Moment(
                startMS: 45_000, excerpt: "platform edge", source: ContentSourceKind.videoSemantic.displayLabel)
            result.moment = m1
            result.additionalMoments = [m2, m3]

            let picked = result.selecting(m3)
            #expect(picked.moment == m3)
            #expect(picked.additionalMoments == [m2, m1])
            #expect(picked.id == result.id)
            #expect(result.moment == m1)

            let repicked = picked.selecting(m2)
            #expect(repicked.moment == m2)
            #expect(repicked.additionalMoments == [m1, m3])

            var pdfResult = FileSearchResult(
                url: home.appending(path: "handbook.pdf"), isDirectory: false, homeDirectory: home)
            let p2 = FileSearchResult.Moment(startMS: 0, excerpt: "intro", source: "PDF", pageNumber: 2)
            let p5 = FileSearchResult.Moment(startMS: 0, excerpt: "summary", source: "PDF", pageNumber: 5)
            pdfResult.moment = p2
            pdfResult.additionalMoments = [p5]
            let pickedP5 = pdfResult.selecting(p5)
            #expect(pickedP5.moment == p5)
            #expect(pickedP5.additionalMoments == [p2])

            #expect(m2.timestamp == "00:03")
            #expect(m1.timestamp == "00:12")
            #expect(m3.timestamp == "00:45")
            #expect(FileSearchResult.Moment(startMS: 3_661_000, excerpt: "hour").timestamp == "1:01:01")
            #expect(FileSearchResult.Moment(startMS: -500, excerpt: "clamped").startMS == 0)
        }

        private actor SearchLog {
            private var pauses: [String: PausedSearch]
            private var active = 0
            private(set) var calls: [String] = []
            private(set) var maximumActive = 0

            init(pausing pauses: [String: PausedSearch] = [:]) {
                self.pauses = pauses
            }

            func pause(_ query: String, with pause: PausedSearch) {
                pauses[query] = pause
            }

            func search(_ query: String, _ filter: FileSearchFilter) async -> [FileSearchResult] {
                active += 1
                defer { active -= 1 }
                maximumActive = max(maximumActive, active)
                calls.append(filter == .all ? query : "\(query) [\(filter.title)]")
                let name = query.isEmpty ? "recent \(calls.count(where: \.isEmpty))" : query
                if let pause = pauses.removeValue(forKey: query) {
                    await pause.suspend()
                }
                let home = URL(filePath: "/Users/test")
                return [
                    FileSearchResult(url: home.appending(path: name), isDirectory: false, homeDirectory: home)
                ]
            }
        }

        private struct PausedSearch: Sendable {
            private let started = AsyncStream<Void>.makeStream()
            private let released = AsyncStream<Void>.makeStream()

            func waitForStart() async {
                var iterator = started.stream.makeAsyncIterator()
                _ = await iterator.next()
            }

            func suspend() async {
                started.continuation.yield()
                started.continuation.finish()
                var iterator = released.stream.makeAsyncIterator()
                _ = await iterator.next()
            }

            func resume() {
                released.continuation.finish()
            }
        }
    }
}
