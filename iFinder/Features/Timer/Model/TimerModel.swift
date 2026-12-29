import Foundation

enum TimerKind: String, Codable, Sendable, CaseIterable {
    case countdown
    case pomodoroWork
    case pomodoroShortBreak
    case pomodoroLongBreak
    case stopwatch

    var isPomodoro: Bool {
        switch self {
        case .pomodoroWork, .pomodoroShortBreak, .pomodoroLongBreak:
            true
        case .countdown, .stopwatch:
            false
        }
    }

    var isBreak: Bool {
        self == .pomodoroShortBreak || self == .pomodoroLongBreak
    }

    var displayName: String {
        switch self {
        case .countdown: String(localized: "Timer")
        case .pomodoroWork: String(localized: "Focus")
        case .pomodoroShortBreak: String(localized: "Short Break")
        case .pomodoroLongBreak: String(localized: "Long Break")
        case .stopwatch: String(localized: "Stopwatch")
        }
    }
}

struct PomodoroConfig: Equatable, Codable, Sendable {
    static let defaultWorkMinutes = 25
    static let defaultShortBreakMinutes = 5
    static let defaultLongBreakMinutes = 15
    static let defaultRoundsBeforeLongBreak = 4
    static let allowedRange = 1...180
    static let `default` = PomodoroConfig()

    var workMinutes: Int
    var shortBreakMinutes: Int
    var longBreakMinutes: Int
    var roundsBeforeLongBreak: Int

    init(
        workMinutes: Int = defaultWorkMinutes,
        shortBreakMinutes: Int = defaultShortBreakMinutes,
        longBreakMinutes: Int = defaultLongBreakMinutes,
        roundsBeforeLongBreak: Int = defaultRoundsBeforeLongBreak
    ) {
        self.workMinutes = Self.clamp(workMinutes)
        self.shortBreakMinutes = Self.clamp(shortBreakMinutes)
        self.longBreakMinutes = Self.clamp(longBreakMinutes)
        self.roundsBeforeLongBreak = Self.clamp(roundsBeforeLongBreak)
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            workMinutes: try container.decodeIfPresent(Int.self, forKey: .workMinutes)
                ?? Self.defaultWorkMinutes,
            shortBreakMinutes: try container.decodeIfPresent(Int.self, forKey: .shortBreakMinutes)
                ?? Self.defaultShortBreakMinutes,
            longBreakMinutes: try container.decodeIfPresent(Int.self, forKey: .longBreakMinutes)
                ?? Self.defaultLongBreakMinutes,
            roundsBeforeLongBreak: try container.decodeIfPresent(
                Int.self, forKey: .roundsBeforeLongBreak)
                ?? Self.defaultRoundsBeforeLongBreak)
    }

    private static func clamp(_ value: Int) -> Int {
        min(allowedRange.upperBound, max(allowedRange.lowerBound, value))
    }
}

enum TimerControl: String, Equatable, Sendable {
    case pause
    case resume
    case reset
    case stop
    case skipPhase
}

enum ParsedTimerCommand: Equatable, Sendable {
    case startCountdown(seconds: TimeInterval, label: String?)
    case startPomodoro(workMinutes: Int?, breakMinutes: Int?, label: String?)
    case startStopwatch(label: String?)
    case control(TimerControl)
    case showMenu
    case focusHistory

    static let maxDurationSeconds: TimeInterval = 86_400

