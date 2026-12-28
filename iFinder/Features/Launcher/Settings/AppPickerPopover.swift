import AppKit
import SwiftUI

struct AppPickerPopover: View {
    /// Bundle IDs to leave out — the ones already chosen.
    var excluded: Set<String> = []
    let onSelect: (String) -> Void

    @Environment(AppIndex.self) private var appIndex
    @State private var query = ""
    @State private var hoveredID: AppEntry.ID?

    private var candidates: [AppEntry] {
        (query.isEmpty ? appIndex.apps : appIndex.matches(query))
            .filter { $0.kind == .application }
            .filter { $0.bundleID.map { !excluded.contains($0) } ?? false }
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsFilterField(prompt: "Search apps…", query: $query)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.sm + 2)
            SettingsHairline()
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(candidates) { app in
                        row(app) {
                            if let id = app.bundleID { onSelect(id) }
                        }
                    }
                }
                .padding(Theme.Spacing.sm)
            }
        }
        .frame(width: 220, height: 240)
    }

    private func row(_ app: AppEntry, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.menu, style: .continuous)
        return Button(action: action) {
            HStack(spacing: Theme.Spacing.lg) {
                Image(nsImage: app.icon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: SettingsListMetrics.iconSize, height: SettingsListMetrics.iconSize)
                Text(app.name)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, Theme.Spacing.sm)
            .background(hoveredID == app.id ? Theme.Colors.rowHover : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovering in
            hoveredID = isHovering ? app.id : (hoveredID == app.id ? nil : hoveredID)
        }
    }
}

/// Bundle ID → something showable: the index, then LaunchServices, then a placeholder.
@MainActor
enum AppPresentation {
    static func resolve(bundleID: String, in appIndex: AppIndex) -> (name: String, icon: NSImage) {
        IconCache.observeStyle()
        if let app = appIndex.apps.first(where: { $0.bundleID == bundleID }) {
            return (app.name, app.icon)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            return (url.deletingPathExtension().lastPathComponent, IconCache.icon(forFile: url.path))
        }
        return (bundleID, NSWorkspace.shared.icon(for: .applicationBundle))
    }
}
