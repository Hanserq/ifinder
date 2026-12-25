import Foundation

enum SceneRanker {
    private struct MatchedSegment {
        let startMS: Int64
        let endMS: Int64
        let score: Double
        let excerpt: String
    }

    static func search(
        _ query: String,
        in records: [SceneRecord],
        limit: Int,
        configuration: SceneEngineConfiguration,
        embedder: (any SceneEmbeddingModel)?
    ) async throws -> [SceneHit] {
        try Task.checkCancellation()

        guard limit > 0, !records.isEmpty else {
            return []
        }

        let queryTokens = tokenize(query)
        guard !queryTokens.isEmpty else {
            return []
        }

        let uniqueQueryTokens = uniquePreservingOrder(queryTokens)

        let queryVector: [Float]?
        if let embedder {
            let candidate = try await embedder.embed(text: query)
            queryVector = isValidVector(candidate) ? candidate : nil
        } else {
            queryVector = nil
        }

        var matched: [MatchedSegment] = []
        matched.reserveCapacity(min(records.count, 32))

        for record in records {
            try Task.checkCancellation()

            guard record.startMS >= 0, record.endMS > record.startMS else {
                continue
            }

            let textTokens = tokenize(record.text)
            let labelTokenLists = record.labels.map(tokenize)
            let flatLabelTokens = labelTokenLists.flatMap { $0 }

            let lexicalScore = computeLexicalScore(
                queryTokens: queryTokens,
                uniqueQueryTokens: uniqueQueryTokens,
                textTokens: textTokens,
                labelTokenLists: labelTokenLists,
                flatLabelTokens: flatLabelTokens
            )

            let semanticScore: Double?
            if let embedder, let queryVector {
                let recordSummary = serializedSummary(for: record)
                if !recordSummary.isEmpty {
                    let recordVector = try await embedder.embed(text: recordSummary)
                    if isValidVector(recordVector), recordVector.count == queryVector.count {
                        semanticScore = normalizedCosineSimilarity(queryVector, recordVector)
                    } else {
                        semanticScore = nil
                    }
                } else {
                    semanticScore = nil
                }
            } else {
                semanticScore = nil
            }

            let combinedScore: Double
            if let semanticScore {
                let w = configuration.embeddingWeight
                let blended = (1.0 - w) * lexicalScore + w * semanticScore
                if lexicalScore > 0 || semanticScore >= configuration.minimumSemanticScore {
                    combinedScore = clampUnit(blended)
                } else {
                    combinedScore = 0
                }
            } else {
                combinedScore = clampUnit(lexicalScore)
            }

            guard combinedScore > 0 else {
                continue
            }

            let excerpt = buildExcerpt(
                for: record,
                uniqueQueryTokens: uniqueQueryTokens,
                maxLength: configuration.maxExcerptLength
            )
            matched.append(
                MatchedSegment(
                    startMS: record.startMS,
                    endMS: record.endMS,
                    score: combinedScore,
                    excerpt: excerpt
                )
            )
        }

        guard !matched.isEmpty else {
            return []
        }

        let merged = mergeAdjacentSegments(matched)
        let sorted = merged.sorted { lhs, rhs in
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            if lhs.startMS != rhs.startMS {
                return lhs.startMS < rhs.startMS
            }
            if lhs.endMS != rhs.endMS {
                return lhs.endMS < rhs.endMS
            }
            return lhs.excerpt < rhs.excerpt
        }

        return sorted.prefix(limit).map {
            SceneHit(
                startMS: $0.startMS,
                endMS: $0.endMS,
                score: $0.score,
                excerpt: $0.excerpt
            )
        }
    }

    /// Merges adjacent or overlapping matching intervals while keeping disjoint moments distinct.
    private static func mergeAdjacentSegments(_ segments: [MatchedSegment]) -> [MatchedSegment] {
        let chronological = segments.sorted { lhs, rhs in
            if lhs.startMS != rhs.startMS {
                return lhs.startMS < rhs.startMS
            }
            if lhs.endMS != rhs.endMS {
                return lhs.endMS < rhs.endMS
            }
            if lhs.score != rhs.score {
                return lhs.score > rhs.score
            }
            return lhs.excerpt < rhs.excerpt
        }

        var merged: [MatchedSegment] = []
        merged.reserveCapacity(chronological.count)

        for segment in chronological {
            if let last = merged.last, segment.startMS <= last.endMS {
                let bestScore: Double
                let bestExcerpt: String
                if segment.score > last.score {
                    bestScore = segment.score
                    bestExcerpt = segment.excerpt
                } else if segment.score == last.score {
                    bestScore = last.score
                    bestExcerpt = last.excerpt <= segment.excerpt ? last.excerpt : segment.excerpt
                } else {
                    bestScore = last.score
                    bestExcerpt = last.excerpt
                }

                merged[merged.count - 1] = MatchedSegment(
                    startMS: last.startMS,
                    endMS: max(last.endMS, segment.endMS),
                    score: bestScore,
                    excerpt: bestExcerpt
                )
            } else {
                merged.append(segment)
            }
        }

        return merged
    }

