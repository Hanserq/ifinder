import SwiftUI

/// The installed extensions, each with its page.
struct InstalledExtensionsSection: View {
    @Environment(AppCore.self) private var core
    @Environment(ExtensionCoordinator.self) private var coordinator
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var appControl = Permissions.appControlAccess()
    @State private var page: ExtensionPage?
    @State private var pendingUninstall: ExtensionLibrary.Item?
    @State private var uninstalling: ExtensionLibrary.Item?
    @State private var failure: String?

    private var library: ExtensionLibrary { ExtensionLibrary(coordinator: coordinator, mainApp: mainApp) }

    private var requested: ExtensionLibrary.Item? {
        library.items.first { $0.id == core.pendingExtensionEdit }
    }

    var body: some View {
        Section {
            let items = library.items
            if !library.isLoaded {
                HStack(spacing: Theme.Spacing.md) {
                    ProgressView()
                        .controlSize(.small)
                    Text(verbatim: "Loading installed extensions…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.vertical, Theme.Spacing.lg)
            } else if items.isEmpty {
                VStack(spacing: Theme.Spacing.md) {
                    SettingsSymbolTile(
                        symbol: "puzzlepiece.extension", tint: .graphite, scale: .feature)
                    VStack(spacing: Theme.Spacing.xs) {
                        Text("Nothing here yet.")
                            .font(.headline)
                            .foregroundStyle(.primary)
                        #if DEBUG
                            Text(
                                verbatim:
                                    "Install a local .tcext bundle in Developer Mode below to test native extensions."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        #else
                            Text(
                                verbatim:
                                    "Third-party extension bundles aren't enabled in Release builds yet."
                            )
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        #endif
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Spacing.xl)
                .padding(.horizontal, Theme.Spacing.lg)
            }
            ForEach(items) { item in
                InstalledExtensionRow(
                    item: item, notice: item.appControlNotice(appControl),
                    onOpen: { open(item) })
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(
                        ExtensionBadgePalette.warning(
                            isDark: scheme == .dark, highContrast: contrast == .increased))
            }
        } header: {
            SettingsSectionHeader(.extensionsInstalled)
        }
        .settingsEditorPanel(item: $page) { page in
            ExtensionPageView(
                page: page, library: library, appControl: $appControl,
                onUninstall: { pendingUninstall = page.item })
        }
        .confirmationDialog(
            pendingUninstall.map { String(localized: "Uninstall \($0.manifest.name)?") } ?? "",
            isPresented: uninstallBinding, presenting: pendingUninstall
        ) { item in
            Button("Uninstall", role: .destructive) { uninstalling = item }
        } message: { _ in
            Text(
                """
                The extension and its data move to the Trash. Its settings and shortcuts are deleted.
                """)
        }
        .onChange(of: requested?.id, initial: true) {
            guard let requested else { return }
            core.pendingExtensionEdit = nil
            open(requested)
        }
        .task(id: uninstalling?.id) {
            guard let item = uninstalling else { return }
            await uninstall(item)
            uninstalling = nil
        }
        // macOS doesn't announce the change, so it is read while the pane is open.
        .task {
            while !Task.isCancelled {
                appControl = Permissions.appControlAccess()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private var uninstallBinding: Binding<Bool> {
        Binding(get: { pendingUninstall != nil }, set: { if !$0 { pendingUninstall = nil } })
    }

    /// A page never opens without its secrets, or Save would delete the ones it couldn't read.
    private func open(_ item: ExtensionLibrary.Item) {
        do {
            page = ExtensionPage(item: item, secrets: try library.secrets(of: item))
            failure = nil
        } catch {
            failure = String(localized: "The credentials could not be read from your login Keychain.")
        }
    }

    private func uninstall(_ item: ExtensionLibrary.Item) async {
        do {
            try await library.uninstall(item.id)
            failure = nil
        } catch is CancellationError {
            return
        } catch {
            failure = String(localized: "\(item.manifest.name) couldn't be uninstalled.")
        }
    }
}

private struct InstalledExtensionRow: View {
    let item: ExtensionLibrary.Item
    let notice: String?
    let onOpen: () -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth

    private var metadataLine: String {
        let commandLabel = item.commandCount == 1 ? "1 command" : "\(item.commandCount) commands"
        return "v\(item.manifest.version) · \(item.manifest.author.name) · \(commandLabel)"
    }

    private var visiblePermissionBadges: [ExtensionLibrary.Item.PermissionBadge] {
        Array(item.permissionBadges.prefix(3))
    }

    private var hiddenPermissionCount: Int {
        max(0, item.permissionBadges.count - visiblePermissionBadges.count)
    }

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth)
        let iconShape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        HStack(alignment: .center, spacing: Theme.Spacing.lg) {
            EntryIconView(source: item.bundle.icon)
                .frame(width: SettingsListMetrics.iconSize, height: SettingsListMetrics.iconSize)
                .clipShape(iconShape)
                .overlay(
                    iconShape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth)
                        .allowsHitTesting(false))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(verbatim: item.manifest.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)
                    SettingsStatusBadge(
                        title: item.source.title,
                        systemImage: item.source.isDeveloper ? "hammer.fill" : "shippingbox.fill",
                        tint: item.source.isDeveloper
                            ? ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased)
                            : .secondary)
                }

                Text(verbatim: metadataLine)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if item.primaryCategory != nil || item.hasActiveBackgroundWork || !visiblePermissionBadges.isEmpty {
                    HStack(spacing: Theme.Spacing.xs) {
                        if let category = item.primaryCategory {
                            SettingsStatusBadge(title: category, tint: .secondary)
                        }
                        if item.activeMenuBarCount > 0 {
                            SettingsStatusBadge(
                                title: "Menu Bar", systemImage: "menubar.rectangle", tint: .accentColor)
                        }
                        if item.activeBackgroundRefreshCount > 0 {
                            SettingsStatusBadge(
                                title: "Background", systemImage: "arrow.clockwise", tint: .secondary)
                        }
                        ForEach(visiblePermissionBadges) { badge in
                            SettingsStatusBadge(
                                title: badge.title,
                                systemImage: badge.systemImage,
                                tint: permissionTint(for: badge.tone))
                        }
                        if hiddenPermissionCount > 0 {
                            SettingsStatusBadge(title: "+\(hiddenPermissionCount)", tint: .secondary)
                        }
                    }
                }

                if let notice {
                    Label(notice, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(
                            ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased))
                        .lineLimit(2)
                }
            }

            Spacer(minLength: Theme.Spacing.md)

            Button(action: onOpen) {
                Image(systemName: "gearshape")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .frame(width: Theme.Size.settingsRowButton, height: Theme.Size.settingsRowButton)
                    .background(style.controlFill, in: Circle())
                    .overlay(Circle().strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
            }
            .buttonStyle(.plain)
            .help("Edit \(item.manifest.name)")
            .accessibilityLabel("Edit \(item.manifest.name)")
        }
        .padding(.vertical, Theme.Spacing.xxs)
    }

    private func permissionTint(for tone: ExtensionLibrary.Item.PermissionBadge.Tone) -> Color {
        let isDark = scheme == .dark
        let highContrast = contrast == .increased
        return switch tone {
        case .neutral: .secondary
        case .network: ExtensionBadgePalette.network(isDark: isDark, highContrast: highContrast)
        case .sensitive:
            notice == nil ? .secondary : ExtensionBadgePalette.warning(isDark: isDark, highContrast: highContrast)
        }
    }
}
