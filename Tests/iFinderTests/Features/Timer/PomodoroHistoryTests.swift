import Foundation
import Testing

@testable import iFinder

@Suite("Pomodoro history")
struct PomodoroHistoryTests {
    private static var utc: Calendar {
        var result = Calendar(identifier: .gregorian)
        result.timeZone = .gmt
        return result
    }

    @MainActor
    private final class Fixture {
        let scratch: ScratchDefaults
        var time = Date(timeIntervalSinceReferenceDate: 36_000)
        var uptime: TimeInterval = 100
        var alerts: [String] = []

        init() throws { scratch = try ScratchDefaults("pomodoro") }

        func service(owner: Bool = true) -> TimerService {
            TimerService(
                defaults: scratch.defaults, now: { self.time }, uptime: { self.uptime }, calendar: utc,
                notify: { title, _ in self.alerts.append(title) }, tickInterval: .seconds(1_800), isOwner: owner)
        }

        func advance(_ seconds: TimeInterval) {
            time.addTimeInterval(seconds)
            uptime += seconds
        }
    }

    @Test @MainActor func delayedTicksKeepDeadlinesAndAnnounceOnlyTheLastPhase() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        defer { timer.stop() }
        let config = PomodoroConfig(workMinutes: 1, shortBreakMinutes: 1, longBreakMinutes: 3, roundsBeforeLongBreak: 2)
        timer.setPomodoroDefaults(config)
        timer.startPomodoro()
        fixture.advance(187)
        timer.advanceClockIfNeeded()
        #expect(timer.snapshot?.kind == .pomodoroLongBreak)
        #expect(timer.snapshot?.pomodoroRound == 2)
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 173)
        #expect(timer.phaseCue?.isBreak == true)
        #expect(timer.focusToday.productivitySeconds == 120)
        #expect(timer.focusToday.breakSeconds == 67)
        #expect(fixture.alerts.count == 1)
        let cue = timer.phaseCue
        timer.advanceClockIfNeeded()
        #expect(timer.phaseCue == cue)
        fixture.advance(173 + 360 + 11)
        timer.advanceClockIfNeeded()
        #expect(timer.snapshot?.pomodoroRound == 5)
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 49)
        #expect(timer.phaseCue?.isBreak == false)
        #expect(timer.focusToday.productivitySeconds == 251)
        #expect(timer.focusToday.breakSeconds == 480)
        #expect(fixture.alerts.count == 2)
    }

    @Test @MainActor func skipCreditsElapsedOnlyAndBothKindsOfPauseAreDistraction() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        timer.startPomodoro()
        fixture.advance(5)
        timer.pause()
        fixture.advance(12)
        #expect(timer.focusToday.distractionSeconds == 12)
        timer.skipPhase()
        #expect(timer.snapshot?.kind == .pomodoroShortBreak)
        #expect(timer.snapshot?.isRunning == true)
        fixture.advance(6)
        timer.pause()
        fixture.advance(8)
        timer.resume()
        fixture.advance(10)
        timer.skipPhase()
        #expect(timer.snapshot?.kind == .pomodoroWork)
        #expect(timer.snapshot?.pomodoroRound == 2)
        fixture.advance(3)
        timer.stop()
        fixture.advance(1_000)
        timer.advanceClockIfNeeded()
        #expect(timer.focusToday.productivitySeconds == 8)
        #expect(timer.focusToday.distractionSeconds == 20)
        #expect(timer.focusToday.breakSeconds == 16)
        #expect(fixture.alerts.isEmpty)
        #expect(timer.phaseCue == nil)
        #expect(fixture.service().focusToday == timer.focusToday)
    }

    @Test @MainActor func replacementResetAndOrdinaryTimersCannotInflateHistory() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        timer.startPomodoro()
        for _ in 0..<8 {
            fixture.advance(0.25)
            timer.advanceClockIfNeeded()
        }
        timer.extendActive(by: 60)
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 1558)
        timer.reset()
        fixture.advance(4)
        timer.resume()
        fixture.advance(10)
        timer.startCountdown(seconds: 12)
        fixture.advance(6)
        timer.pause()
        fixture.advance(61)
        timer.startStopwatch()
        fixture.advance(67)
        timer.stop()
        #expect(timer.focusToday.productivitySeconds == 12)
        #expect(timer.focusToday.distractionSeconds == 0)
        #expect(timer.focusToday.breakSeconds == 0)
    }

    @Test @MainActor func shutdownAndSleepAreExcludedDuringWorkAndPause() throws {
        let fixture = try Fixture()
        var timer = fixture.service()
        let firstDay = fixture.time
        timer.startPomodoro(workMinutes: 1, label: "Synthetic private label")
        fixture.advance(9)
        timer.suspendPomodoro()
        fixture.time.addTimeInterval(3_600)
        timer.wakePomodoro()
        fixture.advance(5)
        timer.suspendPomodoro()
        let checkpoint = try #require(fixture.scratch.defaults.data(forKey: TimerService.snapshotKey))
        #expect(!String(decoding: checkpoint, as: UTF8.self).contains("Synthetic"))
        fixture.time.addTimeInterval(5 * 86_400)
        timer = fixture.service()
        #expect(timer.snapshot?.isRunning == true)
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 46)
        #expect(timer.focusDay(on: firstDay).productivitySeconds == 14)
        timer.pause()
        fixture.advance(13)
        timer.suspendPomodoro()
        fixture.time.addTimeInterval(32_000)
        timer = fixture.service()
        #expect(timer.snapshot?.isRunning == false)
        fixture.advance(3)
        timer.resume()
        #expect(timer.focusToday.distractionSeconds == 16)
        #expect(timer.focusToday.productivitySeconds == 0)
        #expect(timer.phaseCue == nil)
        #expect(fixture.alerts.isEmpty)
        timer.stop()
    }

    @Test @MainActor func wallClockChangesDoNotFastForwardOrReverseThePhase() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        timer.startPomodoro(workMinutes: 1)
        fixture.advance(10)
        fixture.time.addTimeInterval(3_600)
        timer.advanceClockIfNeeded()
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 50)
        fixture.advance(5)
        fixture.time.addTimeInterval(-7_200)
        timer.advanceClockIfNeeded()
        #expect(timer.snapshot?.effectiveRemaining(at: fixture.time) == 45)
        timer.stop()
        #expect(timer.focusToday.productivitySeconds == 15)
        #expect(fixture.alerts.isEmpty)
    }

    @Test @MainActor func savedCheckpointIsThrottledAndNeverChangedByNonOwner() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        defer { timer.stop() }
        timer.setPomodoroDefaults(PomodoroConfig(workMinutes: 40, roundsBeforeLongBreak: 3))
        timer.startPomodoro()
        let defaults = fixture.scratch.defaults
        let initial = try #require(defaults.data(forKey: TimerService.historyKey))
        fixture.advance(30)
        timer.advanceClockIfNeeded()
        #expect(timer.focusToday.productivitySeconds == 30)
        #expect(defaults.data(forKey: TimerService.historyKey) == initial)
        fixture.advance(30)
        timer.advanceClockIfNeeded()
        let saved = try #require(defaults.data(forKey: TimerService.historyKey))
        #expect(saved != initial)
        let other = fixture.service(owner: false)
        other.startPomodoro()
        other.pause()
        other.skipPhase()
        other.setPomodoroDefaults(.default)
        other.stop()
        #expect(other.snapshot == nil)
        #expect(defaults.data(forKey: TimerService.historyKey) == saved)
        let restored = fixture.service()
        defer { restored.stop() }
        #expect(restored.pomodoroDefaults.workMinutes == 40)
        #expect(restored.pomodoroDefaults.roundsBeforeLongBreak == 3)
        let remaining = try #require(restored.snapshot?.effectiveRemaining(at: fixture.time))
        #expect(abs(remaining - 39 * 60) < 0.001)
        #expect(restored.focusToday == timer.focusToday)
    }

    @Test @MainActor func phasesAndPausesSplitAtMidnight() throws {
        let fixture = try Fixture()
        fixture.time = Date(timeIntervalSinceReferenceDate: -30)
        let timer = fixture.service()
        timer.startPomodoro(workMinutes: 1)
        fixture.advance(90)
        timer.pause()
        fixture.advance(86_400)
        timer.stop()
        let days = timer.focusHistory.days
        #expect(days[20001231]?.productivitySeconds == 30)
        #expect(days[20010101]?.productivitySeconds == 30)
        #expect(days[20010101]?.breakSeconds == 30)
        #expect(days[20010101]?.distractionSeconds == 86_340)
        #expect(days[20010102]?.distractionSeconds == 60)
    }

    @Test(arguments: [(3, 8, 23), (11, 1, 25)])
    func localCalendarRespectsDST(month: Int, day: Int, hours: Int) throws {
        var calendar = Self.utc
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let local = DateComponents(year: 2026, month: month, day: day)
        let start = try #require(calendar.date(from: local))
        let finish = try #require(calendar.date(byAdding: .day, value: 2, to: start))
        var history = PomodoroHistory()
        history.record(
            from: start.addingTimeInterval(-15), to: finish.addingTimeInterval(5),
            kind: .pomodoroWork, running: true, calendar: calendar)
        #expect(history.days.count == 4)
        #expect(history.day(on: start, calendar: calendar).productivitySeconds == hours * 3_600)
        #expect(history.day(on: finish, calendar: calendar).productivitySeconds == 5)
        #expect(history.days.values.reduce(0) { $0 + $1.productivitySeconds } == (hours + 24) * 3_600 + 20)
    }

    @Test func leapYearGridHasSevenRowsAndCompactDailyRecords() throws {
        let calendar = Self.utc
        let today = try #require(calendar.date(from: DateComponents(year: 2025, month: 12, day: 12)))
        let end = PomodoroHistory.pageEnd(today: today, offset: -1, calendar: calendar)
        let weeks = PomodoroHistory.weeks(endingAt: end, calendar: calendar)
        #expect(weeks.allSatisfy { $0.count == 7 })
        let dates = weeks.flatMap { $0 }.compactMap { $0 }
        #expect(dates.count == 366)
        var history = PomodoroHistory()
        for date in dates {
            let first = date.addingTimeInterval(10_800)
            let second = first.addingTimeInterval(3_600)
            let last = second.addingTimeInterval(900)
            history.record(from: date, to: first, kind: .pomodoroWork, running: true, calendar: calendar)
            history.record(from: first, to: second, kind: .pomodoroShortBreak, running: true, calendar: calendar)
            history.record(from: second, to: last, kind: .pomodoroWork, running: false, calendar: calendar)
        }
        #expect(history.days.count == 366)
        let data = try PropertyListEncoder().encode(history)
        #expect(data.count < 5_000_000)
        #expect(try PropertyListDecoder().decode(PomodoroHistory.self, from: data) == history)
    }

    @Test @MainActor func historyCommandsAndDropGeometryAreAvailableWithoutAnActiveSession() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        for query in ["pomo", "pomodoro", "timer", "pomo history", "timer history"] {
            #expect(timer.entries(for: query).contains { $0.id == "util:timer:history" })
            #expect(timer.entries(for: query, includeTimer: false).isEmpty)
        }
        let geometry = TimerNotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
            safeAreaTop: 0, auxiliaryLeft: nil, auxiliaryRight: nil)
        let frame = geometry.panelFrame(expanded: false, showingCue: true)
        #expect(frame.maxY == geometry.compactFrame.maxY)
        #expect(frame.midX == geometry.compactFrame.midX)
        #expect(frame.height == geometry.compactFrame.height + TimerNotchGeometry.cueHeight)
    }

    @Test @MainActor func subSecondAccumulationSkipFromPausedBreakAndConfigSanitization() throws {
        let fixture = try Fixture()
        let timer = fixture.service()
        defer { timer.stop() }
        var outOfRange = PomodoroConfig.default
        outOfRange.workMinutes = 999
        timer.setPomodoroDefaults(outOfRange)
        let savedConfig = try #require(fixture.scratch.defaults.data(forKey: "timer.focusConfig.v1"))
        #expect(!String(decoding: savedConfig, as: UTF8.self).contains("999"))

        timer.startPomodoro(workMinutes: 1, breakMinutes: 1)
        for _ in 0..<5 {
            fixture.advance(0.4)
            timer.advanceClockIfNeeded()
        }
        #expect(timer.focusToday.productivitySeconds == 2)
        timer.skipPhase()
        #expect(timer.snapshot?.kind == .pomodoroShortBreak)
        #expect(timer.phaseCue?.isBreak == true)
        timer.pause()
        fixture.advance(7)
        timer.skipPhase()
        #expect(timer.snapshot?.kind == .pomodoroWork)
        #expect(timer.snapshot?.pomodoroRound == 2)
        #expect(timer.phaseCue?.isBreak == false)
        #expect(timer.focusToday.productivitySeconds == 2)
        #expect(timer.focusToday.breakSeconds == 0)
        #expect(timer.focusToday.distractionSeconds == 7)

        let legacy = TimerSnapshot(
            kind: .pomodoroWork, label: "Secret", isRunning: true, startedAt: nil,
            targetEndDate: nil, remainingSeconds: 42, elapsedSeconds: 0,
            pomodoroRound: 1, pomodoroConfig: .default, totalDurationSeconds: 0)
        let legacyDefaults = try ScratchDefaults("pomodoro-legacy")
        legacyDefaults.defaults.set(try JSONEncoder().encode(legacy), forKey: TimerService.snapshotKey)
        let restored = TimerService(
            defaults: legacyDefaults.defaults, now: { fixture.time }, uptime: { fixture.uptime },
            calendar: Self.utc, notify: { _, _ in fixture.alerts.append("unexpected") },
            tickInterval: .seconds(1_800), isOwner: true)
        defer { restored.stop() }
        #expect(restored.snapshot?.totalDurationSeconds == 42)
        #expect(restored.snapshot?.label == nil)
        #expect(fixture.alerts.isEmpty)
    }
}
