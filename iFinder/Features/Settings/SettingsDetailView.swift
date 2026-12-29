import SwiftUI

struct SettingsDetailView: View {
    @Environment(AppCore.self) private var core
    @Environment(SettingsNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let shouldAnimate = !reduceMotion && Motion.isEnabled
        // Not a `TabView`: `NSTabView` re-hosts on selection and breaks the recorder.
        ZStack {
            SettingsDetailBackdrop()
            Group {
                switch navigation.tab {
                case .general: GeneralSettingsView()
                case .iCloudSync: CloudSyncSettingsView()
                case .applications: ApplicationsSettingsView()
                case .systemSettings: SystemSettingsSettingsView()
                case .systemActions: SystemActionsSettingsView()
                case .commands: CommandsSettingsView()
                case .quicklinks: QuicklinksSettingsView()
                case .appleShortcuts: AppleShortcutsSettingsView()
                case .widgets: WidgetsSettingsView()
                case .fallbacks: FallbacksSettingsView()
                case .ai: AISettingsView()
                case .quickActions: QuickActionsSettingsView()
                case .extensions: ExtensionsSettingsView()
                case .dictation: DictationSettingsView()
                case .fileSearch: FileSearchSettingsView()
                case .privateVault: PrivateVaultSettingsView()
                case .notes: NotesSettingsView()
                case .snippets: SnippetsSettingsView()
                case .navigation: NavigationSettingsView()
                case .windowManagement: WindowManagementSettingsView()
                case .clipboard: ClipboardSettingsView()
                case .emoji: EmojiSettingsView()
                case .calendar: CalendarSettingsView()
                case .permissions: PermissionsSettingsView()
                case .backup: BackupSettingsView()
                case .about: AboutView()
                }
            }
            .settingsPaneEnvironment(core: core, tab: navigation.tab)
            .id(navigation.tab)
            .transition(shouldAnimate ? .opacity : .identity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .animation(
            shouldAnimate
                ? .timingCurve(0.2, 0, 0, 1, duration: Theme.Duration.settingsTabFade) : nil,
            value: navigation.tab
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // One host for every pane, above their scroll views so a callout is never clipped.
        .shortcutRecorderPopoverHost()
    }
}
