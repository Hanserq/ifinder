import CoreGraphics
import Foundation
import Testing
@testable import SceneSearch

@Suite("Deterministic Scene Ranking and Seam Tests")
struct SceneRankingTests {
    private struct MockEmbeddingModel: SceneEmbeddingModel {
        let vectorsBySubstring: [(String, [Float])]

        func embed(text: String) async throws -> [Float] {
            let lowered = text.lowercased()
            for (needle, vector) in vectorsBySubstring where lowered.contains(needle) {
                return vector
            }
            return []
        }
    }

    @Test("Blank queries and nonpositive limits return empty results")
    func blankQueriesAndNonpositiveLimits() async throws {
        let engine = SceneEngine()
        let records = [
            SceneRecord(startMS: 0, endMS: 1_000, text: "QUARTZ LANTERN", labels: ["lantern"])
        ]

        #expect(try await engine.search("", in: records, limit: 5).isEmpty)
        #expect(try await engine.search("   \n\t  ", in: records, limit: 5).isEmpty)
        #expect(try await engine.search("...---!!!", in: records, limit: 5).isEmpty)
        #expect(try await engine.search("quartz", in: records, limit: 0).isEmpty)
        #expect(try await engine.search("quartz", in: records, limit: -3).isEmpty)
        #expect(try await engine.search("quartz", in: [], limit: 5).isEmpty)
    }

    @Test("Adjacent duplicates merge while disjoint repeated scenes remain separate")
    func mergesAdjacentAndKeepsDisjoint() async throws {
        let engine = SceneEngine()
        let records = [
            SceneRecord(startMS: 0, endMS: 1_000, text: "HARBOR GATE", labels: ["water"]),
            SceneRecord(startMS: 1_000, endMS: 2_000, text: "HARBOR GATE", labels: ["water"]),
            SceneRecord(startMS: 2_000, endMS: 3_000, text: "PINE FOREST", labels: ["tree"]),
            SceneRecord(startMS: 3_000, endMS: 4_000, text: "HARBOR GATE", labels: ["water"]),
            SceneRecord(startMS: 4_000, endMS: 4_500, text: "HARBOR GATE", labels: ["water"])
        ]

        let hits = try await engine.search("harbor gate", in: records, limit: 10)
        #expect(hits.count == 2)
        #expect(hits[0].startMS == 0)
        #expect(hits[0].endMS == 2_000)
        #expect(hits[1].startMS == 3_000)
        #expect(hits[1].endMS == 4_500)
        #expect(hits.allSatisfy { (0.0...1.0).contains($0.score) })
        #expect(hits[0].score == hits[1].score)
    }

    @Test("Text hits outrank label-only hits and exact phrases outrank unordered matches")
    func rankingWeightingAndPhraseBonus() async throws {
        let engine = SceneEngine()
        let records = [
            SceneRecord(startMS: 0, endMS: 1_000, text: "", labels: ["cobalt", "harbor"]),
            SceneRecord(startMS: 2_000, endMS: 3_000, text: "harbor cobalt", labels: []),
            SceneRecord(startMS: 4_000, endMS: 5_000, text: "COBALT HARBOR", labels: []),
            SceneRecord(startMS: 6_000, endMS: 7_000, text: "cobalt only", labels: [])
        ]

        let hits = try await engine.search("cobalt harbor", in: records, limit: 10)
        #expect(hits.count == 4)
        #expect(hits[0].startMS == 4_000) // Exact phrase in text
        #expect(hits[1].startMS == 2_000) // All tokens in text, reversed order
        #expect(hits[2].startMS == 0)     // All tokens in labels only
        #expect(hits[3].startMS == 6_000) // Partial token match
        #expect(hits[0].score > hits[1].score)
        #expect(hits[1].score > hits[2].score)
        #expect(hits[2].score > hits[3].score)
        #expect(hits.allSatisfy { $0.score >= 0.0 && $0.score <= 1.0 })
    }