    /// Parses compact Space-triggered shortcuts (`t20m`, `t80m`, `t1h20m`, `p20m5`, `ps`, `sw`).
    /// Deliberately strict so ordinary typing never triggers on Space.
    static func parseSpaceShortcut(_ rawQuery: String) -> ParsedTimerCommand? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace) else { return nil }
        let lower = trimmed.lowercased()

        if lower == "sw" {
            return .startStopwatch(label: nil)
        }
        if lower == "ps" {
            return .control(.stop)
        }
        if lower.hasPrefix("t"), lower.count >= 3 {
            let body = lower[lower.index(after: lower.startIndex)...]
            guard let firstByte = body.utf8.first, isASCIIDigit(firstByte),
                let seconds = parseStrictCompactDuration(body),
                seconds.isFinite, seconds > 0, seconds <= maxDurationSeconds
            else { return nil }
            return .startCountdown(seconds: seconds, label: nil)
        }
        if lower.hasPrefix("p"), lower.count >= 4 {
            let body = lower[lower.index(after: lower.startIndex)...]
            return parseCompactPomodoro(body)
        }
        return nil
    }

    /// Parses explicit timer, pomodoro, and stopwatch queries without hijacking ordinary words.
    static func parse(_ rawQuery: String) -> ParsedTimerCommand? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let shortcut = parseSpaceShortcut(trimmed) {
            return shortcut
        }

        let (keywordLower, rest) = splitFirstToken(trimmed)
        switch keywordLower {
        case "t":
            guard !rest.isEmpty, let (seconds, label) = parseDurationAndLabel(rest) else {
                return nil
            }
            return .startCountdown(seconds: seconds, label: label)

        case "timer":
            if rest.isEmpty { return .showMenu }
            if rest.lowercased() == "history" { return .focusHistory }
            if let control = parseControl(rest) { return .control(control) }
            guard let (seconds, label) = parseDurationAndLabel(rest) else { return nil }
            return .startCountdown(seconds: seconds, label: label)

        case "pomo", "pomodoro":
            if rest.isEmpty { return .showMenu }
            if rest.lowercased() == "history" { return .focusHistory }
            if let control = parseControl(rest) { return .control(control) }
            return parsePomodoroArguments(rest)

        case "sw", "stopwatch":
            if rest.isEmpty { return .showMenu }
            if let control = parseControl(rest) { return .control(control) }
            let label = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            return .startStopwatch(label: label.isEmpty ? nil : label)

        default:
            return nil
        }
    }

    // MARK: - Private Parsing Helpers

    /// Requires explicit units on every component (e.g. `20m`, `80m`, `1h20m`, `1hr30m`, `90s`, `1.5h`).
    private static func parseStrictCompactDuration(_ body: Substring) -> TimeInterval? {
        var cursor = body.startIndex
        var total: TimeInterval = 0
        var count = 0
        while cursor < body.endIndex {
            let start = cursor
            while cursor < body.endIndex, isASCIIDigit(body[cursor].utf8.first ?? 0) {
                cursor = body.index(after: cursor)
            }
            guard cursor > start else { return nil }
            if cursor < body.endIndex, body[cursor] == "." {
                cursor = body.index(after: cursor)
                let fracStart = cursor
                while cursor < body.endIndex, isASCIIDigit(body[cursor].utf8.first ?? 0) {
                    cursor = body.index(after: cursor)
                }
                guard cursor > fracStart else { return nil }
            }
            guard let value = Double(body[start..<cursor]), value.isFinite else { return nil }
            let unitStart = cursor
            let unitEnd = scanASCIIWordEnd(in: body, from: unitStart)
            guard unitEnd > unitStart else { return nil }
            let unit = String(body[unitStart..<unitEnd])
            guard let multiplier = unitMultiplier(unit) else { return nil }
            total += value * multiplier
            cursor = unitEnd
            count += 1
        }
        return count > 0 ? total : nil
    }

    /// Parses compact Pomodoro shortcuts: `20m5`, `20m5m`, `25m5`, `50m10`, `20/5`, `20m`.
    private static func parseCompactPomodoro(_ body: Substring) -> ParsedTimerCommand? {
        guard let firstByte = body.utf8.first, isASCIIDigit(firstByte) else { return nil }
        if body.contains("/") {
            let parts = body.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2,
                let work = parseBoundedMinutes(parts[0]),
                let breakMins = parseBoundedMinutes(parts[1])
            else { return nil }
            return .startPomodoro(workMinutes: work, breakMinutes: breakMins, label: nil)
        }
        var cursor = body.startIndex
        while cursor < body.endIndex, isASCIIDigit(body[cursor].utf8.first ?? 0) {
            cursor = body.index(after: cursor)
        }
        guard cursor > body.startIndex, let work = parseBoundedMinutes(body[..<cursor]) else {
            return nil
        }
        let unitStart = cursor
        let unitEnd = scanASCIIWordEnd(in: body, from: unitStart)
        let unit = String(body[unitStart..<unitEnd])
        guard unitMultiplier(unit) == 60 else { return nil }
        if unitEnd == body.endIndex {
            return .startPomodoro(workMinutes: work, breakMinutes: nil, label: nil)
        }
        let breakSlice = body[unitEnd...]
        var breakCursor = breakSlice.startIndex
        while breakCursor < breakSlice.endIndex, isASCIIDigit(breakSlice[breakCursor].utf8.first ?? 0) {
            breakCursor = breakSlice.index(after: breakCursor)
        }
        guard breakCursor > breakSlice.startIndex,
            let breakMins = parseBoundedMinutes(breakSlice[..<breakCursor])
        else { return nil }
        let trailing = breakSlice[breakCursor...]
        if trailing.isEmpty || unitMultiplier(String(trailing)) == 60 {
            return .startPomodoro(workMinutes: work, breakMinutes: breakMins, label: nil)
        }
        return nil
    }

    private static func splitFirstToken(_ input: String) -> (keywordLower: String, rest: Substring) {
        guard let whitespaceIndex = input.firstIndex(where: \.isWhitespace) else {
            return (input.lowercased(), "")
        }
        let keyword = input[..<whitespaceIndex].lowercased()
        let rest = input[whitespaceIndex...].drop(while: \.isWhitespace)
        return (keyword, rest)
    }

    private static func parseControl(_ rest: Substring) -> TimerControl? {
        switch rest.lowercased() {
        case "pause": .pause
        case "resume", "unpause", "continue": .resume
        case "reset", "restart": .reset
        case "stop", "cancel", "clear": .stop
        case "skip", "next": .skipPhase
        default: nil
        }
    }

    private static func parsePomodoroArguments(_ rest: Substring) -> ParsedTimerCommand? {
        let (head, tail) = splitFirstToken(String(rest))
        let label = tail.isEmpty ? nil : String(tail)

        if head.contains("/") {
            let parts = head.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2,
                let work = parseBoundedMinutes(parts[0]),
                let breakMinutes = parseBoundedMinutes(parts[1])
            else { return nil }
            return .startPomodoro(workMinutes: work, breakMinutes: breakMinutes, label: label)
        }

        if let firstByte = head.utf8.first, isASCIIDigit(firstByte) {
            guard let (work, remainder) = scanNumberAndUnit(head[...], requireMinuteUnit: true),
                remainder.isEmpty,
                let roundedWork = exactBoundedMinutes(work)
            else { return nil }
            return .startPomodoro(workMinutes: roundedWork, breakMinutes: nil, label: label)
        }

        if head.hasPrefix("-") || head.hasPrefix("+") {
            return nil
        }

        let fullLabel = String(rest).trimmingCharacters(in: .whitespacesAndNewlines)
        return .startPomodoro(
            workMinutes: nil, breakMinutes: nil, label: fullLabel.isEmpty ? nil : fullLabel)
    }

    private static func parseBoundedMinutes(_ text: Substring) -> Int? {
        guard !text.isEmpty, text.utf8.allSatisfy(isASCIIDigit),
            let value = Int(text),
            PomodoroConfig.allowedRange.contains(value)
        else { return nil }
        return value
    }

    private static func exactBoundedMinutes(_ value: Double) -> Int? {
        guard let minutes = Int(exactly: value) else { return nil }
        return PomodoroConfig.allowedRange.contains(minutes) ? minutes : nil
    }

    private static func parseDurationAndLabel(_ raw: Substring) -> (seconds: TimeInterval, label: String?)? {
        var cursor = raw.startIndex
        var totalSeconds: TimeInterval = 0
        var parsedAny = false

        while cursor < raw.endIndex {
            let sawWhitespace = raw[cursor].isWhitespace
            while cursor < raw.endIndex, raw[cursor].isWhitespace {
                cursor = raw.index(after: cursor)
            }
            guard cursor < raw.endIndex else { break }

            guard isASCIIDigit(raw[cursor].utf8.first ?? 0) else {
                break
            }

            if !parsedAny {
                guard let (componentSeconds, nextIndex) = consumeDurationComponent(
                    in: raw, from: cursor, allowBareMinutes: true)
                else { return nil }
                totalSeconds += componentSeconds
                cursor = nextIndex
                parsedAny = true
            } else if sawWhitespace {
                // After whitespace, consume another segment only if it carries an explicit duration unit.
                guard let (componentSeconds, nextIndex) = consumeDurationComponent(
                    in: raw, from: cursor, allowBareMinutes: false)
                else { break }
                totalSeconds += componentSeconds
                cursor = nextIndex
            } else {
                // Compact forms like `1h30m` must carry a valid unit; reject malformed tails like `1h30x`.
                guard let (componentSeconds, nextIndex) = consumeDurationComponent(
                    in: raw, from: cursor, allowBareMinutes: false)
                else { return nil }
                totalSeconds += componentSeconds
                cursor = nextIndex
            }
        }

        guard parsedAny, totalSeconds.isFinite, totalSeconds > 0, totalSeconds <= maxDurationSeconds
        else { return nil }

        let remaining = raw[cursor...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (totalSeconds, remaining.isEmpty ? nil : remaining)
    }

    private static func consumeDurationComponent(
        in text: Substring,
        from start: Substring.Index,
        allowBareMinutes: Bool
    ) -> (seconds: TimeInterval, nextIndex: Substring.Index)? {
        var index = start
        while index < text.endIndex, isASCIIDigit(text[index].utf8.first ?? 0) {
            index = text.index(after: index)
        }
        guard index > start else { return nil }

        if index < text.endIndex, text[index] == "." {
            let dotIndex = index
            index = text.index(after: index)
            let fractionStart = index
            while index < text.endIndex, isASCIIDigit(text[index].utf8.first ?? 0) {
                index = text.index(after: index)
            }
            guard index > fractionStart else {
                // Trailing dot without fractional digits is invalid.
                _ = dotIndex
                return nil
            }
        }

        guard let value = Double(text[start..<index]), value.isFinite else { return nil }

        let afterNumber = index
        // Check unit immediately attached to the number (e.g. `25m`, `1h30m`, `90s`).
        if afterNumber < text.endIndex, isASCIILetter(text[afterNumber].utf8.first ?? 0) {
            let unitEnd = scanASCIIWordEnd(in: text, from: afterNumber)
            let unit = text[afterNumber..<unitEnd].lowercased()
            guard let multiplier = unitMultiplier(unit) else { return nil }
            return (value * multiplier, unitEnd)
        }

        // Check unit separated by horizontal whitespace (e.g. `5 mins`, `1 hour`).
        var unitStart = afterNumber
        while unitStart < text.endIndex, text[unitStart].isWhitespace {
            unitStart = text.index(after: unitStart)
        }
        if unitStart > afterNumber, unitStart < text.endIndex,
            isASCIILetter(text[unitStart].utf8.first ?? 0)
        {
            let unitEnd = scanASCIIWordEnd(in: text, from: unitStart)
            let unit = text[unitStart..<unitEnd].lowercased()
            if let multiplier = unitMultiplier(unit) {
                return (value * multiplier, unitEnd)
            }
        }

        guard allowBareMinutes else { return nil }
        return (value * 60, afterNumber)
    }

    private static func scanNumberAndUnit(
        _ slice: Substring, requireMinuteUnit: Bool
    ) -> (value: Double, remainder: Substring)? {
        var index = slice.startIndex
        while index < slice.endIndex, isASCIIDigit(slice[index].utf8.first ?? 0) {
            index = slice.index(after: index)
        }
        guard index > slice.startIndex, let value = Double(slice[..<index]) else { return nil }
        guard index < slice.endIndex else { return (value, "") }
        let unitEnd = scanASCIIWordEnd(in: slice, from: index)
        let unit = slice[index..<unitEnd].lowercased()
        if requireMinuteUnit {
            guard unitMultiplier(unit) == 60 else { return nil }
        } else {
            guard unitMultiplier(unit) != nil else { return nil }
        }
        return (value, slice[unitEnd...])
    }

    private static func unitMultiplier(_ unit: String) -> TimeInterval? {
        switch unit {
        case "s", "sec", "secs", "second", "seconds": 1
        case "m", "min", "mins", "minute", "minutes": 60
        case "h", "hr", "hrs", "hour", "hours": 3_600
        default: nil
        }
    }

    private static func scanASCIIWordEnd(
        in text: Substring, from start: Substring.Index
    ) -> Substring.Index {
        var index = start
        while index < text.endIndex, isASCIILetter(text[index].utf8.first ?? 0) {
            index = text.index(after: index)
        }
        return index
    }

    private static func isASCIIDigit(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte)
    }

    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
    }
}

