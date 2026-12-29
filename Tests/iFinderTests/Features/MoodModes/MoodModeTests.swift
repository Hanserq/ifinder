import Foundation
import Testing

@testable import iFinder

@MainActor
private final class MockMoodSystemAdapter: MoodSystemAdapter {
    var desktopIconsVisible: Bool? = true
    var darkMode: Bool? = false
    var micMuted: Bool? = false
    var micUID = "first"
    var onDesktopWrite: (() -> Void)?

    var desktopReadCount = 0
    var darkModeReadCount = 0
    var micReadCount = 0

    var desktopWrites: [Bool] = []
    var darkModeWrites: [Bool] = []
    var micWrites: [Bool] = []
    var distractionCalls: [(action: MoodDistractionAction, bundleIDs: [String])] = []
    var unhideCalls: [[String]] = []
    var shortcutCalls: [String] = []

    var hiddenReturnValue: [String] = []
    var failDesktopWrite: Error?
    var failDarkModeWrite: Error?
    var failMicWrite: Error?

    func readDesktopIconsVisible() async -> Bool? {
        desktopReadCount += 1
        return desktopIconsVisible
    }

    func setDesktopIconsVisible(_ visible: Bool) async throws {
        onDesktopWrite?()
        if let failDesktopWrite { throw failDesktopWrite }
        desktopWrites.append(visible)
        desktopIconsVisible = visible
    }

    func readDarkMode() async -> Bool? {
        darkModeReadCount += 1
        return darkMode
    }

    func setDarkMode(_ dark: Bool) async throws {
        if let failDarkModeWrite { throw failDarkModeWrite }
        darkModeWrites.append(dark)
        darkMode = dark
    }

    func readMicrophone() async -> (uid: String, muted: Bool)? {
        micReadCount += 1
        return micMuted.map { (micUID, $0) }
    }

    func setMicrophoneMuted(_ muted: Bool, uid: String) async throws {
        #expect(uid == micUID)
        if let failMicWrite { throw failMicWrite }
        micWrites.append(muted)
        micMuted = muted
    }

    func applyDistractionAction(
        _ action: MoodDistractionAction, bundleIDs: [String]
    ) async -> [String] {
        distractionCalls.append((action, bundleIDs))
        if action == .hide {
            return hiddenReturnValue.isEmpty ? bundleIDs : hiddenReturnValue
        }
        return []
    }

    func unhideApps(bundleIDs: [String]) async {
        unhideCalls.append(bundleIDs)
    }

    func runFocusShortcut(name: String) async throws {
        shortcutCalls.append(name)
    }
}

@Suite("Mood Modes")
@MainActor
struct MoodModeTests {
    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "iFinder.MoodModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test func builtInDefaultsMatchSpecification() {
        let defaults = MoodMode.builtInDefaults
        #expect(defaults.map(\.name) == ["Focus", "Present", "Chill", "Off"])

        let focus = defaults[0]
        #expect(focus.symbol == "brain.head.profile")
        #expect(focus.hideDesktopIcons == nil)
        #expect(focus.appearance == .keep)
        #expect(focus.muteMicrophone == nil)
        #expect(focus.keepAwakeMinutes == 60)
        #expect(focus.lockPrivateVault == false)
        #expect(focus.distractionAction == .hide)
        #expect(focus.isBuiltIn == true)

        let present = defaults[1]
        #expect(present.symbol == "rectangle.on.rectangle.slash")
        #expect(present.hideDesktopIcons == true)
        #expect(present.appearance == .dark)
        #expect(present.muteMicrophone == true)
        #expect(present.keepAwakeMinutes == 60)
        #expect(present.lockPrivateVault == true)
        #expect(present.distractionAction == .hide)

        let chill = defaults[2]
        #expect(chill.symbol == "cup.and.saucer")
        #expect(chill.hideDesktopIcons == false)
        #expect(chill.appearance == .keep)
        #expect(chill.muteMicrophone == false)
        #expect(chill.keepAwakeMinutes == 0)
        #expect(chill.lockPrivateVault == false)
        #expect(chill.distractionAction == .none)

