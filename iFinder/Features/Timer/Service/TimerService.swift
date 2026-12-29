import AppKit
import Foundation
import UserNotifications

/// Zero-idle timer, Pomodoro, and stopwatch service.
/// Paused Pomodoros checkpoint distraction once per minute. Ordinary paused timers and idle sessions do no work.
@MainActor
@Observable
final class TimerService {
    nonisolated static let snapshotKey = "timer.activeSnapshot"
    nonisolated static let historyKey = "timer.focusDays.v1"
    private nonisolated static let configKey = "timer.focusConfig.v1"
    nonisolated static let entryIDPrefix = "util:timer:"
    private nonisolated static let placeholderURL = URL(string: "ifinder://timer")!

    private(set) var snapshot: TimerSnapshot?
    private(set) var currentTime: Date
    private(set) var completionFlash: String?

    private(set) var phaseCue: PomodoroCue?
    private(set) var pomodoroDefaults: PomodoroConfig = .default
    @ObservationIgnored private(set) var focusHistory = PomodoroHistory()
    private(set) var historyRevision = 0
    @ObservationIgnored private var lastCheckpoint: TimeInterval = 0
    @ObservationIgnored private var previousUptime: TimeInterval = 0
    @ObservationIgnored private let uptime: () -> TimeInterval
    @ObservationIgnored private let observeSystemClock: Bool
    @ObservationIgnored private let calendar: Calendar
    @ObservationIgnored private var observers: [NotificationToken] = []
    @ObservationIgnored private var suspended = false
    @ObservationIgnored private var cueTask: Task<Void, Never>?
    @ObservationIgnored private lazy var historyWindow = AppWindowController(
        title: String(localized: "Focus History"), contentSize: CGSize(width: 792, height: 476),
        minimumSize: CGSize(width: 570, height: 455), resizable: true,
        autosaveName: "FocusHistory", activation: AppCore.shared.activationPolicy,
        closesOnEscape: true, activatesIgnoringOtherApps: true)

    var focusToday: PomodoroDay {
        focusDay(on: now())
    }

    func focusDay(on date: Date) -> PomodoroDay {
        _ = historyRevision
        let last = currentTime
        if !suspended, let current = snapshot, current.shouldCountPausedDistraction {
            // Update the visible detail on demand without a per-second background task during pauses.
            var projected = focusHistory
            let elapsed = max(0, uptime() - previousUptime)
            projected.record(
                from: last, to: last.addingTimeInterval(elapsed), kind: current.kind,
                running: false, calendar: calendar)
            return projected.day(on: date, calendar: calendar)
        }
        return focusHistory.day(on: date, calendar: calendar)
    }

    var menuBarSummary: String? {
        snapshot?.menuBarText(at: currentTime)
    }

    @ObservationIgnored let isOwner: Bool
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let notify: @MainActor (String, String) -> Void
    @ObservationIgnored private let requestNotificationPermission: @MainActor () async -> Void
    @ObservationIgnored private let playCompletionSound: @MainActor () -> Void
    @ObservationIgnored var onMessage: (@MainActor (String) -> Void)?
    @ObservationIgnored private let tickInterval: Duration
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var flashTask: Task<Void, Never>?
    @ObservationIgnored private(set) var permissionTask: Task<Void, Never>?
    @ObservationIgnored private var didRequestNotificationPermission = false

    init(
        defaults: UserDefaults = .standard,
        now: (() -> Date)? = nil,
        uptime: (() -> TimeInterval)? = nil,
        calendar: Calendar = .pomodoroLocal,
        notify: (@MainActor (String, String) -> Void)? = nil,
        requestNotificationPermission: (@MainActor () async -> Void)? = nil,
        playCompletionSound: (@MainActor () -> Void)? = nil,
        onMessage: (@MainActor (String) -> Void)? = nil,
        tickInterval: Duration = .milliseconds(500),
        isOwner: Bool = ProcessRole.current == .main
    ) {
        self.defaults = defaults
        let clock = now ?? Date.init
        self.now = clock
        self.observeSystemClock = now == nil
        self.calendar = calendar
        if let uptime {
            self.uptime = uptime
        } else if now != nil {
            self.uptime = { clock().timeIntervalSinceReferenceDate }
        } else {
            self.uptime = { ProcessInfo.processInfo.systemUptime }
        }
        self.onMessage = onMessage
        self.tickInterval = tickInterval
        self.isOwner = isOwner
        self.currentTime = clock()

        if let notify {
            self.notify = notify
            self.requestNotificationPermission = requestNotificationPermission ?? {}
            self.playCompletionSound = playCompletionSound ?? {}
        } else {
            self.notify = Self.postSystemNotification
            self.requestNotificationPermission =
                requestNotificationPermission ?? Self.requestSystemNotificationAuthorization
            self.playCompletionSound = playCompletionSound ?? Self.playDefaultSound
        }

        if isOwner {
            if let data = defaults.data(forKey: Self.configKey),
                let saved = try? JSONDecoder().decode(PomodoroConfig.self, from: data)
            {
                pomodoroDefaults = saved
            }
            if let data = defaults.data(forKey: Self.historyKey),
                let saved = try? PropertyListDecoder().decode(PomodoroHistory.self, from: data)
            {
                focusHistory = saved
            }
            restoreSnapshot()
        }
    }

