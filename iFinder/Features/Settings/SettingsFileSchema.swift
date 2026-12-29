import DictationCore
import Foundation

/// Where each settings.json key lives; exhaustive, so a new key fails to build until it is bound.
@MainActor
enum SettingsFileSchema {
    static func bindings(
        settings: AppSettings, ai: AISettingsStore, quickActions: QuickActionSettingsStore,
        shortcuts: HotKeySettingsFile, launcher: LauncherSettingsFile,
        windowManagement: WindowManagementSettingsFile,
        moodModes: MoodModeService? = nil
    ) -> [SettingsFileBinding] {
        SettingsFileKey.allCases.compactMap { key in
            if (key == .moodModes || key == .moodModeShortcuts), moodModes == nil {
                return nil
            }
            return binding(
                for: key, settings: settings, ai: ai, quickActions: quickActions,
                shortcuts: shortcuts, launcher: launcher, windowManagement: windowManagement,
                moodModes: moodModes)
        }
    }

    static func moodModesBinding(
        for key: SettingsFileKey, service: MoodModeService, shortcuts: HotKeySettingsFile
    ) -> SettingsFileBinding {
        SettingsFileBinding(
            key,
            read: {
                .array(service.modes.map(json(for:)))
            },
            write: { json in
                guard let items = json.items else { return [.invalidValue(key)] }
                var issues: [SettingsFileIssue] = []
                var decoded: [MoodMode] = []
                var seen = Set<UUID>()
                var hasNeutral = false
                for (index, item) in items.enumerated() {
                    guard let mode = moodMode(from: item, index: index, key: key, issues: &issues) else {
                        continue
                    }
                    guard seen.insert(mode.id).inserted else {
                        issues.append(.invalidEntry(key, String(localized: "duplicate mood mode “\(mode.name)”")))
                        continue
                    }
                    if mode.isNeutral {
                        guard !hasNeutral else {
                            issues.append(.invalidEntry(key, String(localized: "extra neutral mood mode “\(mode.name)” skipped")))
                            continue
                        }
                        hasNeutral = true
                    }
                    decoded.append(mode)
                }
                if decoded.isEmpty {
                    if items.isEmpty {
                        issues.append(.invalidValue(key))
                    }
                    return issues
                }
                service.replaceModes(decoded)
                let live = Set(service.modes.map(\.id))
                for id in shortcuts.hotKeys.boundMoodModeIDs where !live.contains(id) {
                    shortcuts.hotKeys.setBinding(nil, for: .moodMode(id: id))
                }
                return issues
            })
    }

    static func moodModeShortcutsBinding(
        for key: SettingsFileKey, service: MoodModeService, shortcuts: HotKeySettingsFile
    ) -> SettingsFileBinding {
        SettingsFileBinding(
            key,
            read: {
                let spelling = shortcuts.spelling
                let members = service.modes
                    .sorted { $0.id.uuidString.lowercased() < $1.id.uuidString.lowercased() }
                    .compactMap { mode -> SettingsFileJSON.Member? in
                        guard let text = shortcuts.text(for: .moodMode(id: mode.id), spelling) else {
                            return nil
                        }
                        return .init(key: mode.id.uuidString.lowercased(), value: .string(text))
                    }
                return .object(members)
            },
            write: { json in
                guard let members = json.members else { return [.invalidValue(key)] }
                var issues: [SettingsFileIssue] = []
                var wantedByID: [UUID: String?] = Dictionary(
                    uniqueKeysWithValues: shortcuts.hotKeys.boundMoodModeIDs.map { ($0, String?.none) })
                let byID = Dictionary(
                    uniqueKeysWithValues: service.modes.map { ($0.id, $0) })
                for member in members {
                    guard let id = UUID(uuidString: member.key) else {
                        issues.append(.invalidEntry(key, String(localized: "“\(member.key)” isn’t a mood mode ID")))
                        continue
                    }
                    let live = byID[id]
                    switch member.value {
                    case .null:
                        if live != nil { wantedByID[id] = .some(nil) }
                    case .string(let text):
                        if live != nil {
                            wantedByID[id] = text
                        } else {
                            issues.append(.invalidEntry(key, String(localized: "no mood mode has id “\(member.key)”")))
                        }
                    default:
                        wantedByID.removeValue(forKey: id)
                        issues.append(
                            .invalidEntry(
                                key,
                                String(localized: "“\(member.key)” needs a shortcut in quotes, or null")))
                    }
                }
                let wanted = wantedByID.keys
                    .sorted { $0.uuidString.lowercased() < $1.uuidString.lowercased() }
                    .compactMap { id -> HotKeySettingsFile.Wanted? in
                        guard let text = wantedByID[id] else { return nil }
                        let label = byID[id].map { String(localized: "mood mode “\($0.name)”") }
                            ?? String(localized: "mood mode “\(id.uuidString.lowercased())”")
                        return HotKeySettingsFile.Wanted(action: .moodMode(id: id), text: text, label: label)
                    }
                return issues + shortcuts.apply(wanted, key: key)
            })
    }

