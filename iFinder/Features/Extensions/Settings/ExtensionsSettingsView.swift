import SwiftUI

#if DEBUG
    struct ExtensionsSettingsView: View {
        nonisolated static let searchRows = SettingsSearchCatalog.extensionRows

        @Environment(ExtensionCoordinator.self) private var coordinator
        @Environment(AppSettings.self) private var settings
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            @Bindable var settings = settings
            return Form {
                BuiltInToolsSection()

                Section {
                    Toggle(isOn: $settings.extensionsEnabled) {
                        SettingsFeatureToggleLabel(
                            anchor: .extensionsExtensions, title: "Enable Extensions",
                            subtitle: "Run extension commands from the launcher.")
                    }
                } header: {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(verbatim: "Extension Host")
                            .settingsSectionHeader()
                        SettingsStatusBadge(
                            title: "Debug Host",
                            systemImage: "hammer.fill",
                            tint: ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased))
                    }
                }
                .settingsAnchor(.extensionsExtensions)

                ExtensionStoreNoticeSection()

                if settings.extensionsEnabled {
                    InstalledExtensionsSection()
                    Section {
                        if coordinator.entries.isEmpty {
                            VStack(spacing: Theme.Spacing.md) {
                                SettingsSymbolTile(symbol: "command", tint: .graphite, scale: .feature)
                                VStack(spacing: Theme.Spacing.xs) {
                                    Text(verbatim: "No extension commands yet")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(
                                        verbatim:
                                            "Commands from installed .tcext bundles appear here for aliases and shortcuts."
                                    )
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                                    .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, Theme.Spacing.xl)
                            .padding(.horizontal, Theme.Spacing.lg)
                        } else {
                            LauncherItemsList(entries: coordinator.entries, query: "", isEnabled: true)
                        }
                    } header: {
                        SettingsSectionHeader(.extensionsCommands)
                    }
                }

                ExtensionDeveloperModeSection()
            }
            .settingsFormChrome()
            .settingsScrollTarget(.extensions)
            .releasesFocusOnOutsideClick()
            // Bundles change while Settings sits closed, so the pane reads the manifests fresh.
            .task(id: coordinator.listingKey) { coordinator.refresh() }
        }
    }

    private struct ExtensionStoreNoticeSection: View {
        var body: some View {
            Section {
                HStack(alignment: .top, spacing: Theme.Spacing.lg) {
                    SettingsSymbolTile(symbol: "puzzlepiece.extension.fill", tint: .indigo, scale: .feature)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(verbatim: "Native .tcext Extensions")
                                .font(.body.weight(.medium))
                            SettingsStatusBadge(title: "Native Host", tint: .secondary)
                            SettingsStatusBadge(title: "No JS Runtime", tint: .secondary)
                        }
                        Text(
                            verbatim: """
                                iFinder runs local native .tcext bundles only. Raycast Store JS/React \
                                extensions are not supported without a @raycast/api runtime; use Quicklinks \
                                for web searches like Google Search.
                                """
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, Theme.Spacing.xxs)
            } header: {
                Text(verbatim: "Extension Runtime")
                    .settingsSectionHeader()
            }
        }
    }

    private struct ExtensionDeveloperModeSection: View {
        @Environment(AppSettings.self) private var settings
        @Environment(ExtensionCoordinator.self) private var coordinator
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
        @State private var installMessage: String?
        @State private var installFailed = false

        var body: some View {
            @Bindable var settings = settings
            let style = SettingsSurfaceStyle(
                isDark: scheme == .dark,
                highContrast: contrast == .increased,
                reduceTransparency: reduceTransparency,
                depth: depth)
            let pathShape = RoundedRectangle(cornerRadius: Theme.Radius.settingsPill, style: .continuous)
            Section {
                Toggle(isOn: $settings.extensionDeveloperMode) {
                    HStack(alignment: .top, spacing: Theme.Spacing.lg) {
                        SettingsSymbolTile(symbol: "hammer.fill", tint: .orange)
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            Text(verbatim: "Allow local unverified bundles")
                            Text(
                                verbatim: """
                                    No Apple Developer ID needed. Only lets local native .tcext bundles \
                                    run without signature verification — does not run downloaded Raycast JS extensions.
                                    """
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                LabeledContent {
                    HStack(spacing: Theme.Spacing.sm) {
                        Button {
                            installLocalBundle()
                        } label: {
                            Text(verbatim: "Install .tcext…")
                        }
                        Button {
                            showFolder()
                        } label: {
                            Text(verbatim: "Show Folder")
                        }
                    }
                } label: {
                    Text(verbatim: ExtensionBundle.developerFolder.path)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, Theme.Spacing.sm)
                        .padding(.vertical, Theme.Spacing.xs)
                        .background(style.controlFill, in: pathShape)
                        .overlay(pathShape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
                        .help(ExtensionBundle.developerFolder.path)
                }
                if let installMessage {
                    Label(
                        installMessage,
                        systemImage: installFailed ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(
                        installFailed
                            ? ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased)
                            : ExtensionBadgePalette.success(
                                isDark: scheme == .dark, highContrast: contrast == .increased))
                }
            } header: {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(verbatim: "Developer Mode")
                        .settingsSectionHeader()
                    SettingsStatusBadge(
                        title: settings.extensionDeveloperMode ? "Unverified Local" : "Signature Check On",
                        systemImage: settings.extensionDeveloperMode ? "exclamationmark.shield.fill" : "lock.shield",
                        tint: settings.extensionDeveloperMode
                            ? ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased)
                            : .secondary)
                }
            } footer: {
                Text(
                    verbatim: """
                        Only install .tcext bundles you trust. Turning Developer Mode on lets iFinder \
                        skip Developer ID signature verification for bundles inside this folder.
                        """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .settingsEnabled(settings.extensionsEnabled)

            if settings.extensionsEnabled, settings.extensionDeveloperMode {
                Section {
                    ExtensionDeveloperLogsView()
                } header: {
                    Text(verbatim: "Live Logs")
                        .settingsSectionHeader()
                }
            }
        }

        private func showFolder() {
            let folder = ExtensionBundle.developerFolder
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }

        private func installLocalBundle() {
            let panel = NSOpenPanel()
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.allowsMultipleSelection = false
            panel.treatsFilePackagesAsDirectories = false
            panel.prompt = "Install"
            panel.message = "Choose a local .tcext extension bundle to install."
            NSApp.activate()
            guard panel.runModal() == .OK, let source = panel.url else { return }

            let fm = FileManager.default
            if source.pathExtension.lowercased() != "tcext" {
                let pkgJSON = source.appending(path: "package.json")
                installFailed = true
                if fm.fileExists(atPath: pkgJSON.path) {
                    installMessage =
                        "That folder contains package.json (looks like a Raycast/JS extension). iFinder currently hosts native .tcext bundles only."
                } else {
                    installMessage = "Choose a packed .tcext extension bundle."
                }
                return
            }

            do {
                let bundle = try ExtensionBundle.load(at: source, origin: .developer)
                let folder = ExtensionBundle.developerFolder
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appending(
                    path: "\(bundle.id).tcext", directoryHint: .isDirectory)
                if source.resolvingSymlinksInPath().path != destination.resolvingSymlinksInPath().path {
                    if fm.fileExists(atPath: destination.path) {
                        try fm.removeItem(at: destination)
                    }
                    try fm.copyItem(at: source, to: destination)
                }
                coordinator.refresh()
                installFailed = false
                if settings.extensionDeveloperMode {
                    installMessage = "Installed \(bundle.manifest.name) (\(bundle.manifest.version))."
                } else {
                    installMessage =
                        "Installed \(bundle.manifest.name). Turn on \"Allow local unverified bundles\" above to run it."
                }
            } catch {
                installFailed = true
                installMessage =
                    "Couldn't read extension manifest from \(source.lastPathComponent). Confirm it is a valid .tcext bundle."
            }
        }
    }

    private struct ExtensionDeveloperLogsView: View {
        @Environment(ExtensionCoordinator.self) private var coordinator
        @State private var selectedID: String?

        private var bundles: [ExtensionBundle] {
            coordinator.bundles.values.filter { $0.origin == .developer }.sorted {
                $0.manifest.name.localizedStandardCompare($1.manifest.name) == .orderedAscending
            }
        }

        var body: some View {
            let bundles = bundles
            if let selected = bundles.first(where: { $0.id == selectedID }) ?? bundles.first {
                Picker(selection: Binding(get: { selected.id }, set: { selectedID = $0 })) {
                    ForEach(bundles, id: \.id) { bundle in
                        Text(verbatim: bundle.manifest.name).tag(bundle.id)
                    }
                } label: {
                    Text(verbatim: "Extension")
                }
                ExtensionDeveloperLogOutput(extensionID: selected.id)
                    .id(selected.id)
            } else {
                Text(verbatim: "Add a local extension to view its logs.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, Theme.Spacing.lg)
            }
        }
    }

    private struct ExtensionDeveloperLogOutput: View {
        let extensionID: String
        @Environment(MainAppLink.self) private var mainApp
        @Environment(\.colorScheme) private var scheme
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
        @State private var log: ExtensionDeveloperLog?

        var body: some View {
            let style = SettingsSurfaceStyle(
                isDark: scheme == .dark,
                highContrast: contrast == .increased,
                reduceTransparency: reduceTransparency,
                depth: depth)
            let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
            VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                if let log {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(verbatim: log.commandTitle)
                            .font(.subheadline.weight(.medium))
                        SettingsStatusBadge(title: "stdout", tint: .secondary, monospaced: true)
                    }
                    if log.output.isEmpty {
                        Text(verbatim: "Waiting for output…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            Text(verbatim: log.output)
                                .font(.callout.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Theme.Spacing.md)
                        }
                        .defaultScrollAnchor(.bottom)
                        .defaultScrollAnchor(.topLeading, for: .alignment)
                        .frame(height: Theme.Size.developerLogHeight)
                        .background(style.controlFill, in: shape)
                        .overlay(shape.strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
                    }
                } else {
                    Text(verbatim: "Run a command from this extension to see its logs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, Theme.Spacing.xs)
                }
            }
            .task { await follow() }
        }

        private func follow() async {
            do {
                while !Task.isCancelled {
                    let latest = try await mainApp.extensionLog(for: extensionID)
                    if latest != log { log = latest }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                if !Task.isCancelled { log = nil }
            }
        }
    }
#else
    struct ExtensionsSettingsView: View {
        nonisolated static let searchRows: [SettingsSearchEntry] = []

        var body: some View {
            Form {
                BuiltInToolsSection()
                ExtensionHostReleaseNoticeSection()
            }
            .settingsFormChrome()
            .settingsScrollTarget(.extensions)
            .releasesFocusOnOutsideClick()
        }
    }

    private struct ExtensionHostReleaseNoticeSection: View {
        var body: some View {
            Section {
                HStack(alignment: .top, spacing: Theme.Spacing.lg) {
                    SettingsSymbolTile(
                        symbol: SettingsTab.extensions.systemImage,
                        tint: SettingsTab.extensions.tint,
                        scale: .feature)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        HStack(spacing: Theme.Spacing.sm) {
                            Text(verbatim: "Native Extension Host")
                                .font(.body.weight(.medium))
                            SettingsStatusBadge(
                                title: "Built-in Only",
                                systemImage: "lock.shield",
                                tint: .secondary)
                        }
                        Text(
                            verbatim: """
                                Built-in web providers and local utilities run natively in this build. \
                                Third-party .tcext bundle hosting is disabled in Release builds until signed \
                                distribution is enabled.
                                """
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.vertical, Theme.Spacing.xxs)
            } header: {
                Text(verbatim: "Extension Host")
                    .settingsSectionHeader()
            }
        }
    }
#endif

private struct BuiltInToolsSection: View {
    @AppStorage("builtins.web.google") private var google = false
    @AppStorage("builtins.web.youtube") private var youtube = false
    @AppStorage("builtins.web.wikipedia") private var wikipedia = false
    @AppStorage("builtins.youtube.videos") private var videos = false
    @AppStorage("builtins.network.ip") private var publicIP = false
    @AppStorage("builtins.brew.search") private var brew = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var apiKey = ""
    @State private var feedback = ""
    @State private var feedbackIsError = false

    private var isDark: Bool { scheme == .dark }
    private var highContrast: Bool { contrast == .increased }
    private var networkTint: Color {
        ExtensionBadgePalette.network(isDark: isDark, highContrast: highContrast)
    }

    private var youtubeRowIndent: CGFloat {
        SettingsListMetrics.iconSize + Theme.Spacing.lg
    }

    var body: some View {
        Section {
            toolToggle(
                isOn: $google,
                symbol: "magnifyingglass",
                tint: .blue,
                title: "Google suggestions",
                prefix: "g",
                liveBadge: google ? "Live" : nil,
                subtitle: "Live autocomplete terms before Return. Browser search works when off.")
            toolToggle(
                isOn: $wikipedia,
                symbol: "book.pages.fill",
                tint: .gray,
                title: "Wikipedia suggestions",
                prefix: "wiki",
                liveBadge: wikipedia ? "Live" : nil,
                subtitle: "Live article title suggestions from Wikipedia.")
            toolToggle(
                isOn: $youtube,
                symbol: "play.rectangle.fill",
                tint: .red,
                title: "YouTube search",
                prefix: "yt",
                liveBadge: youtube ? "Live" : nil,
                subtitle: "Live suggestions while typing. Return opens YouTube in your browser.")
            if youtube {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    SettingsHairline()
                    Toggle(isOn: $videos) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            HStack(spacing: Theme.Spacing.sm) {
                                Text(verbatim: "Show videos using my YouTube Data API quota")
                                SettingsStatusBadge(
                                    title: "Keychain",
                                    systemImage: "key.fill",
                                    tint: .secondary)
                            }
                            Text(verbatim: "Requires your own API key stored in Keychain.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if videos {
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            HStack(spacing: Theme.Spacing.sm) {
                                SecureField(text: $apiKey) { Text(verbatim: "YouTube Data API key") }
                                    .textFieldStyle(.roundedBorder)
                                Button("Save to Keychain") { store(remove: false) }
                                    .disabled(apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                                Button("Remove", role: .destructive) { store(remove: true) }
                            }
                            if !feedback.isEmpty {
                                Label(
                                    feedback,
                                    systemImage: feedbackIsError
                                        ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
                                )
                                .font(.caption)
                                .foregroundStyle(
                                    feedbackIsError
                                        ? ExtensionBadgePalette.warning(
                                            isDark: isDark, highContrast: highContrast)
                                        : Color.secondary)
                            }
                        }
                    }
                }
                .padding(.leading, youtubeRowIndent)
            }
        } header: {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: "Built-in Web Providers")
                    .settingsSectionHeader()
                SettingsStatusBadge(
                    title: "Opt-in Network",
                    systemImage: "network",
                    tint: networkTint)
            }
        } footer: {
            Text(
                verbatim: """
                    Opt-in only. Ordinary local searches, filenames, clipboard, and vault shortcuts \
                    are never sent to external providers. Direct shortcuts (gh, r, amz) open your \
                    browser only on Return.
                    """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onDisappear { apiKey = "" }

        Section {
            toolToggle(
                isOn: $publicIP,
                symbol: "globe",
                tint: .cyan,
                title: "Public IP lookup (ipify)",
                prefix: "ip",
                liveBadge: publicIP ? "Opt-in" : nil,
                liveSymbol: "network",
                liveTint: networkTint,
                subtitle: "Local IPv4 and Wi-Fi info always stay on this Mac.")
            toolToggle(
                isOn: $brew,
                symbol: "shippingbox.fill",
                tint: .orange,
                title: "Search Homebrew while typing",
                prefix: "brew",
                liveBadge: brew ? "Local CLI" : nil,
                liveSymbol: nil,
                liveTint: .secondary,
                subtitle: "Runs local brew search after you type a package name.")
            localUtilitiesRow(
                symbol: "wrench.and.screwdriver.fill",
                tint: .graphite,
                title: "Local system tools",
                prefixes: ["qr", "keep awake", "kill", "color", "kb brightness"],
                subtitle: "Runs locally with zero background activity. Keyboard brightness opens macOS Keyboard Settings.")
            localUtilitiesRow(
                symbol: "chevron.left.forwardslash.chevron.right",
                tint: .indigo,
                title: "Developer tools",
                prefixes: ["json", "b64", "urlenc", "urldec", "uuid"],
                subtitle: "Offline formatting, encoding, and UUID v4 generation (256 KiB cap). Aliases jfmt, b64enc, b64dec also work.")
        } header: {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: "Built-in System Utilities")
                    .settingsSectionHeader()
                SettingsStatusBadge(
                    title: "Zero Idle",
                    systemImage: "bolt.slash.fill",
                    tint: .secondary)
            }
        }
    }

    private func toolToggle(
        isOn: Binding<Bool>,
        symbol: String,
        tint: IconTint,
        title: String,
        prefix: String,
        liveBadge: String? = nil,
        liveSymbol: String? = "network",
        liveTint: Color? = nil,
        subtitle: String
    ) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: Theme.Spacing.lg) {
                SettingsSymbolTile(symbol: symbol, tint: tint)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(verbatim: title)
                        SettingsStatusBadge(title: prefix, tint: .secondary, monospaced: true)
                        if let liveBadge {
                            SettingsStatusBadge(
                                title: liveBadge,
                                systemImage: liveSymbol,
                                tint: liveTint ?? networkTint)
                        }
                    }
                    Text(verbatim: subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func localUtilitiesRow(
        symbol: String,
        tint: IconTint,
        title: String,
        prefixes: [String],
        subtitle: String
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.lg) {
            SettingsSymbolTile(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) {
                    Text(verbatim: title)
                    SettingsStatusBadge(title: "Local Only", systemImage: "lock.fill", tint: .secondary)
                }
                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(prefixes, id: \.self) { prefix in
                        SettingsStatusBadge(title: prefix, tint: .secondary, monospaced: true)
                    }
                }
                Text(verbatim: subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, Theme.Spacing.xxs)
    }

    private func store(remove: Bool) {
        defer { apiKey = "" }
        do {
            let store = WebSuggestService.videoKeys
            if remove {
                try store.removeSecret(for: WebSuggestService.videoAccount)
                videos = false
                feedbackIsError = false
                feedback = "Key removed."
            } else {
                try store.setSecret(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: WebSuggestService.videoAccount)
                feedbackIsError = false
                feedback = "Key saved. If video search is unavailable, press Return to search in your browser."
            }
        } catch {
            feedbackIsError = true
            feedback = "Couldn’t update Keychain."
        }
    }
}
