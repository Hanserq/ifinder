import Foundation
import Testing

@testable import iFinder

@Suite("Timer")
struct TimerModelTests {
    // MARK: - Parser (Valid Commands)

    @Test(arguments: [
        ("t 25m", 1_500.0, nil),
        ("t 1h", 3_600.0, nil),
        ("t 1hr", 3_600.0, nil),
        ("t 1hr 30m", 5_400.0, nil),
        ("t 1h30m", 5_400.0, nil),
        ("t 90s", 90.0, nil),
        ("t 1.5h", 5_400.0, nil),
        ("t 25m tea", 1_500.0, "tea"),
        ("t 1hr 15m deep work", 4_500.0, "deep work"),
        ("t 2m30s eggs", 150.0, "eggs"),
        ("t 5", 300.0, nil),
        ("timer 10m", 600.0, nil),
        ("timer 45", 2_700.0, nil),
        ("timer 10", 600.0, nil),
        ("t 2 SECONDS", 2.0, nil),
        ("t 5 mins", 300.0, nil),
        ("t 2 HOURS stretch", 7_200.0, "stretch"),
        ("t 24h", 86_400.0, nil),
        ("t 5 meetings", 300.0, "meetings")
    ] as [(String, TimeInterval, String?)])
    func parsesCountdownDurationsAndLabels(
        _ query: String, _ expectedSeconds: TimeInterval, _ expectedLabel: String?
    ) {
        #expect(
            ParsedTimerCommand.parse(query)
                == .startCountdown(seconds: expectedSeconds, label: expectedLabel))
    }

    @Test(arguments: [
        ("pomo", ParsedTimerCommand.showMenu),
        ("pomodoro", .showMenu),
        ("timer", .showMenu),
        ("stopwatch", .showMenu),
        ("sw", .startStopwatch(label: nil)),
        ("pomo 50/10", .startPomodoro(workMinutes: 50, breakMinutes: 10, label: nil)),
        ("pomo 50/10 focus", .startPomodoro(workMinutes: 50, breakMinutes: 10, label: "focus")),
        ("pomo 25/5 focus", .startPomodoro(workMinutes: 25, breakMinutes: 5, label: "focus")),
        ("pomo 40", .startPomodoro(workMinutes: 40, breakMinutes: nil, label: nil)),
        ("pomo focus", .startPomodoro(workMinutes: nil, breakMinutes: nil, label: "focus")),
        ("sw sprint", .startStopwatch(label: "sprint")),
        ("timer pause", .control(.pause)),
        ("timer resume", .control(.resume)),
        ("timer reset", .control(.reset)),
        ("timer stop", .control(.stop)),
        ("timer skip", .control(.skipPhase)),
        ("TIMER PAUSE", .control(.pause))
    ] as [(String, ParsedTimerCommand)])
    func parsesPomodoroStopwatchMenuAndControls(
        _ query: String, _ expected: ParsedTimerCommand
    ) {
        #expect(ParsedTimerCommand.parse(query) == expected)
    }

    // MARK: - Parser (Rejections)

    @Test(arguments: [
        "",
        "   ",
        "the",
        "test",
        "today",
        "time",
        "table",
        "text",
        "tweet",
        "t",
        "t ",
        "t abc",
        "t 0m",
        "t -5m",
        "t 30h",
        "t 24h1s",
        "t 5meetings",
        "t 1h30x",
        "tr es hello",
        "switch",
        "sweet",
        "swap",
        "timer foo",
        "pomo 0/5",
        "pomo 99999999999999999999",
        "pomodoro 9223372036854775808m",
        "pomo 200/10"
    ])
    func rejectsOrdinaryWordsAndInvalidDurations(_ query: String) {
        #expect(ParsedTimerCommand.parse(query) == nil)
    }

    // MARK: - Formatting & Menu Bar

    @Test(arguments: [
        (1_499.0, "24:59"),
        (5.0, "0:05"),
        (3_912.0, "1:05:12"),
        (0.0, "0:00"),
        (-12.0, "0:00"),
        (0.2, "0:01"),
        (59.4, "1:00"),
        (3_600.0, "1:00:00")
    ] as [(TimeInterval, String)])
    func formatsDurationsCleanly(_ seconds: TimeInterval, _ expected: String) {
        #expect(TimerSnapshot.formatDuration(seconds) == expected)
    }

    @Test func buildsMenuBarTextForEveryKindAndPausedState() {
        let base = Date(timeIntervalSinceReferenceDate: 1_000)

        let countdown = TimerSnapshot(
            kind: .countdown, label: nil, isRunning: true, startedAt: base,
            targetEndDate: base.addingTimeInterval(1_499), remainingSeconds: 1_499,
            elapsedSeconds: 1, pomodoroRound: 0, pomodoroConfig: .default,
            totalDurationSeconds: 1_500)
        #expect(countdown.menuBarText(at: base) == "24:59")

        let work = TimerSnapshot(
            kind: .pomodoroWork, label: "Deep", isRunning: true, startedAt: base,
            targetEndDate: base.addingTimeInterval(1_085), remainingSeconds: 1_085,
            elapsedSeconds: 415, pomodoroRound: 1, pomodoroConfig: .default,
            totalDurationSeconds: 1_500)
        #expect(work.menuBarText(at: base) == "🍅 18:05")

        let shortBreak = TimerSnapshot(
            kind: .pomodoroShortBreak, label: nil, isRunning: true, startedAt: base,
            targetEndDate: base.addingTimeInterval(299), remainingSeconds: 299,
            elapsedSeconds: 1, pomodoroRound: 1, pomodoroConfig: .default,
            totalDurationSeconds: 300)
        #expect(shortBreak.menuBarText(at: base) == "☕ 4:59")

        let stopwatch = TimerSnapshot(
            kind: .stopwatch, label: nil, isRunning: true, startedAt: base,
            targetEndDate: nil, remainingSeconds: 0, elapsedSeconds: 224,
            pomodoroRound: 0, pomodoroConfig: .default, totalDurationSeconds: 0)
        #expect(stopwatch.menuBarText(at: base) == "⏱ 03:44")

        let paused = TimerSnapshot(
            kind: .countdown, label: nil, isRunning: false, startedAt: nil,
            targetEndDate: nil, remainingSeconds: 750, elapsedSeconds: 750,
            pomodoroRound: 0, pomodoroConfig: .default, totalDurationSeconds: 1_500)
        #expect(paused.menuBarText(at: base) == "⏸ 12:30")
    }

    // MARK: - Pomodoro Config & Round Transitions

    @Test func clampsPomodoroConfigToAllowedRange() {
        let clamped = PomodoroConfig(
            workMinutes: 0, shortBreakMinutes: -3, longBreakMinutes: 500,
            roundsBeforeLongBreak: 999)
        #expect(clamped.workMinutes == 1)
        #expect(clamped.shortBreakMinutes == 1)
        #expect(clamped.longBreakMinutes == 180)
        #expect(clamped.roundsBeforeLongBreak == 180)
    }

    @Test func advancesPomodoroThroughShortAndLongBreaks() {
        let config = PomodoroConfig(
            workMinutes: 25, shortBreakMinutes: 5, longBreakMinutes: 15, roundsBeforeLongBreak: 4)
        var snapshot = TimerSnapshot(
            kind: .pomodoroWork, label: "Study", isRunning: true, startedAt: nil,
            targetEndDate: nil, remainingSeconds: 1_500, elapsedSeconds: 0,
            pomodoroRound: 1, pomodoroConfig: config, totalDurationSeconds: 1_500)

        for expectedRound in 1...3 {
            let toBreak = TimerSnapshot.nextPomodoroPhase(from: snapshot)
            #expect(toBreak.0 == .pomodoroShortBreak)
            #expect(toBreak.1 == 300)
            #expect(toBreak.2 == expectedRound)

            snapshot.kind = toBreak.0
            snapshot.pomodoroRound = toBreak.2

            let toWork = TimerSnapshot.nextPomodoroPhase(from: snapshot)
            #expect(toWork.0 == .pomodoroWork)
            #expect(toWork.1 == 1_500)
            #expect(toWork.2 == expectedRound + 1)

            snapshot.kind = toWork.0
            snapshot.pomodoroRound = toWork.2
        }

        // Round 4 transitions to long break, then round 5 work.
        #expect(snapshot.pomodoroRound == 4)
        let toLongBreak = TimerSnapshot.nextPomodoroPhase(from: snapshot)
        #expect(toLongBreak.0 == .pomodoroLongBreak)
        #expect(toLongBreak.1 == 900)
        #expect(toLongBreak.2 == 4)

        snapshot.kind = toLongBreak.0
        snapshot.pomodoroRound = toLongBreak.2
        let toRound5 = TimerSnapshot.nextPomodoroPhase(from: snapshot)
        #expect(toRound5.0 == .pomodoroWork)
        #expect(toRound5.1 == 1_500)
        #expect(toRound5.2 == 5)
    }

    // MARK: - Service Clock Math & Lifecycle

    @MainActor
    @Test func pauseResumeResetAndElapsedMathUseInjectedClock() async throws {
        let scratch = try ScratchDefaults("timer-math")
        var current = Date(timeIntervalSinceReferenceDate: 10_000)
        var alerts: [(String, String)] = []
        var permissionRequests = 0
        let service = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { alerts.append(($0, $1)) },
            requestNotificationPermission: { permissionRequests += 1 },
            tickInterval: .seconds(60))
        defer { service.stop() }

        #expect(permissionRequests == 0)
        service.startCountdown(seconds: 600, label: "Tea")
        await service.permissionTask?.value
        #expect(permissionRequests == 1)
        #expect(service.menuBarSummary == "10:00")

        current = current.addingTimeInterval(120)
        service.advanceClockIfNeeded()
        #expect(service.menuBarSummary == "8:00")

        service.pause()
        current = current.addingTimeInterval(300)
        service.advanceClockIfNeeded()
        #expect(service.snapshot?.isRunning == false)
        #expect(service.snapshot?.effectiveRemaining(at: current) == 480)
        #expect(service.menuBarSummary == "⏸ 8:00")

        service.resume()
        #expect(service.snapshot?.isRunning == true)
        current = current.addingTimeInterval(480)
        service.advanceClockIfNeeded()
        #expect(service.snapshot == nil)
        #expect(alerts.count == 1)
        #expect(alerts.first?.0 == "Tea finished")
    }

    @MainActor
    @Test func stopwatchAccumulatesAcrossPauseResumeAndReset() throws {
        let scratch = try ScratchDefaults("timer-stopwatch")
        var current = Date(timeIntervalSinceReferenceDate: 20_000)
        let service = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { service.stop() }

        service.startStopwatch(label: "Run")
        current = current.addingTimeInterval(45)
        service.pause()
        #expect(service.snapshot?.elapsedSeconds == 45)
        #expect(service.menuBarSummary == "⏸ 00:45")

        current = current.addingTimeInterval(100)
        service.resume()
        current = current.addingTimeInterval(15)
        service.advanceClockIfNeeded()
        #expect(service.menuBarSummary == "⏱ 01:00")

        service.reset()
        #expect(service.snapshot?.isRunning == false)
        #expect(service.snapshot?.elapsedSeconds == 0)
        #expect(service.menuBarSummary == "⏸ 00:00")
    }

    @MainActor
    @Test func persistsAndRestoresRunningAndPausedSnapshots() throws {
        let scratch = try ScratchDefaults("timer-persist")
        var current = Date(timeIntervalSinceReferenceDate: 30_000)
        let first = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { first.stop() }

        first.startCountdown(seconds: 900, label: "Laundry")
        current = current.addingTimeInterval(180)

        let restoredRunning = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { restoredRunning.stop() }
        #expect(restoredRunning.snapshot?.isRunning == true)
        #expect(restoredRunning.snapshot?.label == "Laundry")
        #expect(restoredRunning.snapshot?.effectiveRemaining(at: current) == 720)
        #expect(restoredRunning.menuBarSummary == "12:00")

        restoredRunning.pause()
        current = current.addingTimeInterval(500)
        let restoredPaused = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { restoredPaused.stop() }
        #expect(restoredPaused.snapshot?.isRunning == false)
        #expect(restoredPaused.snapshot?.effectiveRemaining(at: current) == 720)

        // Advance past target end date on relaunch: completes once and clears active snapshot.
        restoredPaused.resume()
        current = current.addingTimeInterval(800)
        var expiredAlerts: [(String, String)] = []
        let restoredExpired = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { expiredAlerts.append(($0, $1)) },
            tickInterval: .seconds(60))
        defer { restoredExpired.stop() }
        #expect(restoredExpired.snapshot == nil)
        #expect(expiredAlerts.count == 1)
    }

    // MARK: - AppEntry Generation

    @MainActor
    @Test func generatesTimerEntriesAndActionTitles() throws {
        let scratch = try ScratchDefaults("timer-entries")
        var current = Date(timeIntervalSinceReferenceDate: 40_000)
        let service = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { service.stop() }

        #expect(service.entries(for: "sw", includeStopwatch: false).isEmpty)
        #expect(service.entries(for: "timer", includeTimer: false).isEmpty)
        #expect(service.entries(for: "stopwatch", includeTimer: false).count == 1)
        #expect(!service.entries(for: "timer", includeStopwatch: false).contains { $0.id.contains("stopwatch") })
        #expect(service.entries(for: "t 0.1s").first?.id == "util:timer:countdown:0.1")
        let countdownEntries = service.entries(for: "t 25m tea")
        #expect(countdownEntries.count == 1)
        #expect(countdownEntries[0].id.hasPrefix("util:timer:countdown:"))
        #expect(countdownEntries[0].name.contains("25:00"))
        #expect(countdownEntries[0].name.contains("tea"))
        #expect(service.actionTitle(for: countdownEntries[0]) == "Start")

        let pomoEntries = service.entries(for: "pomo 50/10 focus")
        #expect(pomoEntries.count == 1)
        #expect(pomoEntries[0].id.hasPrefix("util:timer:pomodoro:50:10"))
        #expect(service.actionTitle(for: pomoEntries[0]) == "Start")

        let inactiveControl = service.entries(for: "timer pause")
        #expect(inactiveControl.count == 1)
        #expect(inactiveControl[0].id == "util:timer:noop")
        #expect(service.actionTitle(for: inactiveControl[0]) == "No Active Timer")

        service.toggleQuickTimer()
        #expect(service.snapshot?.kind == .pomodoroWork)
        let activePause = service.entries(for: "timer pause")
        #expect(activePause.first?.id == "util:timer:control:pause")
        #expect(service.actionTitle(for: activePause[0]) == "Pause")

        let menu = service.entries(for: "timer")
        #expect(menu.first?.id == "util:timer:control:pause")
        #expect(menu.contains { $0.id == "util:timer:control:skipPhase" })
        #expect(menu.contains { $0.id == "util:timer:control:stop" })
        #expect(menu.allSatisfy { $0.id.hasPrefix("util:timer:") })

        current = current.addingTimeInterval(60)
        service.advanceClockIfNeeded()
        #expect(service.menuBarSummary == "🍅 24:00")
    }

    // MARK: - Compact Space Shortcuts & Notch Geometry

    @Test func parsesCompactSpaceShortcuts() {
        #expect(ParsedTimerCommand.parseSpaceShortcut("t20m") == .startCountdown(seconds: 1_200, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("t80m") == .startCountdown(seconds: 4_800, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("T90s") == .startCountdown(seconds: 90, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("t1h20m") == .startCountdown(seconds: 4_800, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("t1hr30m") == .startCountdown(seconds: 5_400, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("t1.5h") == .startCountdown(seconds: 5_400, label: nil))
        #expect(
            ParsedTimerCommand.parseSpaceShortcut("p20m5")
                == .startPomodoro(workMinutes: 20, breakMinutes: 5, label: nil))
        #expect(
            ParsedTimerCommand.parseSpaceShortcut("p50m10")
                == .startPomodoro(workMinutes: 50, breakMinutes: 10, label: nil))
        #expect(
            ParsedTimerCommand.parseSpaceShortcut("p20/5")
                == .startPomodoro(workMinutes: 20, breakMinutes: 5, label: nil))
        #expect(
            ParsedTimerCommand.parseSpaceShortcut("p20m")
                == .startPomodoro(workMinutes: 20, breakMinutes: nil, label: nil))
        #expect(ParsedTimerCommand.parseSpaceShortcut("ps") == .control(.stop))
        #expect(ParsedTimerCommand.parseSpaceShortcut("sw") == .startStopwatch(label: nil))

        for rejected in [
            "t20", "t", "t20mx", "t0m", "ps5", "psd", "psalm",
            "switch", "swift", "sweet", "party", "p20x", "pomo", "t 20m", ""
        ] {
            #expect(ParsedTimerCommand.parseSpaceShortcut(rejected) == nil, "Expected nil for \(rejected)")
        }
    }

    @MainActor
    @Test func psHidesWhenIdleAndExtendActiveAddsTime() throws {
        let scratch = try ScratchDefaults("timer-compact")
        var current = Date(timeIntervalSinceReferenceDate: 50_000)
        let service = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60))
        defer { service.stop() }

        #expect(service.entries(for: "ps").isEmpty)
        service.startCountdown(seconds: 1_200)
        #expect(service.entries(for: "ps").first?.id == "util:timer:control:stop")

        current = current.addingTimeInterval(300)
        service.extendActive(by: 60)
        #expect(service.snapshot?.effectiveRemaining(at: current) == 960)
        #expect(service.menuBarSummary == "16:00")
    }

    @Test func notchGeometryHandlesNotchedAndNonNotchDisplays() {
        let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let left = CGRect(x: 0, y: 944, width: 660, height: 38)
        let right = CGRect(x: 852, y: 944, width: 660, height: 38)
        let notched = TimerNotchGeometry.compute(
            screenFrame: screen, safeAreaTop: 38, auxiliaryLeft: left, auxiliaryRight: right)
        #expect(notched.hasHardwareNotch)
        #expect(notched.notchWidth == 192)
        #expect(notched.compactFrame.width == 192 + TimerNotchGeometry.compactWingWidth * 2)
        #expect(notched.compactFrame.maxY == screen.maxY)
        #expect(notched.expandedFrame.maxY == screen.maxY)
        #expect(notched.expandedFrame.height > notched.compactFrame.height)

        let external = TimerNotchGeometry.compute(
            screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            safeAreaTop: 0, auxiliaryLeft: nil, auxiliaryRight: nil)
        #expect(!external.hasHardwareNotch)
        #expect(external.compactFrame.midX == 960)
        #expect(external.compactFrame.maxY == 1074)
        #expect(external.expandedFrame.width == TimerNotchGeometry.expandedWidth)
    }

    @Test func notchScreenSelectorPrefersMainThenPrimaryThenNotched() {
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: nil, hasNotch: []) == nil)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: 0, hasNotch: [false, true]) == 1)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: 1, hasNotch: [true, true]) == 1)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: nil, hasNotch: [true, true]) == 0)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: 0, hasNotch: [false, true, true]) == 1)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: 1, hasNotch: [false, false]) == 1)
        #expect(TimerNotchScreenSelector.preferredIndex(mainIndex: nil, hasNotch: [false, false]) == 0)
    }

    @MainActor
    @Test func nonOwnerDoesNotRestorePersistAlertOrEraseDefaults() async throws {
        let scratch = try ScratchDefaults("timer-non-owner")
        var current = Date(timeIntervalSinceReferenceDate: 60_000)
        let owner = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { _, _ in },
            tickInterval: .seconds(60),
            isOwner: true)
        defer { owner.stop() }

        owner.startCountdown(seconds: 600, label: "Owned")
        let savedData = try #require(scratch.defaults.data(forKey: TimerService.snapshotKey))

        var alerts: [(String, String)] = []
        var permissionRequests = 0
        let proxy = TimerService(
            defaults: scratch.defaults,
            now: { current },
            notify: { alerts.append(($0, $1)) },
            requestNotificationPermission: { permissionRequests += 1 },
            tickInterval: .milliseconds(10),
            isOwner: false)

        #expect(!proxy.isOwner)
        #expect(proxy.snapshot == nil)
        #expect(alerts.isEmpty)

        proxy.stop()
        #expect(scratch.defaults.data(forKey: TimerService.snapshotKey) == savedData)

        proxy.startCountdown(seconds: 60, label: "Proxy")
        await proxy.permissionTask?.value
        current = current.addingTimeInterval(120)
        proxy.advanceClockIfNeeded()

        #expect(permissionRequests == 0)
        #expect(alerts.isEmpty)
        #expect(scratch.defaults.data(forKey: TimerService.snapshotKey) == savedData)
    }
}