    private static func binding(
        for key: SettingsFileKey, settings: AppSettings, ai: AISettingsStore,
        quickActions: QuickActionSettingsStore, shortcuts: HotKeySettingsFile,
        launcher: LauncherSettingsFile, windowManagement: WindowManagementSettingsFile,
        moodModes: MoodModeService?
    ) -> SettingsFileBinding {
        func bind<Root: AnyObject, Value: SettingsFileValue>(
            _ root: Root, _ path: ReferenceWritableKeyPath<Root, Value>,
            accept: @escaping (Value) -> Value? = { $0 }
        ) -> SettingsFileBinding {
            SettingsFileBinding(key, root, path, accept: accept)
        }

        switch key {
        case .launcherShortcut:
            return shortcuts.binding(
                for: key, action: .togglePalette, name: String(localized: "App Launcher"))
        case .showInMenuBar: return bind(settings, \.showInMenuBar)
        case .popToRootTimeout: return bind(settings, \.popToRootTimeout)
        case .escapeKeyBehavior: return bind(settings, \.escapeKeyBehavior)
        case .autoSwitchInputSource: return bind(settings, \.autoSwitchInputSourceID)
        case .language: return bind(settings, \.language)
        case .appearance: return bind(settings, \.appearance)
        case .animationsEnabled: return bind(settings, \.animationsEnabled)
        case .iconStyle: return bind(settings, \.iconStyle)
        case .interfaceSize: return bind(settings, \.interfaceSize)
        case .compactMode: return bind(settings, \.compactMode)
        case .showWidgetsInCompactMode: return bind(settings, \.showWidgetsInCompactMode)
        case .widgetLayout: return bind(settings, \.widgetLayout)
        case .widgetFlight: return bind(settings, \.widgetFlight)
        case .compactBarCommands:
            return bind(settings, \.compactBarCommands) {
                CommandID.validCompactBarCommands($0) ? $0 : nil
            }
        case .openOnCursorScreen: return bind(settings, \.openOnCursorScreen)
        case .paletteDraggable: return bind(settings, \.paletteDraggable)
        case .hyperKey: return bind(settings, \.hyperKey)
        case .hyperKeyIncludesShift: return bind(settings, \.hyperKeyIncludesShift)
        case .hyperKeyQuickPress: return bind(settings, \.hyperKeyQuickPress)
        case .hyperKeySecureInputCompatibility:
            return bind(settings, \.hyperKeySecureInputCompatibility)
        case .calcNumberStyle: return bind(settings, \.calcNumberStyle)
        case .launcherShowsSuggestions: return bind(settings, \.launcherShowsSuggestions)
        case .rootSearchSensitivity: return bind(settings, \.rootSearchSensitivity)
        case .applicationsEnabled: return launcher.kindBinding(for: key, kind: .application)
        case .searchScopes: return bind(settings, \.searchScopes) { SearchScopes.normalize($0) }
        case .applications: return launcher.appsBinding(for: key)
        case .systemSettingsEnabled: return launcher.kindBinding(for: key, kind: .systemSettings)
        case .systemSettings: return launcher.panesBinding(for: key)
        case .systemActionsEnabled: return launcher.kindBinding(for: key, kind: .systemAction)
        case .systemActions: return launcher.systemActionsBinding(for: key)
        case .systemActionCommands: return launcher.commandsBinding(for: key, owner: .systemActions)
        case .moodModes:
            guard let moodModes else {
                return SettingsFileBinding(key, read: { .array([]) }, write: { _ in [] })
            }
            return moodModesBinding(for: key, service: moodModes, shortcuts: shortcuts)
        case .moodModeShortcuts:
            guard let moodModes else {
                return SettingsFileBinding(key, read: { .object([]) }, write: { _ in [] })
            }
            return moodModeShortcutsBinding(for: key, service: moodModes, shortcuts: shortcuts)
        case .extensionCommands: return launcher.commandsBinding(for: key, owner: .extensions)
        case .builtInCommandsEnabled: return launcher.kindBinding(for: key, kind: .command)
        case .builtInCommands: return launcher.commandsBinding(for: key, owner: nil)
        case .customCommandsEnabled: return bind(settings, \.customCommandsEnabled)
        case .customCommandsShowInLauncher: return bind(settings, \.customCommandsShowInLauncher)
        case .quicklinksEnabled: return bind(settings, \.quicklinksEnabled)
        case .quicklinksShowInLauncher: return bind(settings, \.quicklinksShowInLauncher)
        case .quicklinkOpensNewWindow: return bind(settings, \.quicklinkOpensNewWindow)
        case .quicklinkPassesSelectedText: return bind(settings, \.quicklinkPassesSelectedText)
        case .quicklinkConfirmsBeforeDelete: return bind(settings, \.quicklinkConfirmsBeforeDelete)
        case .quicklinkCommands: return launcher.commandsBinding(for: key, owner: .quicklinks)
        case .appleShortcutsEnabled: return bind(settings, \.appleShortcutsEnabled)
        case .aiEnabled: return bind(settings, \.aiEnabled)
        case .aiWebSearch: return bind(ai, \.webSearchEnabled)
        case .aiChoices: return bind(ai, \.choicesEnabled)
        case .aiExpandsReasoning: return bind(ai, \.expandsReasoning)
        case .aiUsageMenuBar: return bind(ai, \.usageMenuBarEnabled)
        case .aiUsageAlerts: return bind(ai, \.usageAlertsEnabled)
        case .aiSystemPrompt: return bind(ai, \.systemPrompt)
        case .aiSystemPromptEnabled: return bind(ai, \.systemPromptEnabled)
        case .aiRetention: return bind(ai, \.retention)
        case .aiOpensTo: return bind(ai, \.opensTo)
        case .aiNewChatAfter: return bind(ai, \.newChatAfter)
        case .aiToolRounds: return bind(ai, \.toolRounds)
        case .aiCommands: return launcher.commandsBinding(for: key, owner: .ai)
        case .quickActionLanguage: return bind(quickActions, \.settings.targetLanguage)
        case .quickActionCommands: return launcher.commandsBinding(for: key, owner: .quickActions)
        case .fileSearchEnabled: return bind(settings, \.fileSearchEnabled)
        case .fileSearchScopes: return bind(settings, \.fileSearchScopes)
        case .fileSearchIncludesHiddenFiles: return bind(settings, \.fileSearchIncludesHiddenFiles)
        case .fileSearchIgnorePatterns: return bind(settings, \.fileSearchIgnorePatterns)
        case .fileSearchRemovedDefaultPatterns:
            return bind(settings, \.fileSearchRemovedDefaultPatterns)
        case .fileSearchShowInLauncher: return bind(settings, \.fileSearchShowInLauncher)
        case .fileContentSearchEnabled: return bind(settings, \.fileContentSearchEnabled)
        case .fileContentModelPath: return bind(settings, \.fileContentModelPath)
        case .fileContentIndexOnBattery: return bind(settings, \.fileContentIndexOnBattery)
        case .fileSearchBlurPreviews: return bind(settings, \.fileSearchBlurPreviews)
        case .fileSearchProjectDirs: return bind(settings, \.fileSearchProjectDirs)
        case .fileSearchCommands: return launcher.commandsBinding(for: key, owner: .fileSearch)
        case .notesEnabled: return bind(settings, \.notesEnabled)
        case .notesRendersMarkdown: return bind(settings, \.notesRendersMarkdown)
        case .notesShowsFormattingBar: return bind(settings, \.notesShowsFormattingBar)
        case .notesShowsInMenuBar: return bind(settings, \.notesShowsInMenuBar)
        case .notesFolder: return bind(settings, \.notesFolder, accept: folder)
        case .notesCommands: return launcher.commandsBinding(for: key, owner: .notes)
        case .dictationMode: return bind(settings, \.dictationMode)
        case .dictationShortcut:
            return shortcuts.binding(for: key, action: .dictation, name: String(localized: "Dictation"))
        case .dictationPlaysSounds: return bind(settings, \.dictationPlaysSounds)
        case .dictationModel: return bind(settings, \.dictationModel)
        case .dictationMicrophone: return bind(settings, \.dictationMicrophone)
        case .dictationDestination: return bind(settings, \.dictationDestination)
        case .dictationAdaptsCapitalization: return bind(settings, \.dictationAdaptsCapitalization)
        case .dictationLiveInsertion: return bind(settings, \.dictationLiveInsertion)
        case .dictationIdleRelease: return bind(settings, \.dictationIdleRelease)
        case .dictationLanguage:
            return bind(settings, \.dictationLanguage) { language in
                guard let language else { return .some(nil) }
                return DictationLanguage(rawValue: language) == nil ? nil : .some(language)
            }
        case .snippetsShowInLauncher: return bind(settings, \.snippetsShowInLauncher)
        case .snippetsFolder: return bind(settings, \.snippetsFolder, accept: folder)
        case .snippetDefaultAction: return bind(settings, \.snippetDefaultAction)
        case .snippetsCommands: return launcher.commandsBinding(for: key, owner: .snippets)
        case .navigationEnabled: return bind(settings, \.navigationEnabled)
        case .menuSearchShowsAppleMenu: return bind(settings, \.menuSearchShowsAppleMenu)
        case .menuSearchDisabledApps: return bind(settings, \.menuSearchDisabledApps)
        case .navigationCommands: return launcher.commandsBinding(for: key, owner: .navigation)
        case .windowManagementEnabled: return bind(settings, \.windowManagementEnabled)
        case .windowManagementShowInLauncher:
            return bind(settings, \.windowManagementShowInLauncher)
        case .windowGap:
            return bind(settings, \.windowGap) {
                WindowPlacementEngine.gapRange.contains($0) ? $0 : nil
            }
        case .windowCycle: return bind(settings, \.windowCycle)
        case .windowWrapsDisplays: return bind(settings, \.windowWrapsDisplays)
        case .windowKeepsProportions: return bind(settings, \.windowKeepsProportions)
        case .windowLayoutsShowInLauncher: return bind(settings, \.windowLayoutsShowInLauncher)
        case .windowRoomsShowInLauncher: return bind(settings, \.windowRoomsShowInLauncher)
        case .windowShortcuts: return windowManagement.commandShortcutsBinding(for: key)
        case .windowAliases: return windowManagement.commandAliasesBinding(for: key)
        case .customWindowSizes: return windowManagement.customSizesBinding(for: key)
        case .windowLayouts: return windowManagement.layoutsBinding(for: key)
        case .windowRooms: return windowManagement.roomsBinding(for: key)
        case .windowManagementCommands:
            return launcher.commandsBinding(for: key, owner: .windowManagement)
        case .clipboardEnabled: return bind(settings, \.clipboardEnabled)
        case .clipboardRetention: return bind(settings, \.clipboardRetention)
        case .clipboardDefaultAction: return bind(settings, \.clipboardDefaultAction)
        case .clipboardDisabledApps: return bind(settings, \.clipboardDisabledApps)
        case .clipboardCommands: return launcher.commandsBinding(for: key, owner: .clipboard)
        case .emojiEnabled: return bind(settings, \.emojiEnabled)
        case .emojiSkinTone: return bind(settings, \.emojiSkinTone)
        case .emojiGridColumns: return bind(settings, \.emojiGridColumns)
        case .emojiCommands: return launcher.commandsBinding(for: key, owner: .emoji)
        case .calendarShowInLauncher: return bind(settings, \.calendarShowInLauncher)
        case .calendarLauncherLimit: return bind(settings, \.calendarLauncherLimit)
        case .calendarSpan: return bind(settings, \.calendarSpan)
        case .joinWindowMinutes: return bind(settings, \.joinWindowMinutes)
        case .autoJoinConfirms: return bind(settings, \.autoJoinConfirms)
        case .autoJoinNamedProvidersOnly: return bind(settings, \.autoJoinNamedProvidersOnly)
        case .meetingBrowser: return bind(settings, \.meetingBrowserBundleID)
        case .calendarMenuBarDisplay: return bind(settings, \.calendarMenuBarDisplay)
        case .menuBarEvents: return bind(settings, \.menuBarEvents)
        case .menuBarLinkedEventsOnly: return bind(settings, \.menuBarLinkedEventsOnly)
        case .calendarMenuBarHidesWhenEmpty: return bind(settings, \.calendarMenuBarHidesWhenEmpty)
        case .hideCurrentEvent: return bind(settings, \.hideCurrentEvent)
        case .calendarCommands: return launcher.commandsBinding(for: key, owner: .calendar)
        }
    }

