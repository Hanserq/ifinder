import SwiftUI

/// Launcher screen entered via `pv ` (Touch ID unlock, normal Private Vault only;
/// typing `PVH` inside reveals the Hidden Vault folder row/box; auto-locks when closed).
struct PrivateVaultScreen: PaletteScreen {
    let vault: PrivateVaultService
    let core: AppCore
    let vm: PaletteState
    let openActions: () -> Void

    struct Row: Identifiable {
        enum Kind {
            case hiddenVaultPortal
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
        if vault.status.hiddenVaultRevealed && !vault.status.viewingHiddenVault {
            list.append(
                Row(
                    id: "portal:hidden-vault",
                    title: "Hidden Vault",
                    subtitle: "Protected container · press Return to open",
                    symbol: "folder.badge.gearshape",
                    tint: .indigo,
                    kind: .hiddenVaultPortal))
        }
        let items = vault.filteredItems(query: trimmed)
        for item in items {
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
                _ = vault.restore(id: item.id)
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
                _ = vault.delete(id: item.id)
            })
        return PopoverMenuContent(header: item.originalName, items: items)
    }

    func activate(at selection: Int) {
        guard let row = row(at: selection) else { return }
        switch row.kind {
        case .hiddenVaultPortal:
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
                if !vault.isAuthenticating {
                    Button("Unlock with Touch ID") {
                        Task { _ = await vault.unlock(fromLauncher: true) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                if vault.status.viewingHiddenVault || activeFolder != nil {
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
                                ? (vault.status.viewingHiddenVault
                                    ? "Hidden Vault is empty"
                                    : "Private Vault is empty")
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
        } else if vault.status.viewingHiddenVault {
            vault.exitHiddenVault()
        }
        vm.selection = 0
    }

    private var breadcrumbLabel: String {
        var parts = [vault.status.viewingHiddenVault ? "Hidden Vault" : "Private Vault"]
        if let folder = activeFolder {
            parts.append(folder.originalName)
            if !vm.vaultFolderSubpath.isEmpty {
                parts.append(contentsOf: vm.vaultFolderSubpath.split(separator: "/").map(String.init))
            }
        }
        return parts.joined(separator: "  ›  ")
    }

    private func folderRows(for folder: PrivateVaultService.Item) -> [Row] {
        let prefix = vm.vaultFolderSubpath.isEmpty ? "" : (vm.vaultFolderSubpath + "/")
        let needle = vm.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var seenDirs = Set<String>()
        var result: [Row] = []
        for entry in folder.entries {
            guard entry.relativePath.hasPrefix(prefix) else { continue }
            let remainder = String(entry.relativePath.dropFirst(prefix.count))
            if let slash = remainder.firstIndex(of: "/") {
                let dirName = String(remainder[..<slash])
                if !needle.isEmpty && !dirName.lowercased().contains(needle) { continue }
                if seenDirs.insert(dirName).inserted {
                    let full = prefix + dirName
                    result.append(
                        Row(
                            id: "dir:\(full)",
                            title: dirName,
                            subtitle: "Folder",
                            symbol: "folder.fill",
                            tint: .blue,
                            kind: .subfolder(parentItemID: folder.id, fullSubpath: full, name: dirName)))
                }
            } else {
                if !needle.isEmpty && !remainder.lowercased().contains(needle) { continue }
                result.append(
                    Row(
                        id: "entry:\(entry.id)",
                        title: remainder,
                        subtitle: entry.byteSize.formatted(.byteCount(style: .file)),
                        symbol: symbol(for: remainder),
                        tint: tint(for: remainder),
                        kind: .folderFile(parentItemID: folder.id, entry: entry)))
            }
        }
        return result.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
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