struct TimerSnapshot: Codable, Equatable, Sendable {
    static let maxDurationSeconds = ParsedTimerCommand.maxDurationSeconds

    var kind: TimerKind
    var label: String?
    var isRunning: Bool
    var startedAt: Date?
    var targetEndDate: Date?
    var remainingSeconds: TimeInterval
    var elapsedSeconds: TimeInterval
    var pomodoroRound: Int
    var pomodoroConfig: PomodoroConfig
    var totalDurationSeconds: TimeInterval
    /// Optional flag set by `reset()` on a Pomodoro so idle reset state does not count as distraction.
    var isResetIdle: Bool? = nil

    func effectiveRemaining(at now: Date) -> TimeInterval {
        guard kind != .stopwatch else { return 0 }
        if isRunning, let targetEndDate {
            return max(0, targetEndDate.timeIntervalSince(now))
        }
        return max(0, remainingSeconds)
    }

    func effectiveElapsed(at now: Date) -> TimeInterval {
        if kind == .stopwatch {
            guard isRunning, let startedAt else { return max(0, elapsedSeconds) }
            return max(0, elapsedSeconds + now.timeIntervalSince(startedAt))
        }
        return max(0, totalDurationSeconds - effectiveRemaining(at: now))
    }

    /// Formats durations as `"0:05"`, `"24:59"`, or `"1:05:12"`; never returns negative values.
    static func formatDuration(_ seconds: TimeInterval) -> String {
        formatDuration(seconds, roundUp: true, padMinutes: false)
    }