    /// A folder is absolute or under `~/`; null puts it back in Application Support.
    private static func folder(_ path: String?) -> String?? {
        guard let path else { return .some(nil) }
        return AppPaths.isFolderPath(path) ? path : nil
    }

    private static func json(for mode: MoodMode) -> SettingsFileJSON {
        .object([
            "id": .string(mode.id.uuidString.lowercased()),
            "name": .string(mode.name),
            "symbol": .string(mode.symbol),
            "tint": .string(mode.tintRaw),
            "hideDesktopIcons": mode.hideDesktopIcons.map(SettingsFileJSON.bool) ?? .null,
            "appearance": .string(mode.appearance.rawValue),
            "muteMicrophone": mode.muteMicrophone.map(SettingsFileJSON.bool) ?? .null,
            "keepAwakeMinutes": mode.keepAwakeMinutes.map { .number(Double($0)) } ?? .null,
            "lockPrivateVault": .bool(mode.lockPrivateVault),
            "distractionAction": .string(mode.distractionAction.rawValue),
            "distractionBundleIDs": .array(mode.distractionBundleIDs.map(SettingsFileJSON.string)),
            "focusShortcutName": mode.focusShortcutName.map(SettingsFileJSON.string) ?? .null,
            "isBuiltIn": .bool(mode.isBuiltIn),
            "isNeutral": .bool(mode.isNeutral)
        ])
    }

