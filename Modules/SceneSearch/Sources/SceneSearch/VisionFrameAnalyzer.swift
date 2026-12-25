import CoreGraphics
import Foundation
import Vision

struct FrameRecognitionOutput: Sendable, Equatable {
    let text: String
    let labels: [String]
}

enum VisionFrameAnalyzer {
    /// Extracts on-screen text and visual classification labels from a single oriented frame.
    /// Does not retain `image` after returning.
    static func analyze(
        image: CGImage,
        configuration: SceneEngineConfiguration
    ) async throws -> FrameRecognitionOutput {
        try Task.checkCancellation()

        let textLines: [String]
        let labels: [String]

        do {
            textLines = try await recognizeText(in: image, configuration: configuration)
            try Task.checkCancellation()
            if configuration.maxLabelsPerFrame > 0 {
                labels = try await classifyImage(in: image, configuration: configuration)
            } else {
                labels = []
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch VisionError.requestCancelled {
            throw CancellationError()
        } catch let error as SceneSearchError {
            throw error
        } catch {
            try Task.checkCancellation()
            throw SceneSearchError.recognitionFailed(String(describing: error))
        }

        return FrameRecognitionOutput(
            text: textLines.joined(separator: "\n"),
            labels: labels
        )
    }

    private static func recognizeText(
        in image: CGImage,
        configuration: SceneEngineConfiguration
    ) async throws -> [String] {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true

        let observations = try await request.perform(on: image)
        try Task.checkCancellation()

        // Sort top-to-bottom (Vision origin is bottom-left), then left-to-right.
        let ordered = observations.sorted { lhs, rhs in
            let ly = lhs.boundingBox.origin.y + lhs.boundingBox.height / 2
            let ry = rhs.boundingBox.origin.y + rhs.boundingBox.height / 2
            if abs(ly - ry) > 0.02 {
                return ly > ry
            }
            return lhs.boundingBox.origin.x < rhs.boundingBox.origin.x
        }

        var seen = Set<String>()
        var lines: [String] = []

        for observation in ordered {
            guard let candidate = observation.topCandidates(1).first else { continue }
            guard candidate.confidence >= configuration.minimumTextConfidence else { continue }
            let trimmed = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let dedupeKey = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            guard seen.insert(dedupeKey).inserted else { continue }
            lines.append(trimmed)
        }

        return lines
    }

    private static func classifyImage(
        in image: CGImage,
        configuration: SceneEngineConfiguration
    ) async throws -> [String] {
        let request = ClassifyImageRequest()
        let observations = try await request.perform(on: image)
        try Task.checkCancellation()

        let filtered = observations
            .filter { $0.confidence >= configuration.minimumLabelConfidence }
            .sorted { lhs, rhs in
                if lhs.confidence != rhs.confidence {
                    return lhs.confidence > rhs.confidence
                }
                return lhs.identifier < rhs.identifier
            }

        var seen = Set<String>()
        var labels: [String] = []
        for observation in filtered {
            let trimmed = observation.identifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            guard seen.insert(key).inserted else { continue }
            labels.append(key)
            if labels.count >= configuration.maxLabelsPerFrame {
                break
            }
        }
        return labels
    }
}
