import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Dedicated in-memory thumbnail cache for launcher Private Vault previews.
/// Purged on hide, lock, mode exit, and switching between Private and Hidden Vault.
@MainActor
enum PrivateVaultLauncherThumbnailCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 8 * 1024 * 1024
        cache.countLimit = 96
        return cache
    }()

    static func purge() {
        cache.removeAllObjects()
    }

    static func cached(key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    static func store(_ image: NSImage, key: String) {
        let pixels: Int64
        if let rep = image.representations.max(by: {
            Int64($0.pixelsWide) * Int64($0.pixelsHigh) < Int64($1.pixelsWide) * Int64($1.pixelsHigh)
        }), rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            pixels = Int64(rep.pixelsWide) * Int64(rep.pixelsHigh)
        } else if let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            pixels = Int64(cg.width) * Int64(cg.height)
        } else {
            pixels = Int64(image.size.width) * Int64(image.size.height)
        }
        let cost = max(1, Int(min(Int64(Int.max), pixels * 4)))
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    static func cacheKey(
        itemID: String, entryID: String?, maxPixel: Int, vaultKind: PrivateVaultService.VaultKind
    ) -> String {
        "\(vaultKind.rawValue)|\(itemID)|\(entryID ?? "")@\(maxPixel)"
    }

    static func cacheKey(itemID: String, entryID: String?, maxPixel: Int) -> String {
        "\(itemID)|\(entryID ?? "")@\(maxPixel)"
    }
}

/// Both launcher routes share authentication, File Search-style list/grid + split preview,
/// keyboard navigation, and strictly in-memory decryption.
struct PrivateVaultScreen: PaletteScreen {
    static let viewModeDefaultsKey = "privateVaultViewMode"
    static let blurPreviewsDefaultsKey = "privateVaultBlurPreviews"
    static let gridColumns = 3

    let vault: PrivateVaultService
    let core: AppCore
    let vm: PaletteState
    let openActions: () -> Void

    struct Row: Identifiable {
        enum Kind {
            case hiddenVaultPortal
            case batchFolder(String)
            case vaultItem(PrivateVaultService.Item)
            case subfolder(parentItemID: String, fullSubpath: String, name: String)
            case folderFile(parentItemID: String, entry: PrivateVaultService.DirectoryEntry)
        }

        let id: String
        let title: String
        let subtitle: String
        let symbol: String
        let tint: Color
        let kind: Kind

        var selectableID: String? {
            guard case .vaultItem(let item) = kind, item.isEncrypted else { return nil }
            return item.id
        }

        var isDirectory: Bool {
            switch kind {
            case .hiddenVaultPortal, .batchFolder, .subfolder: true
            case .vaultItem(let item): item.isDirectory
            case .folderFile: false
            }
        }
    }

    static func currentViewMode(defaults: UserDefaults = .standard) -> FileSearchViewMode {
        defaults.string(forKey: viewModeDefaultsKey).flatMap(FileSearchViewMode.init(rawValue:)) ?? .grid
    }

    static func viewerKey(itemID: String, entryID: String?) -> String {
        "\(itemID)|\(entryID ?? "")"
    }

    static func quickLookTarget(for row: Row) -> (itemID: String, entryID: String?)? {
        switch row.kind {
        case .vaultItem(let item) where !item.isDirectory:
            return (item.id, nil)
        case .folderFile(let parentItemID, let entry):
            return (parentItemID, entry.id)
        default:
            return nil
        }
    }

    @MainActor
    static func toggleQuickLook(
        row: Row,
        isShowing: (String) -> Bool,
        open: (String, String?) -> Void,
        close: () -> Void
    ) -> Bool {
        guard let target = quickLookTarget(for: row) else { return false }
        let key = viewerKey(itemID: target.itemID, entryID: target.entryID)
        if isShowing(key) {
            close()
        } else {
            open(target.itemID, target.entryID)
        }
        return true
    }

    @MainActor
    static func quickLook(row: Row, vault: PrivateVaultService, viewer: PrivateVaultViewerController) -> Bool {
        toggleQuickLook(
            row: row,
            isShowing: { viewer.isShowing(key: $0) },
            open: { itemID, entryID in vault.open(id: itemID, entryID: entryID, preview: true) },
            close: { viewer.close() })
    }

    @MainActor
    static func canQuickLookSelected(vault: PrivateVaultService, vm: PaletteState) -> Bool {
        guard vault.status.isUnlocked else { return false }
        let rows = buildRows(
            status: vault.status,
            batchFolder: vm.vaultBatchFolder,
            folderID: vm.vaultFolderID,
            folderSubpath: vm.vaultFolderSubpath,
            query: vm.query)
        let index = vm.clampedSelection(rowCount: rows.count)
        guard rows.indices.contains(index) else { return false }
        return quickLookTarget(for: rows[index]) != nil
    }

    @MainActor
    @discardableResult
    static func quickLookSelected(
        vault: PrivateVaultService,
        vm: PaletteState,
        viewer: PrivateVaultViewerController
    ) -> Bool {
        guard vault.status.isUnlocked else { return false }
        let rows = buildRows(
            status: vault.status,
            batchFolder: vm.vaultBatchFolder,
            folderID: vm.vaultFolderID,
            folderSubpath: vm.vaultFolderSubpath,
            query: vm.query)
        let index = vm.clampedSelection(rowCount: rows.count)
        guard rows.indices.contains(index) else { return false }
        return quickLook(row: rows[index], vault: vault, viewer: viewer)
    }