        let off = defaults[3]
        #expect(off.id == MoodMode.offID)
        #expect(off.symbol == "desktopcomputer")
        #expect(off.isBuiltIn == true)
        #expect(off.isNeutral == true)
    }

    @Test func snapshotCapturesAndRestoresOnlyChangedFields() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        var keepAwakeCalls: [Int] = []
        var vaultLockCount = 0

        let service = MoodModeService(
            defaults: defaults,
            adapter: adapter,
            lockPrivateVault: { vaultLockCount += 1 },
            setKeepAwake: { keepAwakeCalls.append($0) })

        await service.activate(modeID: MoodMode.focusID)

        #expect(service.activeModeID == MoodMode.focusID)
        #expect(adapter.desktopReadCount == 0)
        #expect(adapter.darkModeReadCount == 0)
        #expect(adapter.micReadCount == 0)
        #expect(adapter.desktopWrites.isEmpty)
        #expect(adapter.darkModeWrites.isEmpty)
        #expect(adapter.micWrites.isEmpty)
        #expect(vaultLockCount == 0)
        #expect(keepAwakeCalls == [60])
        #expect(service.snapshot == MoodSnapshot(startedKeepAwake: true))

        await service.restore()

        #expect(service.activeModeID == nil)
        #expect(service.snapshot == nil)
        #expect(adapter.desktopWrites.isEmpty)
        #expect(adapter.darkModeWrites.isEmpty)
        #expect(adapter.micWrites.isEmpty)
        #expect(adapter.unhideCalls.isEmpty)
        #expect(keepAwakeCalls == [60, 0])
    }

    @Test func switchingFocusToPresentPreservesOriginalSnapshot() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        adapter.desktopIconsVisible = true
        adapter.darkMode = false
        adapter.micMuted = false
        var keepAwakeCalls: [Int] = []
        var vaultLockCount = 0

        let service = MoodModeService(
            defaults: defaults,
            adapter: adapter,
            lockPrivateVault: { vaultLockCount += 1 },
            setKeepAwake: { keepAwakeCalls.append($0) })

        var focus = MoodMode.builtInDefaults[0]
        focus.distractionBundleIDs = ["com.discord.Discord"]
        service.updateMode(focus)

        var present = MoodMode.builtInDefaults[1]
        present.distractionBundleIDs = ["com.tinyspeck.slackmacgap"]
        service.updateMode(present)

        let lightMode = MoodMode(
            name: "Bright",
            symbol: "sun.max.fill",
            tint: .yellow,
            appearance: .light)
        service.addMode(lightMode)

        await service.activate(modeID: focus.id)
        await service.activate(modeID: present.id)
        // Switching to a third mode that changes appearance must keep the original `false`.
        await service.activate(modeID: lightMode.id)

        #expect(vaultLockCount == 1)
        #expect(
            service.snapshot == MoodSnapshot(
                previousDesktopIconsVisible: true,
                previousDarkMode: false,
                appliedDesktopIconsVisible: false, appliedDarkMode: false,
                previousMicMuted: false,
                microphoneUID: "first",
                appliedMicMuted: true,
                hiddenBundleIDs: ["com.discord.Discord", "com.tinyspeck.slackmacgap"],
                startedKeepAwake: true))

        await service.restore()

        #expect(adapter.desktopWrites == [false, true])
        #expect(adapter.darkModeWrites == [true, false])
        #expect(adapter.micWrites == [true, false])
        #expect(adapter.unhideCalls == [["com.discord.Discord", "com.tinyspeck.slackmacgap"]])
        #expect(keepAwakeCalls == [60, 60, 0])
        #expect(service.snapshot == nil)
        #expect(service.activeModeID == nil)
    }

    @Test func protectedBundleIDsAreNeverHiddenOrQuit() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let protected: [String] = [
            "local.hanser.ifinder",
            "local.hanser.ifinder.dev",
            "com.apple.finder",
            "com.apple.loginwindow",
            "com.apple.WindowServer"
        ]
        for bundleID in protected {
            #expect(MoodMode.isProtectedBundleID(bundleID))
            #expect(MoodMode.isProtectedBundleID(bundleID.uppercased()))
        }
        #expect(MacMoodSystemAdapter.eligibleBundleIDs(from: protected + ["com.discord.Discord"]) == ["com.discord.Discord"])

        let adapter = MockMoodSystemAdapter()
        let service = MoodModeService(defaults: defaults, adapter: adapter)

        let hideMode = MoodMode(
            name: "Hide Test",
            symbol: "eye.slash",
            tint: .blue,
            distractionAction: .hide,
            distractionBundleIDs: protected + ["com.discord.Discord"])
        let quitMode = MoodMode(
            name: "Quit Test",
            symbol: "xmark.circle",
            tint: .red,
            distractionAction: .quit,
            distractionBundleIDs: protected)
        service.addMode(hideMode)
        service.addMode(quitMode)

        await service.activate(modeID: hideMode.id)
        #expect(adapter.distractionCalls.count == 1)
        #expect(adapter.distractionCalls[0].action == .hide)
        #expect(adapter.distractionCalls[0].bundleIDs == ["com.discord.Discord"])

        await service.activate(modeID: quitMode.id)
        // All targets were protected, so the adapter is not called for quitMode.
        #expect(adapter.distractionCalls.count == 1)
    }

    @Test func hideVersusQuitDistractionSemantics() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        let service = MoodModeService(defaults: defaults, adapter: adapter)

        let quitMode = MoodMode(
            name: "Quit Distractions",
            symbol: "xmark.app",
            tint: .red,
            distractionAction: .quit,
            distractionBundleIDs: ["com.discord.Discord"])
        let noneMode = MoodMode(
            name: "No Distraction Action",
            symbol: "circle",
            tint: .gray,
            distractionAction: .none,
            distractionBundleIDs: ["com.tinyspeck.slackmacgap"])
        service.addMode(quitMode)
        service.addMode(noneMode)

        await service.activate(modeID: quitMode.id)
        #expect(adapter.distractionCalls.count == 1)
        #expect(adapter.distractionCalls[0].action == .quit)
        #expect(adapter.distractionCalls[0].bundleIDs == ["com.discord.Discord"])
        #expect(service.snapshot == nil)

        await service.restore()
        #expect(adapter.unhideCalls.isEmpty)

        await service.activate(modeID: noneMode.id)
        #expect(adapter.distractionCalls.count == 1)
    }

    @Test func invalidAndFlagLikeShortcutNamesAreRejected() async {
        let invalid: [String] = [
            "",
            "   ",
            "-help",
            "--list",
            "Focus\nMode",
            "Bad\u{0000}Name",
            String(repeating: "a", count: MoodMode.maxShortcutNameLength + 1)
        ]
        for candidate in invalid {
            #expect(MoodMode.sanitizedShortcutName(candidate) == nil)
        }
        #expect(MoodMode.sanitizedShortcutName("  Work Focus  ") == "Work Focus")
        #expect(MoodMode.sanitizedShortcutName("Do Not Disturb") == "Do Not Disturb")

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        var messages: [(String, DialogTone)] = []
        let service = MoodModeService(
            defaults: defaults,
            adapter: adapter,
            showMessage: { messages.append(($0, $1)) })

        let badMode = MoodMode(
            name: "Bad Shortcut",
            symbol: "exclamationmark.triangle",
            tint: .red,
            focusShortcutName: "--delete-all")
        let goodMode = MoodMode(
            name: "Good Shortcut",
            symbol: "moon.fill",
            tint: .indigo,
            focusShortcutName: "  Work Focus ")
        service.addMode(badMode)
        service.addMode(goodMode)

        await service.activate(modeID: badMode.id)
        #expect(adapter.shortcutCalls.isEmpty)
        #expect(service.lastError != nil)
        #expect(messages.last?.1 == .danger)

        await service.activate(modeID: goodMode.id)
        #expect(adapter.shortcutCalls == ["Work Focus"])
        #expect(service.lastError == nil)
    }

    @Test func cycleNextModeWrapsThroughAllModesAndRestore() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        let service = MoodModeService(defaults: defaults, adapter: adapter)

        let first = await service.cycleNextMode()
        #expect(first?.id == MoodMode.focusID)

        let second = await service.cycleNextMode()
        #expect(second?.id == MoodMode.presentID)

        let third = await service.cycleNextMode()
        #expect(third?.id == MoodMode.chillID)

        let restored = await service.cycleNextMode()
        #expect(restored?.id == MoodMode.offID)
        #expect(restored?.isNeutral == true)
        #expect(service.activeModeID == nil)
        #expect(service.activeOrNeutralID == MoodMode.offID)
        #expect(service.snapshot == nil)

        let restarted = await service.cycleNextMode()
        #expect(restarted?.id == MoodMode.focusID)
    }

    @Test func persistenceRoundTripsModesActiveIDAndSnapshot() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter1 = MockMoodSystemAdapter()
        adapter1.darkMode = true
        adapter1.micMuted = true
        let service1 = MoodModeService(
            defaults: defaults, adapter: adapter1, lockPrivateVault: {}, setKeepAwake: { _ in })

        let custom = MoodMode(
            name: "Writing",
            symbol: "pencil.line",
            tint: .purple,
            hideDesktopIcons: true,
            appearance: .light,
            muteMicrophone: false,
            keepAwakeMinutes: 90,
            lockPrivateVault: true,
            distractionAction: .hide,
            distractionBundleIDs: ["com.discord.Discord"],
            focusShortcutName: "Writing Focus")
        service1.addMode(custom)
        await service1.activate(modeID: custom.id)

        let adapter2 = MockMoodSystemAdapter()
        let service2 = MoodModeService(defaults: defaults, adapter: adapter2)

        #expect(service2.modes.count == 5)
        #expect(service2.modes.last == custom)
        #expect(service2.activeModeID == custom.id)
        #expect(
            service2.snapshot == MoodSnapshot(
                previousDesktopIconsVisible: true,
                previousDarkMode: true,
                appliedDesktopIconsVisible: false, appliedDarkMode: false,
                previousMicMuted: true,
                microphoneUID: "first",
                appliedMicMuted: false,
                hiddenBundleIDs: ["com.discord.Discord"],
                startedKeepAwake: true))
    }

    @Test func crudOperationsPersistEmptyListAndResetDefaults() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = MoodModeService(defaults: defaults, adapter: MockMoodSystemAdapter())
        #expect(service.modes.count == 4)

        var custom = MoodMode(name: "  Gaming  ", symbol: "gamecontroller", tint: .green)
        service.addMode(custom)
        #expect(service.modes.count == 5)
        #expect(service.modes.last?.name == "Gaming")

        custom = service.modes.last!
        custom.appearance = .dark
        custom.keepAwakeMinutes = 120
        service.updateMode(custom)
        #expect(service.modes.last?.appearance == .dark)
        #expect(service.modes.last?.keepAwakeMinutes == 120)

        for id in service.modes.map(\.id) {
            service.deleteMode(id: id)
        }
        #expect(service.modes.isEmpty)

        // An intentionally empty persisted list must stay empty until resetDefaults().
        let reloaded = MoodModeService(defaults: defaults, adapter: MockMoodSystemAdapter())
        #expect(reloaded.modes.isEmpty)

        reloaded.resetDefaults()
        #expect(reloaded.modes.count == 4)
        #expect(reloaded.modes.map(\.id) == MoodMode.builtInDefaults.map(\.id))
    }

    @Test func launcherQueryMatchingAndOrdinaryWordRejection() async {
        let valid: [(String, MoodQuery)] = [
            ("shield", .list),
            ("Shield", .list),
            ("privacy shield", .list),
            ("  Privacy   Shield ", .list),
            ("present", .mode("present")),
            ("mood", .list),
            ("mood focus", .mode("focus")),
            ("MOOD  off", .restore),
            ("mood restore", .restore)
        ]
        for (query, expected) in valid {
            #expect(MoodMode.matches(query))
            #expect(MoodMode.parseQuery(query) == expected)
        }

        let rejected = [
            "",
            "   ",
            "moody",
            "moods",
            "presentation",
            "presenting",
            "shielded",
            "shields",
            "privacy"
        ]
        for query in rejected {
            #expect(!MoodMode.matches(query))
            #expect(MoodMode.parseQuery(query) == nil)
        }

        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let service = MoodModeService(defaults: defaults, adapter: MockMoodSystemAdapter())
        let listEntries = service.entries(for: "mood")
        #expect(listEntries.count == 4)
        #expect(listEntries.allSatisfy { $0.id.hasPrefix(MoodModeService.entryIDPrefix) })

        let presentEntries = service.entries(for: "present")
        #expect(presentEntries.map(\.name) == ["Present"])

        await service.activate(modeID: MoodMode.focusID)
        let activeList = service.entries(for: "shield")
        #expect(activeList.last?.id == MoodModeService.restoreEntryID)
        #expect(service.actionTitle(for: activeList[0]) == "Reapply Mode")
        #expect(service.actionTitle(for: activeList.last!) == "Restore")

        let offEntries = service.entries(for: "mood off")
        #expect(offEntries.map(\.id) == [MoodModeService.restoreEntryID])
    }

    @Test func settingsForwardsEditsAndActionsWithoutTouchingSystemOrWritingSnapshots() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adapter = MockMoodSystemAdapter()
        let child = MoodModeService(defaults: defaults, adapter: adapter)
        var commands: [MoodSettingsCommand] = []
        child.forwardToMain = { commands.append($0) }
        let custom = MoodMode(name: "Work", symbol: "star", tint: .green)
        child.addMode(custom)
        child.updateMode(custom)
        child.deleteMode(id: custom.id)
        child.resetDefaults()
        await child.activate(modeID: MoodMode.presentID)
        await child.restore()
        #expect(commands.count == 6)
        #expect(adapter.desktopWrites.isEmpty)
        #expect(adapter.micWrites.isEmpty)
        #expect(defaults.data(forKey: "moodModes.modes") == nil)
        #expect(defaults.data(forKey: "moodModes.snapshot") == nil)
        let owner = MoodModeService(defaults: defaults, adapter: adapter)
        owner.addMode(custom)
        await owner.activate(modeID: custom.id)
        let data = try JSONEncoder().encode(SettingsWire.ToSettings.mood(owner.settingsState))
        guard case .mood(let state) = try JSONDecoder().decode(SettingsWire.ToSettings.self, from: data)
        else { Issue.record("Missing mood state"); return }
        child.adopt(state)
        #expect(child.activeMode == custom)
        #expect(child.canRestore)
        var removed: Set<UUID> = []
        owner.onRemovedModeIDs = { removed.formUnion($0) }
        owner.resetDefaults()
        #expect(removed == [custom.id])
        #expect(owner.activeModeID == nil)
    }

    @Test func restoreCannotUnmuteAnotherMicrophoneAndCanRetryAfterRestart() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adapter = MockMoodSystemAdapter()
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})
        await owner.activate(modeID: MoodMode.presentID)
        adapter.micUID = "second"
        await owner.restore()
        #expect(adapter.micWrites == [true])
        #expect(owner.canRestore)
        #expect(owner.activeOrNeutralID == nil)
        let next = MoodModeService(defaults: defaults, adapter: adapter)
        adapter.micUID = "first"
        await next.restore()
        #expect(adapter.micWrites == [true, false])
        #expect(!next.canRestore)
    }

    @Test func recordsBeforeMutatingAndSkipsUnreadableOrUnchangedPreferences() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adapter = MockMoodSystemAdapter()
        adapter.darkMode = nil
        adapter.micMuted = true
        adapter.onDesktopWrite = {
            let data = defaults.data(forKey: "moodModes.snapshot")
            let saved = data.flatMap { try? JSONDecoder().decode(MoodSnapshot.self, from: $0) }
            #expect(saved?.previousDesktopIconsVisible == true)
        }
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})
        await owner.activate(modeID: MoodMode.presentID)
        #expect(adapter.desktopWrites == [false])
        #expect(adapter.micWrites.isEmpty)
        #expect(adapter.darkModeWrites.isEmpty)
        #expect(owner.lastError != nil)
    }

    @Test func restorePreservesNewManualKeepAwake() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var deadline: Date? = Date().addingTimeInterval(600)
        var calls: [Int] = []
        let owner = MoodModeService(defaults: defaults, adapter: MockMoodSystemAdapter())
        owner.awakeUntil = { deadline }
        owner.setKeepAwake = { minutes in
            calls.append(minutes)
            deadline = Date().addingTimeInterval(Double(minutes * 60))
        }
        await owner.activate(modeID: MoodMode.focusID)
        await owner.restore()
        #expect(calls == [60, 10])
        await owner.activate(modeID: MoodMode.focusID)
        deadline = Date().addingTimeInterval(120)
        await owner.restore()
        #expect(calls == [60, 10, 60])
    }

    @Test func allIconTintsRoundTripThroughRawValue() {
        let allTints: [IconTint] = [
            .gray, .graphite, .blue, .cyan, .mint, .green,
            .yellow, .orange, .red, .pink, .purple, .indigo, .brown
        ]
        for tint in allTints {
            let mode = MoodMode(name: "Tint Test", symbol: "circle", tint: tint)
            #expect(mode.tint == tint)
            #expect(MoodMode.iconTint(for: mode.tintRaw) == tint)
        }
    }

    @Test func proxyInitDoesNotLoadStaleSnapshotFromDefaults() throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let stale = MoodSnapshot(
            previousDesktopIconsVisible: true,
            previousDarkMode: false,
            previousMicMuted: false,
            microphoneUID: "first",
            appliedMicMuted: true,
            startedKeepAwake: true)
        defaults.set(try JSONEncoder().encode(stale), forKey: "moodModes.snapshot")

        let proxy = MoodModeService(defaults: defaults, adapter: MockMoodSystemAdapter(), isProxy: true)
        #expect(proxy.snapshot == nil)
    }

    @Test func micFailureClearsSnapshotMicStateAndPreservesPriorAppliedMicState() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        adapter.failMicWrite = SystemActionFailure("mic write failed")
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})

        await owner.activate(modeID: MoodMode.presentID)
        #expect(owner.lastError != nil)
        #expect(owner.snapshot?.previousMicMuted == nil)
        #expect(owner.snapshot?.microphoneUID == nil)
        #expect(owner.snapshot?.appliedMicMuted == nil)

        // When switching from a mode that applied mute to one whose unmute fails, keep prior applied state.
        adapter.failMicWrite = nil
        await owner.activate(modeID: MoodMode.presentID)
        #expect(owner.snapshot?.previousMicMuted == false)
        #expect(owner.snapshot?.microphoneUID == "first")
        #expect(owner.snapshot?.appliedMicMuted == true)

        adapter.failMicWrite = SystemActionFailure("mic unmute failed")
        await owner.activate(modeID: MoodMode.chillID)
        #expect(owner.snapshot?.previousMicMuted == false)
        #expect(owner.snapshot?.microphoneUID == "first")
        #expect(owner.snapshot?.appliedMicMuted == true)

        adapter.failMicWrite = nil
        await owner.restore()
        #expect(adapter.micWrites == [true, false])
        #expect(owner.snapshot == nil)
    }

    @Test func restoreRetriesUnreadableAppearanceAfterRelaunch() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let adapter = MockMoodSystemAdapter()
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})
        await owner.activate(modeID: MoodMode.presentID)
        #expect(defaults.object(forKey: "moodModes.appliedDesktopIconsVisible") == nil)
        #expect(defaults.object(forKey: "moodModes.appliedDarkMode") == nil)
        adapter.darkMode = nil
        let reopened = MoodModeService(defaults: defaults, adapter: adapter)
        await reopened.restore()
        #expect(adapter.darkModeWrites == [true])
        #expect(reopened.snapshot?.appliedDarkMode == true)
        adapter.darkMode = true
        await reopened.restore()
        #expect(adapter.darkModeWrites == [true, false])
        #expect(reopened.snapshot == nil)
    }

    @Test func restorePreservesUnreadableDesktopAndMicrophoneAndMigratesLegacyCompanionKeys() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})
        await owner.activate(modeID: MoodMode.presentID)
        #expect(defaults.object(forKey: "moodModes.appliedDesktopIconsVisible") == nil)
        #expect(defaults.object(forKey: "moodModes.appliedDarkMode") == nil)

        adapter.desktopIconsVisible = nil
        adapter.micMuted = nil
        await owner.restore()
        #expect(adapter.desktopWrites == [false])
        #expect(adapter.micWrites == [true])
        #expect(owner.snapshot?.appliedDesktopIconsVisible == false)
        #expect(owner.snapshot?.appliedMicMuted == true)

        adapter.desktopIconsVisible = false
        adapter.micMuted = true
        await owner.restore()
        #expect(adapter.desktopWrites == [false, true])
        #expect(adapter.micWrites == [true, false])
        #expect(owner.snapshot == nil)

        // Legacy 0.3.3 snapshot without embedded applied* keys migrates companion keys and clears them on persist.
        let legacyJSON = Data(
            """
            {
              "previousDesktopIconsVisible": true,
              "previousDarkMode": false,
              "hiddenBundleIDs": [],
              "startedKeepAwake": false
            }
            """.utf8)
        defaults.set(legacyJSON, forKey: "moodModes.snapshot")
        defaults.set(false, forKey: "moodModes.appliedDesktopIconsVisible")
        defaults.set(true, forKey: "moodModes.appliedDarkMode")

        let migratedAdapter = MockMoodSystemAdapter()
        migratedAdapter.desktopIconsVisible = true // user manually restored desktop icons
        migratedAdapter.darkMode = nil // unreadable appearance forces checkpoint
        let migrated = MoodModeService(defaults: defaults, adapter: migratedAdapter)
        #expect(migrated.snapshot?.appliedDesktopIconsVisible == false)
        #expect(migrated.snapshot?.appliedDarkMode == true)
        await migrated.restore()
        #expect(migratedAdapter.desktopWrites.isEmpty)
        #expect(migratedAdapter.darkModeWrites.isEmpty)
        #expect(defaults.object(forKey: "moodModes.appliedDesktopIconsVisible") == nil)
        #expect(defaults.object(forKey: "moodModes.appliedDarkMode") == nil)
        #expect(migrated.snapshot?.appliedDarkMode == true)
    }

    @Test func restoreRespectsDesktopAndDarkModeDriftAndSupportsLegacySnapshots() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let adapter = MockMoodSystemAdapter()
        let owner = MoodModeService(defaults: defaults, adapter: adapter, lockPrivateVault: {})
        await owner.activate(modeID: MoodMode.presentID)
        #expect(adapter.desktopWrites == [false])
        #expect(adapter.darkModeWrites == [true])

        // Simulate the user manually overriding both preferences while the mood is active.
        adapter.desktopIconsVisible = true
        adapter.darkMode = false
        await owner.restore()
        #expect(adapter.desktopWrites == [false])
        #expect(adapter.darkModeWrites == [true])
        #expect(owner.snapshot == nil)

        // Legacy persisted snapshot without applied* keys still restores unconditionally.
        let legacySnapshot = MoodSnapshot(previousDesktopIconsVisible: true, previousDarkMode: false)
        defaults.set(try JSONEncoder().encode(legacySnapshot), forKey: "moodModes.snapshot")
        defaults.removeObject(forKey: "moodModes.appliedDesktopIconsVisible")
        defaults.removeObject(forKey: "moodModes.appliedDarkMode")

        let legacyAdapter = MockMoodSystemAdapter()
        legacyAdapter.desktopIconsVisible = false
        legacyAdapter.darkMode = true
        let legacy = MoodModeService(defaults: defaults, adapter: legacyAdapter)
        await legacy.restore()
        #expect(legacyAdapter.desktopWrites == [true])
        #expect(legacyAdapter.darkModeWrites == [false])
        #expect(legacy.snapshot == nil)
    }

    @Test func blockedStdinDoesNotDelayWatchdogAndLargeRepliesDrain() async {
        let perl = URL(filePath: "/usr/bin/perl")
        let payload = Data(repeating: 65, count: 524288)
        let start = ContinuousClock.now
        let stalled = await CommandProbe.run(executable: perl, arguments: ["-e", "sleep 10"],
            input: payload, timeout: .milliseconds(200))
        #expect(stalled.status != 0)
        #expect(start.duration(to: .now) < .seconds(5))
        let duplex = await CommandProbe.run(executable: perl, arguments: [
            "-e", "$| = 1; print 'x' x 524288; local $/; my $in = <STDIN>; print length($in);"
        ], input: payload, timeout: .seconds(5))
        #expect(duplex.status == 0)
        #expect(duplex.output.hasSuffix("524288"))
    }

    @Test func commandProbeKillsHungProcessOnTimeoutAndDrainsVerboseOutput() async {
        let perl = URL(filePath: "/usr/bin/perl")
        let clock = ContinuousClock()
        let start = clock.now
        let hung = await CommandProbe.run(
            executable: perl,
            arguments: ["-e", "$SIG{TERM}='IGNORE'; sleep 30;"],
            timeout: .milliseconds(200))
        let elapsed = start.duration(to: clock.now)
        #expect(hung.status != 0)
        #expect(elapsed < .seconds(5))

        let drained = await CommandProbe.run(
            executable: perl,
            arguments: ["-e", "print 'x' x (2 * 1048576 + 4096)"],
            timeout: .seconds(5),
            truncateExcessOutput: true)
        #expect(drained.status == 0)
        #expect(drained.wasTruncated)
        #expect(drained.output.utf8.count == CommandProbe.maximumOutputBytes)

        let capped = await CommandProbe.run(
            executable: perl,
            arguments: ["-e", "print 'x' x (2 * 1048576 + 262144)"],
            timeout: .seconds(5))
        #expect(!capped.wasTruncated)
        #expect(capped.status != 0)
    }
}
