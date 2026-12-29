import Foundation

enum MoodAppearance: String, CaseIterable, Codable, Identifiable, Sendable {
    case keep
    case dark
    case light

    var id: String { rawValue }

    var label: String {
        switch self {
        case .keep: String(localized: "Keep")
        case .dark: String(localized: "Dark")
        case .light: String(localized: "Light")
        }
    }
}

enum MoodDistractionAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case none
    case hide
    case quit

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: String(localized: "None")
        case .hide: String(localized: "Hide")
        case .quit: String(localized: "Quit")
        }
    }
}

enum MoodQuery: Equatable, Sendable {
    case list
    case mode(String)
    case restore
}

struct MoodMode: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var name: String
    var symbol: String
    /// Stored as a raw string because `IconTint` is not `Codable`.
    var tintRaw: String
    /// `nil` leaves Desktop icons unchanged, `true` hides them, `false` shows them.
    var hideDesktopIcons: Bool?
    var appearance: MoodAppearance
    /// `nil` leaves microphone mute unchanged, `true` mutes it, `false` unmutes it.
    var muteMicrophone: Bool?
    /// `nil` leaves keep-awake unchanged, `0` stops keep-awake, `> 0` starts timed keep-awake.
    var keepAwakeMinutes: Int?
    var lockPrivateVault: Bool
    var distractionAction: MoodDistractionAction
    var distractionBundleIDs: [String]
    /// Optional Apple Shortcut name used for macOS Focus / Do Not Disturb via `/usr/bin/shortcuts`.
    var focusShortcutName: String?
    var isBuiltIn: Bool
    /// Neutral "Off" mode restores any active snapshot back to the normal untouched desktop.
    var isNeutral: Bool

    var tint: IconTint {
        get { Self.iconTint(for: tintRaw) }
        set { tintRaw = Self.rawValue(for: newValue) }
    }

    init(
        id: UUID = UUID(),
        name: String,
        symbol: String,
        tint: IconTint,
        hideDesktopIcons: Bool? = nil,
        appearance: MoodAppearance = .keep,
        muteMicrophone: Bool? = nil,
        keepAwakeMinutes: Int? = nil,
        lockPrivateVault: Bool = false,
        distractionAction: MoodDistractionAction = .none,
        distractionBundleIDs: [String] = [],
        focusShortcutName: String? = nil,
        isBuiltIn: Bool = false,
        isNeutral: Bool = false
    ) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.tintRaw = Self.rawValue(for: tint)
        self.hideDesktopIcons = hideDesktopIcons
        self.appearance = appearance
        self.muteMicrophone = muteMicrophone
        self.keepAwakeMinutes = keepAwakeMinutes
        self.lockPrivateVault = lockPrivateVault
        self.distractionAction = distractionAction
        self.distractionBundleIDs = Self.sanitizedBundleIDs(distractionBundleIDs)
        self.focusShortcutName = Self.trimmedShortcutInput(focusShortcutName)
        self.isBuiltIn = isBuiltIn
        self.isNeutral = isNeutral
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(UUID.self, forKey: .id)
        let name = try container.decode(String.self, forKey: .name)
        let symbol = try container.decode(String.self, forKey: .symbol)
        let tintRaw = try container.decode(String.self, forKey: .tintRaw)
        let hideDesktopIcons = try container.decodeIfPresent(Bool.self, forKey: .hideDesktopIcons)
        let appearance = try container.decode(MoodAppearance.self, forKey: .appearance)
        let muteMicrophone = try container.decodeIfPresent(Bool.self, forKey: .muteMicrophone)
        let keepAwakeMinutes = try container.decodeIfPresent(Int.self, forKey: .keepAwakeMinutes)
        let lockPrivateVault = try container.decode(Bool.self, forKey: .lockPrivateVault)
        let distractionAction = try container.decode(MoodDistractionAction.self, forKey: .distractionAction)
        let distractionBundleIDs = try container.decode([String].self, forKey: .distractionBundleIDs)
        let focusShortcutName = try container.decodeIfPresent(String.self, forKey: .focusShortcutName)
        let isBuiltIn = try container.decode(Bool.self, forKey: .isBuiltIn)
        let isNeutral = try container.decodeIfPresent(Bool.self, forKey: .isNeutral) ?? false
        self.init(
            id: id,
            name: name,
            symbol: symbol,
            tint: Self.iconTint(for: tintRaw),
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

    // MARK: - Built-in Defaults

    static let focusID = UUID(uuidString: "00000000-0000-0000-0000-00000000E151")!
    static let presentID = UUID(uuidString: "00000000-0000-0000-0000-00000000E152")!
    static let chillID = UUID(uuidString: "00000000-0000-0000-0000-00000000E153")!
    static let offID = UUID(uuidString: "00000000-0000-0000-0000-00000000E154")!

    static let offDefault = MoodMode(
        id: offID,
        name: "Off",
        symbol: "desktopcomputer",
        tint: .gray,
        hideDesktopIcons: nil,
        appearance: .keep,
        muteMicrophone: nil,
        keepAwakeMinutes: nil,
        lockPrivateVault: false,
        distractionAction: .none,
        distractionBundleIDs: [],
        focusShortcutName: nil,
        isBuiltIn: true,
        isNeutral: true
    )

    static let builtInDefaults: [MoodMode] = [
        MoodMode(
            id: focusID,
            name: "Focus",
            symbol: "brain.head.profile",
            tint: .indigo,
            hideDesktopIcons: nil,
            appearance: .keep,
            muteMicrophone: nil,
            keepAwakeMinutes: 60,
            lockPrivateVault: false,
            distractionAction: .hide,
            distractionBundleIDs: [],
            focusShortcutName: nil,
            isBuiltIn: true
        ),
        MoodMode(
            id: presentID,
            name: "Present",
            symbol: "rectangle.on.rectangle.slash",
            tint: .orange,
            hideDesktopIcons: true,
            appearance: .dark,
            muteMicrophone: true,
            keepAwakeMinutes: 60,
            lockPrivateVault: true,
            distractionAction: .hide,
            distractionBundleIDs: [],
            focusShortcutName: nil,
            isBuiltIn: true
        ),
        MoodMode(
            id: chillID,
            name: "Chill",
            symbol: "cup.and.saucer",
            tint: .mint,
            hideDesktopIcons: false,
            appearance: .keep,
            muteMicrophone: false,
            keepAwakeMinutes: 0,
            lockPrivateVault: false,
            distractionAction: .none,
            distractionBundleIDs: [],
            focusShortcutName: nil,
            isBuiltIn: true
        ),
        offDefault
    ]

    // MARK: - Safety

    static let protectedBundleIDs: Set<String> = [
        "local.hanser.ifinder",
        "local.hanser.ifinder.dev",
        "com.apple.finder",
        "com.apple.loginwindow",
        "com.apple.WindowServer"
    ]

    private static let protectedBundleIDsLowercased: Set<String> = Set(
        protectedBundleIDs.map { $0.lowercased() }
    )

    static let maxShortcutNameLength = 128

    static func isProtectedBundleID(_ bundleID: String) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return protectedBundleIDs.contains(trimmed)
            || protectedBundleIDsLowercased.contains(trimmed.lowercased())
    }

    static func sanitizedBundleIDs(_ raw: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    /// Rejects empty values, leading `-` (CLI flag injection), control characters, and newlines.
    static func sanitizedShortcutName(_ raw: String?) -> String? {
        guard let trimmed = trimmedShortcutInput(raw) else { return nil }
        guard trimmed.count <= maxShortcutNameLength, !trimmed.hasPrefix("-") else { return nil }
        let forbidden = CharacterSet.controlCharacters.union(.newlines)
        guard trimmed.unicodeScalars.allSatisfy({ !forbidden.contains($0) }) else { return nil }
        return trimmed
    }

    static func isValidShortcutInput(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return true }
        return sanitizedShortcutName(trimmed) != nil
    }

    private static func trimmedShortcutInput(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Launcher Query Parsing

    static func matches(_ rawQuery: String) -> Bool {
        parseQuery(rawQuery) != nil
    }

    static func parseQuery(_ rawQuery: String) -> MoodQuery? {
        let tokens = rawQuery
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else { return nil }

        if tokens.count == 1 {
            switch tokens[0] {
            case "shield", "mood":
                return .list
            case "present":
                return .mode("present")
            default:
                return nil
            }
        }

        if tokens == ["privacy", "shield"] {
            return .list
        }

        if tokens[0] == "mood" {
            let rest = tokens.dropFirst().joined(separator: " ")
            if rest == "off" || rest == "restore" {
                return .restore
            }
            return .mode(rest)
        }

        return nil
    }

    // MARK: - Tint Mapping

    static let selectableTints: [(raw: String, label: String, tint: IconTint)] = [
        ("gray", "Gray", .gray),
        ("graphite", "Graphite", .graphite),
        ("blue", "Blue", .blue),
        ("cyan", "Cyan", .cyan),
        ("mint", "Mint", .mint),
        ("green", "Green", .green),
        ("yellow", "Yellow", .yellow),
        ("orange", "Orange", .orange),
        ("red", "Red", .red),
        ("pink", "Pink", .pink),
        ("purple", "Purple", .purple),
        ("indigo", "Indigo", .indigo),
        ("brown", "Brown", .brown)
    ]

    static func rawValue(for tint: IconTint) -> String {
        switch tint {
        case .gray: "gray"
        case .graphite: "graphite"
        case .blue: "blue"
        case .cyan: "cyan"
        case .mint: "mint"
        case .green: "green"
        case .yellow: "yellow"
        case .orange: "orange"
        case .red: "red"
        case .pink: "pink"
        case .purple: "purple"
        case .indigo: "indigo"
        case .brown: "brown"
        }
    }

    static func iconTint(for raw: String) -> IconTint {
        switch raw.lowercased() {
        case "gray": .gray
        case "graphite": .graphite
        case "blue": .blue
        case "cyan": .cyan
        case "mint": .mint
        case "green": .green
        case "yellow": .yellow
        case "orange": .orange
        case "red": .red
        case "pink": .pink
        case "purple": .purple
        case "indigo": .indigo
        case "brown": .brown
        default: .indigo
        }
    }

    // MARK: - Summary

    var summaryText: String {
        if isNeutral {
            return String(localized: "Normal desktop · restores active mode changes")
        }
        var parts: [String] = []
        if let hideDesktopIcons {
            parts.append(hideDesktopIcons ? String(localized: "Hide desktop") : String(localized: "Show desktop"))
        }
        switch appearance {
        case .keep: break
        case .dark: parts.append(String(localized: "Dark"))
        case .light: parts.append(String(localized: "Light"))
        }
        if let muteMicrophone {
            parts.append(muteMicrophone ? String(localized: "Mute mic") : String(localized: "Unmute mic"))
        }
        if let keepAwakeMinutes {
            parts.append(
                keepAwakeMinutes > 0
                    ? String(localized: "Awake \(keepAwakeMinutes)m")
                    : String(localized: "Awake off"))
        }
        if lockPrivateVault {
            parts.append(String(localized: "Lock vault"))
        }
        if distractionAction != .none, !distractionBundleIDs.isEmpty {
            let verb = distractionAction == .hide ? String(localized: "Hide") : String(localized: "Quit")
            let count = distractionBundleIDs.count
            parts.append(String(localized: "\(verb) \(count) \(count == 1 ? "app" : "apps")"))
        }
        if let shortcut = Self.sanitizedShortcutName(focusShortcutName) {
            parts.append(String(localized: "Shortcut: \(shortcut)"))
        }
        return parts.isEmpty ? String(localized: "No system changes") : parts.joined(separator: " · ")
    }
}

