import AppKit
import Darwin
import FileIndexing
import Foundation
import Observation
import SwiftUI

/// Lightweight floating File Shelf and Scratchpad utilities.
/// Windows are built on demand and released completely on close so idle memory stays near zero.
@MainActor
@Observable
final class NativeShelf {
    static let shared = NativeShelf()

    nonisolated static let pathsKey = "nativeShelf.paths"
    nonisolated static let scratchpadKey = "nativeScratchpad.text"
    nonisolated static let maxItems = 100
    nonisolated static let maxScratchpadBytes = 256 * 1024

    struct AddSummary: Equatable, Sendable {
        var added = 0
        var skippedDuplicates = 0
        var skippedVault = 0
        var skippedInvalid = 0
        var skippedLimit = 0

        var message: String {
            var parts: [String] = []
            if added > 0 {
                parts.append(String(localized: "Added \(added) item(s)."))
            }
            if skippedVault > 0 {
                parts.append(String(localized: "Skipped \(skippedVault) Private Vault item(s)."))
            }
            if skippedLimit > 0 {
                parts.append(String(localized: "Shelf limit is \(NativeShelf.maxItems) items."))
            }
            if skippedDuplicates > 0 && added == 0 {
                parts.append(String(localized: "Already on the shelf."))
            }
            if skippedInvalid > 0 {
                parts.append(String(localized: "Skipped \(skippedInvalid) missing or unsupported item(s)."))
            }
            return parts.joined(separator: " ")
        }
    }

    struct MoveReport: Equatable, Sendable {
        var movedSources: [URL] = []
        var renamedCount = 0
        var skippedAlreadyThere = 0
        var skippedVault = 0
        var skippedInvalid = 0
        var failureMessages: [String] = []

        var summaryMessage: String {
            var parts: [String] = []
            if !movedSources.isEmpty {
                if renamedCount > 0 {
                    parts.append(
                        String(
                            localized: "Moved \(movedSources.count) item(s) (\(renamedCount) renamed to avoid overwriting)."
                        )
                    )
                } else {
                    parts.append(String(localized: "Moved \(movedSources.count) item(s)."))
                }
            }
            if skippedAlreadyThere > 0 {
                parts.append(String(localized: "Skipped \(skippedAlreadyThere) already in that folder."))
            }
            if skippedVault > 0 {
                parts.append(String(localized: "Skipped \(skippedVault) Private Vault item(s)."))
            }
            if skippedInvalid > 0 {
                parts.append(String(localized: "Skipped \(skippedInvalid) unavailable item(s)."))
            }
            if let firstError = failureMessages.first {
                parts.append(firstError)
            }
            return parts.joined(separator: " ")
        }
    }

