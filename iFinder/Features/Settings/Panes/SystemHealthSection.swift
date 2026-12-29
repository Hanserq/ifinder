import AVFoundation
import AppKit
import CoreBluetooth
import CoreGraphics
import Darwin
import SwiftUI

// Snapshot the mutable C global `mach_task_self_`, so actor code never reads it raw.
private let machTaskSelf = mach_task_self_

struct SystemHealthSection: View {
    @Environment(AppCore.self) private var core
    @Environment(MainAppLink.self) private var mainApp: MainAppLink?
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var snapshot: SystemHealthSnapshot?
    @State private var isRefreshing = false
    @State private var refreshToken = 0

    private var isDark: Bool { scheme == .dark }
    private var highContrast: Bool { contrast == .increased }

    private var isVaultUnlocked: Bool {
        if ProcessRole.current == .settings {
            return mainApp?.status.privateVault.isUnlocked ?? false
        }
        return core.privateVault.status.isUnlocked
    }

    private var isVaultWatchArmed: Bool {
        if ProcessRole.current == .settings {
            return isVaultUnlocked
        }
        return isVaultUnlocked || core.privateVaultViewer.isOpen
    }

    private var isClipboardEnabled: Bool { core.settings.clipboardEnabled }

    var body: some View {
        Section {
            versionRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
            memoryRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
            indexesAndVaultRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
            backgroundWorkRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
            permissionsRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
            backupRow.onScrollVisibilityChange(threshold: 0.1, firstVisible)
        } header: {
            SettingsSectionHeader(.generalSystemHealth)
                .settingsSectionHeader()
        }
        .task(id: refreshToken) {
            guard refreshToken > 0 else { return }
            await loadSnapshot()
        }
    }

    // MARK: - Rows

