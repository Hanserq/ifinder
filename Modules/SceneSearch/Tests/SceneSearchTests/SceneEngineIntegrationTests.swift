import CoreGraphics
import Foundation
import Testing
@testable import SceneSearch

@Suite("SceneEngine Integration Tests")
struct SceneEngineIntegrationTests {
    private actor FrameCounter {
        var count = 0
        func increment() { count += 1 }
    }

    private struct CountingEmbeddingModel: SceneEmbeddingModel {
        let counter: FrameCounter

        func embed(text: String) async throws -> [Float] { [] }
        func embed(image: CGImage) async throws -> [Float] {
            await counter.increment()
            return [Float(image.width), Float(image.height)]
        }
    }

    @Test("Finds distinctive title only in scene 2 with measured timestamp error and last partial interval")
    func syntheticMovieSecondSceneTitleAndPartialInterval() async throws {
        let movieURL = try await SyntheticMovieBuilder.writeMovie(
            scenes: [
                SyntheticSceneSpec(durationMS: 2_500, backgroundRGB: (0.10, 0.14, 0.22), title: "NORTHERN PINE"),
                SyntheticSceneSpec(durationMS: 2_000, backgroundRGB: (0.04, 0.30, 0.32), title: "QUARTZ LANTERN"),
                SyntheticSceneSpec(durationMS: 2_000, backgroundRGB: (0.28, 0.16, 0.12), title: "MAPLE BRIDGE")
            ],
            width: 640,
            height: 360,
            fps: 10
        )
        defer { SyntheticMovieBuilder.cleanup(movieURL) }

        let engine = SceneEngine()
        let result = try await engine.indexDetailed(video: movieURL)

        #expect(result.sampling.durationMS == 6_500)
        #expect(result.sampling.effectiveSampleIntervalMS == 1_000)
        #expect(!result.sampling.wasBoundedByMaxSamples)
        #expect(result.records.count == 7)

        // Verify contiguous end-exclusive intervals within duration, including final partial [6000, 6500).
        for (index, record) in result.records.enumerated() {
            #expect(record.startMS >= 0)
            #expect(record.endMS > record.startMS)
            #expect(record.endMS <= result.sampling.durationMS)
            if index > 0 {
                #expect(record.startMS == result.records[index - 1].endMS)
            }
        }
        #expect(result.records.last?.startMS == 6_000)
        #expect(result.records.last?.endMS == 6_500)

        let hits = try await engine.search("QUARTZ LANTERN", in: result.records, limit: 5)
        #expect(!hits.isEmpty)

        let topHit = try #require(hits.first)
        // Scene 2 spans [2500, 4500). Top hit should sit inside/overlap scene 2 without drifting into scene 1 or 3.
        let scene2StartMS: Int64 = 2_500
        let scene2EndMS: Int64 = 4_500
        let playback = try #require(result.records.first { $0.startMS == topHit.startMS }?.sampleMS)
        #expect((scene2StartMS..<scene2EndMS).contains(playback))
        print("MEASURED_PLAYBACK_MS=\(playback)")
        let startErrorMS = abs(topHit.startMS - scene2StartMS)
        let endErrorMS = abs(topHit.endMS - scene2EndMS)

        print("MEASURED_SCENE2_HIT startMS=\(topHit.startMS) endMS=\(topHit.endMS) score=\(topHit.score) excerpt=\"\(topHit.excerpt)\"")
        print("MEASURED_TIMESTAMP_ERROR startErrorMS=\(startErrorMS) endErrorMS=\(endErrorMS) maxPresentationOffsetMS=\(result.sampling.maxPresentationOffsetMS) estimatedPrecisionMS=\(result.sampling.estimatedPrecisionMS)")

        #expect(topHit.startMS < scene2EndMS && topHit.endMS > scene2StartMS)
        #expect(startErrorMS <= result.sampling.effectiveSampleIntervalMS)
        #expect(endErrorMS <= result.sampling.effectiveSampleIntervalMS)
        #expect((0.0...1.0).contains(topHit.score))
        #expect(hits.count == 1)

        // Absent query returns empty results.
        let missingHits = try await engine.search("VOLCANO ORCHARD", in: result.records, limit: 5)
        #expect(missingHits.isEmpty)
    }

    @Test("Applies preferredTrackTransform for rotated video orientation")
    func orientedRotatedVideo() async throws {
        // Raw buffer is 360x640 with text pre-rotated +90 deg in CGContext;
        // track transform rotates +90 deg CW in screen coords so display is upright 640x360.
        let movieURL = try await SyntheticMovieBuilder.writeMovie(
            scenes: [
                SyntheticSceneSpec(durationMS: 1_500, backgroundRGB: (0.12, 0.16, 0.28), title: "ORBIT BEACON")
            ],
            width: 360,
            height: 640,
            fps: 10,
            trackTransform: CGAffineTransform(rotationAngle: .pi / 2),
            prerotateQuarterTurnsCCWInBuffer: 1
        )
        defer { SyntheticMovieBuilder.cleanup(movieURL) }

        let engine = SceneEngine()
        let records = try await engine.index(video: movieURL)
        let hits = try await engine.search("ORBIT BEACON", in: records, limit: 5)

        print("MEASURED_ROTATED_RECORDS \(records.map { "[\($0.startMS),\($0.endMS)):\($0.text)" })")
        #expect(!hits.isEmpty)
    }