    private static func moodMode(
        from json: SettingsFileJSON, index: Int, key: SettingsFileKey,
        issues: inout [SettingsFileIssue]
    ) -> MoodMode? {
        guard let name = json["name"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
            !name.isEmpty
        else {
            issues.append(.invalidEntry(key, String(localized: "mood mode \(index + 1) needs a “name”")))
            return nil
        }
        let label = String(localized: "mood mode “\(name)”")
        let id: UUID
        if let rawID = json["id"] {
            guard let parsed = rawID.string.flatMap(UUID.init(uuidString:)) else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “id” isn’t a UUID")))
                return nil
            }
            id = parsed
        } else {
            id = SettingsFileIdentity.uuid(for: "mood-mode:" + name.lowercased())
        }
        let symbol = json["symbol"]?.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "sparkles"
        let tintRaw = json["tint"]?.string ?? "indigo"

        var hideDesktopIcons: Bool?
        if let value = json["hideDesktopIcons"], value != .null {
            guard let flag = value.bool else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “hideDesktopIcons” must be true, false, or null")))
                return nil
            }
            hideDesktopIcons = flag
        }

        var appearance: MoodAppearance = .keep
        if let value = json["appearance"] {
            guard let parsed = value.string.flatMap(MoodAppearance.init(rawValue:)) else {
                issues.append(.invalidEntry(key, String(localized: "\(label): invalid “appearance”")))
                return nil
            }
            appearance = parsed
        }