    private(set) var items: [URL] = []
    private(set) var isMoving = false
    fileprivate var statusMessage: String?
    fileprivate var statusIsError = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var itemsRevision = 0
    @ObservationIgnored private var pruneTask: Task<Void, Never>?
    @ObservationIgnored private var shelfWindow: FloatingToolPanel?
    @ObservationIgnored private var shelfDelegate: ToolPanelDelegate?
    @ObservationIgnored private var scratchpadWindow: FloatingToolPanel?
    @ObservationIgnored private var scratchpadDelegate: ToolPanelDelegate?
    @ObservationIgnored private var scratchpadState: ScratchpadState?

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        loadPersistedItems()
        schedulePrune()
    }

    // MARK: - Presentation

    func show() {
        schedulePrune()
        if let shelfWindow {
            raise(shelfWindow, activatingApp: true)
            return
        }

        let contentSize = CGSize(width: 348, height: 430)
        let panel = FloatingToolPanel(
            title: String(localized: "File Shelf"),
            contentSize: contentSize,
            minimumSize: CGSize(width: 290, height: 270),
            autosaveName: "NativeFileShelf"
        )
        let delegate = ToolPanelDelegate { [weak self, weak panel] in
            panel?.contentViewController = nil
            panel?.delegate = nil
            if self?.shelfWindow === panel {
                self?.shelfWindow = nil
                self?.shelfDelegate = nil
            }
        }
        panel.delegate = delegate

        let hosting = NSHostingController(rootView: FileShelfView(shelf: self).motionScope())
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setContentSize(contentSize)
        restoreFrame(for: panel, autosaveName: "NativeFileShelf")

        shelfDelegate = delegate
        shelfWindow = panel
        raise(panel, activatingApp: true)
    }

    func showScratchpad() {
        if let scratchpadWindow {
            raise(scratchpadWindow, activatingApp: true)
            return
        }

        let state = ScratchpadState(defaults: defaults, key: Self.scratchpadKey)
        let contentSize = CGSize(width: 390, height: 330)
        let panel = FloatingToolPanel(
            title: String(localized: "Scratchpad"),
            contentSize: contentSize,
            minimumSize: CGSize(width: 270, height: 210),
            autosaveName: "NativeScratchpad"
        )
        let delegate = ToolPanelDelegate { [weak self, weak panel, weak state] in
            state?.flush()
            panel?.contentViewController = nil
            panel?.delegate = nil
            if self?.scratchpadWindow === panel {
                self?.scratchpadWindow = nil
                self?.scratchpadDelegate = nil
                self?.scratchpadState = nil
            }
        }
        panel.delegate = delegate

        let hosting = NSHostingController(rootView: ScratchpadView(state: state).motionScope())
        hosting.sizingOptions = []
        panel.contentViewController = hosting
        panel.setContentSize(contentSize)
        restoreFrame(for: panel, autosaveName: "NativeScratchpad")

        scratchpadState = state
        scratchpadDelegate = delegate
        scratchpadWindow = panel
        raise(panel, activatingApp: true)
    }

    // MARK: - Shelf Operations

    @discardableResult
    func add(_ urls: [URL]) -> AddSummary {
        var summary = AddSummary()
        var existingPaths = Set(items.map(Self.canonicalPath))
        var changed = false

        for url in urls {
            guard url.isFileURL, url.host?.isEmpty != false else {
                summary.skippedInvalid += 1
                continue
            }
            if Self.isProtectedURL(url) {
                summary.skippedVault += 1
                continue
            }
            guard Self.existsOnDisk(url) else {
                summary.skippedInvalid += 1
                continue
            }
            let canonical = Self.canonicalPath(url)
            if existingPaths.contains(canonical) {
                summary.skippedDuplicates += 1
                continue
            }
            guard items.count < Self.maxItems else {
                summary.skippedLimit += 1
                continue
            }
            items.append(url.standardizedFileURL)
            existingPaths.insert(canonical)
            summary.added += 1
            changed = true
        }

        if changed {
            itemsRevision += 1
            persistItems()
        }
        let message = summary.message
        if !message.isEmpty {
            statusMessage = message
            statusIsError = summary.skippedVault > 0 || (summary.added == 0 && summary.skippedInvalid > 0)
        }
        return summary
    }

    func remove(_ url: URL) {
        guard !isMoving else { return }
        let target = Self.canonicalPath(url)
        let before = items.count
        items.removeAll { Self.canonicalPath($0) == target }
        if items.count != before {
            itemsRevision += 1
            persistItems()
        }
    }

    func clear() {
        guard !isMoving, !items.isEmpty else { return }
        items.removeAll()
        itemsRevision += 1
        persistItems()
        statusMessage = String(localized: "Shelf cleared.")
        statusIsError = false
    }

    func schedulePrune() {
        pruneTask?.cancel()
        let snapshot = items
        guard !snapshot.isEmpty else { return }
        let revision = itemsRevision
        pruneTask = Task { [weak self] in
            let validPaths = await Task.detached(priority: .utility) {
                snapshot.filter {
                    !Task.isCancelled && $0.isFileURL && !Self.isProtectedURL($0) && Self.existsOnDisk($0)
                }
            }.value
            guard !Task.isCancelled, let self, self.itemsRevision == revision else { return }
            if validPaths.count != self.items.count {
                self.items = validPaths
                self.itemsRevision += 1
                self.persistItems()
            }
        }
    }

    func promptAddFiles() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = String(localized: "Add")
        panel.message = String(localized: "Choose files or folders to hold on the shelf.")
        if let shelfWindow {
            panel.beginSheetModal(for: shelfWindow) { [weak self] response in
                guard response == .OK else { return }
                Task { @MainActor in self?.add(panel.urls) }
            }
        } else {
            NSApp.activate()
            if panel.runModal() == .OK {
                add(panel.urls)
            }
        }
    }

    func promptMoveAll() {
        guard !items.isEmpty, !isMoving else { return }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Move Here")
        panel.message = String(localized: "Choose a destination folder. Existing files are never overwritten.")

        let handle: (URL) -> Void = { [weak self] destination in
            self?.moveAll(to: destination)
        }
        if let shelfWindow {
            panel.beginSheetModal(for: shelfWindow) { response in
                guard response == .OK, let destination = panel.url else { return }
                Task { @MainActor in handle(destination) }
            }
        } else {
            NSApp.activate()
            if panel.runModal() == .OK, let destination = panel.url {
                handle(destination)
            }
        }
    }

    func moveAll(to destination: URL) {
        guard !isMoving else { return }
        if Self.isProtectedURL(destination) {
            statusMessage = String(localized: "Can't move shelf items into protected app storage.")
            statusIsError = true
            return
        }
        let sources = items
        guard !sources.isEmpty else { return }

        isMoving = true
        pruneTask?.cancel()
        statusMessage = String(localized: "Moving \(sources.count) item(s)…")
        statusIsError = false

        Task { [weak self] in
            let report = await Task.detached(priority: .userInitiated) {
                Self.moveItems(sources, to: destination)
            }.value
            guard let self else { return }
            self.isMoving = false
            if !report.movedSources.isEmpty {
                let movedSet = Set(report.movedSources.map(Self.canonicalPath))
                self.items.removeAll { movedSet.contains(Self.canonicalPath($0)) }
                self.itemsRevision += 1
                self.persistItems()
            }
            self.schedulePrune()
            self.statusMessage = report.summaryMessage
            self.statusIsError = !report.failureMessages.isEmpty || report.skippedVault > 0
        }
    }

    // MARK: - Persistence & Safety

    private func loadPersistedItems() {
        guard let paths = defaults.stringArray(forKey: Self.pathsKey), !paths.isEmpty else {
            items = []
            return
        }
        // Keep init free of synchronous disk I/O; schedulePrune() verifies existence & symlinks off main.
        var loaded: [URL] = []
        var seen = Set<String>()
        for path in paths where path.hasPrefix("/") {
            let url = URL(filePath: path).standardizedFileURL
            guard !FileSearchPolicy.isInternalStorage(url.path),
                !Self.matchesProtectedRoots(url.path)
            else { continue }
            guard seen.insert(url.path).inserted else { continue }
            loaded.append(url)
            if loaded.count >= Self.maxItems { break }
        }
        items = loaded
        if loaded.count != paths.count {
            persistItems()
        }
    }

    private func persistItems() {
        let paths = items.prefix(Self.maxItems).map(\.path)
        defaults.set(paths, forKey: Self.pathsKey)
    }

    private func restoreFrame(for panel: NSPanel, autosaveName: String) {
        panel.setFrameAutosaveName(autosaveName)
        if !panel.setFrameUsingName(autosaveName) {
            panel.center()
        }
    }

    private func raise(_ panel: NSPanel, activatingApp: Bool) {
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        if activatingApp {
            NSApp.activate(ignoringOtherApps: true)
            panel.orderFrontRegardless()
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        DispatchQueue.main.async { [weak panel] in
            guard let panel, panel.isVisible else { return }
            panel.makeKeyAndOrderFront(nil)
        }
    }

    nonisolated private static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    nonisolated private static func existsOnDisk(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }

    /// Pure string check for app-support roots (avoids disk I/O during init).
    nonisolated private static func protectedRootPaths() -> [String] {
        guard let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first else {
            return []
        }
        let bundleID = Bundle.main.bundleIdentifier ?? "local.hanser.ifinder"
        return Array(Set([bundleID, "local.hanser.ifinder"])).map {
            appSupport.appending(path: $0, directoryHint: .isDirectory).standardizedFileURL.path
        }
    }

    nonisolated private static func matchesProtectedRoots(_ path: String) -> Bool {
        let candidate = URL(filePath: path).standardizedFileURL.path
        return protectedRootPaths().contains { root in
            root == "/" || candidate == root || candidate.hasPrefix(root + "/")
                || root.hasPrefix(candidate + "/")
        }
    }

    /// Blocks reading, holding, sharing, moving, or writing iFinder's Private Vault,
    /// internal storage, app-support directory, or any ancestor containing them.
    nonisolated static func isProtectedURL(_ url: URL) -> Bool {
        guard url.isFileURL, url.host?.isEmpty != false else { return false }
        let standardized = url.standardizedFileURL
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        if FileSearchPolicy.isInternalStorage(standardized.path)
            || FileSearchPolicy.isInternalStorage(resolved.path)
        {
            return true
        }
        return protectedRootPaths().contains { rootPath in
            let root = URL(filePath: rootPath, directoryHint: .isDirectory)
            return PrivateVaultStorage.contains(root, standardized)
                || PrivateVaultStorage.contains(standardized, root)
                || PrivateVaultStorage.contains(root, resolved)
                || PrivateVaultStorage.contains(resolved, root)
        }
    }

    /// Collision-safe, non-overwriting same-volume move using pinned directory descriptors.
    /// Cross-volume (EXDEV) moves are refused cleanly so source files are never deleted without verification.
    nonisolated private static func moveItems(_ sources: [URL], to destination: URL) -> MoveReport {
        var report = MoveReport()
        let destFolder = destination.resolvingSymlinksInPath().standardizedFileURL

        guard destFolder.isFileURL, !isProtectedURL(destFolder) else {
            report.failureMessages.append(String(localized: "Choose a valid destination folder."))
            return report
        }
        let dirFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let destFD = Darwin.open(destFolder.path, dirFlags)
        guard destFD >= 0 else {
            report.failureMessages.append(String(localized: "Destination folder is unavailable."))
            return report
        }
        defer { Darwin.close(destFD) }

        for source in sources {
            guard source.isFileURL, source.host?.isEmpty != false else {
                report.skippedInvalid += 1
                continue
            }
            if isProtectedURL(source) {
                report.skippedVault += 1
                continue
            }
            let standardizedSource = source.standardizedFileURL
            let originalName = standardizedSource.lastPathComponent
            guard PrivateVaultStorage.validComponent(originalName) else {
                report.skippedInvalid += 1
                continue
            }
            let parentURL = standardizedSource.deletingLastPathComponent()
            let sourceParentFD = Darwin.open(parentURL.path, dirFlags)
            guard sourceParentFD >= 0 else {
                report.skippedInvalid += 1
                continue
            }
            defer { Darwin.close(sourceParentFD) }

            var sourceInfo = stat()
            guard fstatat(sourceParentFD, originalName, &sourceInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                report.skippedInvalid += 1
                continue
            }
            if parentURL.resolvingSymlinksInPath().standardizedFileURL.path == destFolder.path {
                report.skippedAlreadyThere += 1
                continue
            }
            let resolvedSource = standardizedSource.resolvingSymlinksInPath().standardizedFileURL
            if PrivateVaultStorage.contains(standardizedSource, destFolder)
                || PrivateVaultStorage.contains(resolvedSource, destFolder)
            {
                report.failureMessages.append(
                    String(localized: "Can't move \(originalName) into itself.")
                )
                continue
            }

            let isDirectory = (sourceInfo.st_mode & S_IFMT) == S_IFDIR
            var moved = false
            for attempt in 0..<10_000 {
                let candidateName = collisionSafeName(
                    originalName: originalName, isDirectory: isDirectory, attempt: attempt)
                if renameatx_np(sourceParentFD, originalName, destFD, candidateName, UInt32(RENAME_EXCL)) == 0 {
                    moved = true
                    if attempt > 0 { report.renamedCount += 1 }
                    report.movedSources.append(source)
                    break
                }
                if errno == EEXIST || errno == ENOTEMPTY { continue }
                if errno == EXDEV {
                    report.failureMessages.append(
                        String(
                            localized:
                                "Can't move \(originalName) across volumes; original was kept in place."
                        )
                    )
                    break
                }
                let errText = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO).localizedDescription
                report.failureMessages.append(
                    String(localized: "Couldn't move \(originalName): \(errText)")
                )
                break
            }

            if !moved && report.failureMessages.isEmpty {
                report.failureMessages.append(
                    String(localized: "Couldn't find an unused filename for \(originalName).")
                )
            }
        }

        return report
    }

    nonisolated private static func collisionSafeName(
        originalName: String, isDirectory: Bool, attempt: Int
    ) -> String {
        guard attempt > 0 else { return originalName }
        let nsName = originalName as NSString
        let ext = isDirectory || nsName.pathExtension.isEmpty ? "" : "." + nsName.pathExtension
        let stem = ext.isEmpty ? originalName : nsName.deletingPathExtension
        let suffix = " (\(attempt))"
        var prefix = stem
        while !prefix.isEmpty && (prefix + suffix + ext).utf8.count > 255 {
            prefix.removeLast()
        }
        return prefix.isEmpty ? "Item\(suffix)\(ext)" : "\(prefix)\(suffix)\(ext)"
    }
}

