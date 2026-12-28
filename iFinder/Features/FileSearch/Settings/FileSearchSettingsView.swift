import Combine
import FileIndexing
import SwiftUI

struct FileSearchSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        let results = SettingsRowTitle(.fileSearchFileSearch, "Include file results in the launcher")
        return Form {
            FeatureSwitchSection(
                anchor: .fileSearchFileSearch,
                enableTitle: "Enable File Search",
                enableSubtitle: "Indexes your selected folders on this Mac. Protected folders need permission.",
                isEnabled: $settings.fileSearchEnabled,
                showsInLauncher: $settings.fileSearchShowInLauncher,
                launcherTitle: results,
                showsIcon: true,
                showsHeader: false)

            FileSearchAccessSection()
            FileSearchPrivacySection()
            FileSearchIndexSection()
                .settingsEnabled(settings.fileSearchEnabled)
            FileSearchContentSection()
                .settingsEnabled(settings.fileSearchEnabled)
            FileSearchProjectDirsSection()
                .settingsEnabled(settings.fileSearchEnabled)
            FeatureCommandsSection(owner: .fileSearch, anchor: .fileSearchCommands)
                .settingsEnabled(settings.fileSearchEnabled)
            FileSearchScopesSection()
            FileSearchIgnoreSection()
        }
        .settingsFormChrome()
        .settingsScrollTarget(.fileSearch)
    }
}

private enum FileSearchSemanticTone {
    case granted
    case attention
    case present

    func color(isDark: Bool, highContrast: Bool) -> Color {
        switch self {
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
        case .present:
            if isDark {
                return highContrast
                    ? Color(red: 0.50, green: 0.94, blue: 0.95)
                    : Color(red: 0.36, green: 0.84, blue: 0.86)
            }
            return highContrast
                ? Color(red: 0.0, green: 0.34, blue: 0.36)
                : Color(red: 0.0, green: 0.44, blue: 0.46)
        }
    }
}

