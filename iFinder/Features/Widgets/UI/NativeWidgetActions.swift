import AppKit
import EventKit

extension WidgetCoordinator {
    func turnPage(_ direction: Int) {
        let count = settings.widgetLayout.pageCount
        guard count > 1 else { return }
        let next = (settings.widgetLayout.pageIndex + direction + count) % count
        settings.widgetLayout.selectPage(next)
        if core.palette.selectedWidget != nil { core.palette.selectedWidget = layout.visible.first?.kind }
    }

    private func seed(_ prefix: String) {
        core.paletteCoordinator.showPalette(mode: .launcher, seeding: prefix)
    }

    func nativeTitle(_ card: NativeWidget) -> String {
        switch card {
        case .focus: return String(localized: "Focus History")
        case .audio: return String(localized: "Switch audio output")
        case .moods: return CommandID.cycleMoodMode.name
        case .capture: return settings.notesEnabled ? CommandID.createNote.name : String(localized: "Scratchpad")
        case .shortcuts: return selectedShortcut?.name ?? card.title
        case .workspace: return CommandID.switchRoom.name
        case .swatches: return String(localized: "Pick Color")
        case .pins: return CommandID.clipboardHistory.name
        case .habit: return String(localized: "Check in")
        case .word: return CommandID.define.name
        case .sensors: return String(localized: "Privacy & Sound Settings")
        case .trash: return String(localized: "Open Trash")
        case .countdown, .photo, .daylight: return String(localized: "Manage Widgets")
        default: return card.title
        }
    }

    var selectedShortcut: AppEntry? {
        guard settings.appleShortcutsEnabled,
            let id = UserDefaults.standard.string(forKey: "widget.shortcut") else { return nil }
        return core.appleShortcutCoordinator.entries.first { $0.id == id }
    }

    func activateNative(_ card: NativeWidget) {
        switch card {
        case .focus:
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            core.timer.showFocusHistory()
        case .audio: seed("bt ")
        case .battery: openURL("x-apple.systempreferences:com.apple.Battery-Settings.extension")
        case .reminders: NativeToolWindow.open(.remind, input: "", core: core)
        case .moods: core.launcherCoordinator.runCommand(.cycleMoodMode)
        case .capture:
            if settings.notesEnabled { core.launcherCoordinator.runCommand(.createNote) }
            else {
                core.paletteCoordinator.hidePalette(restoreFocus: false)
                NativeShelf.shared.showScratchpad()
            }
        case .shortcuts:
            if let selectedShortcut, let id = AppleShortcut.id(fromEntryID: selectedShortcut.id) {
                core.appleShortcutCoordinator.run(id: id)
            } else { showSettings(.appleShortcuts) }
        case .workspace:
            guard settings.windowManagementEnabled else { return showSettings(.windowManagement) }
            core.launcherCoordinator.runCommand(.switchRoom)
        case .shelf:
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            NativeShelf.shared.show()
        case .downloads:
            guard let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            NSWorkspace.shared.open(folder)
        case .pins:
            guard settings.clipboardEnabled else { return showSettings(.clipboard) }
            core.paletteCoordinator.navigate(to: .clipboard)
        case .countdown, .photo, .daylight: showSettings()
        case .today:
            if settings.calendarEnabled { core.calendarCoordinator.showSchedule() } else { openApp("com.apple.iCal") }
        case .storage: NativeToolWindow.open(.drives, input: "", core: core)
        case .connection: seed("wifi")
        case .swatches: seed("color")
        case .year: openApp("com.apple.iCal")
        case .habit:
            let defaults = UserDefaults.standard
            var days = Set(defaults.stringArray(forKey: "widget.habitDays") ?? [])
            let today = NativeWidget.dayKey(Date())
            if days.remove(today) == nil { days.insert(today) }
            defaults.set(Array(days.sorted().suffix(366)), forKey: "widget.habitDays")
        case .word: openURL("dict://" + NativeWidget.word(on: Date()))
        case .breathing:
            if core.timer.snapshot == nil {
                core.timer.startCountdown(seconds: 60, label: NativeWidget.breathingTimerTag)
            } else { seed("timer") }
        case .sensors: openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .trash:
            let trashURL = FileManager.default.homeDirectoryForCurrentUser
                .appending(path: ".Trash", directoryHint: .isDirectory)
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            NSWorkspace.shared.open(trashURL)
        }
    }

