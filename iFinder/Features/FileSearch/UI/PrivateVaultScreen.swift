import SwiftUI

/// Both launcher routes share authentication, keyboard navigation and the same vault catalog.
struct PrivateVaultScreen: PaletteScreen {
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
    }

    private var activeFolder: PrivateVaultService.Item? {
        guard let folderID = vm.vaultFolderID else { return nil }
        return vault.status.items.first(where: { $0.id == folderID && $0.isDirectory })
    }

    var rows: [Row] {
        guard vault.status.isUnlocked else { return [] }
        if let folder = activeFolder {
            return folderRows(for: folder)
        }
        var list: [Row] = []
        let trimmed = vm.query.trimmingCharacters(in: .whitespacesAndNewlines)
        if vm.vaultBatchFolder == nil && vault.status.hiddenVaultRevealed && !vault.status.viewingHiddenVault {
            list.append(
                Row(
                    id: "portal:hidden-vault",
                    title: "Hidden Vault",
                    subtitle: "Protected container · press Return to open",
                    symbol: "folder.badge.gearshape",
                    tint: .indigo,
                    kind: .hiddenVaultPortal))
        }
        let listing = VaultListing(status: vault.status, batchFolder: vm.vaultBatchFolder, query: trimmed)
        for folder in listing.batches {
            list.append(
                Row(
                    id: folder.id, title: folder.name, subtitle: folder.detail,
                    symbol: "folder.fill", tint: .blue, kind: .batchFolder(folder.name)))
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
                    symbol: item.isDirectory ? "folder.fill" : symbol(for: item.originalName),
                    tint: item.isDirectory ? .blue : tint(for: item.originalName),
                    kind: .vaultItem(item)))
        }
        return list
    }

    var primaryActionTitle: String {
        guard let row = row(at: vm.selection) else {
            return vault.status.isUnlocked ? String(localized: "Open") : String(localized: "Unlock")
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

    private func row(at selection: Int) -> Row? {
        rows.indices.contains(selection) ? rows[selection] : nil
    }

    func hasPrimaryAction(at selection: Int) -> Bool { row(at: selection) != nil }

    func hasActions(at selection: Int) -> Bool {
        guard let row = row(at: selection) else { return false }
        if case .vaultItem = row.kind { return true }
        return false
    }

    func actions(at selection: Int) -> PopoverMenuContent? {
        guard let row = row(at: selection), case .vaultItem(let item) = row.kind else { return nil }
        var items: [PopoverMenuItem] = [
            PopoverMenuItem(title: "Open in iFinder", systemImage: "eye") {
                activate(at: selection)
            },
            PopoverMenuItem(title: "Restore to Original Location", systemImage: "arrow.uturn.backward") {
                Task {
                    guard await core.confirm(
                        title: "Restore “\(item.originalName)”?",
                        message: "The item will leave the vault and become visible in its original folder.",
                        symbol: "arrow.uturn.backward", confirmTitle: "Restore",
                        tone: .neutral, confirmRole: .standard)
                    else { return }
                    if await vault.restoreAsync(id: item.id) {
                        core.showMessage("Restored to the original folder")
                    }
                }
            }
        ]
        if vault.status.hiddenVaultRevealed && !vault.status.viewingHiddenVault {
            items.append(
                PopoverMenuItem(title: "Move to Hidden Vault", systemImage: "eye.slash") {
                    vault.moveItemToVaultKind(id: item.id, target: .hidden)
                })
        } else if vault.status.viewingHiddenVault {
            items.append(
                PopoverMenuItem(title: "Move to Private Vault", systemImage: "lock.square.stack") {
                    vault.moveItemToVaultKind(id: item.id, target: .standard)
                })
        }
        items.append(
            PopoverMenuItem(
                title: "Delete Permanently", systemImage: "trash", isDestructive: true
            ) {
                Task {
                    guard await core.confirm(
                        title: "Permanently delete “\(item.originalName)”?",
                        message: "This removes the vault copy and cannot be undone.",
                        symbol: "trash", confirmTitle: "Delete Permanently")
                    else { return }
                    _ = vault.delete(id: item.id)
                }
            })
        return PopoverMenuContent(header: item.originalName, items: items)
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
                vault.open(id: item.id)
                core.paletteCoordinator.hidePalette(restoreFocus: false)
            }
        case .subfolder(_, let fullSubpath, _):
            vm.vaultFolderSubpath = fullSubpath
            vm.query = ""
            vm.selection = 0
        case .folderFile(let parentItemID, let entry):
            vault.open(id: parentItemID, entryID: entry.id)
            core.paletteCoordinator.hidePalette(restoreFocus: false)
        }
    }

    func secondary(at selection: Int) -> Bool { false }

    func body(selection: Int, scroll: ScrollIntent) -> AnyView {
        AnyView(content(selection: selection))
    }

    @ViewBuilder
    private func content(selection: Int) -> some View {
        if !vault.status.isUnlocked {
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
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if let code = vault.status.pendingRecoveryCode {
                    VaultRecoveryBanner(code: code) { vault.dismissPendingRecoveryCode() }
                }
                if let error = vault.status.lastError {
                    Text(verbatim: error)
                        .foregroundStyle(.orange)
                        .font(.caption)
                        .padding(8)
                }
                if activeFolder != nil || vm.vaultBatchFolder != nil
                    || (vault.status.viewingHiddenVault && !vm.vaultRequestedHidden)
                {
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
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    Divider()
                }
                if rows.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: vault.status.viewingHiddenVault ? "eye.slash" : "tray")
                            .font(.system(size: 28))
                            .foregroundStyle(.secondary)
                        Text(
                            verbatim: vm.query.isEmpty
                                ? (vm.vaultBatchFolder != nil || activeFolder != nil
                                    ? "Empty folder"
                                    : (vault.status.viewingHiddenVault ? "Hidden Vault is empty" : "Private Vault is empty"))
                                : "No matching vault items"
                        )
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                                    let isSelected = index == selection
                                    HStack(spacing: 10) {
                                        Image(systemName: row.symbol)
                                            .font(.system(size: 16))
                                            .foregroundStyle(row.tint)
                                            .frame(width: 24)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(verbatim: row.title)
                                                .font(.body)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Text(verbatim: row.subtitle)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(isSelected ? Theme.Colors.selection : Color.clear))
                                    .contentShape(Rectangle())
                                    .id(row.id)
                                    .onTapGesture {
                                        vm.selection = index
                                        activate(at: index)
                                    }
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .onChange(of: selection) { _, newIndex in
                            if rows.indices.contains(newIndex) {
                                proxy.scrollTo(rows[newIndex].id)
                            }
                        }
                    }
                }
            }
        }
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

    private func folderRows(for folder: PrivateVaultService.Item) -> [Row] {
        VaultListing.children(of: folder, at: vm.vaultFolderSubpath, query: vm.query).map { child in
            switch child.kind {
            case .subfolder(let path):
                return Row(
                    id: child.id, title: child.name, subtitle: "Folder", symbol: "folder.fill", tint: .blue,
                    kind: .subfolder(parentItemID: folder.id, fullSubpath: path, name: child.name))
            case .file(let entry):
                return Row(
                    id: child.id, title: child.name, subtitle: child.byteSize.formatted(.byteCount(style: .file)),
                    symbol: symbol(for: child.name), tint: tint(for: child.name),
                    kind: .folderFile(parentItemID: folder.id, entry: entry))
            }
        }
    }

    private func symbol(for name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) { return "film" }
        if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff"].contains(ext) { return "photo" }
        if ext == "pdf" { return "doc.richtext" }
        return "doc.fill"
    }

    private func tint(for name: String) -> Color {
        let ext = (name as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) { return .purple }
        if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff"].contains(ext) { return .teal }
        return .secondary
    }
}
