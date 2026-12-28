import AVFoundation
import Combine
import SwiftUI

struct PermissionsSettingsView: View {
    @Environment(AppCore.self) private var core
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var appControl = Permissions.appControlAccess()
    @State private var fullDiskAccess = Permissions.hasFullDiskAccess()
    @State private var calendarAccess = Permissions.calendarAccess()
    @State private var microphoneAccess = Permissions.microphoneAccess()
    private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let isDark = scheme == .dark
        let highContrast = contrast == .increased
        Form {
            Section {
                PermissionRow(
                    symbol: "accessibility.fill",
                    tint: SettingsTab.permissions.tint,
                    status: appControlStatus,
                    isDark: isDark,
                    highContrast: highContrast,
                    buttonTitle: appControl == .notGranted ? "Grant Access…" : "Open…",
                    helpText: "Opens Privacy & Security › \(Permissions.appControlName)."
                ) {
                    SettingsRowTitle(.permissionsAccessibility, PrivacySettings.current.appControl)
                } subtitle: {
                    if appControl == .limited {
                        Text("iFinder can control only the apps you choose.")
                    } else {
                        Text("Allows pasting and window management.")
                    }
                } action: {
                    Permissions.openAccessibilitySettings()
                }
            } header: {
                SettingsSectionHeader(.permissionsAccessibility)
                    .settingsSectionHeader()
            }

            Section {
                PermissionRow(
                    symbol: "internaldrive.fill",
                    tint: .gray,
                    status: fullDiskAccessStatus,
                    isDark: isDark,
                    highContrast: highContrast,
                    buttonTitle: fullDiskAccess ? "Open…" : "Open Privacy Settings…",
                    helpText: "Open Privacy & Security and select Full Disk Access."
                ) {
                    SettingsRowTitle(.permissionsFullDiskAccess, "Full Disk Access")
                } subtitle: {
                    Text("Allows File Search and finding protected app leftovers.")
                } action: {
                    Permissions.openFullDiskAccessSettings()
                }
            } header: {
                SettingsSectionHeader(.permissionsFullDiskAccess)
                    .settingsSectionHeader()
            } footer: {
                if #available(macOS 27.3, *) {
                    Text("Open Privacy & Security and select Full Disk Access.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                PermissionRow(
                    symbol: "calendar",
                    tint: SettingsTab.calendar.tint,
                    status: calendarStatus,
                    isDark: isDark,
                    highContrast: highContrast,
                    buttonTitle: calendarNeedsPrompt ? "Grant Access…" : "Open…",
                    helpText: calendarNeedsPrompt
                        ? "Turns the calendar on, then asks macOS for access."
                        : "Opens Privacy & Security › Calendars."
                ) {
                    SettingsRowTitle(.permissionsCalendars, "Calendars")
                } subtitle: {
                    Text("Allows joining your next meeting.")
                } action: {
                    // Settings lists no app TCC was never asked about, so asking is the way in.
                    if calendarNeedsPrompt {
                        Task {
                            guard await core.calendarCoordinator.setCalendarEnabled(true) else {
                                return
                            }
                            mainApp.send(.reloadCalendar)
                        }
                    } else {
                        Permissions.openCalendarSettings()
                    }
                }
            } header: {
                SettingsSectionHeader(.permissionsCalendars)
                    .settingsSectionHeader()
            }

            Section {
                PermissionRow(
                    symbol: "mic.fill",
                    tint: SettingsTab.dictation.tint,
                    status: microphoneStatus,
                    isDark: isDark,
                    highContrast: highContrast,
                    buttonTitle: microphoneAccess == .notDetermined ? "Grant Access…" : "Open…",
                    helpText: microphoneAccess == .notDetermined
                        ? "Asks macOS for microphone access."
                        : "Opens Privacy & Security › Microphone."
                ) {
                    SettingsRowTitle(.permissionsMicrophone, "Microphone")
                } subtitle: {
                    Text("Allows dictating text.")
                } action: {
                    if microphoneAccess == .notDetermined {
                        Task {
                            _ = await Permissions.requestMicrophoneAccess()
                            refresh()
                        }
                    } else {
                        Permissions.openMicrophoneSettings()
                    }
                }
            } header: {
                SettingsSectionHeader(.permissionsMicrophone)
                    .settingsSectionHeader()
            }
        }
        .settingsFormChrome()
        .settingsScrollTarget(.permissions)
        .onAppear(perform: refresh)
        .onReceive(refreshTimer) { _ in refresh() }
    }

    private var calendarNeedsPrompt: Bool { calendarAccess == .notDetermined }

    private var appControlStatus: PermissionStatus {
        switch appControl {
        case .granted:
            PermissionStatus(title: appControl.title.resolved(), symbol: "checkmark.circle.fill", tone: .granted)
        case .limited:
            PermissionStatus(title: appControl.title.resolved(), symbol: "exclamationmark.triangle.fill", tone: .attention)
        case .unverified:
            PermissionStatus(title: appControl.title.resolved(), symbol: "questionmark.circle.fill", tone: .attention)
        case .notGranted:
            PermissionStatus(title: appControl.title.resolved(), symbol: "exclamationmark.triangle.fill", tone: .attention)
        }
    }

    private var fullDiskAccessStatus: PermissionStatus {
        fullDiskAccess
            ? PermissionStatus(title: String(localized: "Granted"), symbol: "checkmark.circle.fill", tone: .granted)
            : PermissionStatus(title: String(localized: "Not granted"), symbol: "exclamationmark.triangle.fill", tone: .attention)
    }

    private var calendarStatus: PermissionStatus {
        switch calendarAccess {
        case .granted:
            PermissionStatus(title: String(localized: "Granted"), symbol: "checkmark.circle.fill", tone: .granted)
        case .notDetermined:
            PermissionStatus(title: String(localized: "Not asked yet"), symbol: "questionmark.circle.fill", tone: .neutral)
        case .denied:
            PermissionStatus(title: String(localized: "Not granted"), symbol: "exclamationmark.triangle.fill", tone: .attention)
        }
    }

    private var microphoneStatus: PermissionStatus {
        switch microphoneAccess {
        case .authorized:
            PermissionStatus(title: String(localized: "Granted"), symbol: "checkmark.circle.fill", tone: .granted)
        case .notDetermined:
            PermissionStatus(title: String(localized: "Not asked yet"), symbol: "questionmark.circle.fill", tone: .neutral)
        default:
            PermissionStatus(title: String(localized: "Not granted"), symbol: "exclamationmark.triangle.fill", tone: .attention)
        }
    }

    private func refresh() {
        let access = Permissions.appControlAccess()
        if access != appControl { appControl = access }
        let diskAccess = Permissions.hasFullDiskAccess()
        if diskAccess != fullDiskAccess {
            fullDiskAccess = diskAccess
            mainApp.send(.refreshFileAccess)
        }
        let calendar = Permissions.calendarAccess()
        if calendar != calendarAccess { calendarAccess = calendar }
        let microphone = Permissions.microphoneAccess()
        if microphone != microphoneAccess { microphoneAccess = microphone }
    }
}

