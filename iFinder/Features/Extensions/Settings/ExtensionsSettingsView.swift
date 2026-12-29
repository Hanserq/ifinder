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
                        Text("Extension Host")
                            .settingsSectionHeader()
                        SettingsStatusBadge(
                            title: String(localized: "Debug Host"),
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
                                    Text("No extension commands yet")
                                        .font(.headline)
                                        .foregroundStyle(.primary)
                                    Text(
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
                            Text("Native .tcext Extensions")
                                .font(.body.weight(.medium))
                            SettingsStatusBadge(title: String(localized: "Native Host"), tint: .secondary)
                            SettingsStatusBadge(title: String(localized: "No JS Runtime"), tint: .secondary)
                        }
                        Text(
                            """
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
                Text("Extension Runtime")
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
                            Text("Allow local unverified bundles")
                            Text(
                                """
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
                            Text("Install .tcext…")
                        }
                        Button {
                            showFolder()
                        } label: {
                            Text("Show Folder")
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
                    Text("Developer Mode")
                        .settingsSectionHeader()
                    SettingsStatusBadge(
                        title: settings.extensionDeveloperMode
                            ? String(localized: "Unverified Local")
                            : String(localized: "Signature Check On"),
                        systemImage: settings.extensionDeveloperMode ? "exclamationmark.shield.fill" : "lock.shield",
                        tint: settings.extensionDeveloperMode
                            ? ExtensionBadgePalette.warning(
                                isDark: scheme == .dark, highContrast: contrast == .increased)
                            : .secondary)
                }
            } footer: {
                Text(
                    """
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
                    Text("Live Logs")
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
            panel.prompt = String(localized: "Install")
            panel.message = String(localized: "Choose a local .tcext extension bundle to install.")
            NSApp.activate()
            guard panel.runModal() == .OK, let source = panel.url else { return }

            let fm = FileManager.default
            if source.pathExtension.lowercased() != "tcext" {
                let pkgJSON = source.appending(path: "package.json")
                installFailed = true
                if fm.fileExists(atPath: pkgJSON.path) {
                    installMessage = String(
                        localized:
                            """
                            That folder contains package.json (looks like a Raycast/JS extension). \
                            iFinder currently hosts native .tcext bundles only.
                            """)
                } else {
                    installMessage = String(localized: "Choose a packed .tcext extension bundle.")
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
                    installMessage = String(
                        localized: "Installed \(bundle.manifest.name) (\(bundle.manifest.version)).")
                } else {
                    installMessage = String(
                        localized:
                            """
                            Installed \(bundle.manifest.name). Turn on "Allow local unverified bundles" \
                            above to run it.
                            """)
                }
            } catch {
                installFailed = true
                installMessage = String(
                    localized:
                        """
                        Couldn't read extension manifest from \(source.lastPathComponent). \
                        Confirm it is a valid .tcext bundle.
                        """)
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
                    Text("Extension")
                }
                ExtensionDeveloperLogOutput(extensionID: selected.id)
                    .id(selected.id)
            } else {
                Text("Add a local extension to view its logs.")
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
                        Text("Waiting for output…")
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
                    Text("Run a command from this extension to see its logs.")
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
                            Text("Native Extension Host")
                                .font(.body.weight(.medium))
                            SettingsStatusBadge(
                                title: String(localized: "Built-in Only"),
                                systemImage: "lock.shield",
                                tint: .secondary)
                        }
                        Text(
                            """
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
                Text("Extension Host")
                    .settingsSectionHeader()
            }
        }
    }
#endif