// MARK: - Panel & Delegate

private final class FloatingToolPanel: NSPanel {
    init(title: String, contentSize: CGSize, minimumSize: CGSize, autosaveName: String) {
        super.init(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: [.titled, .closable, .resizable, .utilityWindow, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        self.title = title
        titlebarAppearsTransparent = true
        titleVisibility = .hidden
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = false
        isReleasedWhenClosed = false
        isRestorable = false
        isMovableByWindowBackground = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        contentMinSize = minimumSize
        setFrameAutosaveName(autosaveName)
    }

    override func cancelOperation(_ sender: Any?) {
        guard attachedSheet == nil else {
            super.cancelOperation(sender)
            return
        }
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
            event.charactersIgnoringModifiers?.lowercased() == "w",
            attachedSheet == nil
        {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class ToolPanelDelegate: NSObject, NSWindowDelegate {
    private var onClose: (() -> Void)?

    init(onClose: @escaping () -> Void) {
        self.onClose = onClose
    }

    func windowWillClose(_ notification: Notification) {
        let cleanup = onClose
        onClose = nil
        cleanup?()
    }
}

// MARK: - File Shelf View

private struct FileShelfView: View {
    @Bindable var shelf: NativeShelf
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    @State private var isDropTargeted = false
    @State private var confirmingClear = false

    private var surfaceStyle: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            divider
            content
            if let message = shelf.statusMessage, !message.isEmpty {
                statusBanner(message)
            }
            if !shelf.items.isEmpty {
                divider
                footer
            }
        }
        .background(surfaceStyle.detailBackgroundColor)
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                    .strokeBorder(
                        Color.accentColor,
                        style: StrokeStyle(lineWidth: 2, dash: [Theme.Size.dropHintDash])
                    )
                    .padding(Theme.Spacing.xs)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let summary = shelf.add(urls)
            return summary.added > 0 || summary.skippedDuplicates > 0
        } isTargeted: { targeted in
            if reduceMotion {
                isDropTargeted = targeted
            } else {
                withAnimation(.easeOut(duration: Theme.Duration.hover)) {
                    isDropTargeted = targeted
                }
            }
        }
        .confirmationDialog(
            Text("Clear File Shelf?"),
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear Shelf", role: .destructive) { shelf.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes items from the shelf list without deleting files from disk.")
        }
    }

    private var header: some View {
        HStack(spacing: Theme.Spacing.md) {
            Spacer().frame(width: 44)
            HStack(spacing: Theme.Spacing.sm) {
                Image(systemName: "tray.and.arrow.down.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text("File Shelf")
                    .font(Theme.Typography.panelTitle)
                Text("\(shelf.items.count)")
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, Theme.Spacing.sm)
                    .padding(.vertical, Theme.Spacing.xxs)
                    .background(surfaceStyle.controlFill, in: Capsule())
                    .accessibilityLabel(Text("\(shelf.items.count) items"))
            }
            Spacer()
            Button {
                shelf.promptAddFiles()
            } label: {
                Image(systemName: "plus")
                    .font(.callout.weight(.medium))
            }
            .buttonStyle(.borderless)
            .help(Text("Add files to shelf"))
            .accessibilityLabel(Text("Add files to shelf"))

            Button {
                confirmingClear = true
            } label: {
                Image(systemName: "trash")
                    .font(.callout.weight(.medium))
            }
            .buttonStyle(.borderless)
            .disabled(shelf.items.isEmpty || shelf.isMoving)
            .help(Text("Clear shelf"))
            .accessibilityLabel(Text("Clear shelf"))
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.vertical, Theme.Spacing.md)
    }

    @ViewBuilder
    private var content: some View {
        if shelf.items.isEmpty {
            VStack(spacing: Theme.Spacing.md) {
                Image(systemName: isDropTargeted ? "arrow.down.doc.fill" : "tray")
                    .font(.system(size: 30, weight: .light))
                    .foregroundStyle(isDropTargeted ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                VStack(spacing: Theme.Spacing.xs) {
                    Text("Drop files here")
                        .font(.headline)
                    Text("Keep files handy across spaces, then drag them out, share, or move them safely.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                Button("Add Files…") {
                    shelf.promptAddFiles()
                }
                .controlSize(.small)
            }
            .padding(Theme.Spacing.xxl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: Theme.Spacing.xs) {
                    ForEach(shelf.items, id: \.path) { url in
                        FileShelfRow(url: url, style: surfaceStyle, isMoving: shelf.isMoving) {
                            shelf.remove(url)
                        }
                    }
                }
                .padding(Theme.Spacing.md)
            }
        }
    }

    private func statusBanner(_ message: String) -> some View {
        HStack(spacing: Theme.Spacing.sm) {
            Image(systemName: shelf.statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.caption)
                .foregroundStyle(shelf.statusIsError ? Color.orange : Color.secondary)
                .accessibilityHidden(true)
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button {
                shelf.statusMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(Text("Dismiss message"))
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.vertical, Theme.Spacing.sm)
        .background(surfaceStyle.cardFill)
    }

    private var footer: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Button {
                shelf.promptMoveAll()
            } label: {
                Label("Move to Folder…", systemImage: "folder.badge.plus")
            }
            .controlSize(.small)
            .disabled(shelf.isMoving)

            Spacer()

            Button {
                NSWorkspace.shared.activateFileViewerSelecting(shelf.items)
            } label: {
                Image(systemName: "folder")
            }
            .buttonStyle(.borderless)
            .help(Text("Reveal all in Finder"))
            .accessibilityLabel(Text("Reveal all in Finder"))

            SharingPickerButton(
                items: shelf.items,
                accessibilityLabel: String(localized: "Share all items"),
                title: nil
            )
            .frame(width: 24, height: 22)
        }
        .padding(.horizontal, Theme.Spacing.xl)
        .padding(.vertical, Theme.Spacing.md)
    }

    private var divider: some View {
        Rectangle()
            .fill(surfaceStyle.hairlineColor)
            .frame(height: surfaceStyle.hairlineWidth)
            .accessibilityHidden(true)
    }
}

private enum ShelfIconCache {
    @MainActor static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 128
        return cache
    }()