private struct PermissionStatus {
    enum Tone { case granted, attention, neutral }

    let title: String
    let symbol: String
    let tone: Tone

    func tint(isDark: Bool, highContrast: Bool) -> Color {
        switch tone {
        case .granted:
            if isDark {
                return highContrast
                    ? Color(red: 0.48, green: 0.94, blue: 0.56)
                    : Color(red: 0.36, green: 0.85, blue: 0.45)
            }
            return highContrast
                ? Color(red: 0.04, green: 0.38, blue: 0.14)
                : Color(red: 0.08, green: 0.50, blue: 0.20)
        case .attention:
            if isDark {
                return highContrast
                    ? Color(red: 1.0, green: 0.78, blue: 0.34)
                    : Color(red: 1.0, green: 0.68, blue: 0.24)
            }
            return highContrast
                ? Color(red: 0.52, green: 0.25, blue: 0.0)
                : Color(red: 0.68, green: 0.36, blue: 0.0)
        case .neutral:
            return highContrast ? .primary : .secondary
        }
    }
}

private struct PermissionRow<Title: View, Subtitle: View>: View {
    let symbol: String
    let tint: IconTint
    let status: PermissionStatus
    let isDark: Bool
    let highContrast: Bool
    let buttonTitle: LocalizedStringResource
    let helpText: LocalizedStringResource
    let title: Title
    let subtitle: Subtitle
    let action: () -> Void

    init(
        symbol: String,
        tint: IconTint,
        status: PermissionStatus,
        isDark: Bool,
        highContrast: Bool,
        buttonTitle: LocalizedStringResource,
        helpText: LocalizedStringResource,
        @ViewBuilder title: () -> Title,
        @ViewBuilder subtitle: () -> Subtitle,
        action: @escaping () -> Void
    ) {
        self.symbol = symbol
        self.tint = tint
        self.status = status
        self.isDark = isDark
        self.highContrast = highContrast
        self.buttonTitle = buttonTitle
        self.helpText = helpText
        self.title = title()
        self.subtitle = subtitle()
        self.action = action
    }

    var body: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.md) {
                SettingsStatusBadge(
                    title: status.title,
                    systemImage: status.symbol,
                    tint: status.tint(isDark: isDark, highContrast: highContrast)
                )
                .fixedSize(horizontal: true, vertical: false)
                Button(action: action) {
                    Text(buttonTitle)
                }
                .help(Text(helpText))
            }
        } label: {
            HStack(alignment: .center, spacing: Theme.Spacing.lg) {
                SettingsSymbolTile(symbol: symbol, tint: tint, scale: .feature)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    title
                    subtitle
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