struct MoodSnapshot: Codable, Equatable, Sendable {
    var previousDesktopIconsVisible: Bool?
    var previousDarkMode: Bool?
    var appliedDesktopIconsVisible: Bool?
    var appliedDarkMode: Bool?
    var previousMicMuted: Bool?
    var microphoneUID: String?
    var appliedMicMuted: Bool?
    var previousAwakeUntil: Date?
    var appliedAwakeUntil: Date?
    var hiddenBundleIDs: [String]
    var startedKeepAwake: Bool

    init(
        previousDesktopIconsVisible: Bool? = nil,
        previousDarkMode: Bool? = nil,
        appliedDesktopIconsVisible: Bool? = nil,
        appliedDarkMode: Bool? = nil,
        previousMicMuted: Bool? = nil,
        microphoneUID: String? = nil,
        appliedMicMuted: Bool? = nil,
        hiddenBundleIDs: [String] = [],
        startedKeepAwake: Bool = false
    ) {
        self.previousDesktopIconsVisible = previousDesktopIconsVisible
        self.previousDarkMode = previousDarkMode
        self.appliedDesktopIconsVisible = appliedDesktopIconsVisible
        self.appliedDarkMode = appliedDarkMode
        self.previousMicMuted = previousMicMuted
        self.microphoneUID = microphoneUID
        self.appliedMicMuted = appliedMicMuted
        self.hiddenBundleIDs = hiddenBundleIDs
        self.startedKeepAwake = startedKeepAwake
    }

    var isEmpty: Bool {
        previousDesktopIconsVisible == nil
            && previousDarkMode == nil
            && previousMicMuted == nil
            && hiddenBundleIDs.isEmpty
            && !startedKeepAwake && previousAwakeUntil == nil
    }
}

enum MoodSettingsCommand: Codable, Sendable {
    case add(MoodMode)
    case update(MoodMode)
    case delete(UUID)
    case reset
    case activate(UUID)
    case restore
    case discardRestore
}

/// Only configuration and presentation state cross the wire. Restore data stays with the owner.
struct MoodSettingsState: Codable, Sendable, Equatable {
    let modes: [MoodMode]
    let activeModeID: UUID?
    let canRestore: Bool
    let isTransitioning: Bool
    let lastError: String?
}