/// Only known local examples can cross the Settings link. They populate the launcher field
/// without dispatching a result, touching a live clipboard, or starting a provider lookup.
enum NativeToolExample: String, CaseIterable, Codable, Sendable {
    case reminder = "remind Take a walk"
    case event = "event Team sync"
    case scratch
    case shelf
    case focus = "pomo history"
    case timer = "t20m"
    case pomodoro = "p20m5"
    case drives
    case ocr
    case bluetooth = "bt"
    case shield
    case keyboard = "kb brightness"
    case awake = "keep awake"
    case img
    case pdf
    case translate = "tr es hello"
    case clean = "clean https://example.org/?utm_source=test"
    case letterCase = "case iFinder"
    case qr = "qr Hello"
    case color
    case port
    case json = #"json {"item":1}"#
    case base64 = "b64 hello"
    case epoch = "epoch 1700000000"
    case http = "http 404"
    case regex = "regex abc | cabc"
    case diff = "diff one | two"
    case jwt = "jwt eyJhbGciOiJub25lIiwidHlwIjoiSldUIn0.eyJzdWIiOiJkZW1vIiwiZXhwIjoyMDAwMDAwMDAwfQ."
    case hash = "hash iFinder"

    enum Category: CaseIterable {
        case productivity, macOS, creative, developer

        var title: LocalizedStringResource {
            switch self {
            case .productivity: "Productivity"
            case .macOS: "macOS"
            case .creative: "Creative"
            case .developer: "Developer"
            }
        }
    }

    var category: Category {
        switch self {
        case .reminder, .event, .scratch, .shelf, .focus, .timer, .pomodoro: .productivity
        case .drives, .ocr, .bluetooth, .shield, .keyboard, .awake: .macOS
        case .img, .pdf, .translate, .clean, .letterCase, .qr, .color: .creative
        case .port, .json, .base64, .epoch, .http, .regex, .diff, .jwt, .hash: .developer
        }
    }

    var title: LocalizedStringResource {
        switch self {
        case .reminder: "Reminders"
        case .event: "Quick Event"
        case .scratch: "Scratchpad"
        case .shelf: "File Shelf"
        case .focus: "Focus History"
        case .timer: "Countdown Timer"
        case .pomodoro: "Pomodoro Session"
        case .drives: "External Drives"
        case .ocr: "Screen OCR"
        case .bluetooth: "Bluetooth Audio"
        case .shield: "Privacy & Focus Shield"
        case .keyboard: "Keyboard Brightness"
        case .awake: "Keep Awake"
        case .img: "Image Actions"
        case .pdf: "PDF Actions"
        case .translate: "Offline Translate"
        case .clean: "Clean URL"
        case .letterCase: "Convert Case"
        case .qr: "QR Code"
        case .color: "Color Picker"
        case .port: "Port Manager"
        case .json: "Format JSON"
        case .base64: "Base64"
        case .epoch: "Epoch Time"
        case .http: "HTTP Status"
        case .regex: "Regex Test"
        case .diff: "Text Diff"
        case .jwt: "Decode JWT"
        case .hash: "SHA-256 & SHA-512"
        }
    }
}

private struct NativeToolExamplesSection: View {
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("iFinder.motionDetail") private var motionDetail = "balanced"
    @State private var category: NativeToolExample.Category = .productivity