    static func buildRows(
        status: PrivateVaultService.Status,
        batchFolder: String?,
        folderID: String?,
        folderSubpath: String,
        query: String
    ) -> [Row] {
        guard status.isUnlocked else { return [] }
        if let folderID,
            let folder = status.items.first(where: { $0.id == folderID && $0.isDirectory })
        {
            return VaultListing.children(of: folder, at: folderSubpath, query: query).map { child in
                switch child.kind {
                case .subfolder(let path):
                    return Row(
                        id: child.id, title: child.name, subtitle: String(localized: "Folder"),
                        symbol: "folder.fill", tint: .secondary,
                        kind: .subfolder(parentItemID: folder.id, fullSubpath: path, name: child.name))
                case .file(let entry):
                    return Row(
                        id: child.id, title: child.name,
                        subtitle: child.byteSize.formatted(.byteCount(style: .file)),
                        symbol: vaultSymbol(for: child.name), tint: .secondary,
                        kind: .folderFile(parentItemID: folder.id, entry: entry))
                }
            }
        }
        var list: [Row] = []
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if batchFolder == nil && status.hiddenVaultRevealed && !status.viewingHiddenVault {
            list.append(
                Row(
                    id: "portal:hidden-vault",
                    title: "Hidden Vault",
                    subtitle: "Protected container · press Return to open",
                    symbol: "folder.badge.gearshape",
                    tint: .indigo,
                    kind: .hiddenVaultPortal))
        }
        let listing = VaultListing(status: status, batchFolder: batchFolder, query: trimmed)
        for folder in listing.batches {
            list.append(
                Row(
                    id: folder.id, title: folder.name, subtitle: folder.detail,
                    symbol: "folder.fill", tint: .secondary, kind: .batchFolder(folder.name)))
        }
        for item in listing.items {
            let size = item.byteSize.formatted(.byteCount(style: .file))
            let subtitle: String
            if item.isDirectory {
                subtitle = "Folder · \(item.childCount.formatted()) file\(item.childCount == 1 ? "" : "s") · \(size)"
            } else {
                subtitle = "\(size) · \(item.originalParentPath)"
            }
            list.append(
                Row(
                    id: "item:\(item.id)",
                    title: item.originalName,
                    subtitle: subtitle,
                    symbol: item.isDirectory ? "folder.fill" : vaultSymbol(for: item.originalName),
                    tint: .secondary,
                    kind: .vaultItem(item)))
        }
        return list
    }

    static func nextSelection(
        delta: Int,
        axis: PaletteAxis,
        from selection: Int,
        rowCount: Int,
        viewMode: FileSearchViewMode,
        isBrowsingResults: Bool,
        columns: Int = PrivateVaultScreen.gridColumns
    ) -> Int? {
        guard rowCount > 0 else { return nil }
        switch axis {
        case .vertical:
            guard viewMode == .grid else { return nil }
            let geometry = PaletteGridGeometry(counts: [rowCount], columns: columns)
            return delta > 0 ? geometry.down(from: selection) : geometry.up(from: selection)
        case .horizontal:
            guard viewMode == .grid, isBrowsingResults else { return nil }
            return min(max(selection + delta, 0), rowCount - 1)
        }
    }

    var rows: [Row] {
        Self.buildRows(
            status: vault.status,
            batchFolder: vm.vaultBatchFolder,
            folderID: vm.vaultFolderID,
            folderSubpath: vm.vaultFolderSubpath,
            query: vm.query)
    }

    static func primaryActionTitle(for row: Row?, isUnlocked: Bool) -> String {
        guard let row else {
            return isUnlocked ? String(localized: "Open") : String(localized: "Unlock")
        }
        switch row.kind {
        case .hiddenVaultPortal: return String(localized: "Open Hidden Vault")
        case .batchFolder: return String(localized: "Open Folder")
        case .vaultItem(let item):
            return item.isDirectory ? String(localized: "Open Folder") : String(localized: "Open in iFinder")
        case .subfolder: return String(localized: "Open Folder")
        case .folderFile: return String(localized: "Open in iFinder")
        }
    }

    var primaryActionTitle: String {
        Self.primaryActionTitle(for: row(at: vm.selection), isUnlocked: vault.status.isUnlocked)
    }

    private func row(at selection: Int) -> Row? {
        rows.indices.contains(selection) ? rows[selection] : nil
    }

    func hasPrimaryAction(at selection: Int) -> Bool { row(at: selection) != nil }

    func hasActions(at selection: Int) -> Bool {
        guard let row = row(at: selection) else { return false }
        switch row.kind {
        case .vaultItem, .folderFile: return true
        case .hiddenVaultPortal, .batchFolder, .subfolder: return false
        }
    }