    @MainActor static func icon(for path: String) -> NSImage {
        let key = path as NSString
        if let cached = cache.object(forKey: key) { return cached }
        let loaded = NSWorkspace.shared.icon(forFile: path)
        cache.setObject(loaded, forKey: key)
        return loaded
    }
}

private struct FileShelfRow: View {
    let url: URL
    let style: SettingsSurfaceStyle
    let isMoving: Bool
    let onRemove: () -> Void
    @State private var isHovered = false
    @State private var icon: NSImage?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.row, style: .continuous)
        HStack(spacing: Theme.Spacing.md) {
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    Image(systemName: "doc")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 28, height: 28)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
                Text(url.lastPathComponent)
                    .font(.callout.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: Theme.Spacing.xs) {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "folder")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .help(Text("Reveal in Finder"))
                .accessibilityLabel(Text("Reveal \(url.lastPathComponent) in Finder"))

                SharingPickerButton(
                    items: [url],
                    accessibilityLabel: String(localized: "Share \(url.lastPathComponent)"),
                    title: nil
                )
                .frame(width: 20, height: 20)

                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .disabled(isMoving)
                .help(Text("Remove from shelf"))
                .accessibilityLabel(Text("Remove \(url.lastPathComponent) from shelf"))
            }
            .opacity(isHovered ? 1 : 0.72)
        }
        .padding(.horizontal, Theme.Spacing.md)
        .padding(.vertical, Theme.Spacing.sm)
        .background(isHovered ? style.controlFill : style.cardFill, in: shape)
        .overlay(shape.strokeBorder(style.cardStroke, lineWidth: style.cardStrokeWidth))
        .contentShape(shape)
        .draggable(url)
        .onHover { isHovered = $0 }
        .task(id: url.path) {
            icon = ShelfIconCache.icon(for: url.path)
        }
    }
}