    var body: some View {
        Section {
            Picker("Examples", selection: $category) {
                ForEach(NativeToolExample.Category.allCases, id: \.self) { group in
                    Text(group.title).tag(group)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            ForEach(NativeToolExample.allCases.filter { $0.category == category }, id: \.self) { example in
                LabeledContent {
                    Button("Try") { mainApp.send(.previewTool(example)) }
                        .accessibilityLabel(Text("Try \(String(localized: example.title))"))
                        .controlSize(.small)
                } label: {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text(example.title)
                            .font(.callout)
                        Text(verbatim: example.rawValue)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .textSelection(.enabled)
                    }
                }
            }
        } header: {
            SettingsSectionHeader(.extensionsExamples)
                .settingsSectionHeader()
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text("Try opens the launcher with an example. Press Return to run it.")
                Text("Calendar and Reminders require access. Screen OCR needs Screen Recording permission.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section {
            LabeledContent {
                Picker("Motion Feedback", selection: $motionDetail) {
                    Text("Minimal").tag("minimal")
                    Text("Balanced").tag("balanced")
                    Text("Playful").tag("playful")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 240)
            } label: {
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        Text("Motion Feedback")
                        if reduceMotion {
                            SettingsStatusBadge(
                                title: String(localized: "Reduce Motion On"),
                                systemImage: "figure.walk.motion",
                                tint: .secondary)
                        }
                    }
                    Text("Sets animation detail for launcher feedback and Pomodoro cues. macOS Reduce Motion is always honored.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("Personality & Motion")
                .settingsSectionHeader()
        }
    }
}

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
        NativeToolExamplesSection()
        Section {
            ForEach(CommandCatalog.entries(ownedBy: .extensions)) { entry in
                LauncherItemRow(entry: entry, anchor: .extensionsBuiltIn)
            }
        } header: {
            HStack(spacing: Theme.Spacing.sm) {
                SettingsSectionHeader(.extensionsBuiltIn)
                    .settingsSectionHeader()
                SettingsStatusBadge(
                    title: String(localized: "Local"),
                    systemImage: "lock.fill",
                    tint: .secondary)
            }
        } footer: {
            Text("Assign aliases, record hotkeys (including Hyper Key), or uncheck to hide from search.")
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        Section {
            toolToggle(
                isOn: $google,
                symbol: "magnifyingglass",
                tint: .blue,
                title: SettingsRowTitle(.extensionsWebProviders, "Google suggestions"),
                prefix: "g",
                liveBadge: google ? String(localized: "Live") : nil,
                subtitle: "Live autocomplete terms before Return. Browser search works when off.")
            toolToggle(
                isOn: $wikipedia,
                symbol: "book.pages.fill",
                tint: .gray,
                title: SettingsRowTitle(.extensionsWebProviders, "Wikipedia suggestions"),
                prefix: "wiki",
                liveBadge: wikipedia ? String(localized: "Live") : nil,
                subtitle: "Live article title suggestions from Wikipedia.")
            toolToggle(
                isOn: $youtube,
                symbol: "play.rectangle.fill",
                tint: .red,
                title: SettingsRowTitle(.extensionsWebProviders, "YouTube search"),
                prefix: "yt",
                liveBadge: youtube ? String(localized: "Live") : nil,
                subtitle: "Live suggestions while typing. Return opens YouTube in your browser.")
            if youtube {
                VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                    SettingsHairline()
                    Toggle(isOn: $videos) {
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            HStack(spacing: Theme.Spacing.sm) {
                                Text("Show videos using my YouTube Data API quota")
                                SettingsStatusBadge(
                                    title: String(localized: "Keychain"),
                                    systemImage: "key.fill",
                                    tint: .secondary)
                            }
                            Text("Requires your own API key stored in Keychain.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if videos {
                        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
                            HStack(spacing: Theme.Spacing.sm) {
                                SecureField(text: $apiKey) { Text("YouTube Data API key") }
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
                SettingsSectionHeader(.extensionsWebProviders)
                    .settingsSectionHeader()
                SettingsStatusBadge(
                    title: String(localized: "Opt-in Network"),
                    systemImage: "network",
                    tint: networkTint)
            }
        } footer: {
            Text(
                """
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
                title: SettingsRowTitle(.extensionsSystemUtilities, "Public IP lookup (ipify)"),
                prefix: "ip",
                liveBadge: publicIP ? String(localized: "Opt-in") : nil,
                liveSymbol: "network",
                liveTint: networkTint,
                subtitle: "Local IPv4 and Wi-Fi info always stay on this Mac.")
            toolToggle(
                isOn: $brew,
                symbol: "shippingbox.fill",
                tint: .orange,
                title: SettingsRowTitle(.extensionsSystemUtilities, "Search Homebrew while typing"),
                prefix: "brew",
                liveBadge: brew ? String(localized: "Local CLI") : nil,
                liveSymbol: nil,
                liveTint: .secondary,
                subtitle: "Runs local brew search after you type a package name.")
            localUtilitiesRow(
                symbol: "wrench.and.screwdriver.fill",
                tint: .graphite,
                title: SettingsRowTitle(.extensionsSystemUtilities, "Local system & productivity tools"),
                prefixes: ["qr", "keep awake", "kill", "color", "ocr", "bt", "shield", "wifi"],
                subtitle: """
                    Runs locally with zero background activity. Timers (pomo, t, sw), keyboard \
                    brightness (kb brightness), Homebrew (brew), and draft WhatsApp links (wa) \
                    also work offline.
                    """)
            localUtilitiesRow(
                symbol: "macwindow.on.rectangle",
                tint: .blue,
                title: SettingsRowTitle(.extensionsSystemUtilities, "Native utility windows & media"),
                prefixes: ["remind", "event", "scratch", "shelf", "drives", "img", "pdf", "tr"],
                subtitle: """
                    On-demand native windows for Reminders, Quick Event, Scratchpad, File Shelf, \
                    and External Drives, plus local image, PDF, and offline translation actions.
                    """)
            localUtilitiesRow(
                symbol: "chevron.left.forwardslash.chevron.right",
                tint: .indigo,
                title: SettingsRowTitle(.extensionsSystemUtilities, "Developer & text tools"),
                prefixes: ["json", "b64", "jwt", "hash", "port", "clean", "case", "epoch"],
                subtitle: """
                    Offline formatting, encoding, JWT decoding, SHA-256/SHA-512 hashing, port \
                    inspection, URL cleaning, case conversion, epoch time, HTTP status (http), \
                    URL encoding (urlenc/urldec), UUID v4 (uuid), regex testing (regex a | b), \
                    and text diff (diff a | b) with a 256 KiB cap. Aliases jfmt, b64enc, b64dec \
                    also work.
                    """)
        } header: {
            HStack(spacing: Theme.Spacing.sm) {
                SettingsSectionHeader(.extensionsSystemUtilities)
                    .settingsSectionHeader()
                SettingsStatusBadge(
                    title: String(localized: "Zero Idle"),
                    systemImage: "bolt.slash.fill",
                    tint: .secondary)
            }
        }
    }

    private func toolToggle(
        isOn: Binding<Bool>,
        symbol: String,
        tint: IconTint,
        title: SettingsRowTitle,
        prefix: String,
        liveBadge: String? = nil,
        liveSymbol: String? = "network",
        liveTint: Color? = nil,
        subtitle: LocalizedStringResource
    ) -> some View {
        Toggle(isOn: isOn) {
            HStack(spacing: Theme.Spacing.lg) {
                SettingsSymbolTile(symbol: symbol, tint: tint)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    HStack(spacing: Theme.Spacing.sm) {
                        title
                        SettingsStatusBadge(title: prefix, tint: .secondary, monospaced: true)
                        if let liveBadge {
                            SettingsStatusBadge(
                                title: liveBadge,
                                systemImage: liveSymbol,
                                tint: liveTint ?? networkTint)
                        }
                    }
                    Text(subtitle)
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
        title: SettingsRowTitle,
        prefixes: [String],
        subtitle: LocalizedStringResource
    ) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.lg) {
            SettingsSymbolTile(symbol: symbol, tint: tint)
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: Theme.Spacing.sm) {
                    title
                    SettingsStatusBadge(
                        title: String(localized: "Local Only"),
                        systemImage: "lock.fill",
                        tint: .secondary)
                }
                HStack(spacing: Theme.Spacing.xs) {
                    ForEach(prefixes, id: \.self) { prefix in
                        SettingsStatusBadge(title: prefix, tint: .secondary, monospaced: true)
                    }
                }
                Text(subtitle)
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
                feedback = String(localized: "Key removed.")
            } else {
                try store.setSecret(apiKey.trimmingCharacters(in: .whitespacesAndNewlines), for: WebSuggestService.videoAccount)
                feedbackIsError = false
                feedback = String(
                    localized: "Key saved. If video search is unavailable, press Return to search in your browser."
                )
            }
        } catch {
            feedbackIsError = true
            feedback = String(localized: "Couldn’t update Keychain.")
        }
    }
}