    private static func computeLexicalScore(
        queryTokens: [String],
        uniqueQueryTokens: [String],
        textTokens: [String],
        labelTokenLists: [[String]],
        flatLabelTokens: [String]
    ) -> Double {
        guard !uniqueQueryTokens.isEmpty else { return 0 }
        let denominator = Double(uniqueQueryTokens.count)

        var textSum = 0.0
        var labelSum = 0.0
        var coverageCount = 0.0

        for queryToken in uniqueQueryTokens {
            let bestText = bestTokenMatch(queryToken, in: textTokens)
            let bestLabel = bestTokenMatch(queryToken, in: flatLabelTokens)
            textSum += bestText
            labelSum += bestLabel
            let bestCombined = max(bestText, bestLabel)
            if bestCombined > 0 {
                coverageCount += bestCombined
            }
        }

        guard coverageCount > 0 else { return 0 }

        let coverage = coverageCount / denominator
        let textScore = textSum / denominator
        let labelScore = labelSum / denominator

        let hasPhraseMatchInText = containsContiguousSubsequence(queryTokens, in: textTokens)
        let hasExactLabelMatch = labelTokenLists.contains { $0 == queryTokens }
        let phraseBonus = (hasPhraseMatchInText || hasExactLabelMatch) ? 1.0 : 0.0

        // Text hits outrank label-only hits; exact phrase matches outrank unordered token hits.
        let score = (0.40 * coverage) + (0.30 * textScore) + (0.15 * labelScore) + (0.15 * phraseBonus)
        return clampUnit(score)
    }

    private static func bestTokenMatch(_ queryToken: String, in candidateTokens: [String]) -> Double {
        guard !candidateTokens.isEmpty else { return 0 }
        var best = 0.0
        for candidate in candidateTokens {
            if candidate == queryToken {
                return 1.0
            }
            if queryToken.count >= 3 && candidate.hasPrefix(queryToken) {
                best = max(best, 0.65)
            }
        }
        return best
    }

    private static func containsContiguousSubsequence(_ needle: [String], in haystack: [String]) -> Bool {
        guard !needle.isEmpty, needle.count <= haystack.count else { return false }
        let limit = haystack.count - needle.count
        for start in 0...limit {
            var matched = true
            for offset in 0..<needle.count where haystack[start + offset] != needle[offset] {
                matched = false
                break
            }
            if matched {
                return true
            }
        }
        return false
    }

    private static func buildExcerpt(
        for record: SceneRecord,
        uniqueQueryTokens: [String],
        maxLength: Int
    ) -> String {
        let lines = record.text
            .components(separatedBy: .newlines)
            .map { collapseWhitespace($0) }
            .filter { !$0.isEmpty }

        if let matchingLine = lines.first(where: { line in
            let tokens = tokenize(line)
            return uniqueQueryTokens.contains { bestTokenMatch($0, in: tokens) > 0 }
        }) {
            return truncate(matchingLine, maxLength: maxLength)
        }

        let matchingLabels = record.labels.filter { label in
            let tokens = tokenize(label)
            return uniqueQueryTokens.contains { bestTokenMatch($0, in: tokens) > 0 }
        }
        if !matchingLabels.isEmpty {
            return truncate("Labels: \(matchingLabels.joined(separator: ", "))", maxLength: maxLength)
        }

        if !lines.isEmpty {
            return truncate(lines.joined(separator: " "), maxLength: maxLength)
        }

        if !record.labels.isEmpty {
            return truncate("Labels: \(record.labels.joined(separator: ", "))", maxLength: maxLength)
        }

        return ""
    }

    private static func serializedSummary(for record: SceneRecord) -> String {
        var parts: [String] = []
        let trimmedText = collapseWhitespace(record.text)
        if !trimmedText.isEmpty {
            parts.append(trimmedText)
        }
        if !record.labels.isEmpty {
            parts.append(record.labels.joined(separator: " "))
        }
        return parts.joined(separator: " ")
    }

    private static func collapseWhitespace(_ string: String) -> String {
        string
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func truncate(_ string: String, maxLength: Int) -> String {
        guard string.count > maxLength else { return string }
        let targetCount = max(1, maxLength - 1)
        let prefix = String(string.prefix(targetCount))
        if let lastSpace = prefix.lastIndex(of: " "), prefix.distance(from: prefix.startIndex, to: lastSpace) > targetCount / 2 {
            return String(prefix[..<lastSpace]) + "…"
        }
        return prefix + "…"
    }

    static func tokenize(_ input: String) -> [String] {
        let folded = input.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var tokens: [String] = []
        var current = ""

        for character in folded {
            if character.isLetter || character.isNumber {
                current.append(character)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty {
            tokens.append(current)
        }
        return tokens
    }

    private static func uniquePreservingOrder(_ tokens: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(tokens.count)
        for token in tokens where seen.insert(token).inserted {
            result.append(token)
        }
        return result
    }

    private static func isValidVector(_ vector: [Float]) -> Bool {
        guard !vector.isEmpty else { return false }
        var sumSquares = 0.0
        for value in vector {
            guard value.isFinite else { return false }
            let d = Double(value)
            sumSquares += d * d
        }
        return sumSquares > 0
    }

    private static func normalizedCosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        var dot = 0.0
        var normA = 0.0
        var normB = 0.0
        for index in 0..<a.count {
            let av = Double(a[index])
            let bv = Double(b[index])
            dot += av * bv
            normA += av * av
            normB += bv * bv
        }
        let denom = (normA.squareRoot() * normB.squareRoot())
        guard denom > 0, denom.isFinite else { return 0 }
        let cosine = dot / denom
        guard cosine.isFinite else { return 0 }
        // Clamp negative cosine similarities to 0 so unrelated vectors do not produce spurious positive scores.
        return clampUnit(cosine)
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(1.0, max(0.0, value))
    }
}