private struct FileSearchAccessSection: View {
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var granted = Permissions.hasFullDiskAccess()
    /// Nothing announces a grant made in System Settings, so the pane asks while it is open.
    private let refreshTimer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let grantedColor = FileSearchSemanticTone.granted.color(
            isDark: scheme == .dark, highContrast: contrast == .increased)
        Section {
            LabeledContent {
                HStack(spacing: Theme.Spacing.md) {
                    SettingsStatusBadge(
                        title: granted ? "Granted" : "Optional",
                        systemImage: granted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                        tint: granted ? grantedColor : .secondary)
                    Button(granted ? "Open…" : "Open Privacy Settings…") {
                        Permissions.openFullDiskAccessSettings()
                    }
                    .help("Open Privacy & Security and select Full Disk Access.")
                }
            } label: {
                HStack(alignment: .center, spacing: Theme.Spacing.md) {
                    SettingsSymbolTile(
                        symbol: granted ? "lock.open.fill" : "lock.shield.fill",
                        tint: granted ? .green : .gray)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        SettingsRowTitle(.fileSearchFullDiskAccess, "Full Disk Access")
                        Text(
                            granted
                                ? "iFinder can read every folder you add."
                                : "Ordinary readable folders work without it. Protected folders need access."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            SettingsSectionHeader(.fileSearchFullDiskAccess)
        } footer: {
            if !granted {
                Text(
                    """
                    macOS protects Desktop, Documents, Downloads, Library, and Mail. Grant Full Disk \
                    Access in System Settings › Privacy & Security only if you add those folders.
                    """
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: refresh)
        .onReceive(refreshTimer) { _ in refresh() }
    }

    private func refresh() {
        let now = Permissions.hasFullDiskAccess()
        guard now != granted else { return }
        granted = now
        mainApp.send(.refreshFileAccess)
    }
}

private struct FileSearchIndexSection: View {
    @Environment(MainAppLink.self) private var mainApp

    /// The index lives in the main app, which crawls and maps it.
    private var status: FileIndexer.Status { mainApp.status.fileIndex }

    var body: some View {
        Section {
            LabeledContent {
                Button("Rebuild Index") { mainApp.send(.rebuildFileIndex) }
                    .disabled(!canRebuild)
                    .help("Crawls every scope again from scratch.")
            } label: {
                HStack(alignment: .center, spacing: Theme.Spacing.md) {
                    SettingsSymbolTile(symbol: "magnifyingglass", tint: .blue)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        SettingsRowTitle(.fileSearchIndex, "Indexed Items")
                        summary
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            SettingsSectionHeader(.fileSearchIndex)
        } footer: {
            Text(
                """
                Built once, then kept current as files change. Indexing uses extra memory only \
                while it runs.
                """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var canRebuild: Bool {
        switch status {
        case .ready, .failed, .needsAccess: return true
        case .off, .needsScope, .building: return false
        }
    }

    @ViewBuilder
    private var summary: some View {
        switch status {
        case .off:
            Text("Not indexed")
        case .needsScope:
            Text("Choose a folder below to start indexing")
        case .needsAccess:
            Text("Waiting for folder access or Full Disk Access")
        case .building(let items):
            HStack(spacing: Theme.Spacing.xs) {
                ProgressView().controlSize(.mini)
                Text("Indexing… \(items.formatted()) items")
                    .monospacedDigit()
            }
        case .ready(let items, let builtAt):
            Text("\(items.formatted()) items · Built \(builtAt, format: .relative(presentation: .named))")
                .monospacedDigit()
        case .failed:
            Text("The last build failed")
        }
    }
}

private struct FileSearchContentSection: View {
    @Environment(AppSettings.self) private var settings
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var status: ContentIndexService.Status { mainApp.status.contentIndex }
    private var attentionColor: Color {
        FileSearchSemanticTone.attention.color(
            isDark: scheme == .dark, highContrast: contrast == .increased)
    }

    var body: some View {
        @Bindable var settings = settings
        return Section {
            Toggle(isOn: $settings.fileContentSearchEnabled) {
                HStack(alignment: .center, spacing: Theme.Spacing.md) {
                    SettingsSymbolTile(symbol: "doc.text.magnifyingglass", tint: .purple)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        SettingsRowTitle(.fileSearchContent, "Search inside files & video scenes")
                        Text(verbatim: "Indexes text, code, PDF pages, image OCR, and video moments on this Mac.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if settings.fileContentSearchEnabled {
                Toggle(isOn: $settings.fileContentIndexOnBattery) {
                    HStack(alignment: .center, spacing: Theme.Spacing.md) {
                        SettingsSymbolTile(symbol: "battery.100percent", tint: .green)
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            Text(verbatim: "Index on battery power")
                            Text(verbatim: "Off by default so indexing runs only while plugged into AC power. Never runs in Low Power Mode.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                LabeledContent {
                    HStack(spacing: Theme.Spacing.sm) {
                        Button(status.isPaused ? "Resume" : "Pause") {
                            mainApp.send(.setContentIndexPaused(!status.isPaused))
                        }
                        Button {
                            mainApp.send(.scanContentIndex)
                        } label: {
                            Text(verbatim: "Scan Now")
                        }
                        .disabled(status.isRunning)
                        Button(role: .destructive) {
                            mainApp.send(.clearContentIndex)
                        } label: {
                            Text(verbatim: "Clear")
                        }
                        .help("Remove indexed content and visual frames. Your files are not modified.")
                    }
                } label: {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                        if status.waitingForLowPower {
                            SettingsStatusBadge(
                                title: "Low Power",
                                systemImage: "bolt.batteryblock",
                                tint: attentionColor)
                            Text(verbatim: "Low Power Mode is on — indexing will resume automatically.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if status.waitingForACPower {
                            SettingsStatusBadge(
                                title: "Waiting for AC",
                                systemImage: "powerplug",
                                tint: attentionColor)
                            Text(verbatim: "Plug in Mac or enable “Index on battery power”.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else if status.isRunning {
                            HStack(spacing: Theme.Spacing.xs) {
                                ProgressView().controlSize(.mini)
                                Text(verbatim: runningLabel)
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                            }
                            if status.totalCount > 0 {
                                let fraction: Double = status.isIndexingVideo && status.frameTotal > 0
                                    ? Double(status.doneCount) + Double(status.frameDone) / Double(max(1, status.frameTotal))
                                    : Double(status.doneCount)
                                ProgressView(
                                    value: min(fraction, Double(max(1, status.totalCount))),
                                    total: Double(max(1, status.totalCount)))
                                    .progressViewStyle(.linear)
                                    .frame(maxWidth: 320)
                            }
                            Text(verbatim: statsSummary)
                                .font(.caption2)
                                .monospacedDigit()
                        } else if status.isPaused {
                            SettingsStatusBadge(title: "Paused", systemImage: "pause.circle.fill", tint: .secondary)
                        } else {
                            Text(verbatim: statsSummary)
                                .font(.caption)
                                .monospacedDigit()
                        }
                        if let error = status.lastError {
                            Label {
                                Text(verbatim: error)
                                    .font(.caption)
                            } icon: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption)
                            }
                            .foregroundStyle(.orange)
                        }
                    }
                    .foregroundStyle(.secondary)
                }

                if !topSkipReasons.isEmpty {
                    LabeledContent {
                        Text(verbatim: topSkipReasons)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                            .monospacedDigit()
                    } label: {
                        Text(verbatim: "Skipped reasons")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                LabeledContent {
                    HStack(spacing: Theme.Spacing.sm) {
                        Button("Choose Folder…", action: chooseModelFolder)
                        if !settings.fileContentModelPath.isEmpty {
                            Button("Clear") { settings.fileContentModelPath = "" }
                        }
                    }
                } label: {
                    HStack(alignment: .center, spacing: Theme.Spacing.md) {
                        SettingsSymbolTile(symbol: "folder.badge.gearshape", tint: .gray)
                        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                            Text(verbatim: "Use Existing Model Folder")
                            Text(verbatim: status.modelStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                }

                ForEach(EmbeddingModelID.allCases) { model in
                    EmbeddingModelRow(model: model)
                }

                if let error = mainApp.status.embeddingModels.lastError {
                    Label {
                        Text(verbatim: error)
                            .font(.caption)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                    }
                    .foregroundStyle(.orange)
                }
            }
        } header: {
            SettingsSectionHeader(.fileSearchContent)
        } footer: {
            Text(verbatim: footerText)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { mainApp.send(.refreshEmbeddingModels) }
    }

    private var footerText: String {
        "Stored locally in Application Support/ContentIndex and Models/. Once EmbeddingGemma 2 (Q8_0) is downloaded, visual video frame embeddings run directly on Apple Silicon Metal GPU inside iFinder (no llama-server required). Settings checks model presence by file size; SHA-256 digests are verified before cold load. Excluded folders, hidden rules, and cloud placeholders are skipped."
    }

    private var runningLabel: String {
        let phase = status.isIndexingVideo ? "Video" : "File"
        var parts: [String] = []
        if status.totalCount > 0 {
            parts.append("\(phase) \(status.doneCount)/\(status.totalCount) done · \(status.remainingCount) left")
        } else {
            parts.append(status.isIndexingVideo ? "Indexing videos…" : "Scanning files…")
        }
        if status.isIndexingVideo && status.frameTotal > 0 {
            if status.framesSkipped > 0 {
                parts.append("frame \(status.frameDone)/\(status.frameTotal) (\(status.framesSkipped) dup skipped)")
            } else {
                parts.append("frame \(status.frameDone)/\(status.frameTotal)")
            }
        }
        if let eta = status.estimatedRemainingSeconds {
            parts.append(Self.formatETA(eta))
        }
        if let name = status.currentItemName {
            parts.append(name)
        }
        return parts.joined(separator: " · ")
    }

    private static func formatETA(_ seconds: Int) -> String {
        if seconds < 60 { return "~\(seconds)s left" }
        let minutes = seconds / 60
        if minutes < 60 { return "~\(minutes) min left" }
        let hours = minutes / 60
        let remMin = minutes % 60
        return remMin > 0 ? "~\(hours)h \(remMin)m left" : "~\(hours)h left"
    }

    private var statsSummary: String {
        let s = status.stats
        let dbSize = s.databaseBytes.formatted(.byteCount(style: .file))
        if s.vectorCount > 0 {
            return "\(s.indexedCount.formatted()) indexed · \(s.chunkCount.formatted()) chunks · \(s.vectorCount.formatted()) visual frames · \(s.skippedCount.formatted()) skipped · \(dbSize)"
        }
        return "\(s.indexedCount.formatted()) indexed · \(s.chunkCount.formatted()) chunks · \(s.skippedCount.formatted()) skipped · \(dbSize)"
    }

    private var topSkipReasons: String {
        status.stats.skipReasons
            .sorted { $0.value == $1.value ? $0.key.rawValue < $1.key.rawValue : $0.value > $1.value }
            .prefix(5)
            .map { "\($0.key.rawValue.replacingOccurrences(of: "_", with: " ")): \($0.value)" }
            .joined(separator: " · ")
    }

    private func chooseModelFolder() {
        guard let urls = chooseFolders(
            message: "Choose a local folder containing EmbeddingGemma 1 or 2 model files."),
            let folder = urls.first
        else { return }
        settings.fileContentModelPath = folder.path
    }
}

private struct EmbeddingModelRow: View {
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    let model: EmbeddingModelID

    private var state: EmbeddingModelManager.Status { mainApp.status.embeddingModels }
    private var isInstalled: Bool { state.installed.contains(model) }
    private var isDownloading: Bool { state.downloading == model }
    private var anotherDownloading: Bool { state.downloading != nil && !isDownloading }

    var body: some View {
        let presentColor = FileSearchSemanticTone.present.color(
            isDark: scheme == .dark, highContrast: contrast == .increased)
        LabeledContent {
            if isDownloading {
                HStack(spacing: Theme.Spacing.sm) {
                    ProgressView(value: state.progressFraction)
                        .progressViewStyle(.linear)
                        .frame(width: 96)
                    Button("Cancel") {
                        mainApp.send(.cancelEmbeddingModelDownload)
                    }
                }
            } else if isInstalled {
                HStack(spacing: Theme.Spacing.sm) {
                    SettingsStatusBadge(
                        title: "Present · verified on load",
                        systemImage: "checkmark.circle",
                        tint: presentColor)
                        .help("Detected by expected file size in Settings. SHA-256 integrity is verified before cold load.")
                        .accessibilityLabel("Present, verified on load")
                    Button("Remove", role: .destructive) {
                        mainApp.send(.removeEmbeddingModel(model))
                    }
                }
            } else {
                Button("Download") {
                    mainApp.send(.downloadEmbeddingModel(model))
                }
                .disabled(anotherDownloading)
            }
        } label: {
            HStack(alignment: .center, spacing: Theme.Spacing.md) {
                SettingsSymbolTile(
                    symbol: model == .embeddingGemma2 ? "sparkles" : "cube.box.fill",
                    tint: model == .embeddingGemma2 ? .purple : .blue)
                VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                    Text(verbatim: model.displayName)
                    if isDownloading {
                        let received = state.receivedBytes.formatted(.byteCount(style: .file))
                        let total = state.totalBytes.formatted(.byteCount(style: .file))
                        let file = state.currentFileName ?? ""
                        Text(verbatim: "\(received) / \(total) · \(file)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        Text(verbatim: model.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

private struct FileSearchPrivacySection: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        return Section {
            Toggle(isOn: $settings.fileSearchBlurPreviews) {
                HStack(alignment: .center, spacing: Theme.Spacing.md) {
                    SettingsSymbolTile(symbol: "eye.slash.fill", tint: .indigo)
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        Text(verbatim: "Blur image and video previews")
                        Text(
                            verbatim: "Blurs thumbnails in Grid View, inline preview, and timestamp Quick Look by default. Toggle anytime from the eye button in File Search."
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(verbatim: "Privacy")
                .settingsSectionHeader()
        }
    }
}

private struct FileSearchProjectDirsSection: View {
    @Environment(AppSettings.self) private var settings

    private let home = FileManager.default.homeDirectoryForCurrentUser

    var body: some View {
        Section {
            if settings.fileSearchProjectDirs.isEmpty {
                Text(verbatim: "No coding repositories added")
                    .foregroundStyle(.secondary)
            }
            ForEach(settings.fileSearchProjectDirs, id: \.self) { dir in
                LabeledContent {
                    Button {
                        settings.fileSearchProjectDirs.removeAll { $0 == dir }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Remove \(dir)")
                    .accessibilityLabel("Remove \(dir)")
                } label: {
                    HStack(alignment: .center, spacing: Theme.Spacing.md) {
                        SettingsSymbolTile(symbol: "folder.fill", tint: .blue)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: URL(filePath: dir).lastPathComponent)
                            Text(verbatim: FileSearchScope.abbreviate(dir, homeDirectory: home))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            HStack(spacing: Theme.Spacing.md) {
                Button("Add Repository…", action: addRepos)
                if !settings.fileSearchProjectDirs.isEmpty {
                    Button("Clear", role: .destructive) { settings.fileSearchProjectDirs = [] }
                }
            }
        } header: {
            Text(verbatim: "Coding Repositories (Directories Only)")
                .settingsSectionHeader()
        } footer: {
            Text(
                verbatim: "Source code files are excluded from automatic content indexing. Add repository folders here to find and open project directories by name without indexing inner files like index.html."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func addRepos() {
        guard let urls = chooseFolders(message: "Choose coding repository folders to find by name only.")
        else { return }
        var updated = settings.fileSearchProjectDirs
        for url in urls {
            let path = url.standardizedFileURL.path
            if !updated.contains(path) { updated.append(path) }
        }
        settings.fileSearchProjectDirs = updated
    }
}

private struct FileSearchScopesSection: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppSettings.self) private var settings
    @Environment(MainAppLink.self) private var mainApp
    /// Recomputed only on change: a `fileExists` per row is too much per body render.
    @State private var missing: Set<String> = []

    private let home = FileManager.default.homeDirectoryForCurrentUser

    private var hasHomeScope: Bool {
        settings.fileSearchScopes.contains { FileSearchScope.isHome($0, homeDirectory: home) }
    }

    var body: some View {
        @Bindable var settings = settings
        return Section {
            if settings.fileSearchScopes.isEmpty {
                LabeledContent {
                    Text("None selected")
                        .foregroundStyle(.secondary)
                } label: {
                    VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                        Text("No folders will be indexed yet")
                        Text("Add only the folders you want iFinder to search before turning File Search on.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            ForEach(settings.fileSearchScopes, id: \.self) { scope in
                SettingsScopeRow(
                    scope: title(for: scope),
                    path: FileSearchScope.expand(scope, homeDirectory: home).path,
                    isMissing: missing.contains(scope)
                ) {
                    settings.fileSearchScopes.removeAll { $0 == scope }
                }
            }

            HStack(spacing: Theme.Spacing.lg) {
                Button("Add…", action: addScopes)
                    .help("Add a folder to index and search.")
                if !settings.fileSearchScopes.isEmpty {
                    Button("Clear") {
                        settings.fileSearchScopes = []
                    }
                    .help("Remove all selected folders so nothing is indexed.")
                }
            }

            Toggle(isOn: $settings.fileSearchIncludesHiddenFiles) {
                SettingsRowTitle(.fileSearchSearchScopes, "Include hidden files")
                Text("Files and folders whose names start with a dot, like ~/.config.")
            }
        } header: {
            SettingsSectionHeader(.fileSearchSearchScopes)
        } footer: {
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                Text(
                    """
                    Only these folders and their contents are indexed. You can review and edit \
                    folders and exclusions while File Search is off.
                    """
                )
                if hasHomeScope {
                    Text(
                        """
                        Your entire home folder is currently listed. Remove it before adding a \
                        single subfolder if you only want that folder indexed.
                        """
                    )
                    .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .onAppear(perform: refreshMissing)
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            refreshMissing()
            mainApp.send(.refreshFileAccess)
        }
        .onChange(of: settings.fileSearchScopes) { _, _ in refreshMissing() }
    }

    private func title(for scope: String) -> String {
        guard scope == "/" else { return scope }
        let name = try? URL(filePath: "/").resourceValues(forKeys: [.volumeLocalizedNameKey])
            .volumeLocalizedName
        return name ?? "Macintosh HD"
    }

    private func refreshMissing() {
        let fm = FileManager.default
        missing = Set(
            settings.fileSearchScopes.filter { scope in
                !fm.fileExists(atPath: FileSearchScope.expand(scope, homeDirectory: home).path)
            })
    }

    private func addScopes() {
        guard let urls = chooseFolders(message: String(localized: "Choose folders to index and search."))
        else { return }
        let scopes = FileSearchScope.normalize(
            settings.fileSearchScopes + urls.map(\.path), homeDirectory: home)
        if scopes == settings.fileSearchScopes {
            refreshMissing()
            if settings.fileSearchEnabled {
                mainApp.send(.rebuildFileIndex)
            }
        } else {
            settings.fileSearchScopes = scopes
        }
    }
}

private struct FileSearchIgnoreSection: View {
    @Environment(AppSettings.self) private var settings
    @State private var draft = ""

    private let home = FileManager.default.homeDirectoryForCurrentUser

    private var patterns: [String] { settings.fileSearchEffectiveIgnorePatterns }

    var body: some View {
        Section {
            ForEach(patterns, id: \.self) { pattern in
                PatternRow(pattern: pattern) { remove(pattern) }
            }

            // Titled, a grouped form squeezes the field into a sliver too narrow to click.
            HStack(spacing: Theme.Spacing.lg) {
                TextField("Pattern", text: $draft, prompt: Text("node_modules, *.tmp or ~/Movies"))
                    .labelsHidden()
                    .onSubmit { add(draft) }
                Button("Add") { add(draft) }
                    .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Add Folder…", action: addFolders)
                    .help("Skip a folder and everything in it.")
                if patterns != FileSearchIgnoreList.defaults {
                    Button("Restore Defaults", action: restoreDefaults)
                }
            }
        } header: {
            SettingsSectionHeader(.fileSearchIgnorePatterns)
        } footer: {
            Text(
                """
                Matching folders are skipped while indexing. A name like node_modules or *.tmp \
                matches anywhere; a path like ~/Movies skips that folder.
                """
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private func addFolders() {
        guard
            let urls = chooseFolders(
                message: String(localized: "Choose folders to leave out of the index."))
        else { return }
        for url in urls {
            add(FileSearchScope.abbreviate(url.standardizedFileURL.path, homeDirectory: home))
        }
    }

    private func add(_ text: String) {
        let pattern = text.trimmingCharacters(in: .whitespaces)
        draft = ""
        guard !pattern.isEmpty, !patterns.contains(pattern) else { return }
        if FileSearchIgnoreList.defaults.contains(pattern) {
            settings.fileSearchRemovedDefaultPatterns.removeAll { $0 == pattern }
        } else {
            settings.fileSearchIgnorePatterns.append(pattern)
        }
    }

    private func remove(_ pattern: String) {
        if FileSearchIgnoreList.defaults.contains(pattern) {
            settings.fileSearchRemovedDefaultPatterns.append(pattern)
        } else {
            settings.fileSearchIgnorePatterns.removeAll { $0 == pattern }
        }
    }

    private func restoreDefaults() {
        settings.fileSearchIgnorePatterns = []
        settings.fileSearchRemovedDefaultPatterns = []
    }
}

@MainActor
private func chooseFolders(message: String) -> [URL]? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.allowsMultipleSelection = true
    panel.prompt = String(localized: "Add")
    panel.message = message
    // iFinder is an accessory app, so the panel opens behind the frontmost app without this.
    NSApp.activate()
    guard panel.runModal() == .OK else { return nil }
    return panel.urls
}

private struct PatternRow: View {
    let pattern: String
    let onRemove: () -> Void

    var body: some View {
        LabeledContent {
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Remove \(pattern)")
            .accessibilityLabel("Remove \(pattern)")
        } label: {
            Text(pattern)
                .font(.body.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
