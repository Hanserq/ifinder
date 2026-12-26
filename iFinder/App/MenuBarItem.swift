import AppKit
import SwiftUI

/// iFinder's own menu-bar item. It carries no feature state, so no feature can hide or reshape it.
struct MenuBarLabel: View {
    let appName: String

    private static let icon: NSImage? = {
        guard let image = NSImage(named: "MenuBarIcon")
            ?? Bundle.main.image(forResource: "MenuBarIcon")
        else { return nil }
        let copy = (image.copy() as? NSImage) ?? image
        copy.size = NSSize(width: 18, height: 18)
        copy.isTemplate = true
        return copy
    }()

    var body: some View {
        Group {
            if let icon = Self.icon {
                Image(nsImage: icon)
                    .renderingMode(.template)
                    .interpolation(.high)
            } else {
                Image(systemName: "magnifyingglass")
            }
        }
        .accessibilityLabel(appName)
    }
}

struct MenuBarMenu: View {
    let appName: String

    var body: some View {
        Button("Open \(appName)") {
            AppCore.shared.paletteCoordinator.showPalette(mode: .launcher)
        }
        // Read through Observation, so switching the feature off takes the row with it.
        if AppCore.shared.settings.clipboardEnabled {
            Button("Clipboard History") {
                AppCore.shared.paletteCoordinator.showPalette(mode: .clipboard)
            }
        }
        Divider()
        Button("Settings…") { AppCore.shared.settingsCoordinator.showSettings() }
            .keyboardShortcut(",")
        Divider()
        // No ⌘Q: the app menu binds it to Close Settings, and two contradictory ⌘Qs is a lie.
        Button("Quit \(appName)") { NSApp.terminate(nil) }
    }
}