    func actions(at selection: Int) -> PopoverMenuContent? {
        guard let row = row(at: selection) else { return nil }
        switch row.kind {
        case .vaultItem(let item):
            var items: [PopoverMenuItem] = []
            if item.isDirectory {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Open Folder"), systemImage: "folder", shortcut: "↵"
                    ) { activate(at: selection) })
            } else {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Quick Look"), systemImage: "eye", shortcut: "⌘Y"
                    ) { _ = Self.quickLook(row: row, vault: vault, viewer: core.privateVaultViewer) })
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Open in iFinder"), systemImage: "arrow.up.forward.app",
                        shortcut: "↵"
                    ) { activate(at: selection) })
            }
            items.append(
                PopoverMenuItem(
                    title: String(localized: "Restore to Original Location"),
                    systemImage: "arrow.uturn.backward", startsSection: true
                ) {
                    Task {
                        guard await core.confirm(
                            title: "Restore “\(item.originalName)”?",
                            message: "The item will leave the vault and become visible in its original folder.",
                            symbol: "arrow.uturn.backward", confirmTitle: "Restore",
                            tone: .neutral, confirmRole: .standard)
                        else { return }
                        if await vault.restoreAsync(id: item.id) {
                            if let warning = vault.status.lastError, !warning.isEmpty {
                                core.showMessage(warning, tone: .danger)
                            } else {
                                core.showMessage("Restored to the original folder")
                            }
                        } else if let error = vault.status.lastError, !error.isEmpty {
                            core.showMessage(error, tone: .danger)
                        }
                    }
                })
            if vault.status.hiddenVaultRevealed && !vault.status.viewingHiddenVault {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Move to Hidden Vault"), systemImage: "eye.slash"
                    ) {
                        vault.moveItemToVaultKind(id: item.id, target: .hidden)
                    })
            } else if vault.status.viewingHiddenVault {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Move to Private Vault"), systemImage: "lock.square.stack"
                    ) {
                        vault.moveItemToVaultKind(id: item.id, target: .standard)
                    })
            }
            items.append(
                PopoverMenuItem(
                    title: String(localized: "Delete Permanently"), systemImage: "trash",
                    isDestructive: true
                ) {
                    Task {
                        guard await core.confirm(
                            title: "Permanently delete “\(item.originalName)”?",
                            message: "This removes the vault copy and cannot be undone.",
                            symbol: "trash", confirmTitle: "Delete Permanently")
                        else { return }
                        if vault.delete(id: item.id) {
                            if let warning = vault.status.lastError, !warning.isEmpty {
                                core.showMessage(warning, tone: .danger)
                            }
                        } else {
                            core.showMessage(
                                vault.status.lastError ?? String(localized: "Couldn’t delete item"),
                                tone: .danger)
                        }
                    }
                })
            return PopoverMenuContent(header: item.originalName, items: items)
        case .folderFile(_, let entry):
            let items = [
                PopoverMenuItem(
                    title: String(localized: "Quick Look"), systemImage: "eye", shortcut: "⌘Y"
                ) { _ = Self.quickLook(row: row, vault: vault, viewer: core.privateVaultViewer) },
                PopoverMenuItem(
                    title: String(localized: "Open in iFinder"), systemImage: "arrow.up.forward.app",
                    shortcut: "↵"
                ) { activate(at: selection) }
            ]
            return PopoverMenuContent(header: entry.fileName, items: items)
        case .hiddenVaultPortal, .batchFolder, .subfolder:
            return nil
        }
    }

    func perform(_ shortcut: PaletteShortcut, at selection: Int) -> Bool {
        guard shortcut == .quickLook, let row = row(at: selection) else { return false }
        return Self.quickLook(row: row, vault: vault, viewer: core.privateVaultViewer)
    }

    func move(_ delta: Int, axis: PaletteAxis, from selection: Int) -> Int? {
        Self.nextSelection(
            delta: delta,
            axis: axis,
            from: selection,
            rowCount: rows.count,
            viewMode: Self.currentViewMode(),
            isBrowsingResults: vm.isBrowsingResults,
            columns: PrivateVaultScreen.gridColumns)
    }

    func activate(at selection: Int) {
        guard let row = row(at: selection) else { return }
        switch row.kind {
        case .batchFolder(let name):
            vm.vaultBatchFolder = name
            vm.query = ""
            vm.selection = 0
        case .hiddenVaultPortal:
            vm.vaultBatchFolder = nil
            vault.enterHiddenVault()
            vm.vaultFolderID = nil
            vm.vaultFolderSubpath = ""
            vm.query = ""
            vm.selection = 0
        case .vaultItem(let item):
            if item.isDirectory {
                vm.vaultFolderID = item.id
                vm.vaultFolderSubpath = ""
                vm.query = ""
                vm.selection = 0
            } else {
                Task {
                    if await vault.openAsync(id: item.id), vm.isVisible, vm.mode == .privateVault {
                        core.paletteCoordinator.hidePalette(restoreFocus: false)
                    }
                }
            }
        case .subfolder(_, let fullSubpath, _):
            vm.vaultFolderSubpath = fullSubpath
            vm.query = ""
            vm.selection = 0
        case .folderFile(let parentItemID, let entry):
            Task {
                if await vault.openAsync(id: parentItemID, entryID: entry.id),
                    vm.isVisible, vm.mode == .privateVault
                {
                    core.paletteCoordinator.hidePalette(restoreFocus: false)
                }
            }
        }
    }

    func secondary(at selection: Int) -> Bool { false }

    func body(selection: Int, scroll: ScrollIntent) -> AnyView {
        AnyView(
            PrivateVaultContentView(
                vault: vault,
                core: core,
                vm: vm,
                rows: rows,
                selection: selection,
                scroll: scroll,
                onActivate: activate,
                openActions: openActions))
    }
}

private struct PrivateVaultContentView: View {
    @Environment(\.metrics) private var metrics
    @AppStorage(PrivateVaultScreen.viewModeDefaultsKey)
    private var viewModeRaw = FileSearchViewMode.grid.rawValue
    @AppStorage(PrivateVaultScreen.blurPreviewsDefaultsKey)
    private var blurPreviews = false

    let vault: PrivateVaultService
    let core: AppCore
    let vm: PaletteState
    let rows: [PrivateVaultScreen.Row]
    let selection: Int
    let scroll: ScrollIntent
    let onActivate: (Int) -> Void
    let openActions: () -> Void

    private var viewMode: FileSearchViewMode {
        FileSearchViewMode(rawValue: viewModeRaw) ?? .grid
    }

    private var activeFolder: PrivateVaultService.Item? {
        guard let folderID = vm.vaultFolderID else { return nil }
        return vault.status.items.first(where: { $0.id == folderID && $0.isDirectory })
    }

