import Foundation

/// Store integer milliseconds. Rounding every pause or half-second tick to seconds loses short intervals.
struct PomodoroDay: Codable, Equatable, Sendable {
    private var work = 0
    private var rest = 0
    private var paused = 0

    var productivitySeconds: Int { work / 1_000 }
    var breakSeconds: Int { rest / 1_000 }
    var distractionSeconds: Int { paused / 1_000 }

    fileprivate mutating func add(_ milliseconds: Int, kind: TimerKind, running: Bool) {
        if !running {
            paused += milliseconds
        } else if kind.isBreak {
            rest += milliseconds
        } else {
            work += milliseconds
        }
    }

    /// Civil dates remain associated with the day on which they were recorded when time zones change.
    static func key(_ date: Date, calendar: Calendar) -> Int {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return (parts.year ?? 0) * 10_000 + (parts.month ?? 0) * 100 + (parts.day ?? 0)
    }
}

struct PomodoroHistory: Codable, Equatable, Sendable {
    private(set) var days: [Int: PomodoroDay] = [:]

    mutating func record(
        from start: Date, to end: Date, kind: TimerKind, running: Bool, calendar: Calendar
    ) {
        guard kind.isPomodoro,
            start.timeIntervalSinceReferenceDate.isFinite,
            end.timeIntervalSinceReferenceDate.isFinite
        else { return }
        var cursor = start
        while cursor < end {
            guard let interval = calendar.dateInterval(of: .day, for: cursor), interval.end > cursor
            else { break }
            let boundary = min(interval.end, end)
            let milliseconds = Int((boundary.timeIntervalSinceReferenceDate * 1_000).rounded())
                - Int((cursor.timeIntervalSinceReferenceDate * 1_000).rounded())
            if milliseconds > 0 {
                let day = PomodoroDay.key(cursor, calendar: calendar)
                days[day, default: PomodoroDay()].add(milliseconds, kind: kind, running: running)
            }
            cursor = boundary
        }
    }

    func day(on date: Date, calendar: Calendar) -> PomodoroDay {
        days[PomodoroDay.key(date, calendar: calendar)] ?? PomodoroDay()
    }

    /// Past pages end on the last day of the month so even the previous leap day remains reachable.
    static func pageEnd(today: Date, offset: Int, calendar: Calendar) -> Date {
        guard offset < 0, let month = calendar.dateInterval(of: .month, for: today),
            let boundary = calendar.date(byAdding: .year, value: offset, to: month.end),
            let previousDay = calendar.date(byAdding: .day, value: -1, to: boundary)
        else { return today }
        return previousDay
    }

    /// Covers the current month and eleven previous months. The first and last weeks have empty cells.
    static func weeks(endingAt date: Date, calendar: Calendar) -> [[Date?]] {
        guard let month = calendar.dateInterval(of: .month, for: date),
            let start = calendar.date(byAdding: .month, value: -11, to: month.start),
            let firstWeek = calendar.dateInterval(of: .weekOfYear, for: start)
        else { return [] }
        var weeks: [[Date?]] = []
        var cursor = firstWeek.start
        while cursor <= date {
            var week: [Date?] = []
            for _ in 0..<7 {
                week.append(cursor >= start && cursor <= date ? cursor : nil)
                guard let next = calendar.dateInterval(of: .day, for: cursor)?.end, next > cursor
                else { return weeks }
                cursor = next
            }
            weeks.append(week)
        }
        return weeks
    }
}

extension TimerSnapshot {
    /// A paused Pomodoro counts as distraction unless it was explicitly reset to the start of its phase.
    /// Pausing during work or break (including at 0s elapsed) still counts as distraction.
    var shouldCountPausedDistraction: Bool {
        kind.isPomodoro && !isRunning && isResetIdle != true
    }

    mutating func advancePomodoro(at start: Date) {
        let (nextKind, duration, round) = Self.nextPomodoroPhase(from: self)
        kind = nextKind
        pomodoroRound = round
        totalDurationSeconds = duration
        remainingSeconds = duration
        elapsedSeconds = 0
        isRunning = true
        isResetIdle = nil
        startedAt = start
        targetEndDate = start.addingTimeInterval(duration)
    }

    /// Return a title-free checkpoint valid even if the wall clock changes while the app is closed.
    func pomodoroCheckpoint(at timestamp: Date) -> TimerSnapshot {
        var checkpoint = self
        checkpoint.label = nil
        checkpoint.remainingSeconds = effectiveRemaining(at: timestamp)
        checkpoint.elapsedSeconds = max(0, totalDurationSeconds - checkpoint.remainingSeconds)
        checkpoint.targetEndDate = nil
        checkpoint.startedAt = nil
        return checkpoint
    }

    mutating func reanchorPomodoro(at timestamp: Date) {
        guard isRunning else { return }
        startedAt = timestamp
        targetEndDate = timestamp.addingTimeInterval(remainingSeconds)
    }
}

extension Calendar {
    static var pomodoroLocal: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.locale = .autoupdatingCurrent
        calendar.timeZone = .autoupdatingCurrent
        calendar.firstWeekday = Calendar.current.firstWeekday
        return calendar
    }
}

struct PomodoroCue: Identifiable, Equatable, Sendable {
    let id = UUID()
    let isBreak: Bool

    var title: String {
        isBreak ? String(localized: "Take a break") : String(localized: "Welcome back")
    }
}