        var muteMicrophone: Bool?
        if let value = json["muteMicrophone"], value != .null {
            guard let flag = value.bool else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “muteMicrophone” must be true, false, or null")))
                return nil
            }
            muteMicrophone = flag
        }

        var keepAwakeMinutes: Int?
        if let value = json["keepAwakeMinutes"], value != .null {
            guard let minutes = value.int else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “keepAwakeMinutes” must be a whole number or null")))
                return nil
            }
            keepAwakeMinutes = min(480, max(0, minutes))
        }

        var lockPrivateVault = false
        if let value = json["lockPrivateVault"] {
            guard let flag = value.bool else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “lockPrivateVault” must be true or false")))
                return nil
            }
            lockPrivateVault = flag
        }

        var distractionAction: MoodDistractionAction = .none
        if let value = json["distractionAction"] {
            guard let parsed = value.string.flatMap(MoodDistractionAction.init(rawValue:)) else {
                issues.append(.invalidEntry(key, String(localized: "\(label): invalid “distractionAction”")))
                return nil
            }
            distractionAction = parsed
        }

        var distractionBundleIDs: [String] = []
        if let value = json["distractionBundleIDs"] {
            guard let bundleIDs = [String](settingsJSON: value) else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “distractionBundleIDs” must be strings")))
                return nil
            }
            distractionBundleIDs = MoodMode.sanitizedBundleIDs(bundleIDs)
        }

        var focusShortcutName: String?
        if let value = json["focusShortcutName"], value != .null {
            guard let rawShortcut = value.string else {
                issues.append(.invalidEntry(key, String(localized: "\(label): “focusShortcutName” must be a string or null")))
                return nil
            }
            let trimmed = rawShortcut.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let sanitized = MoodMode.sanitizedShortcutName(trimmed) else {
                    issues.append(.invalidEntry(key, String(localized: "\(label): invalid “focusShortcutName”")))
                    return nil
                }
                focusShortcutName = sanitized
            }
        }

        let isBuiltIn = json["isBuiltIn"]?.bool ?? false
        let isNeutral = json["isNeutral"]?.bool ?? false
        return MoodMode(
            id: id,
            name: name,
            symbol: symbol.isEmpty ? "sparkles" : symbol,
            tint: MoodMode.iconTint(for: tintRaw),
            hideDesktopIcons: hideDesktopIcons,
            appearance: appearance,
            muteMicrophone: muteMicrophone,
            keepAwakeMinutes: keepAwakeMinutes,
            lockPrivateVault: lockPrivateVault,
            distractionAction: distractionAction,
            distractionBundleIDs: distractionBundleIDs,
            focusShortcutName: focusShortcutName,
            isBuiltIn: isBuiltIn,
            isNeutral: isNeutral)
    }
}

