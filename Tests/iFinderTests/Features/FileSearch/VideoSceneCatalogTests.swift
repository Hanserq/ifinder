import Foundation
import SceneSearch
import Testing

@testable import FileIndexing
@testable import iFinder

@MainActor
@Suite("Launcher scene search")
struct VideoSceneCatalogTests {
    private struct Fixture {
        let scratch: ScratchDirectory
        let index: FileIndex
        let file: FileSearchResult

        init() throws {
            let scratch = try ScratchDirectory("scene-catalog")
            self.scratch = scratch
            let values = try scratch.url.resourceValues(forKeys: [.canonicalPathKey])
            let root = URL(filePath: try #require(values.canonicalPath), directoryHint: .isDirectory)
            let clip = root.appending(path: "trip.mov", directoryHint: .notDirectory)
            try Data("synthetic fixture".utf8).write(to: clip)
            file = FileSearchResult(url: clip, isDirectory: false, homeDirectory: root)
            let policy = FileSearchPolicy(scopes: [root.path], ignorePatterns: FileSearchIgnoreList.defaults,
                includesHiddenFiles: false, homeDirectory: root)
            let (roots, listings) = try #require(FileIndexCrawler.Crawl(policy: policy).run(workers: 1))
            let snapshot = root.appending(path: "index.bin")
            try FileIndexSnapshot.write(listings, roots: roots, eventID: 0,
                fingerprint: policy.fingerprint, to: snapshot)
            index = FileIndex()
            let stored = try #require(FileIndexSnapshot(contentsOf: snapshot))
            index.replace(with: stored, policy: policy)
            try #require(index.containsFile(at: clip.path))
        }

        @MainActor func catalog() -> VideoSceneCatalog {
            VideoSceneCatalog(files: index) { _ in
                [SceneRecord(startMS: 84_000, endMS: 86_000, text: "Boarding in Tokyo",
                    labels: ["train"], sampleMS: 84_500)]
            }
        }
    }

    @Test func oneLauncherQueryFindsTheMomentAndForgetRemovesIt() async throws {
        let fixture = try Fixture()
        let video = fixture.catalog()
        let session = FileSearchSession(index: fixture.index, videos: video)
        try await video.add(fixture.file)
        await session.search("Tokyo")?.value
        let hits = FileSearchQuery.launcherResults("Tokyo", favorites: [], indexed: session.results)
        #expect(hits.map(\.id) == [fixture.file.id])
        #expect(hits.first?.moment?.timestamp == "01:24")
        #expect(hits.first?.moment?.badgeText == "01:24")
        #expect(hits.first?.moment?.source == "Scene match")
        #expect(hits.first?.favoriteKey == fixture.file.favoriteKey)
        await session.search("Tokyo", filter: .images)?.value
        #expect(session.results.isEmpty)
        await session.search("train", filter: .video)?.value
        #expect(session.results.first?.moment?.startMS == 84_500)
        video.forget(fixture.file)
        await session.refresh(clearResults: true).value
        #expect(session.results.isEmpty)
    }

    @Test func rejectsStaleAndOutOfScopeFiles() async throws {
        let fixture = try Fixture()
        let video = fixture.catalog()
        try await video.add(fixture.file)
        try Data("different video".utf8).write(to: fixture.file.url, options: .atomic)
        #expect(await !video.isCurrent(fixture.file))
        #expect(await video.merging([], query: "Tokyo", filter: .all).isEmpty)
        fixture.index.replace(with: nil, policy: nil)
        #expect(!video.allows(fixture.file))
        await #expect(throws: VideoSceneCatalog.Failure.inaccessible) {
            try await video.add(fixture.file)
        }
    }

    @Test func matchingFavoriteKeepsTheSceneWithoutDuplicatingTheFile() {
        let base = FileSearchResult(url: URL(filePath: "/Movies/trip.mov"), isDirectory: false,
            homeDirectory: URL(filePath: "/"))
        var hit = base
        hit.moment = .init(startMS: 3_661_500, excerpt: "Trip")
        let result = FileSearchQuery.launcherResults("trip", favorites: [base], indexed: [hit])
        #expect(result.count == 1)
        #expect(result.first?.moment?.timestamp == "1:01:01")
    }
}
