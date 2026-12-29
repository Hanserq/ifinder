import SwiftUI

/// Settings' own process: one window, with the menus a titled window needs and nothing else.
struct SettingsApp: App {
    @NSApplicationDelegateAdaptor(SettingsAppDelegate.self) private var delegate

    private let appName = Bundle.main.appDisplayName

    /// A scene SwiftUI never opens by itself; it is here only to carry the menus.
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appInfo) {
                    Button("About \(appName)") { AppCore.shared.settingsCoordinator.showAbout() }
                }
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { AppCore.shared.settingsCoordinator.showSettings() }
                        .keyboardShortcut(",")
                }
                CommandGroup(replacing: .appTermination) {
                    Button("Close Window") { AppCore.shared.settingsCoordinator.closeSettings() }
                        .keyboardShortcut("q")
                }
            }
    }
}

@MainActor
final class SettingsAppDelegate: NSObject, NSApplicationDelegate {
    private var session: SettingsCore?

    /// Before any window: built first, one joins a fullscreen Space its menus never reach.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        ProcessDisplayName.set(String(localized: "\(Bundle.main.appDisplayName) (Settings)"))
        UserDefaults.standard.set("WhenScrolling", forKey: "AppleShowScrollBars")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let session = SettingsCore(core: .shared)
        self.session = session
        session.start()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { AppCore.shared.mainApp?.open(url) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppCore.shared.settingsCoordinator.showSettings()
        return true
    }

    /// The window's close ends the process, so a closed last window must not end it first.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let deferred = AppCore.shared.mainApp?.prepareToClose {
            sender.reply(toApplicationShouldTerminate: true)
        }
        return deferred == true ? .terminateLater : .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.stop()
        session = nil
    }
}


/// Child-only lifecycle. The main app owns capture, indexing, registration and timer work.
/// Editors still share their existing store implementations and the window dies with the link.
@MainActor
final class SettingsCore {
    private unowned let core: AppCore
    private var reloaders: [() -> Void] = []
    private var pane: SettingsTab?
    private var snippetLoad: Task<Void, Never>?
    private weak var index: AppIndex?

    init(core: AppCore) { self.core = core }

    func start() {
        guard let transport = ProcessLink<SettingsWire.ToMainApp, SettingsWire.ToSettings>.standardIO()
        else { return core.terminate() }
        let link = MainAppLink(link: transport, mirror: core.makeSharedStateMirror, core: core)
        core.attachSettings(self, link: link)
        link.start()
    }

    func onDefaultsChange(_ reload: @escaping () -> Void) {
        reloaders.append(reload)
    }

    func reloadDefaults() {
        for reload in reloaders { reload() }
    }

    func attach(_ index: AppIndex) {
        self.index = index
        core.mainApp?.subscribe(.launcherRanking)
        if let status = core.mainApp?.status { adoptCommands(status) }
    }

    func adoptCommands(_ status: MainAppStatus) {
        index?.adoptCommands(hidden: status.hiddenCommands, unlisted: status.unlistedCommands)
    }

    func select(_ tab: SettingsTab) {
        guard pane != tab else { return }
        leavePane()
        pane = tab
        core.mainApp?.selectPane(tab)
        switch tab {
        case .calendar:
            core.calendarStore.applyEnabled()
        case .ai, .quickActions:
            core.configureInstalledAI()
            if tab == .ai {
                core.chatPresets.load()
                core.mainApp?.subscribe(.chatPresets)
            } else {
                core.mainApp?.subscribe(.customQuickActions)
            }
        case .quicklinks, .fallbacks, .windowManagement:
            core.mainApp?.subscribe(.quicklinks)
        case .snippets:
            refreshSnippets()
        default: break
        }
    }

    func refreshSnippets() {
        guard pane == .snippets else { return }
        snippetLoad?.cancel()
        let store = core.snippetsStore
        let enabled = core.settings.snippetsEnabled
        guard enabled else {
            store.stop()
            return
        }
        let repository = AppCore.snippetsRepository(for: core.settings)
        snippetLoad = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await store.relocate(to: repository)
            guard !Task.isCancelled, self?.pane == .snippets else { return }
            await store.start()
        }
    }

    private func leavePane() {
        switch pane {
        case .calendar, .permissions:
            if pane == .calendar { core.calendarStore.stop() }
        case .snippets:
            snippetLoad?.cancel()
            snippetLoad = nil
            core.snippetsStore.stop()
        case .ai, .quickActions:
            core.chatGPTSubscription.stop()
            core.installedAI.stop()
        default: break
        }
        pane = nil
    }

    func stop() {
        leavePane()
        reloaders.removeAll()
    }
}