    typealias NativeAction = (String, String, @MainActor @Sendable () -> Void)

    func nativeOptions(_ card: NativeWidget) -> [NativeAction] {
        var actions: [NativeAction] = []
        func option(
            _ title: String, _ symbol: String, _ action: @escaping @MainActor @Sendable () -> Void
        ) {
            actions.append((title, symbol, action))
        }
        switch card {
        case .focus:
            let timer = core.timer
            guard let snapshot = timer.snapshot else {
                option(String(localized: "Start Pomodoro"), "play.fill") {
                    if timer.snapshot == nil { timer.startPomodoro() }
                }
                return actions
            }
            option(
                snapshot.isRunning ? String(localized: "Pause") : String(localized: "Resume"),
                snapshot.isRunning ? "pause" : "play"
            ) {
                if snapshot.isRunning { timer.pause() } else { timer.resume() }
            }
            if snapshot.kind.isPomodoro {
                option(String(localized: "Skip"), "forward.end") { timer.skipPhase() }
            }
            if snapshot.kind != .stopwatch {
                option("+5 min", "plus") { timer.extendActive(by: 300) }
            }
            option(String(localized: "Stop"), "stop") { timer.stop() }
        case .capture:
            option(String(localized: "Reminders"), "checklist") { self.activateNative(.reminders) }
            option(String(localized: "Scratchpad"), "note.text") {
                self.core.paletteCoordinator.hidePalette(restoreFocus: false)
                NativeShelf.shared.showScratchpad()
            }
        case .moods:
            for mode in core.moodModes.modes {
                let modeID = mode.id
                option(mode.name, mode.symbol) {
                    self.core.paletteCoordinator.hidePalette(restoreFocus: false)
                    Task { await self.core.moodModes.activate(modeID: modeID) }
                }
            }
        case .shortcuts where settings.appleShortcutsEnabled:
            for entry in core.appleShortcutCoordinator.entries {
                let entryID = entry.id
                option(entry.name, "pin") {
                    UserDefaults.standard.set(entryID, forKey: "widget.shortcut")
                    self.core.showMessage(String(localized: "Pinned"))
                }
            }
        case .workspace where settings.windowManagementEnabled:
            for room in core.rooms.rooms {
                let roomID = room.id
                option(room.name, "door.left.hand.open") {
                    self.core.roomCoordinator.enterRoom(id: roomID)
                }
            }
        case .pins where settings.clipboardEnabled:
            for (index, row) in core.clipboardStore.items.filter(\.isPinned).prefix(8).enumerated() {
                let rowID = row.id
                option(String(localized: "Paste") + " #\(index + 1)", "pin") {
                    guard self.settings.clipboardEnabled,
                        let live = self.core.clipboardStore.items.first(where: { $0.id == rowID && $0.isPinned })
                    else { return }
                    self.core.clipboardCoordinator.perform(.paste, on: live)
                }
            }
        case .audio:
            option(CommandID.cycleBluetoothAudio.name, "arrow.triangle.2.circlepath") {
                self.core.launcherCoordinator.runCommand(.cycleBluetoothAudio)
            }
        case .today:
            option(String(localized: "New Event"), "calendar.badge.plus") {
                NativeToolWindow.open(.event, input: "", core: self.core)
            }
        case .swatches:
            for value in core.launcherUtilities.recentColors {
                let hex = ColorFormat.primary(for: value).string(for: value)
                option(hex, "doc.on.doc") { self.copy(hex) }
            }
        case .sensors:
            option(String(localized: "Microphone Privacy"), "mic") {
                self.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
            }
            option(String(localized: "Camera Privacy"), "video") {
                self.openURL("x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
            }
            option(String(localized: "Sound Settings"), "speaker.wave.2") {
                self.openURL("x-apple.systempreferences:com.apple.Sound-Settings.extension")
            }
        default:
            break
        }
        return actions
    }
}
