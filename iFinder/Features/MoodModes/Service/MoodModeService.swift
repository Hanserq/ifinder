import AppKit
import CoreAudio
import Foundation
import Observation

@MainActor
protocol MoodSystemAdapter: AnyObject {
    func readDesktopIconsVisible() async -> Bool?
    func setDesktopIconsVisible(_ visible: Bool) async throws
    func readDarkMode() async throws -> Bool?
    func setDarkMode(_ dark: Bool) async throws
    func readMicrophone() async -> (uid: String, muted: Bool)?
    func setMicrophoneMuted(_ muted: Bool, uid: String) async throws
    /// Hides or terminates eligible running apps matching `bundleIDs` and returns newly hidden bundle IDs.
    func applyDistractionAction(
        _ action: MoodDistractionAction, bundleIDs: [String]
    ) async -> [String]
    func unhideApps(bundleIDs: [String]) async
    func runFocusShortcut(name: String) async throws
}

@MainActor
final class MacMoodSystemAdapter: MoodSystemAdapter {
    private struct AppleScriptResult: Sendable {
        let flag: Bool
    }

    private let audio: SystemActionRunner.AudioProperties
    private let currentPID: pid_t

    init(
        audio: SystemActionRunner.AudioProperties = .system,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.audio = audio
        self.currentPID = currentPID
    }

    nonisolated static func eligibleBundleIDs(from bundleIDs: [String]) -> [String] {
        MoodMode.sanitizedBundleIDs(bundleIDs)
            .filter { !MoodMode.isProtectedBundleID($0) }
    }

    // MARK: - Desktop Icons

    func readDesktopIconsVisible() async -> Bool? {
        // Finder defaults to showing icons when this preference has never been set.
        guard let value = CFPreferencesCopyAppValue(
            "CreateDesktop" as CFString, "com.apple.finder" as CFString)
        else { return true }
        return (value as? NSNumber)?.boolValue
    }

    func setDesktopIconsVisible(_ visible: Bool) async throws {
        let write = try await Self.process(
            "/usr/bin/defaults",
            arguments: ["write", "com.apple.finder", "CreateDesktop", "-bool", visible ? "true" : "false"])
        guard write.status == 0 else {
            throw Self.processFailure(write, executable: "/usr/bin/defaults")
        }
        let restart = try await Self.process("/usr/bin/killall", arguments: ["Finder"])
        if restart.status != 0 && restart.status != 1 {
            throw Self.processFailure(restart, executable: "/usr/bin/killall")
        }
    }

    // MARK: - Appearance

    func readDarkMode() async throws -> Bool? {
        let result = try await Self.runAppleScript(
            "tell application \"System Events\" to tell appearance preferences to return dark mode")
        return result.flag
    }

    func setDarkMode(_ dark: Bool) async throws {
        _ = try await Self.runAppleScript(
            """
            tell application "System Events" to tell appearance preferences
                set dark mode to \(dark ? "true" : "false")
                return dark mode
            end tell
            """
        )
    }

    // MARK: - Microphone Mute (CoreAudio, matching SystemActionRunner+Microphone)

    func readMicrophone() async -> (uid: String, muted: Bool)? {
        let audio = self.audio
        return await Task.detached(priority: .userInitiated) { () -> (uid: String, muted: Bool)? in
            guard let device = Self.defaultInputDevice(audio: audio),
                let uid = Self.microphoneUID(device, audio: audio),
                let muted = try? Self.microphoneMuted(on: device, audio: audio)
            else { return nil }
            return (uid, muted)
        }.value
    }

    func setMicrophoneMuted(_ muted: Bool, uid: String) async throws {
        let audio = self.audio
        try await Self.setMicMuteState(muted, uid: uid, audio: audio)
    }