    private var versionRow: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.sm) {
                Text(verbatim: snapshot?.version ?? "—")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button {
                    refresh()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(isRefreshing)
            }
        } label: {
            Text("App Version & Bundle Size")
            Text(bundleSizeSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var memoryRow: some View {
        LabeledContent {
            VStack(alignment: .trailing, spacing: Theme.Spacing.xxs) {
                LabeledContent("Main process", value: mainFootprintText)
                LabeledContent("Settings process", value: settingsFootprintText)
                LabeledContent("Combined", value: combinedFootprintText)
            }
            .font(.callout.monospacedDigit())
            .fixedSize(horizontal: true, vertical: false)
        } label: {
            SettingsRowTitle(.generalSystemHealth, "Memory & Footprint")
            Text("Physical footprint in MiB (distinct from RSS).")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var indexesAndVaultRow: some View {
        LabeledContent {
            SettingsStatusBadge(
                title: isVaultUnlocked
                    ? String(localized: "Unlocked")
                    : String(localized: "Locked"),
                systemImage: isVaultUnlocked ? "lock.open.fill" : "lock.fill",
                tint: badgeTint(isVaultUnlocked ? .attention : .granted))
        } label: {
            Text("Indexes & Vault")
            Text(indexesSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
    }

    private var backgroundWorkRow: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.xs) {
                SettingsStatusBadge(
                    title: timerBadgeTitle,
                    tint: badgeTint(snapshot?.timerState == .running ? .granted : .neutral))
                SettingsStatusBadge(
                    title: isVaultWatchArmed
                        ? String(localized: "Watch Armed")
                        : String(localized: "Watch Standby"),
                    tint: badgeTint(isVaultWatchArmed ? .attention : .neutral))
                SettingsStatusBadge(
                    title: isClipboardEnabled
                        ? String(localized: "Clipboard On")
                        : String(localized: "Clipboard Off"),
                    tint: badgeTint(isClipboardEnabled ? .granted : .neutral))
            }
            .fixedSize(horizontal: true, vertical: false)
        } label: {
            Text("Background Activity")
            Text("Timer, vault idle lock watch, and clipboard capture.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var permissionsRow: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                SettingsRowTitle(.generalSystemHealth, "Permissions Status")
                Text("Read-only check. Open System Settings to change access.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let permissions = snapshot?.permissions {
                VStack(spacing: Theme.Spacing.xs) {
                    ForEach(permissions.entries) { entry in
                        permissionEntryRow(entry)
                    }
                }
            } else {
                Text("Checking…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, Theme.Spacing.xxs)
    }

    private func permissionEntryRow(_ entry: PermissionEntry) -> some View {
        HStack(spacing: Theme.Spacing.md) {
            Text(entry.title)
                .font(.callout)
                .lineLimit(1)
            Spacer(minLength: Theme.Spacing.sm)
            SettingsStatusBadge(
                title: entry.statusTitle,
                systemImage: entry.symbol,
                tint: badgeTint(entry.tone))
                .fixedSize(horizontal: true, vertical: false)
            Button("Open…") {
                openPrivacyPane(entry.pane)
            }
            .controlSize(.small)
            .help(Text("Opens Privacy & Security › \(entry.title)."))
            .accessibilityLabel("Open \(entry.title) settings")
        }
    }

    private var backupRow: some View {
        LabeledContent {
            HStack(spacing: Theme.Spacing.sm) {
                Button("Reveal App") {
                    guard let bundleURL = snapshot?.bundleURL else { return }
                    NSWorkspace.shared.activateFileViewerSelecting([bundleURL])
                }
                .controlSize(.small)
                .disabled(snapshot == nil)
                if let backupURL = snapshot?.backup?.url {
                    Button("Reveal Backup") {
                        NSWorkspace.shared.activateFileViewerSelecting([backupURL])
                    }
                    .controlSize(.small)
                }
            }
        } label: {
            SettingsRowTitle(.generalSystemHealth, "Backup & Rollback")
            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(verbatim: abbreviatedBundlePath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(snapshot?.bundleURL.path ?? Bundle.main.bundleURL.path)
                Text(backupSubtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
    }

    // MARK: - Formatting

    private var bundleSizeSubtitle: String {
        guard let snapshot else { return String(localized: "Measuring bundle size…") }
        guard let bytes = snapshot.bundleSizeBytes else { return String(localized: "Bundle size unavailable") }
        return String(localized: "\(formatBytes(bytes)) on disk")
    }

    private static func footprintText(_ bytes: UInt64?) -> String {
        guard let bytes else { return String(localized: "Unavailable") }
        let mib = Double(bytes) / 1_048_576
        return mib.formatted(.number.precision(.fractionLength(1))) + " MiB"
    }

    private var mainFootprintText: String {
        guard let snapshot else { return "—" }
        return Self.footprintText(snapshot.mainFootprint)
    }

    private var settingsFootprintText: String {
        guard let snapshot else { return "—" }
        if ProcessRole.current == .main {
            return String(localized: "Not open")
        }
        return Self.footprintText(snapshot.settingsFootprint)
    }

    private var combinedFootprintText: String {
        guard let snapshot else { return "—" }
        if let main = snapshot.mainFootprint, let settings = snapshot.settingsFootprint {
            let (total, overflow) = main.addingReportingOverflow(settings)
            return overflow ? String(localized: "Unavailable") : Self.footprintText(total)
        }
        if ProcessRole.current == .main, let main = snapshot.mainFootprint {
            return Self.footprintText(main)
        }
        return String(localized: "Unavailable")
    }

    private var indexesSubtitle: String {
        guard let snapshot else { return String(localized: "Checking…") }
        let fileSize = snapshot.fileIndexSizeBytes.map(formatBytes) ?? String(localized: "Not created")
        let contentSize = snapshot.contentIndexSizeBytes.map(formatBytes) ?? String(localized: "Not created")
        return String(localized: "File Index: \(fileSize) · Content Index: \(contentSize)")
    }

    private var timerBadgeTitle: String {
        switch snapshot?.timerState {
        case .running: String(localized: "Timer Running")
        case .paused: String(localized: "Timer Paused")
        case .idle, .none: String(localized: "Timer Idle")
        }
    }

    private var abbreviatedBundlePath: String {
        let path = snapshot?.bundleURL.path ?? Bundle.main.bundleURL.path
        return (path as NSString).abbreviatingWithTildeInPath
    }

    private var backupSubtitle: String {
        guard let backup = snapshot?.backup else {
            return String(localized: "No local backup recorded")
        }
        return Self.formatVersion(short: backup.version, build: backup.build) + " · " + backup.url.lastPathComponent
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private func badgeTint(_ tone: BadgeTone) -> Color {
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

    // MARK: - Actions

    // A grouped Form can mount a section below the fold. Wait for an actual visible row,
    // including direct jumps from Settings search, before enumerating indexes or checking TCC.
    private func firstVisible(_ visible: Bool) {
        if visible, refreshToken == 0 { refresh() }
    }

    private func refresh() {
        refreshToken &+= 1
    }

    private func loadSnapshot() async {
        isRefreshing = true
        defer { isRefreshing = false }

        let bundleURL = Bundle.main.bundleURL
        let bundleID = Bundle.main.bundleIdentifier
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let appSupportURL = AppPaths.applicationSupport()
        let lastBackupPath = UserDefaults.standard.string(forKey: "iFinder.lastBackupPath")
        let version = Self.formatVersion(short: shortVersion, build: buildVersion)
        let permissions = PermissionsSnapshot.readCurrent()
        let timerState = Self.readTimerState()

        let task = Task.detached(priority: .utility) {
            SystemHealthProbe.capture(
                bundleURL: bundleURL,
                appSupportURL: appSupportURL,
                identifier: bundleID,
                lastBackupPath: lastBackupPath)
        }
        let probe = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard !Task.isCancelled else { return }

        let mainFootprint: UInt64?
        let settingsFootprint: UInt64?
        if ProcessRole.current == .settings {
            mainFootprint = await mainApp?.mainFootprintBytes()
            settingsFootprint = SystemHealthProbe.physicalFootprintBytes()
        } else {
            mainFootprint = SystemHealthProbe.physicalFootprintBytes()
            settingsFootprint = nil
        }
        guard !Task.isCancelled else { return }
        snapshot = SystemHealthSnapshot(
            version: version,
            bundleURL: bundleURL,
            bundleSizeBytes: probe.bundleSizeBytes,
            mainFootprint: mainFootprint,
            settingsFootprint: settingsFootprint,
            fileIndexSizeBytes: probe.fileIndexSizeBytes,
            contentIndexSizeBytes: probe.contentIndexSizeBytes,
            backup: probe.backup,
            permissions: permissions,
            timerState: timerState)
    }

    private static func formatVersion(short: String?, build: String?) -> String {
        let trimmedShort = short?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trimmedBuild = build?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedShort.isEmpty, !trimmedBuild.isEmpty {
            return "\(trimmedShort) (\(trimmedBuild))"
        }
        if !trimmedShort.isEmpty { return trimmedShort }
        if !trimmedBuild.isEmpty { return trimmedBuild }
        return "—"
    }

    private static func readTimerState() -> TimerState {
        guard let data = UserDefaults.standard.data(forKey: TimerService.snapshotKey),
            let saved = try? JSONDecoder().decode(TimerSnapshot.self, from: data)
        else { return .idle }
        return saved.isRunning ? .running : .paused
    }

    private func openPrivacyPane(_ pane: PrivacyPane) {
        switch pane {
        case .accessibility:
            Permissions.openAccessibilitySettings()
        case .screenRecording:
            if let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
            {
                NSWorkspace.shared.open(url)
            }
        case .microphone:
            Permissions.openMicrophoneSettings()
        case .bluetooth:
            if let url = URL(
                string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")
            {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

// MARK: - Models & Off-Main Probe

private enum BadgeTone: Equatable, Sendable {
    case granted
    case attention
    case neutral
}

private enum TimerState: Equatable, Sendable {
    case idle
    case paused
    case running
}

private enum PrivacyPane: String, Equatable, Sendable {
    case accessibility
    case screenRecording
    case microphone
    case bluetooth
}

private struct PermissionEntry: Identifiable, Equatable, Sendable {
    var id: PrivacyPane { pane }
    let pane: PrivacyPane
    let title: String
    let statusTitle: String
    let symbol: String
    let tone: BadgeTone
}

private struct PermissionsSnapshot: Equatable, Sendable {
    let entries: [PermissionEntry]

    static func readCurrent() -> Self {
        let appControl = Permissions.appControlAccess()
        let appControlEntry = PermissionEntry(
            pane: .accessibility,
            title: Permissions.appControlName,
            statusTitle: appControl.title.resolved(),
            symbol: appControl == .granted
                ? "checkmark.circle.fill"
                : (appControl == .unverified ? "questionmark.circle.fill" : "exclamationmark.triangle.fill"),
            tone: appControl == .granted ? .granted : .attention)

        let screenGranted = CGPreflightScreenCaptureAccess()
        let screenEntry = PermissionEntry(
            pane: .screenRecording,
            title: String(localized: "Screen Recording"),
            statusTitle: screenGranted
                ? String(localized: "Granted")
                : String(localized: "Not granted"),
            symbol: screenGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            tone: screenGranted ? .granted : .attention)

        let microphone = Permissions.microphoneAccess()
        let micEntry = PermissionEntry(
            pane: .microphone,
            title: String(localized: "Microphone"),
            statusTitle: microphoneStatusTitle(microphone),
            symbol: microphoneSymbol(microphone),
            tone: microphoneTone(microphone))

        // Read-only enum query; never instantiates `CBCentralManager` or prompts the user.
        let bluetooth = CBCentralManager.authorization
        let bluetoothEntry = PermissionEntry(
            pane: .bluetooth,
            title: String(localized: "Bluetooth"),
            statusTitle: bluetoothStatusTitle(bluetooth),
            symbol: bluetoothSymbol(bluetooth),
            tone: bluetoothTone(bluetooth))

        return Self(entries: [appControlEntry, screenEntry, micEntry, bluetoothEntry])
    }

    private static func microphoneStatusTitle(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: String(localized: "Granted")
        case .notDetermined: String(localized: "Not asked yet")
        default: String(localized: "Not granted")
        }
    }

    private static func microphoneSymbol(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "checkmark.circle.fill"
        case .notDetermined: "questionmark.circle.fill"
        default: "exclamationmark.triangle.fill"
        }
    }

    private static func microphoneTone(_ status: AVAuthorizationStatus) -> BadgeTone {
        switch status {
        case .authorized: .granted
        case .notDetermined: .neutral
        default: .attention
        }
    }

    private static func bluetoothStatusTitle(_ status: CBManagerAuthorization) -> String {
        switch status {
        case .allowedAlways: String(localized: "Granted")
        case .notDetermined: String(localized: "Not asked yet")
        case .denied, .restricted: String(localized: "Not granted")
        @unknown default: String(localized: "Unknown")
        }
    }

    private static func bluetoothSymbol(_ status: CBManagerAuthorization) -> String {
        switch status {
        case .allowedAlways: "checkmark.circle.fill"
        case .notDetermined: "questionmark.circle.fill"
        case .denied, .restricted: "exclamationmark.triangle.fill"
        @unknown default: "questionmark.circle.fill"
        }
    }

    private static func bluetoothTone(_ status: CBManagerAuthorization) -> BadgeTone {
        switch status {
        case .allowedAlways: .granted
        case .notDetermined: .neutral
        case .denied, .restricted: .attention
        @unknown default: .neutral
        }
    }
}

private struct SystemHealthSnapshot: Equatable, Sendable {
    let version: String
    let bundleURL: URL
    let bundleSizeBytes: Int64?
    let mainFootprint: UInt64?
    let settingsFootprint: UInt64?
    let fileIndexSizeBytes: Int64?
    let contentIndexSizeBytes: Int64?
    let backup: SystemHealthProbe.Backup?
    let permissions: PermissionsSnapshot
    let timerState: TimerState
}

nonisolated enum SystemHealthProbe {
    struct Backup: Equatable, Sendable {
        let url: URL
        let version: String
        let build: String
    }

    struct RollbackRecord: Codable, Sendable {
        let path: String
        let version: String
        let build: String
        let identifier: String
    }

    struct Result: Sendable {
        let bundleSizeBytes: Int64?
        let fileIndexSizeBytes: Int64?
        let contentIndexSizeBytes: Int64?
        let backup: SystemHealthProbe.Backup?
    }

    static func capture(
        bundleURL: URL, appSupportURL: URL, identifier: String?, lastBackupPath: String? = nil
    ) -> Result {
        let fileIndexURL = appSupportURL.appending(path: "FileIndex", directoryHint: .isDirectory)
        let contentIndexURL = appSupportURL.appending(path: "ContentIndex", directoryHint: .isDirectory)
        return Result(
            bundleSizeBytes: directorySize(at: bundleURL),
            fileIndexSizeBytes: directorySize(at: fileIndexURL),
            contentIndexSizeBytes: directorySize(at: contentIndexURL),
            backup: rollback(
                bundleURL: bundleURL, appSupportURL: appSupportURL,
                identifier: identifier, lastBackupPath: lastBackupPath))
    }

    static func physicalFootprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(machTaskSelf, task_flavor_t(TASK_VM_INFO), rebound, &count)
            }
        }
        guard status == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    private static func directorySize(at url: URL) -> Int64? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey,
            .totalFileAllocatedSizeKey,
            .fileAllocatedSizeKey,
            .fileSizeKey
        ]
        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: Array(keys),
            options: []
        ) else { return nil }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard !Task.isCancelled else { return nil }
            guard let values = try? fileURL.resourceValues(forKeys: keys),
                values.isRegularFile == true
            else { continue }
            let size = values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0
            total += Int64(size)
        }
        return total
    }

    /// The installer records the app it verified. User settings exports are unrelated.
    /// Check metadata on disk instead of using Bundle(url:), which caches replaced bundles.
    static func rollback(
        bundleURL: URL, appSupportURL: URL, identifier: String?, lastBackupPath: String? = nil
    ) -> Backup? {
        guard let identifier, !identifier.isEmpty else { return nil }
        let marker = appSupportURL.appending(path: "Rollback.plist")
        if let data = smallFile(marker),
            let record = try? PropertyListDecoder().decode(RollbackRecord.self, from: data),
            record.identifier == identifier, record.path.hasPrefix("/"),
            let backup = inspect(
                URL(filePath: record.path), excluding: bundleURL,
                identifier: identifier, requireCanonicalName: false),
            backup.version == record.version, backup.build == record.build
        {
            return backup
        }
        if let lastBackupPath, lastBackupPath.hasPrefix("/"),
            let backup = inspect(
                URL(filePath: lastBackupPath), excluding: bundleURL,
                identifier: identifier, requireCanonicalName: false)
        {
            return backup
        }
        let parent = bundleURL.deletingLastPathComponent()
        var candidates = [appSupportURL.appending(path: "Backups/iFinder-previous.app")]
        if parent.lastPathComponent == "build" {
            candidates.insert(parent.appending(path: "backup/iFinder-previous.app"), at: 0)
        }
        return candidates.lazy.compactMap {
            inspect($0, excluding: bundleURL, identifier: identifier, requireCanonicalName: true)
        }.first
    }

    private static func inspect(
        _ url: URL, excluding current: URL, identifier: String, requireCanonicalName: Bool
    ) -> Backup? {
        let nameValid = requireCanonicalName
            ? url.lastPathComponent == "iFinder-previous.app"
            : url.pathExtension == "app"
        guard nameValid,
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            values.isDirectory == true, values.isSymbolicLink == false,
            url.resolvingSymlinksInPath().path != current.resolvingSymlinksInPath().path,
            let data = smallFile(url.appending(path: "Contents/Info.plist")),
            let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
            info["CFBundleIdentifier"] as? String == identifier,
            info["CFBundlePackageType"] as? String == "APPL",
            let name = info["CFBundleExecutable"] as? String, !name.isEmpty, !name.contains("/"),
            name != ".", name != "..",
            let version = info["CFBundleShortVersionString"] as? String, !version.isEmpty,
            let build = info["CFBundleVersion"] as? String, !build.isEmpty
        else { return nil }
        let executable = url.appending(path: "Contents/MacOS").appending(component: name)
        guard let executableValues = try? executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
            executableValues.isRegularFile == true, executableValues.isSymbolicLink == false,
            FileManager.default.isExecutableFile(atPath: executable.path)
        else { return nil }
        return Backup(url: url, version: version, build: build)
    }

    private static func smallFile(_ url: URL) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
            values.isRegularFile == true, values.isSymbolicLink == false,
            let size = values.fileSize, size > 0, size <= 1_048_576
        else { return nil }
        return try? Data(contentsOf: url)
    }
}