    nonisolated static func isTimerEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix(entryIDPrefix)
    }

    // MARK: - Actions

    func showFocusHistory() {
        guard isOwner else { return }
        advanceClockIfNeeded()
        historyWindow.show { PomodoroHistoryView(service: self, calendar: calendar) }
    }

    func setPomodoroDefaults(_ config: PomodoroConfig) {
        guard isOwner, let rawData = try? JSONEncoder().encode(config),
            let validated = try? JSONDecoder().decode(PomodoroConfig.self, from: rawData),
            let data = try? JSONEncoder().encode(validated)
        else { return }
        pomodoroDefaults = validated
        defaults.set(data, forKey: Self.configKey)
    }

    func startCountdown(seconds: TimeInterval, label: String? = nil) {
        guard isOwner, seconds.isFinite, seconds > 0, seconds <= TimerSnapshot.maxDurationSeconds else {
            return
        }
        let cleanLabel = normalizedLabel(label)
        let started = prepareReplacement()
        let next = TimerSnapshot(
            kind: .countdown,
            label: cleanLabel,
            isRunning: true,
            startedAt: started,
            targetEndDate: started.addingTimeInterval(seconds),
            remainingSeconds: seconds,
            elapsedSeconds: 0,
            pomodoroRound: 0,
            pomodoroConfig: .default,
            totalDurationSeconds: seconds)
        apply(next, at: started)
        requestPermissionLazily()
    }

    func startPomodoro(workMinutes: Int? = nil, breakMinutes: Int? = nil, label: String? = nil) {
        guard isOwner else { return }
        let config = PomodoroConfig(
            workMinutes: workMinutes ?? pomodoroDefaults.workMinutes,
            shortBreakMinutes: breakMinutes ?? pomodoroDefaults.shortBreakMinutes,
            longBreakMinutes: pomodoroDefaults.longBreakMinutes,
            roundsBeforeLongBreak: pomodoroDefaults.roundsBeforeLongBreak)
        let duration = TimeInterval(config.workMinutes * 60)
        let cleanLabel = normalizedLabel(label)
        let started = prepareReplacement()
        let next = TimerSnapshot(
            kind: .pomodoroWork,
            label: cleanLabel,
            isRunning: true,
            startedAt: started,
            targetEndDate: started.addingTimeInterval(duration),
            remainingSeconds: duration,
            elapsedSeconds: 0,
            pomodoroRound: 1,
            pomodoroConfig: config,
            totalDurationSeconds: duration)
        apply(next, at: started)
        requestPermissionLazily()
    }

    func startStopwatch(label: String? = nil) {
        guard isOwner else { return }
        let cleanLabel = normalizedLabel(label)
        let started = prepareReplacement()
        let next = TimerSnapshot(
            kind: .stopwatch,
            label: cleanLabel,
            isRunning: true,
            startedAt: started,
            targetEndDate: nil,
            remainingSeconds: 0,
            elapsedSeconds: 0,
            pomodoroRound: 0,
            pomodoroConfig: .default,
            totalDurationSeconds: 0)
        apply(next, at: started)
    }

    func toggleQuickTimer() {
        guard isOwner else { return }
        guard let snapshot else {
            startPomodoro()
            return
        }
        if snapshot.isRunning {
            pause()
        } else {
            resume()
        }
    }

    func pause() {
        guard isOwner else { return }
        let timestamp = settlePomodoro()
        guard var current = snapshot, current.isRunning else { return }
        if current.kind == .stopwatch {
            current.elapsedSeconds = current.effectiveElapsed(at: timestamp)
            current.remainingSeconds = 0
        } else {
            let remaining = current.effectiveRemaining(at: timestamp)
            current.remainingSeconds = remaining
            current.elapsedSeconds = max(0, current.totalDurationSeconds - remaining)
        }
        current.isRunning = false
        current.startedAt = nil
        current.targetEndDate = nil
        current.isResetIdle = nil
        apply(current, at: timestamp)
    }

    func resume() {
        guard isOwner else { return }
        let timestamp = settlePomodoro()
        guard var current = snapshot, !current.isRunning else { return }
        current.isRunning = true
        current.isResetIdle = nil
        current.startedAt = timestamp
        if current.kind == .stopwatch {
            current.targetEndDate = nil
        } else {
            guard current.remainingSeconds > 0 else {
                completeCountdown(current)
                return
            }
            current.targetEndDate = timestamp.addingTimeInterval(current.remainingSeconds)
            requestPermissionLazily()
        }
        apply(current, at: timestamp)
    }

    func reset() {
        guard isOwner else { return }
        let timestamp = settlePomodoro()
        guard var current = snapshot else { return }
        current.isRunning = false
        current.startedAt = nil
        current.targetEndDate = nil
        current.elapsedSeconds = 0
        current.remainingSeconds = current.kind == .stopwatch ? 0 : current.totalDurationSeconds
        current.isResetIdle = current.kind.isPomodoro ? true : nil
        apply(current, at: timestamp)
    }

    func stop() {
        guard isOwner else { return }
        currentTime = prepareReplacement()
        suspended = false
        observers.removeAll()
        cancelTickLoop()
        snapshot = nil
        defaults.removeObject(forKey: Self.snapshotKey)
    }

    private func prepareReplacement() -> Date {
        let timestamp = settlePomodoro(announce: false)
        if snapshot?.kind.isPomodoro == true { saveHistory() }
        dismissCompletionFlash()
        clearCue()
        return timestamp
    }

    /// Extends an active countdown or Pomodoro phase cleanly from the notch HUD or menu.
    func extendActive(by seconds: TimeInterval) {
        guard isOwner else { return }
        let timestamp = settlePomodoro()
        guard var current = snapshot, current.kind != .stopwatch, seconds.isFinite, seconds > 0
        else { return }
        let currentRemaining = current.effectiveRemaining(at: timestamp)
        let newRemaining = min(TimerSnapshot.maxDurationSeconds, currentRemaining + seconds)
        current.remainingSeconds = newRemaining
        current.totalDurationSeconds += max(0, newRemaining - currentRemaining)
        if current.isRunning {
            current.targetEndDate = timestamp.addingTimeInterval(newRemaining)
        }
        current.isResetIdle = nil
        apply(current, at: timestamp)
    }

    /// Handles bare Space inside the launcher for compact shortcuts (`t20m`, `t80m`, `p20m5`, `ps`, `sw`).
    /// Returns `true` when consumed so Space does not insert whitespace.
    @discardableResult
    func handleSpaceShortcut(query: String, core: AppCore) -> Bool {
        guard isOwner else { return false }
        guard let command = ParsedTimerCommand.parseSpaceShortcut(query) else { return false }
        switch command {
        case .startCountdown(let seconds, let label):
            startCountdown(seconds: seconds, label: label)
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return true
        case .startPomodoro(let work, let breakMins, let label):
            startPomodoro(workMinutes: work, breakMinutes: breakMins, label: label)
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return true
        case .startStopwatch(let label):
            startStopwatch(label: label)
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return true
        case .control(.stop):
            guard snapshot != nil else { return false }
            stop()
            flashStatus("Stopped")
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return true
        case .control, .showMenu, .focusHistory:
            return false
        }
    }

    func dismissCompletionFlash() {
        guard isOwner else { return }
        flashTask?.cancel()
        flashTask = nil
        completionFlash = nil
    }

    private func flashStatus(_ text: String) {
        guard isOwner else { return }
        flashTask?.cancel()
        completionFlash = text
        flashTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .seconds(2))
            } catch {
                return
            }
            self?.completionFlash = nil
            self?.flashTask = nil
        }
    }

    func skipPhase() {
        guard isOwner else { return }
        let timestamp = settlePomodoro(announce: false)
        guard var current = snapshot, current.kind.isPomodoro else { return }
        current.advancePomodoro(at: timestamp)
        apply(current, at: timestamp)
        showCue(for: current.kind)
        requestPermissionLazily()
    }

    /// Evaluates the current clock against the active snapshot without sleeping.
    func advanceClockIfNeeded() {
        guard isOwner, !suspended else { return }
        if snapshot?.kind.isPomodoro == true {
            _ = settlePomodoro()
            return
        }
        let timestamp = now()
        currentTime = timestamp
        guard let current = snapshot, current.isRunning, current.kind == .countdown else { return }
        if current.effectiveRemaining(at: timestamp) <= 0 {
            completeCountdown(current)
        }
    }

    // MARK: - Launcher Integration

    func entries(
        for rawQuery: String, includeTimer: Bool = true, includeStopwatch: Bool = true
    ) -> [AppEntry] {
        guard let command = ParsedTimerCommand.parse(rawQuery) else { return [] }
        let keyword = rawQuery.split(whereSeparator: \.isWhitespace).first?.lowercased()
        let stopwatchQuery = keyword == "sw" || keyword == "stopwatch"
        guard stopwatchQuery ? includeStopwatch : includeTimer else { return [] }
        let activeVisible = snapshot?.kind == .stopwatch ? includeStopwatch : includeTimer
        switch command {
        case .startCountdown(let seconds, let label):
            return [countdownEntry(seconds: seconds, label: label)]

        case .startPomodoro(let workMinutes, let breakMinutes, let label):
            let work = workMinutes ?? pomodoroDefaults.workMinutes
            let breakDuration = breakMinutes ?? pomodoroDefaults.shortBreakMinutes
            return [pomodoroEntry(workMinutes: work, breakMinutes: breakDuration, label: label)]

        case .startStopwatch(let label):
            return [stopwatchEntry(label: label)]

        case .control(let control):
            guard snapshot == nil || activeVisible else { return [] }
            guard let active = snapshot else {
                // Don't clutter search for bare `ps` when no timer is running.
                if rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "ps" {
                    return []
                }
                return [
                    AppEntry(
                        id: "\(Self.entryIDPrefix)noop",
                        name: "No Active Timer",
                        url: Self.placeholderURL,
                        bundleID: nil,
                        kind: .command,
                        subtitle: "Type timer for presets, or t20m / p20m5 / sw + Space",
                        iconOverride: .tile(symbol: "timer", tint: .gray))
                ]
            }
            return [controlEntry(control, for: active)]

        case .focusHistory:
            return [historyEntry()]
        case .showMenu:
            return menuEntries(
                for: rawQuery, includeTimer: includeTimer, includeStopwatch: includeStopwatch,
                activeVisible: activeVisible)
        }
    }

    func actionTitle(for entry: AppEntry) -> String {
        switch parseEntryAction(entry.id) {
        case .countdown, .pomodoro, .stopwatch: "Start"
        case .control(.pause): "Pause"
        case .control(.resume): "Resume"
        case .control(.reset): "Reset"
        case .control(.stop): "Stop"
        case .control(.skipPhase): "Skip Phase"
        case .history: String(localized: "Open")
        case .noop: "No Active Timer"
        case nil: "Start"
        }
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        guard isOwner else { return }
        guard let action = parseEntryAction(entry.id) else { return }
        switch action {
        case .history:
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            showFocusHistory()
            return
        case .noop:
            core.showMessage("No active timer", tone: .neutral)
            return
        case .countdown(let seconds, let label):
            startCountdown(seconds: seconds, label: label)
            let formatted = TimerSnapshot.formatDuration(seconds)
            core.showMessage(label.map { "Timer started · \(formatted) · \($0)" } ?? "Timer started · \(formatted)")
        case .pomodoro(let work, let breakMinutes, let label):
            startPomodoro(workMinutes: work, breakMinutes: breakMinutes, label: label)
            core.showMessage("Pomodoro started · \(work)/\(breakMinutes)")
        case .stopwatch(let label):
            startStopwatch(label: label)
            core.showMessage(label.map { "Stopwatch started · \($0)" } ?? "Stopwatch started")
        case .control(.pause):
            pause()
            core.showMessage("Timer paused", tone: .neutral)
        case .control(.resume):
            resume()
            core.showMessage("Timer resumed")
        case .control(.reset):
            reset()
            core.showMessage("Timer reset", tone: .neutral)
        case .control(.stop):
            stop()
            core.showMessage("Timer stopped", tone: .neutral)
        case .control(.skipPhase):
            skipPhase()
            if let snapshot {
                core.showMessage("Started \(snapshot.kind.displayName)")
            }
        }
        core.paletteCoordinator.hidePalette(restoreFocus: true)
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        guard let action = parseEntryAction(entry.id), action != .noop else { return nil }
        var items: [PopoverMenuItem] = [
            PopoverMenuItem(
                title: actionTitle(for: entry),
                systemImage: symbolName(for: action),
                shortcut: "↵"
            ) {
                self.activate(entry, core: core)
            }
        ]
        if let active = snapshot, case .control = action {
            let alternates: [TimerControl] = {
                var list: [TimerControl] = [active.isRunning ? .pause : .resume]
                if active.kind.isPomodoro { list.append(.skipPhase) }
                list.append(contentsOf: [.reset, .stop])
                return list
            }()
            for control in alternates {
                let candidate = controlEntry(control, for: active)
                guard candidate.id != entry.id else { continue }
                items.append(
                    PopoverMenuItem(
                        title: candidate.name,
                        systemImage: symbolName(for: .control(control)),
                        isDestructive: control == .stop
                    ) {
                        self.activate(candidate, core: core)
                    })
            }
        }
        return PopoverMenuContent(header: entry.name, items: items)
    }

    // MARK: - Persistence & Lifecycle

    private func restoreSnapshot() {
        guard let data = defaults.data(forKey: Self.snapshotKey),
            var restored = try? JSONDecoder().decode(TimerSnapshot.self, from: data)
        else { return }

        let timestamp = now()
        if restored.kind.isPomodoro {
            // A legacy snapshot can have an expired wall-clock deadline. Never replay offline time.
            guard restored.remainingSeconds > 0, restored.remainingSeconds <= TimerSnapshot.maxDurationSeconds
            else {
                defaults.removeObject(forKey: Self.snapshotKey)
                return
            }
            restored.label = nil
            if !restored.totalDurationSeconds.isFinite
                || restored.totalDurationSeconds < restored.remainingSeconds
            {
                restored.totalDurationSeconds = restored.remainingSeconds
            }
            restored.reanchorPomodoro(at: timestamp)
            apply(restored, at: timestamp)
            return
        }

        currentTime = timestamp
        snapshot = restored
        guard restored.isRunning else { return }
        if restored.kind == .countdown, restored.effectiveRemaining(at: timestamp) <= 0 {
            completeCountdown(restored)
        } else {
            startTickLoop()
        }
    }

    private func apply(_ next: TimerSnapshot, at timestamp: Date) {
        snapshot = next
        currentTime = timestamp
        if next.kind.isPomodoro {
            if observers.isEmpty && observeSystemClock { observeLifecycle() }
            previousUptime = uptime()
            saveCheckpoint(next)
        } else {
            observers.removeAll()
            suspended = false
            persist(next)
        }
        if !suspended && (next.isRunning || next.shouldCountPausedDistraction) {
            startTickLoop()
        } else {
            cancelTickLoop()
        }
    }

    /// Close the preceding interval before any state mutation. A delayed tick can straddle multiple
    /// phases. Anchor each at its actual deadline, with a single cue for the resulting phase.
    private func settlePomodoro(announce: Bool = true) -> Date {
        let timestamp = now()
        guard isOwner, !suspended, var current = snapshot, current.kind.isPomodoro else { return timestamp }
        let uptimeNow = uptime()
        let awake = max(0, uptimeNow - previousUptime)
        let wall = timestamp.timeIntervalSince(currentTime)
        previousUptime = uptimeNow
        // Uptime stops in system sleep and is independent of manual clock changes. Keep ordinary
        // sub-second sampling jitter from pushing the wall deadline backwards on every tick.
        let discontinuity = wall < 0 || abs(wall - awake) > 0.25
        let end = discontinuity ? currentTime.addingTimeInterval(awake) : timestamp
        var cursor = currentTime
        var transitioned = false
        while current.isRunning, let deadline = current.targetEndDate, deadline <= end {
            focusHistory.record(from: cursor, to: deadline, kind: current.kind, running: true, calendar: calendar)
            cursor = deadline
            current.advancePomodoro(at: deadline)
            transitioned = true
        }
        if current.isRunning || current.shouldCountPausedDistraction {
            focusHistory.record(
                from: cursor, to: end, kind: current.kind, running: current.isRunning, calendar: calendar)
        }
        if discontinuity, current.isRunning {
            current.remainingSeconds = current.effectiveRemaining(at: end)
            current.reanchorPomodoro(at: timestamp)
        }
        currentTime = timestamp
        if transitioned || discontinuity { snapshot = current }
        if transitioned || discontinuity || (uptimeNow - lastCheckpoint >= 60 && (current.isRunning || current.shouldCountPausedDistraction)) {
            saveCheckpoint(current)
        }
        if transitioned, announce {
            showCue(for: current.kind)
            let body = "\(current.kind.displayName) · \(TimerSnapshot.formatDuration(current.effectiveRemaining(at: timestamp)))"
            emitCompletionAlert(title: phaseCue?.title ?? current.kind.displayName, body: body)
        }
        return timestamp
    }

    private func saveHistory() {
        guard isOwner, let data = try? PropertyListEncoder().encode(focusHistory) else { return }
        defaults.set(data, forKey: Self.historyKey)
        historyRevision &+= 1
    }

    private func saveCheckpoint(_ current: TimerSnapshot) {
        lastCheckpoint = previousUptime
        saveHistory()
        persist(current.pomodoroCheckpoint(at: currentTime))
    }

    private func observeLifecycle() {
        let workspace = NSWorkspace.shared.notificationCenter
        observers = [
            observe(workspace, NSWorkspace.willSleepNotification) { $0.suspendPomodoro() },
            observe(workspace, NSWorkspace.didWakeNotification) { $0.wakePomodoro() },
            observe(.default, NSApplication.willTerminateNotification) { $0.suspendPomodoro() }
        ]
    }

    private func observe(
        _ center: NotificationCenter, _ name: Notification.Name,
        _ handler: @escaping @Sendable @MainActor (TimerService) -> Void
    ) -> NotificationToken {
        NotificationToken(
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    handler(self)
                }
            }, center: center)
    }

    func suspendPomodoro() {
        guard isOwner, !suspended, snapshot?.kind.isPomodoro == true else { return }
        _ = settlePomodoro(announce: false)
        if let snapshot { saveCheckpoint(snapshot) }
        suspended = true
        cancelTickLoop()
        clearCue()
    }

    func wakePomodoro() {
        guard isOwner, suspended, var current = snapshot, current.kind.isPomodoro else { return }
        let timestamp = now()
        current.remainingSeconds = current.effectiveRemaining(at: currentTime)
        current.reanchorPomodoro(at: timestamp)
        suspended = false
        apply(current, at: timestamp)
    }

    private func showCue(for kind: TimerKind) {
        clearCue()
        phaseCue = PomodoroCue(isBreak: kind.isBreak)
        cueTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(2_400))
            } catch {
                return
            }
            self?.clearCue()
        }
    }

    private func clearCue() {
        cueTask?.cancel()
        cueTask = nil
        phaseCue = nil
    }

    private func completeCountdown(_ completed: TimerSnapshot) {
        stop()
        let title = completed.label.map { "\($0) finished" } ?? "Timer finished"
        let body = "\(TimerSnapshot.formatDuration(completed.totalDurationSeconds)) countdown completed"
        emitCompletionAlert(title: title, body: body)
    }

    private func emitCompletionAlert(title: String, body: String) {
        guard isOwner else { return }
        notify(title, body)
        playCompletionSound()
        onMessage?(title)
        flashStatus("Done")
    }

    private func persist(_ snapshot: TimerSnapshot) {
        guard isOwner else { return }
        if let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: Self.snapshotKey)
        }
    }

    private func startTickLoop() {
        guard isOwner else { return }
        cancelTickLoop()
        tickTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let delay = self?.snapshot?.isRunning == true ? self?.tickInterval ?? .milliseconds(500) : .seconds(60)
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self else { return }
                guard let current = self.snapshot,
                    current.isRunning || current.shouldCountPausedDistraction
                else {
                    self.tickTask = nil
                    return
                }
                self.advanceClockIfNeeded()
            }
        }
    }

    private func cancelTickLoop() {
        tickTask?.cancel()
        tickTask = nil
    }

    private func requestPermissionLazily() {
        guard isOwner, !didRequestNotificationPermission else { return }
        didRequestNotificationPermission = true
        permissionTask = Task { @MainActor [weak self, requestNotificationPermission] in
            await requestNotificationPermission()
            self?.permissionTask = nil
        }
    }

    // MARK: - Default System Alerts

    private static func requestSystemNotificationAuthorization() async {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        _ = try? await UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound])
    }

    private static func postSystemNotification(title: String, body: String) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "ifinder.timer.\(UUID().uuidString)",
            content: content,
            trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    private static func playDefaultSound() {
        NSSound(named: NSSound.Name("Glass"))?.play()
    }

    // MARK: - Entry Builders & ID Codec

    private enum EntryAction: Equatable {
        case countdown(seconds: TimeInterval, label: String?)
        case pomodoro(workMinutes: Int, breakMinutes: Int, label: String?)
        case stopwatch(label: String?)
        case control(TimerControl)
        case noop
        case history
    }

    private func menuEntries(
        for rawQuery: String, includeTimer: Bool, includeStopwatch: Bool, activeVisible: Bool
    ) -> [AppEntry] {
        var rows: [AppEntry] = []
        if activeVisible, let active = snapshot {
            rows.append(controlEntry(active.isRunning ? .pause : .resume, for: active))
            if active.kind.isPomodoro {
                rows.append(controlEntry(.skipPhase, for: active))
            }
            rows.append(controlEntry(.reset, for: active))
            rows.append(controlEntry(.stop, for: active))
        }

        let lower = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let pomodoro25 = pomodoroEntry(workMinutes: 25, breakMinutes: 5, label: nil)
        let pomodoro20 = pomodoroEntry(workMinutes: 20, breakMinutes: 5, label: nil)
        let pomodoro50 = pomodoroEntry(workMinutes: 50, breakMinutes: 10, label: nil)
        let stopwatch = stopwatchEntry(label: nil)
        let presets = [
            countdownEntry(seconds: 300, label: nil),
            countdownEntry(seconds: 600, label: nil),
            countdownEntry(seconds: 1_200, label: nil),
            countdownEntry(seconds: 1_500, label: nil),
            countdownEntry(seconds: 2_700, label: nil)
        ]

        if lower == "pomo" || lower == "pomodoro" {
            rows.append(pomodoroEntry(
                workMinutes: pomodoroDefaults.workMinutes, breakMinutes: pomodoroDefaults.shortBreakMinutes, label: nil))
            rows.append(historyEntry())
            for preset in [pomodoro20, pomodoro25, pomodoro50] where !rows.contains(where: { $0.id == preset.id }) {
                rows.append(preset)
            }
            rows.append(contentsOf: presets.prefix(3))
            if includeStopwatch { rows.append(stopwatch) }
        } else if lower == "sw" || lower == "stopwatch" {
            if includeStopwatch { rows.append(stopwatch) }
            if includeTimer {
                rows.append(pomodoro25)
                rows.append(contentsOf: presets.prefix(3))
            }
        } else {
            rows.append(historyEntry())
            rows.append(contentsOf: presets)
            rows.append(contentsOf: [pomodoro20, pomodoro25])
            if includeStopwatch { rows.append(stopwatch) }
        }
        return rows
    }

    private func historyEntry() -> AppEntry {
        AppEntry(
            id: "\(Self.entryIDPrefix)history", name: String(localized: "Focus History"),
            url: Self.placeholderURL, bundleID: nil, kind: .command,
            subtitle: String(localized: "Pomodoro"), iconOverride: .tile(symbol: "chart.bar.xaxis", tint: .green))
    }

    private func countdownEntry(seconds: TimeInterval, label: String?) -> AppEntry {
        let formatted = TimerSnapshot.formatDuration(seconds)
        let name = label.map { "Timer · \(formatted) · \($0)" } ?? "Timer · \(formatted)"
        let encodedSeconds = Int(exactly: seconds).map(String.init) ?? String(seconds)
        let suffix = encodeLabel(label).map { ":\($0)" } ?? ""
        return AppEntry(
            id: "\(Self.entryIDPrefix)countdown:\(encodedSeconds)\(suffix)",
            name: name,
            url: Self.placeholderURL,
            bundleID: nil,
            kind: .command,
            subtitle: "Press Space or Return · Shows in notch",
            iconOverride: .tile(symbol: "timer", tint: .orange))
    }

    private func pomodoroEntry(workMinutes: Int, breakMinutes: Int, label: String?) -> AppEntry {
        let suffix = encodeLabel(label).map { ":\($0)" } ?? ""
        let name =
            label.map { "Pomodoro · \(workMinutes)m / \(breakMinutes)m · \($0)" }
            ?? "Pomodoro · \(workMinutes)m / \(breakMinutes)m"
        return AppEntry(
            id: "\(Self.entryIDPrefix)pomodoro:\(workMinutes):\(breakMinutes)\(suffix)",
            name: name,
            url: Self.placeholderURL,
            bundleID: nil,
            kind: .command,
            subtitle: "\(workMinutes)m focus, \(breakMinutes)m break · Space or Return",
            iconOverride: .tile(symbol: "flame.fill", tint: .red))
    }

    private func stopwatchEntry(label: String?) -> AppEntry {
        let suffix = encodeLabel(label).map { ":\($0)" } ?? ""
        let name = label.map { "Stopwatch · \($0)" } ?? "Stopwatch"
        return AppEntry(
            id: "\(Self.entryIDPrefix)stopwatch\(suffix)",
            name: name,
            url: Self.placeholderURL,
            bundleID: nil,
            kind: .command,
            subtitle: "Count up in notch · Space or Return",
            iconOverride: .tile(symbol: "stopwatch.fill", tint: .blue))
    }

    private func controlEntry(_ control: TimerControl, for active: TimerSnapshot) -> AppEntry {
        let status = active.menuBarText(at: currentTime) ?? active.kind.displayName
        let detail = active.label.map { "\(status) · \($0)" } ?? status
        let (title, symbol, tint): (String, String, IconTint) = {
            switch control {
            case .pause: ("Pause \(active.kind.displayName)", "pause.fill", .orange)
            case .resume: ("Resume \(active.kind.displayName)", "play.fill", .green)
            case .reset: ("Reset \(active.kind.displayName)", "arrow.counterclockwise", .blue)
            case .stop: ("Stop \(active.kind.displayName)", "stop.fill", .red)
            case .skipPhase: ("Skip Phase", "forward.end.fill", .indigo)
            }
        }()
        return AppEntry(
            id: "\(Self.entryIDPrefix)control:\(control.rawValue)",
            name: title,
            url: Self.placeholderURL,
            bundleID: nil,
            kind: .command,
            subtitle: detail,
            iconOverride: .tile(symbol: symbol, tint: tint))
    }

    private func symbolName(for action: EntryAction) -> String {
        switch action {
        case .countdown: "timer"
        case .pomodoro: "flame.fill"
        case .stopwatch: "stopwatch.fill"
        case .control(.pause): "pause.fill"
        case .control(.resume): "play.fill"
        case .control(.reset): "arrow.counterclockwise"
        case .control(.stop): "stop.fill"
        case .control(.skipPhase): "forward.end.fill"
        case .history: "chart.bar.xaxis"
        case .noop: "timer"
        }
    }

    private func parseEntryAction(_ id: String) -> EntryAction? {
        guard id.hasPrefix(Self.entryIDPrefix) else { return nil }
        let rest = String(id.dropFirst(Self.entryIDPrefix.count))
        if rest == "history" { return .history }
        if rest == "noop" { return .noop }

        let parts = rest.split(separator: ":", omittingEmptySubsequences: false)
        guard let head = parts.first else { return nil }
        switch head {
        case "countdown":
            guard parts.count == 2 || parts.count == 3,
                let seconds = TimeInterval(parts[1]),
                seconds.isFinite, seconds > 0, seconds <= TimerSnapshot.maxDurationSeconds
            else { return nil }
            let label = parts.count == 3 ? decodeLabel(String(parts[2])) : nil
            return .countdown(seconds: seconds, label: label)

        case "pomodoro":
            guard parts.count == 3 || parts.count == 4,
                let work = Int(parts[1]),
                let breakMinutes = Int(parts[2])
            else { return nil }
            let label = parts.count == 4 ? decodeLabel(String(parts[3])) : nil
            return .pomodoro(workMinutes: work, breakMinutes: breakMinutes, label: label)

        case "stopwatch":
            guard parts.count == 1 || parts.count == 2 else { return nil }
            let label = parts.count == 2 ? decodeLabel(String(parts[1])) : nil
            return .stopwatch(label: label)

        case "control":
            guard parts.count == 2, let control = TimerControl(rawValue: String(parts[1])) else {
                return nil
            }
            return .control(control)

        default:
            return nil
        }
    }

    private func normalizedLabel(_ label: String?) -> String? {
        guard let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
        else { return nil }
        return trimmed
    }

    private func encodeLabel(_ label: String?) -> String? {
        guard let clean = normalizedLabel(label) else { return nil }
        return Data(clean.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func decodeLabel(_ encoded: String) -> String? {
        var padded =
            encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = padded.count % 4
        if remainder != 0 {
            padded += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: padded),
            let text = String(data: data, encoding: .utf8),
            !text.isEmpty
        else { return nil }
        return text
    }
}
