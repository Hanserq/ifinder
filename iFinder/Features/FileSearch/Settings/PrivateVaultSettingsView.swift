import AppKit
import SwiftUI

/// Separate in-memory thumbnail cache for decrypted vault previews, purged whenever the vault locks.
@MainActor
private enum PrivateVaultThumbnailCache {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    static func purge() {
        cache.removeAllObjects()
    }

    static func cached(key: String) -> NSImage? {
        cache.object(forKey: key as NSString)
    }

    static func store(_ image: NSImage, key: String) {
        let cost = max(1, Int(image.size.width * image.size.height * 4))
        cache.setObject(image, forKey: key as NSString, cost: cost)
    }

    static func cacheKey(itemID: String, entryID: String?, maxPixel: Int) -> String {
        "\(itemID)|\(entryID ?? "")@\(maxPixel)"
    }
}

struct PrivateVaultSettingsView: View {
    @Environment(MainAppLink.self) private var mainApp
    @AppStorage("privateVaultViewMode") private var viewModeRaw = "grid"
    @AppStorage("privateVaultBlurPreviews") private var blurPreviews = false

    @State private var searchQuery = ""
    @State private var recoveryInput = ""
    @State private var openFolderID: String?
    @State private var folderSubpath = ""
    @State private var showingScanner = false
    @State private var selectedItemID: String?
    @State private var gridColumns = 4
    @State private var keyMonitor: Any?

    private var vault: PrivateVaultService.Status { mainApp.status.privateVault }
    private var isGrid: Bool { viewModeRaw != "list" }
    private var activeFolder: PrivateVaultService.Item? {
        guard let openFolderID else { return nil }
        return vault.items.first(where: { $0.id == openFolderID && $0.isDirectory })
    }