    private var batch: FileBatchSelection<String> { vault.launcherSelection }
    private var choices: [String] { rows.compactMap(\.selectableID) }

    private func performBatch(_ action: FileBatchAction) {
        let revision = vault.status.itemsRevision
        let generation = vm.queryGeneration
        let viewingHidden = vault.status.viewingHiddenVault
        let batchFolder = vm.vaultBatchFolder
        let folderID = vm.vaultFolderID
        let folderSubpath = vm.vaultFolderSubpath
        batch.performVaultAction(
            action, visible: choices, revision: revision,
            isCurrent: {
                vm.isVisible && vm.mode == .privateVault && vm.queryGeneration == generation
                    && vault.status.isUnlocked && vault.status.itemsRevision == revision
                    && vault.status.viewingHiddenVault == viewingHidden
                    && vm.vaultBatchFolder == batchFolder && vm.vaultFolderID == folderID
                    && vm.vaultFolderSubpath == folderSubpath
            }, execute: vault.performBatch, release: vault.finishShare)
    }

    private var showsBreadcrumb: Bool {
        activeFolder != nil || vm.vaultBatchFolder != nil
            || (vault.status.viewingHiddenVault && !vm.vaultRequestedHidden)
    }

    private var sectionHeading: String {
        if !vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return String(localized: "Results")
        }
        if activeFolder != nil || vm.vaultBatchFolder != nil {
            return String(localized: "Contents")
        }
        return vault.status.viewingHiddenVault
            ? String(localized: "Hidden Vault")
            : String(localized: "Private Vault")
    }

    var body: some View {
        Group {
            if !vault.status.isUnlocked {
                lockedView
            } else {
                VStack(spacing: 0) {
                    if let code = vault.status.pendingRecoveryCode {
                        VaultRecoveryBanner(code: code) { vault.dismissPendingRecoveryCode() }
                    }
                    if let error = vault.status.lastError {
                        Text(verbatim: error)
                            .foregroundStyle(.orange)
                            .font(.caption)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if showsBreadcrumb {
                        HStack(spacing: 6) {
                            Button {
                                stepBack()
                            } label: {
                                Label("Back", systemImage: "chevron.left")
                                    .font(.caption.weight(.medium))
                            }
                            .buttonStyle(.borderless)
                            Text(verbatim: breadcrumbLabel)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        Divider()
                    }
                    if !choices.isEmpty || batch.busy || batch.summary != nil {
                        FileBatchBar(selection: batch, choices: choices, vault: true,
                                     processed: vault.status.batchProgress?.processed,
                                     onFocus: { vm.isBrowsingResults = true }, perform: performBatch)
                            .disabled(vault.status.migrationProgress != nil)
                    }
                    if rows.isEmpty {
                        emptyView
                    } else {
                        splitView
                    }
                }
            }
        }
        .onChange(of: vault.status.isUnlocked) { _, unlocked in
            if !unlocked {
                batch.cancel()
                PrivateVaultLauncherThumbnailCache.purge()
            }
        }
        .onChange(of: vault.status.viewingHiddenVault) { _, _ in
            batch.cancel()
            PrivateVaultLauncherThumbnailCache.purge()
        }
        .onChange(of: vm.queryGeneration) { batch.cancel() }
        .onChange(of: vm.vaultBatchFolder) { batch.cancel() }
        .onChange(of: vm.vaultFolderID) { batch.cancel() }
        .onChange(of: choices) { _, ids in batch.retain(ids) }
        .onDisappear {
            batch.cancel()
            PrivateVaultLauncherThumbnailCache.purge()
        }
    }

    private var lockedView: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: vault.isAuthenticating ? "touchid" : "lock.square.stack.fill")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(
                verbatim: vault.isAuthenticating
                    ? "Unlocking Private Vault…"
                    : "Private Vault is Locked"
            )
            .font(.headline)
            if let error = vault.status.lastError {
                Text(verbatim: error)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if vault.status.needsRecoveryCode {
                Button("Enter Recovery Code in Settings") {
                    core.settingsCoordinator.showSettings(tab: .privateVault)
                }
                .buttonStyle(.borderedProminent)
            } else if !vault.isAuthenticating {
                Button("Unlock") {
                    Task {
                        guard await vault.unlock(fromLauncher: true) else { return }
                        guard vm.isVisible, vm.mode == .privateVault else {
                            vault.lockFromLauncher()
                            return
                        }
                        if vm.vaultRequestedHidden {
                            vault.revealHiddenVault()
                            vault.enterHiddenVault()
                        } else {
                            vault.hideHiddenVault()
                        }
                        core.paletteCoordinator.syncPaletteSize()
                        core.paletteCoordinator.focusAfterVaultUnlock()
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyView: some View {
        let trimmed = vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
        let text: String
        if !trimmed.isEmpty {
            text = String(localized: "No matching vault items")
        } else if vm.vaultBatchFolder != nil || activeFolder != nil {
            text = String(localized: "Empty folder")
        } else {
            text = vault.status.viewingHiddenVault
                ? String(localized: "Hidden Vault is empty")
                : String(localized: "Private Vault is empty")
        }
        return EmptyResults(
            text: text,
            systemImage: vault.status.viewingHiddenVault ? "eye.slash" : "tray")
    }

    private var splitView: some View {
        let selectedRow = rows.indices.contains(selection) ? rows[selection] : nil
        return GeometryReader { proxy in
            let paneWidth =
                viewMode == .grid
                ? max(metrics.scaled(460), (proxy.size.width * 0.60).rounded())
                : min(metrics.size.fileSearchListWidth, (proxy.size.width * 0.40).rounded())
            HStack(spacing: 0) {
                Group {
                    if viewMode == .grid {
                        PrivateVaultGrid(
                            title: sectionHeading,
                            rows: rows,
                            selectedIndex: selection,
                            scroll: scroll,
                            vault: vault,
                            blurred: blurPreviews,
                            onSelect: selectRow,
                            onActivate: onActivate,
                            onActions: openRowActions)
                    } else {
                        PrivateVaultList(
                            title: sectionHeading,
                            rows: rows,
                            selectedIndex: selection,
                            scroll: scroll,
                            vault: vault,
                            blurred: blurPreviews,
                            onSelect: selectRow,
                            onActivate: onActivate,
                            onActions: openRowActions)
                    }
                }
                .frame(width: paneWidth)
                Rectangle()
                    .fill(Theme.Colors.separator.opacity(0.65))
                    .frame(width: 0.5)
                PrivateVaultPreviewPane(
                    row: selectedRow,
                    vault: vault,
                    blurred: blurPreviews,
                    onToggleBlur: { blurPreviews.toggle() },
                    onQuickLook: { row in
                        _ = PrivateVaultScreen.quickLook(
                            row: row, vault: vault, viewer: core.privateVaultViewer)
                    })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func selectRow(at index: Int) {
        if rows.indices.contains(index), let id = rows[index].selectableID {
            batch.click(id, among: choices)
        }
        vm.selection = index
        vm.isBrowsingResults = true
    }

    private func openRowActions(at index: Int) {
        vm.selection = index
        vm.isBrowsingResults = true
        openActions()
    }

    private func stepBack() {
        if !vm.vaultFolderSubpath.isEmpty {
            let parts = vm.vaultFolderSubpath.split(separator: "/").dropLast()
            vm.vaultFolderSubpath = parts.joined(separator: "/")
        } else if vm.vaultFolderID != nil {
            vm.vaultFolderID = nil
        } else if vm.vaultBatchFolder != nil {
            vm.vaultBatchFolder = nil
        } else if vault.status.viewingHiddenVault {
            vault.exitHiddenVault()
        }
        vm.query = ""
        vm.selection = 0
    }

    private var breadcrumbLabel: String {
        var parts = [vault.status.viewingHiddenVault ? "Hidden Vault" : "Private Vault"]
        if let name = vm.vaultBatchFolder { parts.append(name) }
        if let folder = activeFolder {
            parts.append(folder.originalName)
            if !vm.vaultFolderSubpath.isEmpty {
                parts.append(contentsOf: vm.vaultFolderSubpath.split(separator: "/").map(String.init))
            }
        }
        return parts.joined(separator: "  ›  ")
    }
}

private struct PrivateVaultGrid: View {
    @Environment(\.metrics) private var metrics
    let title: String
    let rows: [PrivateVaultScreen.Row]
    let selectedIndex: Int
    let scroll: ScrollIntent
    let vault: PrivateVaultService
    let blurred: Bool
    let onSelect: (Int) -> Void
    let onActivate: (Int) -> Void
    let onActions: (Int) -> Void

    private struct IndexedRow: Identifiable {
        let index: Int
        let row: PrivateVaultScreen.Row
        var id: String { row.id }
    }

    private struct RowBucket: Identifiable {
        let id: String
        let items: [IndexedRow]
    }

    private var buckets: [RowBucket] {
        stride(from: 0, to: rows.count, by: PrivateVaultScreen.gridColumns).map { start in
            let end = min(start + PrivateVaultScreen.gridColumns, rows.count)
            let slice = (start..<end).map { IndexedRow(index: $0, row: rows[$0]) }
            return RowBucket(id: slice[0].id, items: slice)
        }
    }

    private func selectedRowID(in buckets: [RowBucket]) -> String? {
        guard rows.indices.contains(selectedIndex) else { return nil }
        let selectedID = rows[selectedIndex].id
        return buckets.first { $0.items.contains { $0.id == selectedID } }?.id
    }

    var body: some View {
        let buckets = buckets
        let targetRow = selectedRowID(in: buckets)
        let firstRowSelected = targetRow != nil && targetRow == buckets.first?.id
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: metrics.spacing.md) {
                    SectionHeader(title: title, isFirst: true)
                    ForEach(buckets) { bucket in
                        HStack(alignment: .top, spacing: metrics.spacing.lg) {
                            ForEach(bucket.items) { entry in
                                PrivateVaultGridCard(
                                    row: entry.row,
                                    selected: entry.index == selectedIndex,
                                    vault: vault,
                                    blurred: blurred)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                                    .contentShape(Rectangle())
                                    .onRowClick(
                                        select: { onSelect(entry.index) },
                                        activate: { onActivate(entry.index) })
                                    .onRightClick { onActions(entry.index) }
                                    .batchCheckbox(vault.launcherSelection, id: entry.row.selectableID,
                                                   name: entry.row.title, grid: true) { onSelect(entry.index) }
                            }
                            if bucket.items.count < PrivateVaultScreen.gridColumns {
                                ForEach(0..<(PrivateVaultScreen.gridColumns - bucket.items.count), id: \.self) { _ in
                                    Color.clear.frame(maxWidth: .infinity)
                                }
                            }
                        }
                        .id(bucket.id)
                        .selectionFrame(bucket.id == targetRow)
                    }
                }
                .padding(.horizontal, metrics.spacing.lg)
                .padding(.top, metrics.spacing.xs)
                .padding(.bottom, metrics.spacing.md)
                .hideNativeScrollers()
                .scrollOriginAnchor()
            }
            .edgeDissolve()
            .thinScrollbar()
            .scrollFollowsSelection(
                scroll, row: targetRow, atOrigin: firstRowSelected, proxy: proxy)
        }
    }
}

private struct PrivateVaultGridCard: View {
    @Environment(\.metrics) private var metrics
    let row: PrivateVaultScreen.Row
    let selected: Bool
    let vault: PrivateVaultService
    let blurred: Bool
    @State private var hovered = false

    private var cardShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.card, style: .continuous)
    }

    private var thumbShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.row, style: .continuous)
    }

    private var fill: Color {
        if selected { return Theme.Colors.selection }
        if hovered { return Theme.Colors.rowHover }
        return Theme.Colors.emojiCell
    }

    private var badgeText: String? {
        switch row.kind {
        case .hiddenVaultPortal: return String(localized: "Hidden")
        case .batchFolder, .subfolder: return String(localized: "Folder")
        case .vaultItem(let item):
            return item.isDirectory ? String(localized: "Folder") : vaultBadge(for: item.originalName)
        case .folderFile(_, let entry):
            return vaultBadge(for: entry.fileName)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.sm) {
            ZStack(alignment: .bottomLeading) {
                Color.black.opacity(0.24)
                PrivateVaultThumbnailMedia(
                    row: row,
                    vault: vault,
                    maxPixel: 420,
                    blurred: blurred,
                    isCompact: false)
                if let badgeText {
                    Text(verbatim: badgeText)
                        .font(metrics.typography.compactKeyCap.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.72), in: Capsule())
                        .padding(6)
                }
            }
            .frame(height: metrics.scaled(112))
            .frame(maxWidth: .infinity)
            .clipShape(thumbShape)
            .overlay(thumbShape.strokeBorder(Theme.Colors.separator.opacity(0.70), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: row.title)
                    .font(metrics.typography.rowTrailing.weight(selected ? .semibold : .medium))
                    .foregroundStyle(Theme.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: row.subtitle)
                    .font(metrics.typography.keyCap)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 2)
        }
        .padding(metrics.spacing.sm)
        .background(fill, in: cardShape)
        .overlay {
            if selected {
                cardShape.strokeBorder(Theme.Colors.emojiSelectionBorder, lineWidth: 2)
            } else {
                cardShape.strokeBorder(Theme.Colors.cardStroke, lineWidth: 1)
            }
        }
        .armedHover($hovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PrivateVaultList: View {
    @Environment(\.metrics) private var metrics
    let title: String
    let rows: [PrivateVaultScreen.Row]
    let selectedIndex: Int
    let scroll: ScrollIntent
    let vault: PrivateVaultService
    let blurred: Bool
    let onSelect: (Int) -> Void
    let onActivate: (Int) -> Void
    let onActions: (Int) -> Void

    private var selectedID: String? {
        rows.indices.contains(selectedIndex) ? rows[selectedIndex].id : nil
    }

    private var firstRowSelected: Bool {
        selectedID != nil && selectedID == rows.first?.id
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    SectionHeader(title: title, isFirst: true)
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        PrivateVaultListRow(
                            row: row,
                            selected: index == selectedIndex,
                            vault: vault,
                            blurred: blurred)
                            .selectionFrame(index == selectedIndex)
                            .contentShape(Rectangle())
                            .onRowClick(
                                select: { onSelect(index) },
                                activate: { onActivate(index) })
                            .onRightClick { onActions(index) }
                            .batchCheckbox(vault.launcherSelection, id: row.selectableID,
                                           name: row.title, grid: false) { onSelect(index) }
                    }
                }
                .padding(.horizontal, metrics.spacing.md)
                .padding(.top, metrics.spacing.xs)
                .padding(.bottom, metrics.spacing.md)
                .hideNativeScrollers()
                .scrollOriginAnchor()
            }
            .edgeDissolve()
            .thinScrollbar()
            .scrollFollowsSelection(
                scroll, row: selectedID, atOrigin: firstRowSelected, proxy: proxy)
        }
    }
}

