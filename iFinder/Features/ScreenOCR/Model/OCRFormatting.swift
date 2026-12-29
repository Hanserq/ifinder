import CoreGraphics
import Foundation

/// Strategy for Vision text recognition and spatial layout reconstruction.
enum OCRMode: String, CaseIterable, Sendable {
    case auto
    case code
    case prose

    var label: String {
        switch self {
        case .auto: "Auto"
        case .code: "Code"
        case .prose: "Text"
        }
    }

    var next: OCRMode {
        switch self {
        case .auto: .code
        case .code: .prose
        case .prose: .auto
        }
    }
}

/// One recognized text fragment in Vision normalized bottom-left coordinates (0...1).
/// Higher `minY` values are higher on screen.
struct OCRLineBox: Equatable, Sendable {
    let text: String
    let minX: CGFloat
    let minY: CGFloat
    let width: CGFloat
    let height: CGFloat

    init(text: String, minX: CGFloat, minY: CGFloat, width: CGFloat, height: CGFloat) {
        self.text = text
        self.minX = minX
        self.minY = minY
        self.width = width
        self.height = height
    }

    init(text: String, boundingBox: CGRect) {
        self.text = text
        self.minX = boundingBox.minX
        self.minY = boundingBox.minY
        self.width = boundingBox.width
        self.height = boundingBox.height
    }

    var maxX: CGFloat { minX + width }
    var maxY: CGFloat { minY + height }
    var midY: CGFloat { minY + height * 0.5 }
}

/// Pure, Sendable layout reconstruction and language-agnostic code detection helpers.
enum OCRFormatting {
    struct Reconstruction: Equatable, Sendable {
        let text: String
        let detectedAsCode: Bool
        let lineCount: Int
    }

    // MARK: - Code Detection Patterns