    @Test("Visual embedding seam runs transiently per sampled frame")
    func visualEmbeddingHookInvokedPerFrame() async throws {
        let movieURL = try await SyntheticMovieBuilder.writeMovie(
            scenes: [
                SyntheticSceneSpec(durationMS: 2_200, backgroundRGB: (0.10, 0.20, 0.30), title: "SIGNAL TEST")
            ],
            width: 320,
            height: 180,
            fps: 10
        )
        defer { SyntheticMovieBuilder.cleanup(movieURL) }

        let counter = FrameCounter()
        let engine = SceneEngine(
            configuration: SceneEngineConfiguration(sampleIntervalMS: 1_000),
            embedder: CountingEmbeddingModel(counter: counter)
        )
        let result = try await engine.indexDetailed(video: movieURL)
        let seenFrames = await counter.count

        #expect(result.records.count == 3)
        #expect(result.embeddings.count == 3)
        #expect(seenFrames == 3)
    }

    @Test("Rejects non-file URLs")
    func rejectsNonFileURL() async {
        let engine = SceneEngine()
        let remoteURL = URL(string: "https://example.com/sample.mp4")!

        do {
            _ = try await engine.index(video: remoteURL)
            Issue.record("Expected nonFileURL error for https URL")
        } catch let error as SceneSearchError {
            if case .nonFileURL = error {
                return
            }
            Issue.record("Unexpected SceneSearchError: \(error)")
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Rejects playlist extensions and disguised playlist content")
    func rejectsPlaylists() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SceneSearchPlaylistTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let m3u8URL = dir.appendingPathComponent("stream.m3u8")
        try Data("#EXTM3U\nhttps://example.com/seg1.ts\n".utf8).write(to: m3u8URL)

        let disguisedURL = dir.appendingPathComponent("disguised.mp4")
        try Data("#EXTM3U\n#EXTINF:10,\nhttps://example.com/seg1.ts\n".utf8).write(to: disguisedURL)

        let engine = SceneEngine()
        for url in [m3u8URL, disguisedURL] {
            do {
                _ = try await engine.index(video: url)
                Issue.record("Expected playlistNotSupported for \(url.lastPathComponent)")
            } catch let error as SceneSearchError {
                if case .playlistNotSupported = error {
                    continue
                }
                Issue.record("Unexpected SceneSearchError for \(url.lastPathComponent): \(error)")
            }
        }
    }

    @Test("Rejects corrupt, empty, and missing files")
    func rejectsCorruptEmptyAndMissingFiles() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SceneSearchCorruptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let corruptURL = dir.appendingPathComponent("corrupt.mp4")
        try Data((0..<256).map { UInt8(($0 * 37) & 0xFF) }).write(to: corruptURL)

        let emptyURL = dir.appendingPathComponent("empty.mp4")
        try Data().write(to: emptyURL)

        let missingURL = dir.appendingPathComponent("does-not-exist.mp4")

        let engine = SceneEngine()
        for url in [corruptURL, emptyURL, missingURL] {
            do {
                _ = try await engine.index(video: url)
                Issue.record("Expected unreadableFile error for \(url.lastPathComponent)")
            } catch let error as SceneSearchError {
                if case .unreadableFile = error {
                    continue
                }
                Issue.record("Unexpected SceneSearchError for \(url.lastPathComponent): \(error)")
            }
        }
    }

    @Test("Honors task cancellation before and during indexing")
    func honorsCancellation() async throws {
        let movieURL = try await SyntheticMovieBuilder.writeMovie(
            scenes: [
                SyntheticSceneSpec(durationMS: 6_000, backgroundRGB: (0.10, 0.14, 0.22), title: "CANCEL CHECK")
            ],
            width: 640,
            height: 360,
            fps: 10
        )
        defer { SyntheticMovieBuilder.cleanup(movieURL) }

        // Pre-cancelled task.
        let engine = SceneEngine(configuration: SceneEngineConfiguration(sampleIntervalMS: 100))
        let preCancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await engine.index(video: movieURL)
        }
        do {
            _ = try await preCancelled.value
            Issue.record("Expected CancellationError for pre-cancelled task")
        } catch is CancellationError {
            // Expected.
        }

        // Mid-flight cancellation.
        let task = Task {
            try await engine.index(video: movieURL)
        }
        try await Task.sleep(for: .milliseconds(25))
        task.cancel()

        do {
            _ = try await task.value
            Issue.record("Expected CancellationError for mid-flight cancelled task")
        } catch is CancellationError {
            // Expected.
        }
    }
}