    @Test("Ties break deterministically and limit is honored")
    func deterministicTieBreakingAndLimit() async throws {
        let engine = SceneEngine()
        // Provide input intentionally out of order.
        let records = [
            SceneRecord(startMS: 5_000, endMS: 6_000, text: "CEDAR", labels: []),
            SceneRecord(startMS: 1_000, endMS: 2_000, text: "CEDAR", labels: []),
            SceneRecord(startMS: 3_000, endMS: 4_000, text: "CEDAR", labels: [])
        ]

        let allHits = try await engine.search("cedar", in: records, limit: 10)
        #expect(allHits.map(\.startMS) == [1_000, 3_000, 5_000])

        let limited = try await engine.search("cedar", in: records, limit: 2)
        #expect(limited.count == 2)
        #expect(limited.map(\.startMS) == [1_000, 3_000])
    }

    @Test("Sample plan preserves last partial interval and bounds maxSamples")
    func samplePlanLastPartialAndBounded() {
        let exact = FrameSampler.makeSamplePlan(durationMS: 6_500, requestedIntervalMS: 1_000, maxSamples: 100)
        #expect(exact.effectiveSampleIntervalMS == 1_000)
        #expect(!exact.wasBoundedByMaxSamples)
        #expect(exact.buckets.count == 7)
        #expect(exact.buckets.last?.startMS == 6_000)
        #expect(exact.buckets.last?.endMS == 6_500)

        let bounded = FrameSampler.makeSamplePlan(durationMS: 10_000, requestedIntervalMS: 500, maxSamples: 4)
        #expect(bounded.wasBoundedByMaxSamples)
        #expect(bounded.effectiveSampleIntervalMS == 2_500)
        #expect(bounded.buckets.count == 4)
        #expect(bounded.buckets.first?.startMS == 0)
        #expect(bounded.buckets.last?.endMS == 10_000)
    }

    @Test("Injectable embedding model enables semantic matches and handles empty or invalid vectors")
    func embeddingSeam() async throws {
        let embedder = MockEmbeddingModel(vectorsBySubstring: [
            ("ocean vessel", [1.0, 0.0]),
            ("maritime ship", [0.95, 0.312]),
            ("desert dune", [0.0, 1.0]),
            ("nan entry", [.nan, 1.0]),
            ("wrong dim", [1.0, 0.0, 0.0])
        ])
        let engine = SceneEngine(
            configuration: SceneEngineConfiguration(embeddingWeight: 0.5, minimumSemanticScore: 0.6),
            embedder: embedder
        )
        let records = [
            SceneRecord(startMS: 0, endMS: 1_000, text: "desert dune", labels: []),
            SceneRecord(startMS: 2_000, endMS: 3_000, text: "maritime ship", labels: []),
            SceneRecord(startMS: 4_000, endMS: 5_000, text: "unembedded note", labels: []),
            SceneRecord(startMS: 6_000, endMS: 7_000, text: "nan entry", labels: []),
            SceneRecord(startMS: 8_000, endMS: 9_000, text: "wrong dim", labels: [])
        ]

        let hits = try await engine.search("ocean vessel", in: records, limit: 5)
        #expect(hits.count == 1)
        #expect(hits[0].startMS == 2_000)
        #expect(hits[0].score > 0.0 && hits[0].score <= 1.0)
    }

    @Test("SceneRecord encodes and decodes cleanly with Codable")
    func sceneRecordCodableRoundTrip() throws {
        let original = SceneRecord(
            startMS: 1_000,
            endMS: 2_500,
            text: "QUARTZ LANTERN",
            labels: ["sign", "text"]
        )
        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(SceneRecord.self, from: data)
        #expect(decoded == original)
    }

    @Test("Invalid intervals and negative timestamps are skipped during search")
    func invalidIntervalsSkipped() async throws {
        let engine = SceneEngine()
        let records = [
            SceneRecord(startMS: -500, endMS: 500, text: "VALID WORD", labels: []),
            SceneRecord(startMS: 1_000, endMS: 1_000, text: "VALID WORD", labels: []),
            SceneRecord(startMS: 2_000, endMS: 1_500, text: "VALID WORD", labels: []),
            SceneRecord(startMS: 3_000, endMS: 3_750, text: "VALID WORD", labels: [])
        ]

        let hits = try await engine.search("valid word", in: records, limit: 10)
        #expect(hits.count == 1)
        #expect(hits[0].startMS == 3_000)
        #expect(hits[0].endMS == 3_750)
    }
}