extension PopToRootTimeout: SettingsFileRawValue {}
extension EscapeKeyBehavior: SettingsFileRawValue {}
extension CommandID: SettingsFileRawValue {}
extension AppAppearance: SettingsFileRawValue {}
extension IconStyle: SettingsFileRawValue {}
extension AppLanguage: SettingsFileRawValue {}
extension InterfaceSize: SettingsFileRawValue {}
extension HyperKeyPhysicalKey: SettingsFileRawValue {}
extension HyperKeyQuickPress: SettingsFileRawValue {}
extension CalcNumberStyle: SettingsFileRawValue {}
extension SearchSensitivity: SettingsFileRawValue {}
extension WindowCycle: SettingsFileRawValue {}
extension ClipboardDefaultAction: SettingsFileRawValue {}
extension SnippetDefaultAction: SettingsFileRawValue {}
extension EmojiSkinTone: SettingsFileRawValue {}
extension EmojiGridColumns: SettingsFileRawValue {}
extension DictationModel: SettingsFileRawValue {}
extension DictationMode: SettingsFileRawValue {}
extension DictationDestination: SettingsFileRawValue {}
extension DictationIdleRelease: SettingsFileRawValue {}
extension JoinWindow: SettingsFileRawValue {}

extension ClipboardRetention: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .day: 1
        case .week: 7
        case .month: 30
        case .threeMonths: 90
        case .sixMonths: 180
        case .year: 365
        case .forever: "forever"
        }
    }
}

extension AIRetention: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .week: 7
        case .month: 30
        case .threeMonths: 90
        case .forever: "forever"
        }
    }
}

extension AIOpensTo: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .recent: "recent"
        case .newConversation: "newConversation"
        }
    }
}

extension AINewChatAfter: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .twoMinutes: 2
        case .fiveMinutes: 5
        case .tenMinutes: 10
        case .thirtyMinutes: 30
        case .never: "never"
        }
    }
}

extension AIToolRounds: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .ten: 10
        case .twentyFive: 25
        case .fifty: 50
        case .hundred: 100
        case .unlimited: "unlimited"
        }
    }
}

extension CalendarLauncherLimit: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .one: 1
        case .three: 3
        case .five: 5
        case .all: "all"
        }
    }
}

extension MeetingSpan: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .today: "today"
        case .todayAndTomorrow: "todayAndTomorrow"
        case .nextSevenDays: "nextSevenDays"
        }
    }
}

extension CalendarMenuBarDisplay: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .disabled: "disabled"
        case .meetingIcon: "meetingIcon"
        case .meetingTitle: "meetingTitle"
        }
    }
}

extension MenuBarEvents: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .today: "today"
        case .two: 2
        case .five: 5
        case .ten: 10
        case .thirty: 30
        }
    }
}

extension HideCurrentEvent: SettingsFileToken {
    var settingsToken: SettingsFileJSON {
        switch self {
        case .dontHide: "never"
        case .automatically: 0
        case .afterFive: 5
        case .afterTen: 10
        case .afterThirty: 30
        }
    }
}