private struct SharingPickerButton: NSViewRepresentable {
    let items: [URL]
    let accessibilityLabel: String
    let title: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .inline
        button.imagePosition = title == nil ? .imageOnly : .imageLeading
        button.image = NSImage(
            systemSymbolName: "square.and.arrow.up",
            accessibilityDescription: accessibilityLabel
        )
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
        button.contentTintColor = .secondaryLabelColor
        button.target = context.coordinator
        button.action = #selector(Coordinator.share(_:))
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.items = items
        nsView.title = title ?? ""
        nsView.isEnabled = !items.isEmpty
        nsView.toolTip = accessibilityLabel
        nsView.setAccessibilityLabel(accessibilityLabel)
    }

    @MainActor
    final class Coordinator: NSObject {
        var items: [URL] = []

        @objc func share(_ sender: NSButton) {
            let valid = items.filter {
                $0.isFileURL && !NativeShelf.isProtectedURL($0)
                    && FileManager.default.fileExists(atPath: $0.path)
            }
            guard !valid.isEmpty else { return }
            let picker = NSSharingServicePicker(items: valid)
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }
}

// MARK: - Floating Scratchpad

@MainActor
@Observable
private final class ScratchpadState {
    var text: String {
        didSet {
            if text.utf8.count > NativeShelf.maxScratchpadBytes {
                text = Self.clampUTF8(text, maxBytes: NativeShelf.maxScratchpadBytes)
                isAtLimit = true
            } else {
                isAtLimit = text.utf8.count == NativeShelf.maxScratchpadBytes
            }
        }
    }
    var copied = false
    private(set) var isAtLimit = false

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var copiedTask: Task<Void, Never>?

