import SwiftUI

/// A SwiftUI split, not `NSSplitViewController`: only its sidebar gives `.searchable` a soft edge.
struct SettingsRootView: View {
    @Environment(SettingsNavigationState.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("settingsSidebarCollapsed") private var sidebarCollapsed = false

    private var sidebarWidth: CGFloat {
        sidebarCollapsed ? Theme.Size.settingsSidebarCollapsed : Theme.Size.settingsSidebar
    }

    var body: some View {
        let shouldAnimate = !reduceMotion && Motion.isEnabled
        NavigationSplitView {
            SettingsSidebarView(
                isCollapsed: sidebarCollapsed,
                onExpand: {
                    withAnimation(shouldAnimate ? .snappy(duration: 0.22) : nil) {
                        sidebarCollapsed = false
                    }
                })
                // Ahead of the width: applied after it, the column shrinks to AppKit's default.
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(
                    min: sidebarWidth, ideal: sidebarWidth, max: sidebarWidth)
        } detail: {
            SettingsDetailView()
                .frame(minWidth: Theme.Size.settingsDetailMinimum)
        }
        .animation(shouldAnimate ? .snappy(duration: 0.22) : nil, value: sidebarCollapsed)
        .navigationTitle(navigation.tab.title)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    withAnimation(shouldAnimate ? .snappy(duration: 0.22) : nil) {
                        sidebarCollapsed.toggle()
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .help(sidebarCollapsed ? "Expand Sidebar  ⌃⌘S" : "Collapse Sidebar  ⌃⌘S")
                .accessibilityLabel(sidebarCollapsed ? "Expand Sidebar" : "Collapse Sidebar")
            }
            ToolbarItem(placement: .navigation) {
                ControlGroup {
                    Button("Back", systemImage: "chevron.backward") { navigation.goBack() }
                        .disabled(!navigation.canGoBack)
                        .help("Back")
                    Button("Forward", systemImage: "chevron.forward") { navigation.goForward() }
                        .disabled(!navigation.canGoForward)
                        .help("Forward")
                }
                .controlGroupStyle(.navigation)
            }
        }
    }
}