    var body: some View {
        Group {
            if !vault.isUnlocked {
                lockedView
            } else {
                unlockedView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked {
                removeKeyMonitor()
                PrivateVaultThumbnailCache.purge()
                openFolderID = nil
                folderSubpath = ""
                searchQuery = ""
                showingScanner = false
                selectedItemID = nil
            } else {
                ensureValidSelection()
                installKeyMonitorIfNeeded()
            }
        }
        .onChange(of: vault.viewingHiddenVault) { _, _ in
            openFolderID = nil
            folderSubpath = ""
            searchQuery = ""
            ensureValidSelection()
        }
        .onChange(of: showingScanner) { _, scanning in
            if scanning {
                removeKeyMonitor()
            } else if vault.isUnlocked {
                ensureValidSelection()
                installKeyMonitorIfNeeded()
            }
        }
        .onChange(of: openFolderID) { _, _ in ensureValidSelection() }
        .onChange(of: folderSubpath) { _, _ in ensureValidSelection() }
        .onChange(of: vault.hiddenVaultRevealed) { _, _ in ensureValidSelection() }
        .onChange(of: vault.items) { _, _ in ensureValidSelection() }
        .onChange(of: searchQuery) { _, newValue in
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.caseInsensitiveCompare("PVH") == .orderedSame {
                mainApp.send(.revealHiddenVault)
                searchQuery = ""
                NSApp.keyWindow?.makeFirstResponder(nil)
            } else {
                ensureValidSelection()
            }
        }
        .onAppear {
            if vault.isUnlocked && !showingScanner {
                ensureValidSelection()
                installKeyMonitorIfNeeded()
            }
        }
        .onDisappear {
            removeKeyMonitor()
            PrivateVaultThumbnailCache.purge()
        }
    }

    private var lockedView: some View {
        Form {
            Section {
                VStack(spacing: Theme.Spacing.md) {
                    Image(systemName: "lock.square.stack.fill")
                        .font(.system(size: 42))
                        .foregroundStyle(.secondary)
                    Text(verbatim: "Private Vault is Locked")
                        .font(.headline)
                    Text(verbatim: lockedSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .monospacedDigit()
                    if vault.needsRecoveryCode {
                        VStack(spacing: 8) {
                            TextField("Enter recovery code", text: $recoveryInput)
                                .textFieldStyle(.roundedBorder)
                                .frame(maxWidth: 360)
                                .font(.system(.caption, design: .monospaced))
                            Button("Unlock with Recovery Code") {
                                mainApp.send(.unlockVaultWithRecovery(recoveryInput))
                                recoveryInput = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(recoveryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } else {
                        Button {
                            mainApp.send(.unlockVault)
                        } label: {
                            Label("Unlock with Touch ID", systemImage: "touchid")
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if let error = vault.lastError {
                        Text(verbatim: error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } footer: {
                Text(
                    verbatim: "Files and names are encrypted with AES-256-GCM inside iFinder without file extensions, so they stay unreadable in Finder and Terminal. Restore returns any item to its original location."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var lockedSubtitle: String {
        if !vault.isEncryptedStorage && vault.itemCount > 0 {
            return "\(vault.itemCount.formatted()) existing item\(vault.itemCount == 1 ? "" : "s") will be encrypted safely after you unlock."
        }
        return "Encrypted local storage inside iFinder · excluded from Finder, Spotlight, and all search indexes."
    }

    private var unlockedView: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            if let recoveryCode = vault.pendingRecoveryCode {
                recoveryBanner(recoveryCode)
            }
            if let progress = vault.migrationProgress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.blue.opacity(0.08))
            }
            if let error = vault.lastError {
                HStack(spacing: Theme.Spacing.xs) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.08))
            }
            if vault.viewingHiddenVault || activeFolder != nil {
                if !showingScanner {
                    breadcrumbBar
                    Divider()
                }
            }
            if showingScanner {
                VaultSmartScannerView()
            } else if let folder = activeFolder {
                folderContent(folder)
            } else {
                rootContent
            }
        }
    }

    private func recoveryBanner(_ code: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "key.fill").foregroundStyle(.orange)
                Text(verbatim: "Save your recovery code somewhere safe")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                }
                .controlSize(.small)
                Button("I Saved It") {
                    mainApp.send(.dismissVaultRecoveryCode)
                }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
            }
            Text(verbatim: code)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .foregroundStyle(.primary)
            Text(verbatim: "You’ll need this code if macOS Keychain is ever reset after an app rebuild or Mac migration.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.orange.opacity(0.10))
    }

    private var toolbar: some View {
        HStack(spacing: Theme.Spacing.sm) {
            Picker("Section", selection: $showingScanner) {
                Text(verbatim: "Vault").tag(false)
                Text(verbatim: "Smart Scanner").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 170)

            if !showingScanner {
                Button {
                    addItems(foldersOnly: false)
                } label: {
                    Label("Add Files…", systemImage: "plus")
                }
                Button {
                    addItems(foldersOnly: true)
                } label: {
                    Label("Add Folder…", systemImage: "folder.badge.plus")
                }
                TextField("Search vault…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 110, maxWidth: 190)
            }
            Spacer()
            if !showingScanner {
                Text(verbatim: "\(filteredRootItems.count.formatted()) item\(filteredRootItems.count == 1 ? "" : "s")")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button {
                    blurPreviews.toggle()
                } label: {
                    Image(systemName: blurPreviews ? "eye.slash" : "eye")
                }
                .help(blurPreviews ? "Show previews" : "Blur previews")
                .accessibilityLabel(blurPreviews ? "Show previews" : "Blur previews")

                Picker("View Mode", selection: $viewModeRaw) {
                    Image(systemName: "list.bullet").tag("list")
                    Image(systemName: "square.grid.2x2").tag("grid")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 68)
                .help("Toggle List / Grid View")
            }

            Button {
                PrivateVaultThumbnailCache.purge()
                mainApp.send(.lockVault)
            } label: {
                Label("Lock", systemImage: "lock.fill")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private var breadcrumbBar: some View {
        HStack(spacing: 6) {
            Button {
                if !folderSubpath.isEmpty {
                    let parts = folderSubpath.split(separator: "/").dropLast()
                    folderSubpath = parts.joined(separator: "/")
                } else if openFolderID != nil {
                    openFolderID = nil
                } else if vault.viewingHiddenVault {
                    mainApp.send(.exitHiddenVault)
                }
            } label: {
                Label("Back", systemImage: "chevron.left")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)

            Text(verbatim: breadcrumbText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(.quaternary.opacity(0.25))
    }

    private var breadcrumbText: String {
        var parts: [String] = [vault.viewingHiddenVault ? "Hidden Vault" : "Private Vault"]
        if let folder = activeFolder {
            parts.append(folder.originalName)
            if !folderSubpath.isEmpty {
                parts.append(contentsOf: folderSubpath.split(separator: "/").map(String.init))
            }
        }
        return parts.joined(separator: "  ›  ")
    }

    private var filteredRootItems: [PrivateVaultService.Item] {
        let needle = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return vault.items }
        return vault.items.filter { item in
            item.originalName.lowercased().contains(needle)
                || item.entries.contains { $0.relativePath.lowercased().contains(needle) }
        }
    }

    private var showsHiddenVaultTile: Bool {
        vault.hiddenVaultRevealed && !vault.viewingHiddenVault
    }

    private var visibleNavIDs: [String] {
        if let folder = activeFolder {
            return folderChildren(of: folder, at: folderSubpath).map(\.id)
        }
        var ids: [String] = []
        if showsHiddenVaultTile { ids.append("portal:hidden-vault") }
        ids.append(contentsOf: filteredRootItems.map(\.id))
        return ids
    }

    private func ensureValidSelection() {
        let ids = visibleNavIDs
        guard !ids.isEmpty else {
            selectedItemID = nil
            return
        }
        if let current = selectedItemID, ids.contains(current) { return }
        selectedItemID = ids.first
    }

    private func computeGridColumns(width: CGFloat) -> Int {
        let usable = max(170, width - 36)
        return max(1, Int((usable + 12) / (170 + 12)))
    }

    private func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let hasModifiers = !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
            let consumed = MainActor.assumeIsolated {
                handleKey(keyCode: keyCode, hasModifiers: hasModifiers)
            }
            return consumed ? nil : event
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }

    private func handleKey(keyCode: UInt16, hasModifiers: Bool) -> Bool {
        guard vault.isUnlocked, !showingScanner, !hasModifiers else { return false }
        if NSApp.keyWindow?.firstResponder is NSTextView { return false }

        let ids = visibleNavIDs
        switch keyCode {
        case 123: // Left arrow
            moveSelection(delta: -1, in: ids)
            return true
        case 124: // Right arrow
            moveSelection(delta: 1, in: ids)
            return true
        case 125: // Down arrow
            moveSelection(delta: isGrid ? gridColumns : 1, in: ids)
            return true
        case 126: // Up arrow
            moveSelection(delta: isGrid ? -gridColumns : -1, in: ids)
            return true
        case 49: // Space -> Quick Look selected item (or open folder/Hidden Vault)
            quickLookSelected()
            return true
        case 36, 76: // Return / Enter -> Open selected item
            openSelected()
            return true
        case 53: // Escape -> close Quick Look first, or step back
            mainApp.send(.closeVaultQuickLook)
            if !folderSubpath.isEmpty {
                let parts = folderSubpath.split(separator: "/").dropLast()
                folderSubpath = parts.joined(separator: "/")
                return true
            } else if openFolderID != nil {
                openFolderID = nil
                return true
            } else if vault.viewingHiddenVault {
                mainApp.send(.exitHiddenVault)
                return true
            }
            return false
        default:
            return false
        }
    }

    private func moveSelection(delta: Int, in ids: [String]) {
        guard !ids.isEmpty else { return }
        guard let current = selectedItemID, let index = ids.firstIndex(of: current) else {
            selectedItemID = ids.first
            return
        }
        let target = min(max(0, index + delta), ids.count - 1)
        selectedItemID = ids[target]
    }

    private func quickLookSelected() {
        guard let id = selectedItemID else { return }
        if let folder = activeFolder {
            let children = folderChildren(of: folder, at: folderSubpath)
            guard let child = children.first(where: { $0.id == id }) else { return }
            switch child.kind {
            case .subfolder(let fullSubpath):
                folderSubpath = fullSubpath
            case .file(let entry):
                mainApp.send(.toggleVaultQuickLook(folder.id, entryID: entry.id))
            }
            return
        }
        if id == "portal:hidden-vault" {
            mainApp.send(.enterHiddenVault)
            return
        }
        guard let item = filteredRootItems.first(where: { $0.id == id }) else { return }
        if item.isDirectory {
            openFolderID = item.id
            folderSubpath = ""
        } else {
            mainApp.send(.toggleVaultQuickLook(item.id, entryID: nil))
        }
    }

    private func openSelected() {
        guard let id = selectedItemID else { return }
        if let folder = activeFolder {
            let children = folderChildren(of: folder, at: folderSubpath)
            guard let child = children.first(where: { $0.id == id }) else { return }
            openFolderChild(folderID: folder.id, child: child)
            return
        }
        if id == "portal:hidden-vault" {
            mainApp.send(.enterHiddenVault)
            return
        }
        guard let item = filteredRootItems.first(where: { $0.id == id }) else { return }
        openRootItem(item)
    }

    @ViewBuilder
    private var rootContent: some View {
        let items = filteredRootItems
        if items.isEmpty && !showsHiddenVaultTile {
            emptyState
        } else if isGrid {
            GeometryReader { proxy in
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 12, alignment: .top)],
                            alignment: .leading,
                            spacing: 12
                        ) {
                            if showsHiddenVaultTile {
                                HiddenVaultGridTile(
                                    selected: selectedItemID == "portal:hidden-vault",
                                    onSelect: { selectedItemID = "portal:hidden-vault" },
                                    onOpen: { mainApp.send(.enterHiddenVault) })
                                    .id("portal:hidden-vault")
                            }
                            ForEach(items) { item in
                                VaultGridCard(
                                    item: item,
                                    selected: selectedItemID == item.id,
                                    blurred: blurPreviews,
                                    canMoveToHidden: vault.hiddenVaultRevealed && !vault.viewingHiddenVault,
                                    isInsideHidden: vault.viewingHiddenVault,
                                    onSelect: { selectedItemID = item.id },
                                    onOpen: { openRootItem(item) },
                                    onQuickLook: {
                                        selectedItemID = item.id
                                        mainApp.send(.toggleVaultQuickLook(item.id, entryID: nil))
                                    },
                                    onRestore: { mainApp.send(.restoreVaultItem(item.id)) },
                                    onMoveVaultKind: { target in
                                        mainApp.send(.moveVaultItemToKind(item.id, target))
                                    },
                                    onDelete: { mainApp.send(.deleteVaultItem(item.id)) })
                                    .id(item.id)
                            }
                        }
                        .padding(18)
                    }
                    .onChange(of: selectedItemID) { _, newID in
                        if let newID {
                            withAnimation(.easeOut(duration: 0.12)) {
                                scrollProxy.scrollTo(newID)
                            }
                        }
                    }
                }
                .onAppear { gridColumns = computeGridColumns(width: proxy.size.width) }
                .onChange(of: proxy.size.width) { _, w in gridColumns = computeGridColumns(width: w) }
            }
        } else {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        if showsHiddenVaultTile {
                            HiddenVaultListTile(
                                selected: selectedItemID == "portal:hidden-vault",
                                onSelect: { selectedItemID = "portal:hidden-vault" },
                                onOpen: { mainApp.send(.enterHiddenVault) })
                                .id("portal:hidden-vault")
                        }
                        ForEach(items) { item in
                            VaultListRow(
                                item: item,
                                selected: selectedItemID == item.id,
                                blurred: blurPreviews,
                                canMoveToHidden: vault.hiddenVaultRevealed && !vault.viewingHiddenVault,
                                isInsideHidden: vault.viewingHiddenVault,
                                onSelect: { selectedItemID = item.id },
                                onOpen: { openRootItem(item) },
                                onQuickLook: {
                                    selectedItemID = item.id
                                    mainApp.send(.toggleVaultQuickLook(item.id, entryID: nil))
                                },
                                onRestore: { mainApp.send(.restoreVaultItem(item.id)) },
                                onMoveVaultKind: { target in
                                    mainApp.send(.moveVaultItemToKind(item.id, target))
                                },
                                onDelete: { mainApp.send(.deleteVaultItem(item.id)) })
                                .id(item.id)
                        }
                    }
                    .padding(18)
                }
                .onChange(of: selectedItemID) { _, newID in
                    if let newID {
                        withAnimation(.easeOut(duration: 0.12)) {
                            scrollProxy.scrollTo(newID)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func folderContent(_ folder: PrivateVaultService.Item) -> some View {
        let children = folderChildren(of: folder, at: folderSubpath)
        if children.isEmpty {
            VStack(spacing: Theme.Spacing.sm) {
                Spacer()
                Image(systemName: "folder")
                    .font(.system(size: 32))
                    .foregroundStyle(.secondary)
                Text(verbatim: "Empty folder")
                    .font(.headline)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isGrid {
            GeometryReader { proxy in
                ScrollViewReader { scrollProxy in
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 170, maximum: 220), spacing: 12, alignment: .top)],
                            alignment: .leading,
                            spacing: 12
                        ) {
                            ForEach(children) { child in
                                VaultFolderChildGridCard(
                                    parentItemID: folder.id,
                                    child: child,
                                    selected: selectedItemID == child.id,
                                    blurred: blurPreviews,
                                    onSelect: { selectedItemID = child.id },
                                    onOpen: { openFolderChild(folderID: folder.id, child: child) })
                                    .id(child.id)
                            }
                        }
                        .padding(18)
                    }
                    .onChange(of: selectedItemID) { _, newID in
                        if let newID {
                            withAnimation(.easeOut(duration: 0.12)) {
                                scrollProxy.scrollTo(newID)
                            }
                        }
                    }
                }
                .onAppear { gridColumns = computeGridColumns(width: proxy.size.width) }
                .onChange(of: proxy.size.width) { _, w in gridColumns = computeGridColumns(width: w) }
            }
        } else {
            ScrollViewReader { scrollProxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        ForEach(children) { child in
                            VaultFolderChildListRow(
                                parentItemID: folder.id,
                                child: child,
                                selected: selectedItemID == child.id,
                                blurred: blurPreviews,
                                onSelect: { selectedItemID = child.id },
                                onOpen: { openFolderChild(folderID: folder.id, child: child) })
                                .id(child.id)
                        }
                    }
                    .padding(18)
                }
                .onChange(of: selectedItemID) { _, newID in
                    if let newID {
                        withAnimation(.easeOut(duration: 0.12)) {
                            scrollProxy.scrollTo(newID)
                        }
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: Theme.Spacing.sm) {
            Spacer()
            Image(systemName: vault.viewingHiddenVault ? "eye.slash.fill" : "tray")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(verbatim: vault.viewingHiddenVault ? "Hidden Vault is empty" : "Your Private Vault is empty")
                .font(.headline)
            Text(
                verbatim: vault.viewingHiddenVault
                    ? "Add sensitive files or folders here. They stay hidden until you type PVH inside Private Vault."
                    : "Add files or whole folders here, or choose Move to Private Vault in File Search (⌘K)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 360)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openRootItem(_ item: PrivateVaultService.Item) {
        if item.isDirectory {
            openFolderID = item.id
            folderSubpath = ""
        } else {
            mainApp.send(.openVaultItem(item.id, entryID: nil))
        }
    }

    private func openFolderChild(folderID: String, child: FolderChild) {
        switch child.kind {
        case .subfolder(let fullSubpath):
            folderSubpath = fullSubpath
        case .file(let entry):
            mainApp.send(.openVaultItem(folderID, entryID: entry.id))
        }
    }

    private func folderChildren(of folder: PrivateVaultService.Item, at subpath: String) -> [FolderChild] {
        let prefix = subpath.isEmpty ? "" : (subpath + "/")
        var seenDirs = Set<String>()
        var result: [FolderChild] = []
        for entry in folder.entries {
            guard entry.relativePath.hasPrefix(prefix) else { continue }
            let remainder = String(entry.relativePath.dropFirst(prefix.count))
            if let slash = remainder.firstIndex(of: "/") {
                let dirName = String(remainder[..<slash])
                if seenDirs.insert(dirName).inserted {
                    let full = prefix + dirName
                    result.append(FolderChild(id: "dir:\(full)", name: dirName, byteSize: 0, kind: .subfolder(full)))
                }
            } else {
                result.append(
                    FolderChild(id: entry.id, name: remainder, byteSize: entry.byteSize, kind: .file(entry)))
            }
        }
        return result.sorted { a, b in
            let aDir = a.isFolder
            let bDir = b.isFolder
            if aDir != bDir { return aDir }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private func addItems(foldersOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = foldersOnly
        panel.canChooseFiles = !foldersOnly
        panel.allowsMultipleSelection = true
        panel.prompt = "Move to Vault"
        panel.message = foldersOnly
            ? "Choose folders to encrypt and move inside your vault."
            : "Choose files to encrypt and move inside your vault."
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        let target: PrivateVaultService.VaultKind = vault.viewingHiddenVault ? .hidden : .standard
        for url in panel.urls {
            mainApp.send(.addVaultFile(url.path, moveOriginal: true, targetVault: target))
        }
    }
}

private struct FolderChild: Identifiable {
    enum Kind {
        case subfolder(String)
        case file(PrivateVaultService.DirectoryEntry)
    }

    let id: String
    let name: String
    let byteSize: Int64
    let kind: Kind

    var isFolder: Bool {
        if case .subfolder = kind { return true }
        return false
    }
}

private struct HiddenVaultGridTile: View {
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(.indigo.opacity(0.18))
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 38))
                    .foregroundStyle(.indigo)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: 112)
            .clipped()
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.indigo.opacity(0.35), lineWidth: 1))

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Hidden Vault")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Text(verbatim: "Protected container")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            HStack {
                Button("Open", action: onOpen)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(.indigo)
                Spacer()
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.indigo.opacity(selected ? 0.18 : 0.09)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.indigo.opacity(0.35), lineWidth: selected ? 2 : 0.75))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct HiddenVaultListTile: View {
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Image(systemName: "folder.badge.gearshape")
                .font(.system(size: 22))
                .foregroundStyle(.indigo)
                .frame(width: 44, height: 34)
                .background(.indigo.opacity(0.16), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: "Hidden Vault")
                    .fontWeight(.semibold)
                Text(verbatim: "Protected container · click Open or press Space")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open", action: onOpen)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(.indigo)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.indigo.opacity(selected ? 0.20 : 0.10)))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct VaultGridCard: View {
    let item: PrivateVaultService.Item
    let selected: Bool
    let blurred: Bool
    let canMoveToHidden: Bool
    let isInsideHidden: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onQuickLook: () -> Void
    let onRestore: () -> Void
    let onMoveVaultKind: (PrivateVaultService.VaultKind) -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Strictly bounded container prevents wide thumbnail aspect ratios from overflowing neighbors.
            ZStack(alignment: .topLeading) {
                Color.clear
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .frame(height: 112)
                    .overlay {
                        VaultThumbnailView(
                            itemID: item.id,
                            entryID: nil,
                            displayName: item.originalName,
                            isDirectory: item.isDirectory,
                            maxPixel: 360,
                            blurred: blurred)
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(.white.opacity(0.08), lineWidth: 0.5))

                Text(verbatim: badgeLabel)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(badgeColor.opacity(0.85), in: Capsule())
                    .padding(6)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .clipped()
            .contentShape(Rectangle())

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: item.originalName)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                Text(verbatim: metadataText)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }

            HStack(spacing: 6) {
                Button("Open", action: onOpen)
                    .controlSize(.small)
                Spacer()
                VaultItemActionsMenu(
                    canMoveToHidden: canMoveToHidden,
                    isInsideHidden: isInsideHidden,
                    onRestore: onRestore,
                    onMoveVaultKind: onMoveVaultKind,
                    onDelete: onDelete)
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.09)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.07), lineWidth: selected ? 2 : 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
        .contextMenu {
            Button("Open in iFinder", action: onOpen)
            if !item.isDirectory {
                Button("Quick Look (Space)", action: onQuickLook)
            }
            Button("Restore to Original Location", action: onRestore)
            if canMoveToHidden {
                Button("Move to Hidden Vault") { onMoveVaultKind(.hidden) }
            }
            if isInsideHidden {
                Button("Move to Private Vault") { onMoveVaultKind(.standard) }
            }
            Divider()
            Button("Delete Permanently", role: .destructive, action: onDelete)
        }
    }

    private var badgeLabel: String {
        if item.isDirectory { return "Folder" }
        return vaultBadgeLabel(for: item.originalName)
    }

    private var badgeColor: Color {
        if item.isDirectory { return .blue }
        return vaultBadgeColor(for: badgeLabel)
    }

    private var metadataText: String {
        let size = item.byteSize.formatted(.byteCount(style: .file))
        let lockPrefix = item.isEncrypted ? "" : "Unencrypted · "
        if item.isDirectory {
            return "\(lockPrefix)\(item.childCount.formatted()) file\(item.childCount == 1 ? "" : "s") · \(size)"
        }
        return "\(lockPrefix)\(size)"
    }
}

private struct VaultListRow: View {
    let item: PrivateVaultService.Item
    let selected: Bool
    let blurred: Bool
    let canMoveToHidden: Bool
    let isInsideHidden: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void
    let onQuickLook: () -> Void
    let onRestore: () -> Void
    let onMoveVaultKind: (PrivateVaultService.VaultKind) -> Void
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: Theme.Spacing.md) {
            Color.clear
                .frame(width: 44, height: 34)
                .overlay {
                    VaultThumbnailView(
                        itemID: item.id,
                        entryID: nil,
                        displayName: item.originalName,
                        isDirectory: item.isDirectory,
                        maxPixel: 96,
                        blurred: blurred)
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.originalName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.isDirectory {
                        Text(verbatim: "Folder")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.blue.opacity(0.14), in: Capsule())
                    }
                }
                Text(verbatim: subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()
            }