    var wordCount: Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }

    var characterCount: Int {
        text.count
    }

    init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
        let raw = defaults.string(forKey: key) ?? ""
        let clamped = Self.clampUTF8(raw, maxBytes: NativeShelf.maxScratchpadBytes)
        self.text = clamped
        self.isAtLimit = clamped.utf8.count >= NativeShelf.maxScratchpadBytes
        if clamped != raw {
            defaults.set(clamped, forKey: key)
        }
    }

    private static func clampUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var used = 0
        var end = value.startIndex
        for character in value {
            let charBytes = character.utf8.count
            if used + charBytes > maxBytes { break }
            used += charBytes
            end = value.index(after: end)
        }
        return String(value[..<end])
    }

    func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    func flush() {
        saveTask?.cancel()
        saveTask = nil
        defaults.set(text, forKey: key)
    }

    func copyAll() {
        guard !text.isEmpty, Paster.copyPlainText(text) else { return }
        copied = true
        copiedTask?.cancel()
        copiedTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            self?.copied = false
        }
    }

    func clear() {
        text = ""
        flush()
    }
}

private struct ScratchpadView: View {
    @Bindable var state: ScratchpadState
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var depth = LauncherGlassStyle.defaultDepth
    @State private var confirmingClear = false
    @FocusState private var editorFocused: Bool