    func menuBarText(at now: Date) -> String? {
        let formatted: String
        if kind == .stopwatch {
            formatted = Self.formatDuration(
                effectiveElapsed(at: now), roundUp: false, padMinutes: true)
        } else {
            formatted = Self.formatDuration(
                effectiveRemaining(at: now), roundUp: true, padMinutes: false)
        }

        guard isRunning else {
            return "⏸ \(formatted)"
        }
        switch kind {
        case .countdown:
            return formatted
        case .pomodoroWork:
            return "🍅 \(formatted)"
        case .pomodoroShortBreak, .pomodoroLongBreak:
            return "☕ \(formatted)"
        case .stopwatch:
            return "⏱ \(formatted)"
        }
    }

    /// Advances Work -> Short Break (or Long Break every `roundsBeforeLongBreak` rounds) -> Work.
    static func nextPomodoroPhase(from snapshot: TimerSnapshot) -> (TimerKind, TimeInterval, Int) {
        let config = PomodoroConfig(
            workMinutes: snapshot.pomodoroConfig.workMinutes,
            shortBreakMinutes: snapshot.pomodoroConfig.shortBreakMinutes,
            longBreakMinutes: snapshot.pomodoroConfig.longBreakMinutes,
            roundsBeforeLongBreak: snapshot.pomodoroConfig.roundsBeforeLongBreak)
        let round = max(1, snapshot.pomodoroRound)
        switch snapshot.kind {
        case .pomodoroWork:
            if round % config.roundsBeforeLongBreak == 0 {
                return (.pomodoroLongBreak, TimeInterval(config.longBreakMinutes * 60), round)
            }
            return (.pomodoroShortBreak, TimeInterval(config.shortBreakMinutes * 60), round)
        case .pomodoroShortBreak, .pomodoroLongBreak:
            return (.pomodoroWork, TimeInterval(config.workMinutes * 60), round == Int.max ? 1 : round + 1)
        case .countdown, .stopwatch:
            return (.pomodoroWork, TimeInterval(config.workMinutes * 60), 1)
        }
    }

    private static func formatDuration(
        _ seconds: TimeInterval, roundUp: Bool, padMinutes: Bool
    ) -> String {
        guard seconds.isFinite, seconds > 0 else {
            return padMinutes ? "00:00" : "0:00"
        }
        // Subtract a tiny epsilon before ceiling so exact floating-point boundaries never tick 1s high.
        let rounded = roundUp ? max(0, ceil(seconds - 1e-6)) : max(0, floor(seconds + 1e-6))
        guard let total = Int(exactly: rounded) else { return padMinutes ? "00:00" : "0:00" }
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        if padMinutes {
            return String(format: "%02d:%02d", minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