    private nonisolated static let jsonKeyPattern = try! NSRegularExpression(
        pattern: #""[^"\\]*(?:\\.[^"\\]*)*"\s*:"#)
    private nonisolated static let yamlLinePattern = try! NSRegularExpression(
        pattern: #"^[ \t]*(?:-\s+)?[A-Za-z_][A-Za-z0-9_.-]*:\s*(?:\S.*)?$"#,
        options: [.anchorsMatchLines])
    private nonisolated static let htmlTagPairPattern = try! NSRegularExpression(
        pattern: #"<([a-zA-Z][a-zA-Z0-9-]*)(?:\s[^>]*)?>.*</\1>"#)
    private nonisolated static let htmlTagLinePattern = try! NSRegularExpression(
        pattern: #"</?[a-zA-Z][a-zA-Z0-9-]*(?:\s+[^<>]*)?/?>"#)
    private nonisolated static let sqlStartPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:SELECT|INSERT\s+INTO|UPDATE|DELETE\s+FROM|CREATE\s+(?:TABLE|INDEX|VIEW)|ALTER\s+TABLE|DROP\s+TABLE|WITH)\b"#,
        options: [.caseInsensitive, .anchorsMatchLines])
    private nonisolated static let sqlClausePattern = try! NSRegularExpression(
        pattern: #"\b(?:FROM|WHERE|VALUES|JOIN|GROUP\s+BY|ORDER\s+BY|HAVING|LIMIT|INNER\s+JOIN|LEFT\s+JOIN|INTO|TABLE)\b"#,
        options: [.caseInsensitive])
    private nonisolated static let strongKeywordLinePattern = try! NSRegularExpression(
        pattern: #"^\s*(?:func\s+[A-Za-z_]|def\s+[A-Za-z_]|async\s+def\s+[A-Za-z_]|(?:pub\s+)?fn\s+[A-Za-z_]|(?:export\s+)?(?:default\s+)?function\s+[A-Za-z_*]|struct\s+[A-Z_][A-Za-z0-9_]*|enum\s+[A-Z_][A-Za-z0-9_]*|protocol\s+[A-Z_]|interface\s+[A-Z_]|impl(?:\s|<)|package\s+[a-z_][a-z0-9_.]*|#include\s*[<"]|#define\s+[A-Z_]|guard\s+(?:let|var|!|\S)|(?:private|public|internal|fileprivate|protected)\s+(?:static\s+|final\s+|override\s+|class|struct|enum|func|fn|var|let|const|void|int|def)|class\s+[A-Za-z_][A-Za-z0-9_]*\s*[:{<(]|class\s+[A-Za-z_][A-Za-z0-9_]*\s+(?:extends|implements)\b|type\s+[A-Z][A-Za-z0-9_]*\s*(?:=|\{)|(?:let|var|const)\s+(?:mut\s+)?[A-Za-z_][A-Za-z0-9_]*\s*(?::\s*[^=\n]+)?=|import\s+(?:[A-Za-z_][A-Za-z0-9_.]*|\{)|from\s+[A-Za-z_][A-Za-z0-9_.]*\s+import\b|elif\b.*:|console\.[A-Za-z_]+\(|fmt\.[A-Z][A-Za-z0-9_]*\(|System\.out\.|std::[A-Za-z_]+|println!\(|printf\(|use\s+[a-z_][a-z0-9_:]*;|if\s+__name__\s*==)"#)
    private nonisolated static let assignmentLinePattern = try! NSRegularExpression(
        pattern: #"^\s*[A-Za-z_][A-Za-z0-9_.]*\s*=\s*(?:[^=\s].*)$"#)
    private nonisolated static let operatorPattern = try! NSRegularExpression(
        pattern: #"(?:===|!==|==|!=|<=|>=|::|&&|\|\||\?\?|\+=|-=|\*=|/=|\->|=>|\$\(|^\s*\.\.\.)"#)
    private nonisolated static let commentPrefixPattern = try! NSRegularExpression(
        pattern: #"^\s*(?://|/\*|\*/|<!--|--\s)"#)
    private nonisolated static let braceEndingPattern = try! NSRegularExpression(
        pattern: #"(?:\{|\}|\};|\}\);|\],|\},|\(\);?|:\s*)$"#)
    private nonisolated static let braceOnlyPattern = try! NSRegularExpression(
        pattern: #"^\s*[\{\}\[\]\(\);,]+\s*$"#)
    private nonisolated static let shellCommandPattern = try! NSRegularExpression(
        pattern: #"^\s*(?:\$\s+\S|export\s+[A-Za-z_][A-Za-z0-9_]*=|curl\s+-|grep\s+|sed\s+-|awk\s+|git\s+(?:status|diff|commit|push|pull|checkout|switch|clone|log|add|rebase|merge)\b|npm\s+(?:run|install|test|ci)\b|pnpm\s+|yarn\s+|cargo\s+(?:build|run|test|check)\b|swift\s+(?:build|test|run)\b|brew\s+(?:install|update|upgrade|search|list)\b|docker\s+|python3?\s+|chmod\s+|mkdir\s+|echo\s+|cat\s+\S)"#)
    private nonisolated static let shellPipePattern = try! NSRegularExpression(
        pattern: #"(?:\s\|\s|\s&&\s|\|\||2>&1|>/dev/null|\$\{?[A-Za-z_][A-Za-z0-9_]*\}?)"#)
    private nonisolated static let emailOrURLPattern = try! NSRegularExpression(
        pattern: #"(?:https?://\S+|www\.\S+|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,})"#)
    private nonisolated static let camelCasePattern = try! NSRegularExpression(
        pattern: #"\b[a-z][a-z0-9]*[A-Z][A-Za-z0-9]*\b"#)
    private nonisolated static let snakeCasePattern = try! NSRegularExpression(
        pattern: #"\b[a-z][a-z0-9]*_[a-z0-9_]+\b"#)
    private nonisolated static let callPattern = try! NSRegularExpression(
        pattern: #"\b[A-Za-z_][A-Za-z0-9_]*\([^)\n]*\)"#)
    private nonisolated static let proseSentenceEndingPattern = try! NSRegularExpression(
        pattern: #"[a-z]{2,}[.!?](?:\s|$)"#)

    /// Returns `true` when `text` structurally resembles source code, config, markup, SQL, or shell commands.
    nonisolated static func detectCode(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        guard !lines.isEmpty else { return false }

        // Immediate high-precision structural checks.
        if lines[0].trimmingCharacters(in: .whitespaces).hasPrefix("#!") {
            return true
        }
        if isJSONDocument(trimmed) {
            return true
        }
        if isYAMLDocument(lines) {
            return true
        }
        if isSQLQuery(trimmed) {
            return true
        }
        if isHTMLOrXML(lines) {
            return true
        }

        var score: Double = 0
        var hardCodeSignals = 0

        // Multi-level indentation is a strong signal across Python, Swift, YAML, JS, CSS, JSON.
        let indentLevels = Set(lines.map { leadingSpacesCount($0) }.filter { $0 >= 2 })
        if indentLevels.count >= 2 {
            score += 2.5
            hardCodeSignals += 1
        } else if indentLevels.count == 1 && lines.count >= 2 {
            score += 1.5
        }

        var strongKeywordLines = 0
        var semicolonLines = 0
        var arrowLines = 0
        var operatorLines = 0
        var commentLines = 0
        var braceLines = 0
        var returnLines = 0
        var shellLines = 0
        var identifierHits = 0
        var proseSentenceLines = 0
        var hasCodeBraces = false

        for line in lines {
            let trimmedLine = line.trimmingCharacters(in: .whitespaces)
            let sanitized = stripEmailsAndURLs(trimmedLine)

            if matches(strongKeywordLinePattern, in: line) {
                strongKeywordLines += 1
                hardCodeSignals += 1
            }
            if matches(commentPrefixPattern, in: line) {
                commentLines += 1
            }
            if trimmedLine.hasSuffix(";") && trimmedLine.count >= 2 {
                semicolonLines += 1
                hardCodeSignals += 1
            }
            if trimmedLine.contains("=>") || trimmedLine.contains("->") {
                arrowLines += 1
                hardCodeSignals += 1
            }
            if matches(operatorPattern, in: sanitized) {
                operatorLines += 1
            }
            if matches(braceOnlyPattern, in: line) {
                braceLines += 1
                if trimmedLine.contains("{") || trimmedLine.contains("}") {
                    hasCodeBraces = true
                    hardCodeSignals += 1
                }
            } else if matches(braceEndingPattern, in: trimmedLine) {
                if trimmedLine.hasSuffix("{") || trimmedLine.hasSuffix("}")
                    || trimmedLine.hasSuffix("};") || trimmedLine.hasSuffix("});")
                    || trimmedLine.hasSuffix("],") || trimmedLine.hasSuffix("},")
                {
                    braceLines += 1
                    hasCodeBraces = true
                    hardCodeSignals += 1
                } else if trimmedLine.hasSuffix(":") && trimmedLine.count <= 80
                    && !trimmedLine.contains(". ")
                {
                    // Trailing colon like Python `if x:` or `def f():` (counted lightly unless paired).
                    score += 0.4
                }
            }
            if (trimmedLine.contains("{") && trimmedLine.contains("}"))
                && !trimmedLine.hasPrefix("{")
            {
                hasCodeBraces = true
                score += 1.2
            }
            if matches(shellCommandPattern, in: line) {
                shellLines += 1
                hardCodeSignals += 1
            } else if matches(shellPipePattern, in: sanitized) {
                shellLines += 1
            }
            if trimmedLine.hasPrefix("return ") || trimmedLine == "return" {
                returnLines += 1
            }
            if matches(assignmentLinePattern, in: sanitized) {
                score += 1.2
            }
            // CSS declarations such as `font-size: 14px;` already bump semicolonLines.
            identifierHits += countMatches(camelCasePattern, in: sanitized)
            identifierHits += countMatches(snakeCasePattern, in: sanitized)
            identifierHits += min(countMatches(callPattern, in: sanitized), 2)

            if matches(proseSentenceEndingPattern, in: sanitized)
                && !trimmedLine.hasSuffix(";")
                && !trimmedLine.contains("{")
                && !trimmedLine.contains("}")
            {
                proseSentenceLines += 1
            }
        }

        score += min(Double(strongKeywordLines) * 2.4, 6.0)
        score += min(Double(semicolonLines) * 1.8, 4.5)
        score += min(Double(arrowLines) * 2.0, 4.0)
        score += min(Double(operatorLines) * 1.2, 3.6)
        score += min(Double(commentLines) * 1.6, 3.2)
        score += min(Double(braceLines) * 1.5, 4.5)
        score += min(Double(shellLines) * 2.0, 4.0)
        if returnLines > 0 && (hardCodeSignals > 0 || indentLevels.count >= 1) {
            score += min(Double(returnLines) * 1.0, 2.0)
        }
        if hasCodeBraces {
            score += 0.8
        }
        if identifierHits >= 2 {
            score += min(Double(identifierHits) * 0.8, 2.5)
        } else if identifierHits == 1 && hardCodeSignals > 0 {
            score += 0.6
        }

        // Single-line quick cases like `let x = y` or `const f = (a) => a`.
        if lines.count == 1 && strongKeywordLines == 1 && (semicolonLines == 1 || arrowLines == 1 || lines[0].contains("=") || lines[0].contains(":")) {
            return true
        }
        if lines.count == 1 && shellLines == 1 && (lines[0].contains("|") || lines[0].contains("&&") || lines[0].contains(" -") || lines[0].hasPrefix("$ ")) {
            return true
        }

        let proseRatio = Double(proseSentenceLines) / Double(lines.count)
        let threshold: Double = (proseRatio >= 0.5 && hardCodeSignals < 2) ? 5.0 : 3.0
        return score >= threshold
    }

    // MARK: - Spatial Text Reconstruction

    /// Reconstructs visual reading order, spacing, blank lines, and indentation from Vision boxes.
    nonisolated static func reconstructText(from boxes: [OCRLineBox], mode: OCRMode) -> String {
        reconstruct(from: boxes, mode: mode).text
    }

    /// Reconstructs text while also reporting whether code heuristics fired and the non-empty line count.
    nonisolated static func reconstruct(from boxes: [OCRLineBox], mode: OCRMode) -> Reconstruction {
        let cleaned = boxes.compactMap { box -> OCRLineBox? in
            let text = box.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty,
                box.minX.isFinite, box.minY.isFinite, box.width.isFinite, box.height.isFinite,
                box.width >= 0, box.height >= 0
            else { return nil }
            return OCRLineBox(
                text: text, minX: box.minX, minY: box.minY, width: box.width, height: box.height)
        }
        guard !cleaned.isEmpty else {
            return Reconstruction(text: "", detectedAsCode: false, lineCount: 0)
        }

        let positiveHeights = cleaned.map(\.height).filter { $0 > 0 }.sorted()
        let medianHeight = median(of: positiveHeights) ?? 0.02
        let rowTolerance = max(medianHeight * 0.55, 0.002)

        // Sort fragments top-to-bottom (higher Vision Y first), then cluster into horizontal lines.
        let verticalSorted = cleaned.sorted {
            if abs($0.midY - $1.midY) > 0.0001 { return $0.midY > $1.midY }
            return $0.minX < $1.minX
        }

        struct Row {
            var boxes: [OCRLineBox]
            var meanMidY: CGFloat
            var minY: CGFloat
            var maxY: CGFloat
        }

        var rows: [Row] = []
        for box in verticalSorted {
            if let lastIndex = rows.indices.last,
                abs(box.midY - rows[lastIndex].meanMidY) <= rowTolerance
            {
                let count = CGFloat(rows[lastIndex].boxes.count)
                rows[lastIndex].meanMidY = (rows[lastIndex].meanMidY * count + box.midY) / (count + 1)
                rows[lastIndex].minY = min(rows[lastIndex].minY, box.minY)
                rows[lastIndex].maxY = max(rows[lastIndex].maxY, box.maxY)
                rows[lastIndex].boxes.append(box)
            } else {
                rows.append(Row(boxes: [box], meanMidY: box.midY, minY: box.minY, maxY: box.maxY))
            }
        }

        rows.sort { $0.meanMidY > $1.meanMidY }
        for index in rows.indices {
            rows[index].boxes.sort {
                if abs($0.minX - $1.minX) > 0.0001 { return $0.minX < $1.minX }
                return $0.maxX < $1.maxX
            }
        }

        let charWidth = estimateCharWidth(from: cleaned, medianHeight: medianHeight)

        let rawLines: [String] = rows.map { row in
            var line = row.boxes[0].text
            for index in 1..<row.boxes.count {
                let previous = row.boxes[index - 1]
                let current = row.boxes[index]
                let gap = current.minX - previous.maxX
                if gap > charWidth * 2.2 {
                    let spaces = max(2, min(Int((gap / charWidth).rounded()), 24))
                    line.append(String(repeating: " ", count: spaces))
                } else {
                    line.append(" ")
                }
                line.append(current.text)
            }
            return line
        }

        let detectedAsCode: Bool
        let preserveIndent: Bool
        switch mode {
        case .code:
            detectedAsCode = true
            preserveIndent = true
        case .prose:
            detectedAsCode = false
            preserveIndent = false
        case .auto:
            let unindented = rawLines.joined(separator: "\n")
            detectedAsCode = detectCode(unindented)
            preserveIndent = detectedAsCode
        }

        let baseMinX = rows.map { $0.boxes[0].minX }.min() ?? 0
        let blankLineGapThreshold = medianHeight * 1.2

        var outputLines: [String] = []
        outputLines.reserveCapacity(rows.count)
        for index in rows.indices {
            if index > 0 {
                let edgeGap = rows[index - 1].minY - rows[index].maxY
                if edgeGap > blankLineGapThreshold {
                    outputLines.append("")
                }
            }
            if preserveIndent {
                let offset = max(0, rows[index].boxes[0].minX - baseMinX)
                let rawSpaces = offset / charWidth
                let indentCount = rawSpaces < 0.6 ? 0 : min(Int(rawSpaces.rounded()), 64)
                outputLines.append(String(repeating: " ", count: indentCount) + rawLines[index])
            } else {
                outputLines.append(rawLines[index])
            }
        }

        return Reconstruction(
            text: outputLines.joined(separator: "\n"),
            detectedAsCode: detectedAsCode,
            lineCount: rows.count)
    }

    // MARK: - Private Helpers

    private nonisolated static func isJSONDocument(_ text: String) -> Bool {
        guard (text.hasPrefix("{") && text.hasSuffix("}"))
            || (text.hasPrefix("[") && text.hasSuffix("]"))
        else { return false }
        if text.hasPrefix("{") && matches(jsonKeyPattern, in: text) {
            return true
        }
        if let data = text.data(using: .utf8),
            (try? JSONSerialization.jsonObject(with: data, options: [])) != nil
        {
            return true
        }
        return false
    }

    private nonisolated static func isYAMLDocument(_ lines: [String]) -> Bool {
        guard lines.count >= 2 else { return false }
        var yamlLikeLines = 0
        var hasIndentedChild = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") || trimmed == "---" { continue }
            if matches(yamlLinePattern, in: line) {
                yamlLikeLines += 1
                if leadingSpacesCount(line) >= 2 { hasIndentedChild = true }
            } else if trimmed.hasPrefix("- ") && leadingSpacesCount(line) >= 2 {
                yamlLikeLines += 1
                hasIndentedChild = true
            }
        }
        let ratio = Double(yamlLikeLines) / Double(lines.count)
        return (hasIndentedChild && yamlLikeLines >= 2 && ratio >= 0.6)
            || (yamlLikeLines >= 3 && ratio >= 0.8 && !lines.contains { $0.contains(". ") })
    }

    private nonisolated static func isSQLQuery(_ text: String) -> Bool {
        matches(sqlStartPattern, in: text) && matches(sqlClausePattern, in: text)
    }

    private nonisolated static func isHTMLOrXML(_ lines: [String]) -> Bool {
        var tagLines = 0
        for line in lines {
            if matches(htmlTagPairPattern, in: line) {
                return true
            }
            if matches(htmlTagLinePattern, in: line) {
                tagLines += 1
            }
        }
        return tagLines >= 2
    }

    private nonisolated static func estimateCharWidth(
        from boxes: [OCRLineBox], medianHeight: CGFloat
    ) -> CGFloat {
        let ratios = boxes.compactMap { box -> CGFloat? in
            let count = box.text.count
            guard count >= 2, box.width > 0 else { return nil }
            return box.width / CGFloat(count)
        }.sorted()
        let raw = median(of: ratios) ?? (medianHeight * 0.55)
        let lowerBound = max(medianHeight * 0.25, 0.001)
        let upperBound = max(medianHeight * 0.9, lowerBound)
        return min(max(raw, lowerBound), upperBound)
    }

    private nonisolated static func median(of sortedValues: [CGFloat]) -> CGFloat? {
        guard !sortedValues.isEmpty else { return nil }
        let mid = sortedValues.count / 2
        if sortedValues.count.isMultiple(of: 2) {
            return (sortedValues[mid - 1] + sortedValues[mid]) * 0.5
        }
        return sortedValues[mid]
    }

    private nonisolated static func leadingSpacesCount(_ line: String) -> Int {
        var count = 0
        for character in line {
            if character == " " {
                count += 1
            } else if character == "\t" {
                count += 4
            } else {
                break
            }
        }
        return count
    }

    private nonisolated static func stripEmailsAndURLs(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return emailOrURLPattern.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: " ")
    }

    private nonisolated static func matches(_ regex: NSRegularExpression, in text: String) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private nonisolated static func countMatches(_ regex: NSRegularExpression, in text: String) -> Int {
        let range = NSRange(text.startIndex..., in: text)
        return regex.numberOfMatches(in: text, options: [], range: range)
    }
}