    private var surfaceStyle: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: scheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: depth
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.md) {
                Spacer().frame(width: 44)
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "note.text")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    Text("Scratchpad")
                        .font(Theme.Typography.panelTitle)
                }
                Spacer()
                Button {
                    state.copyAll()
                } label: {
                    Label(
                        state.copied ? String(localized: "Copied") : String(localized: "Copy"),
                        systemImage: state.copied ? "checkmark" : "doc.on.doc"
                    )
                    .font(.caption.weight(.medium))
                }
                .buttonStyle(.borderless)
                .disabled(state.text.isEmpty)
                .help(Text("Copy all text"))

                Button {
                    confirmingClear = true
                } label: {
                    Image(systemName: "trash")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.borderless)
                .disabled(state.text.isEmpty)
                .help(Text("Clear scratchpad"))
                .accessibilityLabel(Text("Clear scratchpad"))
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.md)

            divider

            TextEditor(text: $state.text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(.horizontal, Theme.Spacing.md)
                .padding(.vertical, Theme.Spacing.sm)
                .focused($editorFocused)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(Text("Scratchpad text"))
                .onChange(of: state.text) { _, _ in
                    state.scheduleSave()
                }

            divider

            HStack {
                Text("\(state.wordCount) words · \(state.characterCount) chars")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Text(state.isAtLimit ? "256 KiB limit reached" : "Saved locally")
                    .font(.caption2)
                    .foregroundStyle(state.isAtLimit ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.tertiary))
            }
            .padding(.horizontal, Theme.Spacing.xl)
            .padding(.vertical, Theme.Spacing.sm)
        }
        .background(surfaceStyle.detailBackgroundColor)
        .onAppear { editorFocused = true }
        .onDisappear { state.flush() }
        .confirmationDialog(
            Text("Clear Scratchpad?"),
            isPresented: $confirmingClear,
            titleVisibility: .visible
        ) {
            Button("Clear", role: .destructive) { state.clear() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This erases your local scratchpad note. You cannot undo this.")
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(surfaceStyle.hairlineColor)
            .frame(height: surfaceStyle.hairlineWidth)
            .accessibilityHidden(true)
    }
}