private struct PrivateVaultListRow: View {
    @Environment(\.metrics) private var metrics
    let row: PrivateVaultScreen.Row
    let selected: Bool
    let vault: PrivateVaultService
    let blurred: Bool
    @State private var hovered = false

    private var fill: Color {
        if selected { return Theme.Colors.selection }
        if hovered { return Theme.Colors.rowHover }
        return .clear
    }

    var body: some View {
        HStack(spacing: metrics.spacing.lg) {
            PrivateVaultThumbnailMedia(
                row: row,
                vault: vault,
                maxPixel: 96,
                blurred: blurred,
                isCompact: true)
                .frame(width: metrics.size.resultRowIcon, height: metrics.size.resultRowIcon)
                .clipShape(RoundedRectangle(cornerRadius: metrics.radius.thumbnail, style: .continuous))
            Text(verbatim: row.title)
                .font(metrics.typography.rowTitle)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
            Spacer(minLength: metrics.spacing.sm)
            Text(verbatim: row.subtitle)
                .font(metrics.typography.rowTrailing)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, metrics.spacing.md)
        .padding(.vertical, metrics.spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: metrics.radius.row, style: .continuous)
                .fill(fill)
        )
        .armedHover($hovered)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.title)
        .accessibilityValue(row.subtitle)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PrivateVaultPreviewPane: View {
    @Environment(\.metrics) private var metrics
    let row: PrivateVaultScreen.Row?
    let vault: PrivateVaultService
    let blurred: Bool
    let onToggleBlur: () -> Void
    let onQuickLook: (PrivateVaultScreen.Row) -> Void

    var body: some View {
        if let row {
            VStack(alignment: .leading, spacing: 0) {
                PrivateVaultPreviewStage(
                    row: row,
                    vault: vault,
                    blurred: blurred,
                    onToggleBlur: onToggleBlur,
                    onQuickLook: { onQuickLook(row) })
                    .aspectRatio(Theme.Size.previewAspectRatio, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                ScrollView {
                    PrivateVaultInfoSection(row: row, vault: vault)
                }
            }
            .padding(.horizontal, metrics.spacing.xl)
        } else {
            Color.clear
        }
    }
}

private struct PrivateVaultPreviewStage: View {
    @Environment(\.metrics) private var metrics
    let row: PrivateVaultScreen.Row
    let vault: PrivateVaultService
    let blurred: Bool
    let onToggleBlur: () -> Void
    let onQuickLook: () -> Void

    private var card: RoundedRectangle {
        RoundedRectangle(cornerRadius: metrics.radius.card, style: .continuous)
    }

    private var canQuickLook: Bool {
        PrivateVaultScreen.quickLookTarget(for: row) != nil
    }

    var body: some View {
        stage
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.top, metrics.spacing.xl)
    }

    @ViewBuilder
    private var stage: some View {
        if row.isDirectory {
            ZStack {
                Color.black.opacity(0.16)
                VStack(spacing: 10) {
                    Image(systemName: row.symbol)
                        .font(.system(size: 40))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(row.tint)
                    Text(verbatim: row.title)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(verbatim: row.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(20)
            }
            .clipShape(card)
            .overlay(card.strokeBorder(Theme.Colors.separator.opacity(0.75), lineWidth: 0.5))
        } else {
            ZStack {
                Color.black.opacity(0.24)
                PrivateVaultThumbnailMedia(
                    row: row,
                    vault: vault,
                    maxPixel: 720,
                    blurred: blurred,
                    isCompact: false,
                    showsFileLabelFallback: true)
            }
            .clipShape(card)
            .overlay(card.strokeBorder(Theme.Colors.separator.opacity(0.75), lineWidth: 0.5))
            .overlay {
                if blurred {
                    Button(action: onToggleBlur) {
                        Label("Preview blurred · Click to reveal", systemImage: "eye.slash")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(.black.opacity(0.65), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .overlay(alignment: .topTrailing) {
                if canQuickLook {
                    Button(action: onQuickLook) {
                        Label("Quick Look", systemImage: "eye")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Quick Look in iFinder (Space or ⌘Y)")
                    .padding(8)
                }
            }
        }
    }
}

private struct PrivateVaultThumbnailMedia: View {
    let row: PrivateVaultScreen.Row
    let vault: PrivateVaultService
    let maxPixel: Int
    let blurred: Bool
    let isCompact: Bool
    var showsFileLabelFallback = false

    @State private var loaded: (id: String, image: NSImage)?

    private var target: (itemID: String, entryID: String?)? {
        PrivateVaultScreen.quickLookTarget(for: row)
    }

    private var cacheKey: String? {
        let kind: PrivateVaultService.VaultKind = vault.status.viewingHiddenVault ? .hidden : .standard
        return target.map {
            PrivateVaultLauncherThumbnailCache.cacheKey(
                itemID: $0.itemID, entryID: $0.entryID, maxPixel: maxPixel, vaultKind: kind)
                + "|\(vault.status.itemsRevision)"
        }
    }

    private var taskID: String {
        "\(cacheKey ?? row.id)|\(vault.status.isUnlocked)|\(vault.status.viewingHiddenVault)"
    }

    var body: some View {
        Group {
            if row.isDirectory {
                Image(systemName: row.symbol)
                    .font(isCompact ? .system(size: 16) : .title)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(row.tint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let loaded, loaded.id == taskID {
                GeometryReader { proxy in
                    Image(nsImage: loaded.image)
                        .resizable()
                        .aspectRatio(contentMode: showsFileLabelFallback ? .fit : .fill)
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .blur(radius: blurred ? (isCompact ? 8 : (showsFileLabelFallback ? 20 : 18)) : 0)
                        .clipped()
                }
                .overlay {
                    if blurred && !isCompact && !showsFileLabelFallback {
                        Image(systemName: "eye.slash.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(6)
                            .background(.black.opacity(0.45), in: Circle())
                    }
                }
            } else if showsFileLabelFallback {
                VStack(spacing: 10) {
                    Image(systemName: row.symbol)
                        .font(.system(size: 40))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                    Text(verbatim: row.title)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(Theme.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.horizontal, 16)
                    if let badge = vaultBadge(for: row.title) {
                        Text(verbatim: badge)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Theme.Colors.controlSurface, in: Capsule())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Image(systemName: row.symbol)
                    .font(isCompact ? .system(size: 14) : .title2)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: taskID) {
            loaded = nil
            guard vault.status.isUnlocked, let target, let cacheKey else { return }
            if let warm = PrivateVaultLauncherThumbnailCache.cached(key: cacheKey) {
                loaded = (taskID, warm)
                return
            }
            let revision = vault.status.itemsRevision
            let generated = await vault.generateThumbnail(
                itemID: target.itemID, entryID: target.entryID, maxPixel: CGFloat(maxPixel))
            guard !Task.isCancelled, vault.status.isUnlocked, vault.status.itemsRevision == revision, let generated,
                vault.status.items.contains(where: { $0.id == target.itemID }) else { return }
            PrivateVaultLauncherThumbnailCache.store(generated, key: cacheKey)
            loaded = (taskID, generated)
        }
    }
}

private struct PrivateVaultInfoSection: View {
    @Environment(\.metrics) private var metrics
    let row: PrivateVaultScreen.Row
    let vault: PrivateVaultService

    private struct InfoRow: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    @MainActor private static let stampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.spacing.sm) {
            Text("Information")
                .font(metrics.typography.sectionHeader)
                .foregroundStyle(.secondary)
            VStack(spacing: 0) {
                let infoRows = self.infoRows
                ForEach(infoRows) { info in
                    if info.id != infoRows.first?.id { Divider() }
                    HStack(spacing: metrics.spacing.sm) {
                        Text(info.label).foregroundStyle(.secondary)
                        Spacer(minLength: metrics.spacing.lg)
                        Text(verbatim: info.value)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .font(metrics.typography.keyCap)
                    .padding(.vertical, metrics.spacing.xs)
                }
            }
        }
        .padding(.vertical, metrics.spacing.md)
    }

    private var infoRows: [InfoRow] {
        switch row.kind {
        case .hiddenVaultPortal:
            return [
                InfoRow(label: String(localized: "Name"), value: "Hidden Vault"),
                InfoRow(label: String(localized: "Type"), value: String(localized: "Protected container"))
            ]
        case .batchFolder(let name):
            let kind: PrivateVaultService.VaultKind = vault.status.viewingHiddenVault ? .hidden : .standard
            let members = vault.status.items.filter { $0.vaultKind == kind && $0.batchFolder == name }
            let totalSize = members.reduce(Int64(0)) { $0 + $1.byteSize }
            return [
                InfoRow(label: String(localized: "Name"), value: name),
                InfoRow(label: String(localized: "Type"), value: String(localized: "Batch folder")),
                InfoRow(label: String(localized: "Items"), value: members.count.formatted()),
                InfoRow(
                    label: String(localized: "Size"),
                    value: totalSize.formatted(.byteCount(style: .file)))
            ]
        case .subfolder(_, let fullSubpath, let name):
            return [
                InfoRow(label: String(localized: "Name"), value: name),
                InfoRow(label: String(localized: "Where"), value: fullSubpath),
                InfoRow(label: String(localized: "Type"), value: String(localized: "Folder"))
            ]
        case .vaultItem(let item):
            var rows = [
                InfoRow(label: String(localized: "Name"), value: item.originalName),
                InfoRow(label: String(localized: "Where"), value: item.originalParentPath),
                InfoRow(
                    label: String(localized: "Type"),
                    value: item.isDirectory
                        ? String(localized: "Folder")
                        : vaultTypeName(for: item.originalName)),
                InfoRow(
                    label: String(localized: "Size"),
                    value: item.byteSize.formatted(.byteCount(style: .file))),
                InfoRow(
                    label: String(localized: "Added"),
                    value: Self.stampFormatter.string(from: item.addedAt)),
                InfoRow(
                    label: String(localized: "Encryption"),
                    value: item.isEncrypted ? "AES-256-GCM (IFV2)" : "Unencrypted (Legacy)"),
                InfoRow(
                    label: String(localized: "Parent Identity Verified"),
                    value: item.hasOriginalParentIdentity
                        ? String(localized: "Yes")
                        : String(localized: "No"))
            ]
            if item.isDirectory {
                rows.insert(
                    InfoRow(label: String(localized: "Items"), value: item.childCount.formatted()),
                    at: 3)
            }
            return rows
        case .folderFile(let parentItemID, let entry):
            let parent = vault.status.items.first(where: { $0.id == parentItemID })
            let dir = (entry.relativePath as NSString).deletingLastPathComponent
            let whereValue: String
            if let parent {
                whereValue = dir.isEmpty || dir == "."
                    ? parent.originalName
                    : "\(parent.originalName)/\(dir)"
            } else {
                whereValue = dir
            }
            var rows = [
                InfoRow(label: String(localized: "Name"), value: entry.fileName),
                InfoRow(label: String(localized: "Where"), value: whereValue),
                InfoRow(label: String(localized: "Type"), value: vaultTypeName(for: entry.fileName)),
                InfoRow(
                    label: String(localized: "Size"),
                    value: entry.byteSize.formatted(.byteCount(style: .file)))
            ]
            if let parent {
                rows.append(
                    InfoRow(
                        label: String(localized: "Added"),
                        value: Self.stampFormatter.string(from: parent.addedAt)))
                rows.append(
                    InfoRow(
                        label: String(localized: "Encryption"),
                        value: parent.isEncrypted ? "AES-256-GCM (IFV2)" : "Unencrypted (Legacy)"))
                rows.append(
                    InfoRow(
                        label: String(localized: "Parent Identity Verified"),
                        value: parent.hasOriginalParentIdentity
                            ? String(localized: "Yes")
                            : String(localized: "No")))
            }
            return rows
        }
    }
}

private func vaultSymbol(for name: String) -> String {
    let ext = (name as NSString).pathExtension.lowercased()
    if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) { return "film" }
    if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp"].contains(ext) {
        return "photo"
    }
    if ext == "pdf" { return "doc.richtext" }
    if ["txt", "md", "markdown", "log", "csv", "json", "xml", "swift", "py", "js"].contains(ext) {
        return "doc.text"
    }
    return "doc.fill"
}

private func vaultBadge(for name: String) -> String? {
    let ext = (name as NSString).pathExtension.uppercased()
    return ext.isEmpty ? nil : ext
}

private func vaultTypeName(for name: String) -> String {
    let ext = (name as NSString).pathExtension.lowercased()
    guard !ext.isEmpty else { return String(localized: "File") }
    if let description = UTType(filenameExtension: ext)?.localizedDescription, !description.isEmpty {
        return description.prefix(1).localizedUppercase + description.dropFirst()
    }
    return ext.uppercased()
}