            Spacer()

            Button("Open", action: onOpen)
                .controlSize(.small)
            VaultItemActionsMenu(
                canMoveToHidden: canMoveToHidden,
                isInsideHidden: isInsideHidden,
                onRestore: onRestore,
                onMoveVaultKind: onMoveVaultKind,
                onDelete: onDelete)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
        .contextMenu {
            Button("Open in iFinder", action: onOpen)
            if !item.isDirectory {
                Button("Quick Look (Space)", action: onQuickLook)
            }
            Button("Restore to Original Location", action: onRestore)
            if canMoveToHidden {
                Button("Move to Hidden Vault") { onMoveVaultKind(.hidden) }
            }
            if isInsideHidden {
                Button("Move to Private Vault") { onMoveVaultKind(.standard) }
            }
            Divider()
            Button("Delete Permanently", role: .destructive, action: onDelete)
        }
    }

    private var subtitle: String {
        let size = item.byteSize.formatted(.byteCount(style: .file))
        if item.isDirectory {
            return "\(item.childCount.formatted()) file\(item.childCount == 1 ? "" : "s") · \(size) · from \(item.originalParentPath)"
        }
        return "\(size) · from \(item.originalParentPath)"
    }
}

private struct VaultFolderChildGridCard: View {
    let parentItemID: String
    let child: FolderChild
    let selected: Bool
    let blurred: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let entryID: String? = {
            if case .file(let entry) = child.kind { return entry.id }
            return nil
        }()
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .frame(minWidth: 0, maxWidth: .infinity)
                .frame(height: 112)
                .overlay {
                    VaultThumbnailView(
                        itemID: parentItemID,
                        entryID: entryID,
                        displayName: child.name,
                        isDirectory: child.isFolder,
                        maxPixel: 360,
                        blurred: blurred)
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Text(verbatim: child.name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack {
                Text(verbatim: child.isFolder ? "Folder" : child.byteSize.formatted(.byteCount(style: .file)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                Button("Open", action: onOpen)
                    .controlSize(.small)
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.09)))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.primary.opacity(0.07), lineWidth: selected ? 2 : 0.5))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct VaultFolderChildListRow: View {
    let parentItemID: String
    let child: FolderChild
    let selected: Bool
    let blurred: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let entryID: String? = {
            if case .file(let entry) = child.kind { return entry.id }
            return nil
        }()
        HStack(spacing: Theme.Spacing.md) {
            Color.clear
                .frame(width: 44, height: 34)
                .overlay {
                    VaultThumbnailView(
                        itemID: parentItemID,
                        entryID: entryID,
                        displayName: child.name,
                        isDirectory: child.isFolder,
                        maxPixel: 96,
                        blurred: blurred)
                }
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: child.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: child.isFolder ? "Folder" : child.byteSize.formatted(.byteCount(style: .file)))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Button("Open", action: onOpen)
                .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? Color.accentColor.opacity(0.16) : Color.secondary.opacity(0.08)))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : Color.clear, lineWidth: 1.5))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct VaultItemActionsMenu: View {
    let canMoveToHidden: Bool
    let isInsideHidden: Bool
    let onRestore: () -> Void
    let onMoveVaultKind: (PrivateVaultService.VaultKind) -> Void
    let onDelete: () -> Void

    var body: some View {
        Menu {
            Button("Restore to Original Location", action: onRestore)
            if canMoveToHidden {
                Button("Move to Hidden Vault") { onMoveVaultKind(.hidden) }
            }
            if isInsideHidden {
                Button("Move to Private Vault") { onMoveVaultKind(.standard) }
            }
            Divider()
            Button("Delete Permanently", role: .destructive, action: onDelete)
        } label: {
            Image(systemName: "ellipsis.circle")
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("More actions")
    }
}

private struct VaultThumbnailView: View {
    @Environment(MainAppLink.self) private var mainApp
    let itemID: String
    let entryID: String?
    let displayName: String
    let isDirectory: Bool
    let maxPixel: CGFloat
    let blurred: Bool

    @State private var image: NSImage?

    var body: some View {
        let key = PrivateVaultThumbnailCache.cacheKey(
            itemID: itemID, entryID: entryID, maxPixel: Int(maxPixel))
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.6))
            if isDirectory {
                Image(systemName: "folder.fill")
                    .font(.system(size: maxPixel > 150 ? 38 : 20))
                    .foregroundStyle(.blue)
            } else if let image {
                GeometryReader { proxy in
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                        .clipped()
                        .blur(radius: blurred ? 16 : 0)
                }
            } else {
                Image(systemName: fallbackSymbol)
                    .font(.system(size: maxPixel > 150 ? 28 : 16))
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: key) {
            guard !isDirectory else { return }
            if let warm = PrivateVaultThumbnailCache.cached(key: key) {
                image = warm
                return
            }
            guard let data = await mainApp.fetchVaultThumbnail(
                itemID: itemID, entryID: entryID, maxPixel: Int(maxPixel)),
                let decoded = NSImage(data: data)
            else { return }
            PrivateVaultThumbnailCache.store(decoded, key: key)
            image = decoded
        }
    }

    private var fallbackSymbol: String {
        let ext = (displayName as NSString).pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) { return "film" }
        if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff"].contains(ext) { return "photo" }
        return "doc.fill"
    }
}

private func vaultBadgeLabel(for fileName: String) -> String {
    let ext = (fileName as NSString).pathExtension.lowercased()
    if ["mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"].contains(ext) { return "Video" }
    if ["jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff"].contains(ext) { return "Image" }
    return ext.isEmpty ? "File" : ext.uppercased()
}

private func vaultBadgeColor(for label: String) -> Color {
    switch label {
    case "Video": return .purple
    case "Image": return .teal
    default: return .gray
    }
}