    nonisolated private static var microphoneMuteAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
    }

    nonisolated private static func defaultInputDevice(
        audio: SystemActionRunner.AudioProperties
    ) -> AudioDeviceID? {
        var deviceAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = audio.get(
            AudioObjectID(kAudioObjectSystemObject), &deviceAddress, 0, nil, &size, &device)
        guard status == noErr, device != kAudioObjectUnknown else { return nil }
        return device
    }

    nonisolated private static func microphoneUID(
        _ device: AudioDeviceID, audio: SystemActionRunner.AudioProperties
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = audio.get(device, &address, 0, nil, &size, &value)
        guard status == noErr, let value else { return nil }
        let uid = value.takeRetainedValue() as String
        return uid.isEmpty ? nil : uid
    }

    nonisolated private static func microphoneMuted(
        on device: AudioDeviceID, audio: SystemActionRunner.AudioProperties
    ) throws -> Bool {
        var address = microphoneMuteAddress
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = audio.get(device, &address, 0, nil, &size, &value)
        guard status == noErr else {
            throw SystemActionFailure(
                String(localized: "macOS could not read microphone mute (error \(String(status)))."))
        }
        return value != 0
    }

    nonisolated private static func setMicMuteState(
        _ muted: Bool, uid: String, audio: SystemActionRunner.AudioProperties
    ) async throws {
        guard let device = defaultInputDevice(audio: audio), microphoneUID(device, audio: audio) == uid else {
            throw SystemActionFailure(String(localized: "Select the original microphone and try again."))
        }
        var address = microphoneMuteAddress
        guard audio.has(device, &address) else {
            throw SystemActionFailure(
                String(localized: "The current microphone does not support software mute."))
        }
        var settable = DarwinBoolean(false)
        let controlStatus = audio.isSettable(device, &address, &settable)
        guard controlStatus == noErr, settable.boolValue else {
            throw SystemActionFailure(
                String(localized: "The current microphone mute is controlled externally."))
        }
        if try microphoneMuted(on: device, audio: audio) == muted {
            return
        }
        var value: UInt32 = muted ? 1 : 0
        try Task.checkCancellation()
        let status = audio.set(device, &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
        guard status == noErr else {
            throw SystemActionFailure(
                String(localized: "macOS could not change microphone mute (error \(String(status)))."))
        }
        for _ in 0..<10 {
            if try microphoneMuted(on: device, audio: audio) == muted { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard try microphoneMuted(on: device, audio: audio) == muted else {
            throw SystemActionFailure(
                String(localized: "The microphone did not confirm the mute change. Try again."))
        }
    }

    // MARK: - Distraction Apps

    func applyDistractionAction(
        _ action: MoodDistractionAction, bundleIDs: [String]
    ) async -> [String] {
        guard action != .none else { return [] }
        let targets = Self.eligibleBundleIDs(from: bundleIDs)
        var newlyHidden: [String] = []
        var seenHidden = Set<String>()

        for bundleID in targets {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for app in apps {
                guard app.processIdentifier != currentPID,
                    let resolvedID = app.bundleIdentifier,
                    !MoodMode.isProtectedBundleID(resolvedID)
                else { continue }

                switch action {
                case .none:
                    continue
                case .hide:
                    if !app.isHidden, app.hide(), seenHidden.insert(resolvedID.lowercased()).inserted {
                        newlyHidden.append(resolvedID)
                    }
                case .quit:
                    _ = app.terminate()
                }
            }
        }
        return newlyHidden
    }

    func unhideApps(bundleIDs: [String]) async {
        let targets = Self.eligibleBundleIDs(from: bundleIDs)
        for bundleID in targets {
            let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            for app in apps {
                guard app.processIdentifier != currentPID,
                    let resolvedID = app.bundleIdentifier,
                    !MoodMode.isProtectedBundleID(resolvedID),
                    app.isHidden
                else { continue }
                app.unhide()
            }
        }
    }

    // MARK: - Focus / DND Apple Shortcut

    func runFocusShortcut(name: String) async throws {
        guard let sanitized = MoodMode.sanitizedShortcutName(name) else {
            throw SystemActionFailure(String(localized: "Invalid Focus shortcut name."))
        }
        let output = try await Self.process("/usr/bin/shortcuts", arguments: ["run", sanitized])
        guard output.status == 0 else {
            throw Self.processFailure(output, executable: "/usr/bin/shortcuts")
        }
    }

    // MARK: - Process & AppleScript Helpers

    @discardableResult
    nonisolated private static func runAppleScript(_ source: String) async throws -> AppleScriptResult {
        try await Task.detached(priority: .userInitiated) {
            guard let script = NSAppleScript(source: "with timeout of 10 seconds\n" + source + "\nend timeout") else {
                throw SystemActionFailure(String(localized: "The system automation could not be prepared."))
            }
            var errorInfo: NSDictionary?
            let result = script.executeAndReturnError(&errorInfo)
            guard let errorInfo else {
                return AppleScriptResult(flag: result.booleanValue)
            }
            let number = errorInfo[NSAppleScript.errorNumber] as? Int
            let detail = errorInfo[NSAppleScript.errorMessage] as? String
                ?? String(localized: "Unknown automation error.")
            if number == -1743 {
                throw SystemActionFailure(
                    String(
                        localized: """
                            Allow iFinder to control System Events in Automation settings, \
                            then try again.
                            """),
                    settings: .automation)
            }
            throw SystemActionFailure(detail)
        }.value
    }

    nonisolated private static func process(
        _ executable: String, arguments: [String]
    ) async throws -> CommandProbe.Result {
        // Drain stdout while the command runs. Shortcuts can emit more than a pipe buffer.
        let result = await CommandProbe.run(
            executable: URL(fileURLWithPath: executable), arguments: arguments,
            timeout: .seconds(executable == "/usr/bin/shortcuts" ? 30 : 10),
            truncateExcessOutput: executable == "/usr/bin/shortcuts")
        try Task.checkCancellation()
        return result
    }

    nonisolated private static func processFailure(
        _ output: CommandProbe.Result, executable: String
    ) -> SystemActionFailure {
        let name = URL(fileURLWithPath: executable).lastPathComponent
        return SystemActionFailure(String(localized: "\(name) failed or timed out (status \(output.status))."))
    }
}

@MainActor
@Observable
final class MoodModeService {
    nonisolated static let entryIDPrefix = "util:mood:"
    nonisolated static let restoreEntryID = "util:mood:restore"

    private enum StorageKey {
        static let modes = "moodModes.modes"
        static let activeModeID = "moodModes.activeModeID"
        static let snapshot = "moodModes.snapshot"
        static let appliedDesktopIconsVisible = "moodModes.appliedDesktopIconsVisible"
        static let appliedDarkMode = "moodModes.appliedDarkMode"
    }

    private(set) var modes: [MoodMode]
    private(set) var activeModeID: UUID?
    private(set) var snapshot: MoodSnapshot?
    private(set) var isTransitioning = false
    private(set) var lastError: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let adapter: any MoodSystemAdapter
    @ObservationIgnored var lockPrivateVault: (() -> Void)?
    @ObservationIgnored var setKeepAwake: ((Int) -> Void)?
    @ObservationIgnored var showMessage: ((String, DialogTone) -> Void)?

    @ObservationIgnored var awakeUntil: (() -> Date?)?
    @ObservationIgnored var onRemovedModeIDs: ((Set<UUID>) -> Void)?
    @ObservationIgnored var forwardToMain: ((MoodSettingsCommand) -> Void)?
    private var mirroredCanRestore: Bool?

    var settingsState: MoodSettingsState {
        MoodSettingsState(
            modes: modes, activeModeID: activeModeID, canRestore: canRestore,
            isTransitioning: isTransitioning, lastError: lastError)
    }

    func adopt(_ state: MoodSettingsState) {
        guard forwardToMain != nil else { return }
        modes = state.modes
        activeModeID = state.activeModeID
        snapshot = nil
        mirroredCanRestore = state.canRestore
        isTransitioning = state.isTransitioning
        lastError = state.lastError
    }

    var activeMode: MoodMode? {
        guard let activeModeID else { return nil }
        return modes.first { $0.id == activeModeID }
    }

    var canRestore: Bool {
        mirroredCanRestore ?? (activeModeID != nil || (snapshot.map { !$0.isEmpty } ?? false))
    }

    var activeOrNeutralID: UUID? {
        activeModeID ?? (canRestore ? nil : modes.first(where: \.isNeutral)?.id)
    }

    init(
        defaults: UserDefaults = .standard,
        adapter: any MoodSystemAdapter = MacMoodSystemAdapter(),
        lockPrivateVault: (() -> Void)? = nil,
        setKeepAwake: ((Int) -> Void)? = nil,
        showMessage: ((String, DialogTone) -> Void)? = nil,
        isProxy: Bool = ProcessRole.current == .settings
    ) {
        self.defaults = defaults
        self.adapter = adapter
        self.lockPrivateVault = lockPrivateVault
        self.setKeepAwake = setKeepAwake
        self.showMessage = showMessage

        if let data = defaults.data(forKey: StorageKey.modes),
            var decoded = try? JSONDecoder().decode([MoodMode].self, from: data)
        {
            // Keep existing saved lists intact while ensuring the neutral Off mode exists once.
            if !decoded.isEmpty && !decoded.contains(where: \.isNeutral) {
                decoded.append(MoodMode.offDefault)
            }
            self.modes = decoded
        } else {
            self.modes = MoodMode.builtInDefaults
        }

        if let rawID = defaults.string(forKey: StorageKey.activeModeID) {
            self.activeModeID = UUID(uuidString: rawID)
        } else {
            self.activeModeID = nil
        }

        if !isProxy,
            let data = defaults.data(forKey: StorageKey.snapshot),
            var decoded = try? JSONDecoder().decode(MoodSnapshot.self, from: data)
        {
            // Read 0.3.3 companion keys only for snapshots predating embedded applied state.
            if decoded.appliedDesktopIconsVisible == nil, decoded.previousDesktopIconsVisible != nil {
                decoded.appliedDesktopIconsVisible = defaults.object(forKey: StorageKey.appliedDesktopIconsVisible) as? Bool
            }
            if decoded.appliedDarkMode == nil, decoded.previousDarkMode != nil {
                decoded.appliedDarkMode = defaults.object(forKey: StorageKey.appliedDarkMode) as? Bool
            }
            self.snapshot = decoded
        } else {
            self.snapshot = nil
        }
    }

    // MARK: - Activation & Restore

    /// Persist recovery data before each system mutation, including a partially failed operation.
    private func checkpoint(_ value: MoodSnapshot) {
        snapshot = value.isEmpty ? nil : value
        persistState()
    }

    func activate(modeID: UUID) async {
        if let forwardToMain { return forwardToMain(.activate(modeID)) }
        guard !isTransitioning, let mode = modes.first(where: { $0.id == modeID }) else { return }
        if mode.isNeutral {
            await restore()
            return
        }
        isTransitioning = true
        lastError = nil
        defer { isTransitioning = false }

        // Preserve any pre-session snapshot when switching directly from one mode to another.
        var updatedSnapshot = snapshot ?? MoodSnapshot()
        var errors: [String] = []

        // Privacy changes take precedence over slow automation or a permission prompt.
        if mode.lockPrivateVault {
            if let lockPrivateVault { lockPrivateVault() }
            else { errors.append(String(localized: "Private Vault lock is unavailable.")) }
        }

        if let hideDesktop = mode.hideDesktopIcons {
            if let current = await adapter.readDesktopIconsVisible() {
                let target = !hideDesktop
                if current != target {
                    let priorPrevious = updatedSnapshot.previousDesktopIconsVisible
                    let priorApplied = updatedSnapshot.appliedDesktopIconsVisible
                    updatedSnapshot.previousDesktopIconsVisible = updatedSnapshot.previousDesktopIconsVisible ?? current
                    updatedSnapshot.appliedDesktopIconsVisible = target
                    checkpoint(updatedSnapshot)
                    do {
                        try await adapter.setDesktopIconsVisible(target)
                    } catch {
                        let actual = await adapter.readDesktopIconsVisible()
                        if actual == current {
                            updatedSnapshot.previousDesktopIconsVisible = priorPrevious
                            updatedSnapshot.appliedDesktopIconsVisible = priorApplied
                            checkpoint(updatedSnapshot)
                        }
                        errors.append(error.localizedDescription)
                    }
                }
            } else {
                errors.append(String(localized: "Could not read desktop visibility. Left unchanged."))
            }
        }

        if mode.appearance != .keep {
            let target = mode.appearance == .dark
            do {
                if let current = try await adapter.readDarkMode() {
                    if current != target {
                        let priorPrevious = updatedSnapshot.previousDarkMode
                        let priorApplied = updatedSnapshot.appliedDarkMode
                        updatedSnapshot.previousDarkMode = updatedSnapshot.previousDarkMode ?? current
                        updatedSnapshot.appliedDarkMode = target
                        checkpoint(updatedSnapshot)
                        do {
                            try await adapter.setDarkMode(target)
                        } catch {
                            let actual = try? await adapter.readDarkMode()
                            if actual == current {
                                updatedSnapshot.previousDarkMode = priorPrevious
                                updatedSnapshot.appliedDarkMode = priorApplied
                                checkpoint(updatedSnapshot)
                            }
                            errors.append(error.localizedDescription)
                        }
                    }
                } else {
                    errors.append(String(localized: "Could not read appearance. Check Automation access to System Events."))
                }
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if let mute = mode.muteMicrophone {
            if let mic = await adapter.readMicrophone(),
                updatedSnapshot.previousMicMuted == nil || updatedSnapshot.microphoneUID == mic.uid
            {
                if mic.muted != mute {
                    let priorMicMuted = updatedSnapshot.previousMicMuted
                    let priorMicUID = updatedSnapshot.microphoneUID
                    let priorAppliedMicMuted = updatedSnapshot.appliedMicMuted
                    updatedSnapshot.previousMicMuted = updatedSnapshot.previousMicMuted ?? mic.muted
                    updatedSnapshot.microphoneUID = mic.uid
                    updatedSnapshot.appliedMicMuted = mute
                    checkpoint(updatedSnapshot)
                    do {
                        try await adapter.setMicrophoneMuted(mute, uid: mic.uid)
                    } catch {
                        let actual = await adapter.readMicrophone()
                        if actual?.uid == mic.uid && actual?.muted == mic.muted {
                            updatedSnapshot.previousMicMuted = priorMicMuted
                            updatedSnapshot.microphoneUID = priorMicUID
                            updatedSnapshot.appliedMicMuted = priorAppliedMicMuted
                            checkpoint(updatedSnapshot)
                        }
                        errors.append(error.localizedDescription)
                    }
                }
            } else {
                errors.append(String(localized: "Microphone changed or unavailable. Mute left unchanged."))
            }
        }

        if let minutes = mode.keepAwakeMinutes, let setKeepAwake {
            if !updatedSnapshot.startedKeepAwake && updatedSnapshot.previousAwakeUntil == nil {
                updatedSnapshot.previousAwakeUntil = awakeUntil?()
            }
            let duration = min(480, max(0, minutes))
            setKeepAwake(duration)
            updatedSnapshot.startedKeepAwake = duration > 0
            updatedSnapshot.appliedAwakeUntil = awakeUntil?()
            checkpoint(updatedSnapshot)
        }

        if mode.distractionAction != .none, !mode.distractionBundleIDs.isEmpty {
            let safeIDs = MacMoodSystemAdapter.eligibleBundleIDs(from: mode.distractionBundleIDs)
            if !safeIDs.isEmpty {
                let hidden = await adapter.applyDistractionAction(mode.distractionAction, bundleIDs: safeIDs)
                if mode.distractionAction == .hide, !hidden.isEmpty {
                    updatedSnapshot.hiddenBundleIDs = MoodMode.sanitizedBundleIDs(
                        updatedSnapshot.hiddenBundleIDs + hidden)
                    checkpoint(updatedSnapshot)
                }
            }
        }

        if let rawShortcut = mode.focusShortcutName, !rawShortcut.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let shortcut = MoodMode.sanitizedShortcutName(rawShortcut) {
                do {
                    try await adapter.runFocusShortcut(name: shortcut)
                } catch {
                    errors.append(error.localizedDescription)
                }
            } else {
                errors.append(String(localized: "Skipped invalid Focus shortcut name."))
            }
        }

        activeModeID = modes.contains(where: { $0.id == mode.id }) ? mode.id : nil
        checkpoint(updatedSnapshot)

        if errors.isEmpty {
            showMessage?(String(localized: "Mood: \(mode.name)"), .success)
        } else {
            let summary = errors.joined(separator: " ")
            lastError = summary
            showMessage?(String(localized: "Mood \(mode.name) partial: \(summary)"), .danger)
        }
    }

    func restore() async {
        if let forwardToMain { return forwardToMain(.restore) }
        guard !isTransitioning else { return }
        guard canRestore else {
            showMessage?(String(localized: "No active mood to restore"), .neutral)
            return
        }
        isTransitioning = true
        lastError = nil
        defer { isTransitioning = false }

        var remaining = snapshot ?? MoodSnapshot()
        var errors: [String] = []

        if let previousDesktop = remaining.previousDesktopIconsVisible {
            do {
                let current = await adapter.readDesktopIconsVisible()
                let shouldRestore: Bool
                if let applied = remaining.appliedDesktopIconsVisible {
                    guard let current else {
                        throw SystemActionFailure(String(localized: "Could not read desktop visibility. Left unchanged."))
                    }
                    shouldRestore = current == applied && current != previousDesktop
                } else {
                    shouldRestore = current.map { $0 != previousDesktop } ?? true
                }
                if shouldRestore {
                    try await adapter.setDesktopIconsVisible(previousDesktop)
                }
                remaining.previousDesktopIconsVisible = nil
                remaining.appliedDesktopIconsVisible = nil
                checkpoint(remaining)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if let previousDark = remaining.previousDarkMode {
            do {
                let current = try await adapter.readDarkMode()
                let shouldRestore: Bool
                if let applied = remaining.appliedDarkMode {
                    guard let current else {
                        throw SystemActionFailure(String(localized: "Could not read appearance. Check Automation access to System Events."))
                    }
                    shouldRestore = current == applied && current != previousDark
                } else {
                    shouldRestore = current.map { $0 != previousDark } ?? true
                }
                if shouldRestore {
                    try await adapter.setDarkMode(previousDark)
                }
                remaining.previousDarkMode = nil
                remaining.appliedDarkMode = nil
                checkpoint(remaining)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if let previousMic = remaining.previousMicMuted {
            do {
                if let uid = remaining.microphoneUID, let applied = remaining.appliedMicMuted {
                    guard let mic = await adapter.readMicrophone(), mic.uid == uid else {
                        throw SystemActionFailure(String(localized: "Select the original microphone and retry Restore."))
                    }
                    // A user adjustment supersedes our change, especially a manual mute.
                    if mic.muted == applied, mic.muted != previousMic {
                        try await adapter.setMicrophoneMuted(previousMic, uid: uid)
                    }
                } else {
                    errors.append(String(localized: "Old snapshot lacks a microphone identity. Check mute manually."))
                }
                remaining.previousMicMuted = nil
                remaining.microphoneUID = nil
                remaining.appliedMicMuted = nil
                checkpoint(remaining)
            } catch {
                errors.append(error.localizedDescription)
            }
        }

        if remaining.startedKeepAwake || remaining.previousAwakeUntil != nil {
            if awakeUntil?() == remaining.appliedAwakeUntil {
                let seconds = remaining.previousAwakeUntil?.timeIntervalSinceNow ?? 0
                setKeepAwake?(Int(ceil(min(480, max(0, seconds / 60)))))
            }
            remaining.startedKeepAwake = false
            remaining.previousAwakeUntil = nil
            remaining.appliedAwakeUntil = nil
            checkpoint(remaining)
        }

        if !remaining.hiddenBundleIDs.isEmpty {
            let toUnhide = MacMoodSystemAdapter.eligibleBundleIDs(from: remaining.hiddenBundleIDs)
            if !toUnhide.isEmpty {
                await adapter.unhideApps(bundleIDs: toUnhide)
            }
            remaining.hiddenBundleIDs = []
        }

        activeModeID = nil
        snapshot = remaining.isEmpty ? nil : remaining
        persistState()

        if errors.isEmpty {
            showMessage?(String(localized: "Restored Normal State"), .success)
        } else {
            let summary = errors.joined(separator: " ")
            lastError = summary
            showMessage?(String(localized: "Restore partial: \(summary)"), .danger)
        }
    }

    /// Clears a stuck restore snapshot without mutating any OS preferences.
    func discardRestoreState() {
        if let forwardToMain { return forwardToMain(.discardRestore) }
        guard !isTransitioning else { return }
        activeModeID = nil
        snapshot = nil
        lastError = nil
        persistState()
        showMessage?(String(localized: "Restore state discarded"), .neutral)
    }

    /// Cycles through configured modes (Focus → Present → Chill → Off → Focus).
    @discardableResult
    func cycleNextMode() async -> MoodMode? {
        guard !isTransitioning else { return activeMode }
        guard !modes.isEmpty else {
            if canRestore { await restore() }
            return nil
        }

        let selectable = modes.filter { !$0.isNeutral }
        let neutral = modes.first(where: \.isNeutral)
        guard !selectable.isEmpty else {
            if canRestore { await restore() }
            return neutral
        }

        guard let activeModeID else {
            let first = selectable[0]
            await activate(modeID: first.id)
            return first
        }

        guard let currentIndex = selectable.firstIndex(where: { $0.id == activeModeID }) else {
            let first = selectable[0]
            await activate(modeID: first.id)
            return first
        }

        let nextIndex = currentIndex + 1
        if nextIndex < selectable.count {
            let next = selectable[nextIndex]
            await activate(modeID: next.id)
            return next
        }

        await restore()
        return neutral
    }

    // MARK: - CRUD

    func addMode(_ mode: MoodMode) {
        if let forwardToMain { return forwardToMain(.add(mode)) }
        guard !modes.contains(where: { $0.id == mode.id }) else { return }
        let normalized = normalizedMode(mode)
        modes.append(normalized)
        persistModes()
    }

    func updateMode(_ mode: MoodMode) {
        if let forwardToMain { return forwardToMain(.update(mode)) }
        guard let index = modes.firstIndex(where: { $0.id == mode.id }) else { return }
        modes[index] = normalizedMode(mode)
        persistModes()
    }

    func deleteMode(id: UUID) {
        if let forwardToMain { return forwardToMain(.delete(id)) }
        replaceModes(modes.filter { $0.id != id }, ensureNeutral: false)
    }

    func resetDefaults() {
        if let forwardToMain { return forwardToMain(.reset) }
        replaceModes(MoodMode.builtInDefaults)
    }

    func replaceModes(_ newModes: [MoodMode], ensureNeutral: Bool = true) {
        guard forwardToMain == nil else { return }
        var seen = Set<UUID>()
        var updated = newModes.filter { seen.insert($0.id).inserted }.map(normalizedMode)
        if ensureNeutral && !updated.isEmpty && !updated.contains(where: \.isNeutral)
            && !seen.contains(MoodMode.offID)
        {
            updated.append(MoodMode.offDefault)
        }
        let removed = Set(modes.map(\.id)).subtracting(updated.map(\.id))
        modes = updated
        if let activeModeID, removed.contains(activeModeID) {
            self.activeModeID = nil
            persistState()
        }
        persistModes()
        if !removed.isEmpty { onRemovedModeIDs?(removed) }
    }

    private func normalizedMode(_ mode: MoodMode) -> MoodMode {
        var copy = mode
        let trimmedName = copy.name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.name = trimmedName.isEmpty ? String(localized: "Untitled Mood") : trimmedName
        let trimmedSymbol = copy.symbol.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.symbol = trimmedSymbol.isEmpty ? "sparkles" : trimmedSymbol
        copy.distractionBundleIDs = MoodMode.sanitizedBundleIDs(copy.distractionBundleIDs)
        if let minutes = copy.keepAwakeMinutes {
            copy.keepAwakeMinutes = min(480, max(0, minutes))
        }
        if let rawShortcut = copy.focusShortcutName?.trimmingCharacters(in: .whitespacesAndNewlines) {
            copy.focusShortcutName = rawShortcut.isEmpty ? nil : rawShortcut
        } else {
            copy.focusShortcutName = nil
        }
        return copy
    }

    // MARK: - Persistence

    private func persistModes() {
        if let data = try? JSONEncoder().encode(modes) {
            defaults.set(data, forKey: StorageKey.modes)
        }
    }

    private func persistState() {
        if let activeModeID {
            defaults.set(activeModeID.uuidString, forKey: StorageKey.activeModeID)
        } else {
            defaults.removeObject(forKey: StorageKey.activeModeID)
        }

        if let snapshot, !snapshot.isEmpty, let data = try? JSONEncoder().encode(snapshot) {
            defaults.set(data, forKey: StorageKey.snapshot)
        } else {
            defaults.removeObject(forKey: StorageKey.snapshot)
        }
        defaults.removeObject(forKey: StorageKey.appliedDesktopIconsVisible)
        defaults.removeObject(forKey: StorageKey.appliedDarkMode)
    }

    // MARK: - Launcher Integration

    nonisolated static func isMoodEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix(entryIDPrefix)
    }

    static func matches(_ rawQuery: String) -> Bool {
        MoodMode.matches(rawQuery)
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let query = MoodMode.parseQuery(rawQuery) else { return [] }
        switch query {
        case .restore:
            return [restoreEntry()]
        case .list:
            var rows = modes.map { modeEntry(for: $0) }
            if canRestore {
                rows.append(restoreEntry())
            }
            return rows
        case .mode(let filter):
            let matched = modes.filter { $0.name.lowercased().contains(filter) }
            var rows = matched.map { modeEntry(for: $0) }
            if canRestore, matched.contains(where: { $0.id == activeModeID }) {
                rows.append(restoreEntry())
            }
            return rows
        }
    }

    func actionTitle(for entry: AppEntry) -> String {
        if entry.id == Self.restoreEntryID {
            return String(localized: "Restore")
        }
        if let id = modeID(from: entry.id), id == activeModeID {
            return String(localized: "Reapply Mode")
        }
        return String(localized: "Activate Mode")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        core.paletteCoordinator.hidePalette(restoreFocus: true)
        if entry.id == Self.restoreEntryID {
            Task { @MainActor [weak self] in
                await self?.restore()
            }
            return
        }
        guard let id = modeID(from: entry.id) else { return }
        Task { @MainActor [weak self] in
            await self?.activate(modeID: id)
        }
    }

    func secondary(_ entry: AppEntry, core: AppCore) -> Bool {
        guard canRestore, entry.id != Self.restoreEntryID else { return false }
        core.paletteCoordinator.hidePalette(restoreFocus: true)
        Task { @MainActor [weak self] in
            await self?.restore()
        }
        return true
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        guard Self.isMoodEntry(entry) else { return nil }
        if entry.id == Self.restoreEntryID {
            return PopoverMenuContent(
                header: String(localized: "Privacy & Focus Shield"),
                items: [
                    PopoverMenuItem(
                        title: String(localized: "Restore Normal State"),
                        systemImage: "arrow.uturn.backward",
                        shortcut: "↵"
                    ) { [weak self] in
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                        Task { @MainActor [weak self] in
                            await self?.restore()
                        }
                    },
                    PopoverMenuItem(
                        title: String(localized: "Cycle Next Mode"),
                        systemImage: "arrow.triangle.2.circlepath"
                    ) { [weak self] in
                        core.paletteCoordinator.hidePalette(restoreFocus: true)
                        Task { @MainActor [weak self] in
                            await self?.cycleNextMode()
                        }
                    }
                ])
        }

        guard let id = modeID(from: entry.id), let mode = modes.first(where: { $0.id == id }) else {
            return nil
        }

        var items: [PopoverMenuItem] = [
            PopoverMenuItem(
                title: id == activeModeID ? String(localized: "Reapply \(mode.name)") : String(localized: "Activate \(mode.name)"),
                systemImage: mode.symbol,
                shortcut: "↵"
            ) { [weak self] in
                core.paletteCoordinator.hidePalette(restoreFocus: true)
                Task { @MainActor [weak self] in
                    await self?.activate(modeID: id)
                }
            }
        ]

        if canRestore {
            items.append(
                PopoverMenuItem(
                    title: String(localized: "Restore Normal State"),
                    systemImage: "arrow.uturn.backward",
                    shortcut: "⌘↵"
                ) { [weak self] in
                    core.paletteCoordinator.hidePalette(restoreFocus: true)
                    Task { @MainActor [weak self] in
                        await self?.restore()
                    }
                })
        }

        items.append(
            PopoverMenuItem(
                title: String(localized: "Cycle Next Mode"),
                systemImage: "arrow.triangle.2.circlepath"
            ) { [weak self] in
                core.paletteCoordinator.hidePalette(restoreFocus: true)
                Task { @MainActor [weak self] in
                    await self?.cycleNextMode()
                }
            })

        return PopoverMenuContent(header: mode.name, items: items)
    }

    private func modeEntry(for mode: MoodMode) -> AppEntry {
        let isActive = mode.id == activeModeID
        let subtitle = isActive
            ? String(localized: "Active · \(mode.summaryText)")
            : mode.summaryText
        return AppEntry(
            id: Self.entryIDPrefix + mode.id.uuidString,
            name: mode.name,
            url: URL(string: "ifinder://mood/\(mode.id.uuidString)")!,
            bundleID: nil,
            kind: .command,
            subtitle: subtitle,
            iconOverride: .tile(symbol: mode.symbol, tint: mode.tint))
    }

    private func restoreEntry() -> AppEntry {
        let subtitle: String
        if let active = activeMode {
            subtitle = String(localized: "Exit \(active.name) and restore changed settings")
        } else if canRestore {
            subtitle = String(localized: "Restore previously changed settings")
        } else {
            subtitle = String(localized: "No active mood to restore")
        }
        return AppEntry(
            id: Self.restoreEntryID,
            name: String(localized: "Restore Normal State"),
            url: URL(string: "ifinder://mood/restore")!,
            bundleID: nil,
            kind: .command,
            subtitle: subtitle,
            iconOverride: .tile(symbol: "arrow.uturn.backward", tint: .graphite))
    }

    private func modeID(from entryID: String) -> UUID? {
        guard entryID != Self.restoreEntryID, entryID.hasPrefix(Self.entryIDPrefix) else { return nil }
        return UUID(uuidString: String(entryID.dropFirst(Self.entryIDPrefix.count)))
    }
}
