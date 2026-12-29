import AppKit
import SwiftUI

/// Separate in-memory thumbnail cache for decrypted vault previews, purged whenever the vault locks.
@MainActor
private enum PrivateVaultThumbnailCache {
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
}

private enum VaultConfirmation: Identifiable {
    case move(VaultImportRequest)
    case restore(PrivateVaultService.Item)
    case delete(PrivateVaultService.Item)

    var id: String {
        switch self {
        case .move(let request): "move:\(request.id)"
        case .restore(let item): "restore:\(item.id)"
        case .delete(let item): "delete:\(item.id)"
        }
    }
}

struct PrivateVaultSettingsView: View {
    @Environment(MainAppLink.self) private var mainApp
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    @AppStorage("privateVaultViewMode") private var viewModeRaw = "grid"
    @AppStorage("privateVaultBlurPreviews") private var blurPreviews = false

    @State private var searchQuery = ""
    @State private var recoveryInput = ""
    @State private var openFolderID: String?
    @State private var openBatch: String?
    @State private var pendingBatch: String?
    @State private var confirmation: VaultConfirmation?
    @State private var folderSubpath = ""
    @State private var showingScanner = false
    @State private var selectedItemID: String?
    @State private var gridColumns = 4
    @State private var keyMonitor: Any?
    @State private var selection = FileBatchSelection<String>()

    private var surfaceStyle: SettingsSurfaceStyle {
        SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
    }

    private var vault: PrivateVaultService.Status {
        var status = mainApp.status.privateVault
        status.items = mainApp.vaultItems
        return status
    }
    private var filter: VaultPageFilter {
        .init(query: searchQuery, batch: openBatch, folderID: openFolderID, subpath: folderSubpath)
    }
    private var listing: VaultListing { mainApp.vaultPage?.listing ?? VaultListing() }
    private var choices: [String] { listing.items.filter(\.isEncrypted).map(\.id) }
    private var moving: Bool { mainApp.status.vaultImport?.isRunning == true || selection.busy }

    private func selectItem(_ item: PrivateVaultService.Item) {
        selectedItemID = item.id
        NSApp.keyWindow?.makeFirstResponder(nil)
        selection.click(item.id, among: choices)
    }

    private func performBatch(_ action: FileBatchAction) {
        let revision = vault.itemsRevision
        let scope = filter
        selection.performVaultAction(
            action, visible: choices, revision: revision,
            isCurrent: {
                vault.isUnlocked && vault.itemsRevision == revision && mainApp.vaultPage?.filter == scope
            }, execute: mainApp.performVaultBatch, release: mainApp.finishVaultShare)
    }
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
        .alert(item: $confirmation, content: confirmationAlert)
        .onChange(of: vault.isUnlocked) { _, unlocked in
            if !unlocked {
                selection.cancel()
                removeKeyMonitor()
                PrivateVaultThumbnailCache.purge()
                openFolderID = nil
                openBatch = nil
                pendingBatch = nil
                confirmation = nil
                recoveryInput = ""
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
            selection.cancel()
            confirmation = nil
            PrivateVaultThumbnailCache.purge()
            openBatch = pendingBatch
            pendingBatch = nil
            openFolderID = nil
            folderSubpath = ""
            searchQuery = ""
            ensureValidSelection()
        }
        .onChange(of: showingScanner) { _, scanning in
            selection.cancel()
            if scanning {
                removeKeyMonitor()
            } else if vault.isUnlocked {
                ensureValidSelection()
                installKeyMonitorIfNeeded()
            }
        }
        .onChange(of: openBatch) { _, _ in ensureValidSelection() }
        .onChange(of: openFolderID) { _, _ in ensureValidSelection() }
        .onChange(of: folderSubpath) { _, _ in ensureValidSelection() }
        .onChange(of: vault.hiddenVaultRevealed) { _, _ in ensureValidSelection() }
        .onChange(of: filter) { _, next in
            selection.cancel()
            mainApp.showVaultPage(next)
        }
        .onChange(of: vault.itemsRevision) {
            if selection.share.isPresented { selection.cancel() }
            if case .restore = confirmation { confirmation = nil }
            if case .delete = confirmation { confirmation = nil }
        }
        .onChange(of: choices) { _, ids in
            if mainApp.vaultPage != nil { selection.retain(ids) }
        }
        .onChange(of: mainApp.vaultPage?.nextOffset) { _, _ in
            guard let page = mainApp.vaultPage, page.filter == filter else { return }
            if openFolderID != nil && page.folder == nil {
                openFolderID = nil
                folderSubpath = ""
            } else if openBatch != nil && page.totalCount == 0 && openFolderID == nil && searchQuery.isEmpty {
                openBatch = nil
            }
            ensureValidSelection()
        }
        .onChange(of: searchQuery) { _, newValue in
            if let route = VaultShortcut.parse(newValue) {
                mainApp.send(route.hidden ? .enterHiddenVault : .exitHiddenVault)
                openBatch = nil
                openFolderID = nil
                folderSubpath = ""
                searchQuery = ""
                NSApp.keyWindow?.makeFirstResponder(nil)
            } else {
                ensureValidSelection()
            }
        }
        .onAppear {
            mainApp.setVaultPaneVisible(true)
            if vault.isUnlocked && !showingScanner {
                ensureValidSelection()
                installKeyMonitorIfNeeded()
            }
        }
        .onDisappear {
            selection.cancel()
            mainApp.send(.closeVaultQuickLook)
            mainApp.setVaultPaneVisible(false)
            removeKeyMonitor()
            PrivateVaultThumbnailCache.purge()
            recoveryInput = ""
            confirmation = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: AppCore.memoryPressureNotification)) { _ in
            PrivateVaultThumbnailCache.purge()
        }
    }

    private var lockedView: some View {
        let style = surfaceStyle
        return ScrollView {
            VStack(spacing: Theme.Spacing.lg) {
                Spacer(minLength: 28)
                VStack(spacing: Theme.Spacing.md) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(style.controlFill)
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(style.cardRimGradient, lineWidth: style.cardStrokeWidth)
                        Image(systemName: "lock.square.stack.fill")
                            .font(.system(size: 30, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .frame(width: 60, height: 60)
                    .accessibilityHidden(true)

                    VStack(spacing: Theme.Spacing.xs) {
                        Text(verbatim: "Private Vault is Locked")
                            .font(.title3.weight(.semibold))
                        Text(verbatim: lockedSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .monospacedDigit()
                            .frame(maxWidth: 340)
                    }

                    if vault.needsRecoveryCode {
                        VStack(spacing: Theme.Spacing.sm) {
                            SecureField("Enter recovery code", text: $recoveryInput)
                                .textFieldStyle(.plain)
                                .font(.system(.callout, design: .monospaced))
                                .padding(.horizontal, Theme.Spacing.md)
                                .frame(maxWidth: 340, minHeight: 34)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(style.controlFill))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
                                .accessibilityLabel("Recovery code")
                                .onSubmit {
                                    guard !recoveryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                                    mainApp.send(.unlockVaultWithRecovery(recoveryInput))
                                    recoveryInput = ""
                                }
                            Button("Unlock with Recovery Code") {
                                mainApp.send(.unlockVaultWithRecovery(recoveryInput))
                                recoveryInput = ""
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(recoveryInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                        .padding(.top, Theme.Spacing.xs)
                    } else {
                        Button {
                            mainApp.send(.unlockVault)
                        } label: {
                            Label("Unlock with Touch ID", systemImage: "touchid")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .padding(.top, Theme.Spacing.xs)
                    }

                    if let error = vault.lastError {
                        HStack(spacing: Theme.Spacing.xs) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text(verbatim: error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                                .multilineTextAlignment(.leading)
                        }
                        .padding(.horizontal, Theme.Spacing.md)
                        .padding(.vertical, Theme.Spacing.sm)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.orange.opacity(style.isDark ? 0.12 : 0.08)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.orange.opacity(style.highContrast ? 0.65 : 0.28), lineWidth: style.hairlineWidth))
                    }
                }
                .padding(.horizontal, 32)
                .padding(.vertical, 32)
                .frame(maxWidth: 460)
                .settingsCardSurface(cornerRadius: Theme.Radius.settingsCard)

                Text(
                    verbatim: "Moving an item removes it from its original folder. Restore returns it to that folder. The encrypted data remains on disk. Existing backups and other copies stay separate."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 440)
                Spacer(minLength: 28)
            }
            .frame(maxWidth: .infinity, minHeight: 380)
            .padding(.horizontal, 24)
        }
        .background(SettingsDetailBackdrop())
    }

    private var lockedSubtitle: String {
        if !vault.isEncryptedStorage && vault.itemCount > 0 {
            return "\(vault.itemCount.formatted()) existing item\(vault.itemCount == 1 ? "" : "s") will be encrypted safely after you unlock."
        }
        return "Unlock to access your encrypted files and folders."
    }

    private var unlockedView: some View {
        let style = surfaceStyle
        return VStack(spacing: 0) {
            toolbar
            SettingsHairline()
            if let recoveryCode = vault.pendingRecoveryCode {
                VaultRecoveryBanner(code: recoveryCode) { mainApp.send(.dismissVaultRecoveryCode) }
            }
            if let progress = vault.migrationProgress {
                HStack(spacing: Theme.Spacing.sm) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: progress)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(style.isDark ? 0.10 : 0.07))
                .overlay(alignment: .bottom) { SettingsHairline() }
            }
            if let error = vault.lastError {
                HStack(spacing: Theme.Spacing.sm) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(verbatim: error)
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(style.isDark ? 0.11 : 0.08))
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.orange.opacity(style.highContrast ? 0.65 : 0.25))
                        .frame(height: style.hairlineWidth)
                }
            }
            if let progress = mainApp.status.vaultImport {
                importProgress(progress)
            }
            if vault.viewingHiddenVault || activeFolder != nil || openBatch != nil {
                if !showingScanner {
                    breadcrumbBar
                    SettingsHairline()
                }
            }
            if !showingScanner && (!choices.isEmpty || selection.busy || selection.summary != nil) {
                FileBatchBar(selection: selection, choices: choices, vault: true,
                             processed: vault.batchProgress?.processed,
                             onFocus: { NSApp.keyWindow?.makeFirstResponder(nil) }, perform: performBatch)
                    .disabled(mainApp.status.vaultImport?.isRunning == true || vault.migrationProgress != nil)
            }
            if !showingScanner, let page = mainApp.vaultPage {
                VaultPageControls(first: page.offset, next: page.nextOffset, count: page.totalCount) {
                    selection.cancel()
                    mainApp.showVaultPage(filter, offset: $0)
                }
                .disabled(moving)
            }
            if showingScanner {
                VaultSmartScannerView { confirmation = .move($0) }
            } else if mainApp.vaultPage == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let folder = activeFolder {
                folderContent(folder).disabled(moving)
            } else {
                rootContent.disabled(moving)
            }
        }
        .background(SettingsDetailBackdrop())
    }

    private func importProgress(_ progress: VaultImportCoordinator.Progress) -> some View {
        let style = surfaceStyle
        let completedAll = !progress.isRunning && progress.moved == progress.total && progress.error == nil
        let accent: Color = completedAll ? .green : (progress.isRunning ? .accentColor : .orange)
        return HStack(spacing: Theme.Spacing.md) {
            if progress.isRunning {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: completedAll ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(accent)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                HStack(spacing: 6) {
                    Text(verbatim: "\(progress.moved.formatted()) of \(progress.total.formatted()) moved to \(progress.destination)")
                        .font(.callout.weight(.medium))
                        .monospacedDigit()
                        .lineLimit(2)
                    if let fileName = progress.failedFileName, !progress.isRunning {
                        SettingsStatusBadge(title: fileName, tint: .orange)
                    }
                }
                if progress.isRunning {
                    ProgressView(value: Double(progress.moved), total: Double(max(1, progress.total)))
                        .progressViewStyle(.linear)
                    if progress.isStopping {
                        Text("Stopping after the current item…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if let error = progress.error {
                    Text(
                        verbatim: progress.hasPartialCommitWarning || progress.remaining == 0
                            ? error
                            : "\(error) \(progress.remaining.formatted()) remaining item\(progress.remaining == 1 ? "" : "s") stayed in the review list."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if progress.isStopping && progress.moved < progress.total {
                    Text(
                        verbatim: "Stopped · \(progress.remaining.formatted()) remaining item\(progress.remaining == 1 ? "" : "s") stayed in the review list. Completed moves are in the vault."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                } else if completedAll {
                    Text("All selected items were encrypted and moved.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: Theme.Spacing.md)
            if progress.isRunning {
                Button(progress.isStopping ? "Stopping…" : "Stop") { mainApp.send(.cancelVaultImport) }
                    .disabled(progress.isStopping)
            } else {
                if progress.moved > 0 {
                    Button("Show in Vault") { showDestination(progress) }
                }
                Button("Done") { mainApp.send(.dismissVaultImport) }
            }
        }
        .controlSize(.small)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(accent.opacity(style.isDark ? 0.10 : 0.07))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(accent.opacity(style.highContrast ? 0.55 : 0.22))
                .frame(height: style.hairlineWidth)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Vault move progress")
    }

    private func showDestination(_ progress: VaultImportCoordinator.Progress) {
        searchQuery = ""
        openFolderID = nil
        folderSubpath = ""
        let hidden = progress.target == .hidden
        if hidden == vault.viewingHiddenVault {
            openBatch = progress.batchFolder
        } else {
            pendingBatch = progress.batchFolder
            mainApp.send(hidden ? .enterHiddenVault : .exitHiddenVault)
        }
        showingScanner = false
        mainApp.send(.dismissVaultImport)
    }

    private func confirmationAlert(_ action: VaultConfirmation) -> Alert {
        switch action {
        case .move(let request):
            return Alert(
                title: Text(verbatim: request.confirmationTitle),
                message: Text(verbatim: request.confirmationDetail),
                primaryButton: .default(Text("Move")) { mainApp.send(.importVaultItems(request)) },
                secondaryButton: .cancel())
        case .restore(let item):
            return Alert(
                title: Text(verbatim: "Restore “\(item.originalName)”?"),
                message: Text(verbatim: "This item will leave the vault and become visible in \(item.originalParentPath)."),
                primaryButton: .default(Text("Restore")) { mainApp.send(.restoreVaultItem(item.id)) },
                secondaryButton: .cancel())
        case .delete(let item):
            return Alert(
                title: Text(verbatim: "Permanently delete “\(item.originalName)”?"),
                message: Text("This removes the vault copy and cannot be undone."),
                primaryButton: .destructive(Text("Delete Permanently")) { mainApp.send(.deleteVaultItem(item.id)) },
                secondaryButton: .cancel())
        }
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
                Menu {
                    Button("Add Files…") { addItems(foldersOnly: false) }
                    Button("Add Folder…") { addItems(foldersOnly: true) }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .fixedSize()
                .disabled(moving || vault.pendingRecoveryCode != nil || vault.migrationProgress != nil || activeFolder != nil)
                .help("Move files or folders into the current vault folder")
                TextField("Search vault…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(minWidth: 110, maxWidth: 190)
            }
            Spacer()
            if !showingScanner {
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
        let style = surfaceStyle
        return HStack(spacing: 8) {
            Button {
                if !folderSubpath.isEmpty {
                    let parts = folderSubpath.split(separator: "/").dropLast()
                    folderSubpath = parts.joined(separator: "/")
                } else if openFolderID != nil {
                    openFolderID = nil
                } else if openBatch != nil {
                    openBatch = nil
                } else if vault.viewingHiddenVault {
                    mainApp.send(.exitHiddenVault)
                }
                searchQuery = ""
            } label: {
                Label("Back", systemImage: "chevron.left")
                    .font(.caption.weight(.medium))
            }
            .buttonStyle(.borderless)

            if vault.viewingHiddenVault {
                SettingsStatusBadge(title: "Hidden Vault", systemImage: "eye.slash.fill", tint: .indigo)
            }

            Text(verbatim: breadcrumbText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(style.isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.025))
    }

    private var breadcrumbText: String {
        var parts: [String] = [vault.viewingHiddenVault ? "Hidden Vault" : "Private Vault"]
        if let openBatch { parts.append(openBatch) }
        if let folder = activeFolder {
            parts.append(folder.originalName)
            if !folderSubpath.isEmpty {
                parts.append(contentsOf: folderSubpath.split(separator: "/").map(String.init))
            }
        }
        return parts.joined(separator: "  ›  ")
    }

    private var showsHiddenVaultTile: Bool {
        openBatch == nil && vault.hiddenVaultRevealed && !vault.viewingHiddenVault
    }

    private var visibleNavIDs: [String] {
        if let folder = activeFolder {
            return folderChildren(of: folder, at: folderSubpath).map(\.id)
        }
        var ids: [String] = []
        if showsHiddenVaultTile { ids.append("portal:hidden-vault") }
        let entries = listing
        ids.append(contentsOf: entries.batches.map(\.id))
        ids.append(contentsOf: entries.items.map(\.id))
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
                guard vault.isUnlocked, !showingScanner, confirmation == nil,
                    NSApp.modalWindow == nil, !(NSApp.keyWindow?.firstResponder is NSTextView)
                else { return false }
                if selection.handleKey(event, focused: selectedItemID, choices: choices, browsing: !moving) {
                    return true
                }
                return handleKey(keyCode: keyCode, hasModifiers: hasModifiers)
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
        guard vault.isUnlocked, !showingScanner, !moving, confirmation == nil, !hasModifiers else { return false }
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
            } else if openBatch != nil {
                openBatch = nil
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
            searchQuery = ""
            case .file(let entry):
                mainApp.send(.toggleVaultQuickLook(folder.id, entryID: entry.id))
            }
            return
        }
        if id == "portal:hidden-vault" {
            mainApp.send(.enterHiddenVault)
            return
        }
        if let folder = listing.batches.first(where: { $0.id == id }) {
            browseBatch(folder)
            return
        }
        guard let item = listing.items.first(where: { $0.id == id }) else { return }
        if item.isDirectory {
            openFolderID = item.id
            folderSubpath = ""
            searchQuery = ""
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
        if let folder = listing.batches.first(where: { $0.id == id }) {
            browseBatch(folder)
            return
        }
        guard let item = listing.items.first(where: { $0.id == id }) else { return }
        openRootItem(item)
    }

    private func browseBatch(_ folder: VaultListing.Batch) {
        openBatch = folder.name
        searchQuery = ""
        NSApp.keyWindow?.makeFirstResponder(nil)
        ensureValidSelection()
    }

    @ViewBuilder
    private var rootContent: some View {
        let entries = listing
        let items = entries.items
        if items.isEmpty && entries.batches.isEmpty && !showsHiddenVaultTile {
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
                                VaultFolderGridTile(
                                    selected: selectedItemID == "portal:hidden-vault",
                                    onSelect: { selectedItemID = "portal:hidden-vault" },
                                    onOpen: { mainApp.send(.enterHiddenVault) })
                                    .id("portal:hidden-vault")
                            }
                            ForEach(entries.batches) { folder in
                                VaultFolderGridTile(
                                    batch: folder,
                                    selected: selectedItemID == folder.id,
                                    onSelect: { selectedItemID = folder.id },
                                    onOpen: { browseBatch(folder) })
                                    .id(folder.id)
                            }
                            ForEach(items) { item in
                                VaultGridCard(
                                    item: item,
                                    selected: selectedItemID == item.id,
                                    blurred: blurPreviews,
                                    canMoveToHidden: vault.hiddenVaultRevealed && !vault.viewingHiddenVault,
                                    isInsideHidden: vault.viewingHiddenVault,
                                    onSelect: { selectItem(item) },
                                    onOpen: { openRootItem(item) },
                                    onQuickLook: {
                                        selectedItemID = item.id
                                        mainApp.send(.toggleVaultQuickLook(item.id, entryID: nil))
                                    },
                                    onRestore: { confirmation = .restore(item) },
                                    onMoveVaultKind: { target in
                                        mainApp.send(.moveVaultItemToKind(item.id, target))
                                    },
                                    onDelete: { confirmation = .delete(item) })
                                    .batchCheckbox(selection, id: item.isEncrypted ? item.id : nil,
                                                   name: item.originalName, grid: true) { selectItem(item) }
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
                            VaultFolderListTile(
                                selected: selectedItemID == "portal:hidden-vault",
                                onSelect: { selectedItemID = "portal:hidden-vault" },
                                onOpen: { mainApp.send(.enterHiddenVault) })
                                .id("portal:hidden-vault")
                        }
                        ForEach(entries.batches) { folder in
                            VaultFolderListTile(
                                batch: folder,
                                selected: selectedItemID == folder.id,
                                onSelect: { selectedItemID = folder.id },
                                onOpen: { browseBatch(folder) })
                                .id(folder.id)
                        }
                        ForEach(items) { item in
                            VaultListRow(
                                item: item,
                                selected: selectedItemID == item.id,
                                blurred: blurPreviews,
                                canMoveToHidden: vault.hiddenVaultRevealed && !vault.viewingHiddenVault,
                                isInsideHidden: vault.viewingHiddenVault,
                                onSelect: { selectItem(item) },
                                onOpen: { openRootItem(item) },
                                onQuickLook: {
                                    selectedItemID = item.id
                                    mainApp.send(.toggleVaultQuickLook(item.id, entryID: nil))
                                },
                                onRestore: { confirmation = .restore(item) },
                                onMoveVaultKind: { target in
                                    mainApp.send(.moveVaultItemToKind(item.id, target))
                                },
                                onDelete: { confirmation = .delete(item) })
                                .batchCheckbox(selection, id: item.isEncrypted ? item.id : nil,
                                               name: item.originalName, grid: false) { selectItem(item) }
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
        VStack {
            Spacer()
            if !searchQuery.isEmpty {
                SettingsEmptyState(
                    systemImage: "magnifyingglass",
                    title: "No matching items",
                    subtitle: "Try a different name or clear the search filter.")
            } else if vault.viewingHiddenVault {
                SettingsEmptyState(
                    systemImage: "eye.slash.fill",
                    title: "Hidden Vault is empty",
                    subtitle: "Use Smart Scanner or add files here. Type PVH followed by a space in the launcher to return.",
                    tint: .indigo)
            } else {
                SettingsEmptyState(
                    systemImage: "tray",
                    title: "Your Private Vault is empty",
                    subtitle: "Add files or whole folders here, or choose Move to Private Vault in File Search (⌘K).",
                    tint: .indigo)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func openRootItem(_ item: PrivateVaultService.Item) {
        if item.isDirectory {
            openFolderID = item.id
            folderSubpath = ""
            searchQuery = ""
        } else {
            mainApp.send(.openVaultItem(item.id, entryID: nil))
        }
    }

    private func openFolderChild(folderID: String, child: FolderChild) {
        switch child.kind {
        case .subfolder(let fullSubpath):
            folderSubpath = fullSubpath
            searchQuery = ""
        case .file(let entry):
            mainApp.send(.openVaultItem(folderID, entryID: entry.id))
        }
    }

    private func folderChildren(of folder: PrivateVaultService.Item, at subpath: String) -> [FolderChild] {
        mainApp.vaultPage?.children ?? []
    }

    private func addItems(foldersOnly: Bool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = foldersOnly
        panel.canChooseFiles = !foldersOnly
        panel.allowsMultipleSelection = true
        panel.prompt = "Review Move"
        panel.message = foldersOnly
            ? "Choose folders to encrypt and move inside your vault."
            : "Choose files to encrypt and move inside your vault."
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        let target: PrivateVaultService.VaultKind = vault.viewingHiddenVault ? .hidden : .standard
        guard !panel.urls.isEmpty else { return }
        confirmation = .move(
            VaultImportRequest(paths: panel.urls.map(\.path), target: target, batchFolder: openBatch))
    }
}

private typealias FolderChild = VaultListing.Child

private struct VaultFolderGridTile: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    var batch: VaultListing.Batch? = nil
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
        let isHiddenPortal = batch == nil
        let tileTint: Color = isHiddenPortal ? .indigo : .blue
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(tileTint.opacity(style.isDark ? 0.16 : 0.11))
                Image(systemName: isHiddenPortal ? "folder.badge.gearshape" : "folder.fill")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(tileTint)
            }
            .frame(minWidth: 0, maxWidth: .infinity)
            .frame(height: 112)
            .clipped()
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        tileTint.opacity(style.highContrast ? 0.60 : 0.28),
                        lineWidth: style.hairlineWidth))

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: batch?.name ?? "Hidden Vault")
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: batch?.detail ?? "Protected container")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .monospacedDigit()
            }

            HStack {
                Button("Open", action: onOpen)
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .tint(tileTint)
                Spacer()
            }
        }
        .padding(8)
        .frame(minWidth: 0, maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(selected ? tileTint.opacity(style.isDark ? 0.20 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    selected ? Color.accentColor : tileTint.opacity(style.highContrast ? 0.65 : 0.26),
                    lineWidth: selected ? 1.75 : style.hairlineWidth))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct VaultFolderListTile: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    var batch: VaultListing.Batch? = nil
    let selected: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
        let isHiddenPortal = batch == nil
        let tileTint: Color = isHiddenPortal ? .indigo : .blue
        HStack(spacing: Theme.Spacing.md) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tileTint.opacity(style.isDark ? 0.16 : 0.12))
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        tileTint.opacity(style.highContrast ? 0.55 : 0.28),
                        lineWidth: style.hairlineWidth)
                Image(systemName: isHiddenPortal ? "folder.badge.gearshape" : "folder.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(tileTint)
            }
            .frame(width: 44, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: batch?.name ?? "Hidden Vault")
                    .fontWeight(.semibold)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: batch?.detail ?? "Protected container · click Open or press Space")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer()
            Button("Open", action: onOpen)
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .tint(tileTint)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(selected ? tileTint.opacity(style.isDark ? 0.22 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    selected ? Color.accentColor : tileTint.opacity(style.highContrast ? 0.60 : 0.24),
                    lineWidth: selected ? 1.5 : style.hairlineWidth))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: onOpen)
        .onTapGesture {
            NSApp.keyWindow?.makeFirstResponder(nil)
            onSelect()
        }
    }
}

private struct VaultGridCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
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
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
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
                            .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))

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
                .fill(selected ? Color.accentColor.opacity(style.isDark ? 0.20 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : style.cardStroke, lineWidth: selected ? 1.75 : style.hairlineWidth))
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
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
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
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
                        .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(verbatim: item.originalName)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.isDirectory {
                        SettingsStatusBadge(title: "Folder", tint: .blue)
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
                .fill(selected ? Color.accentColor.opacity(style.isDark ? 0.20 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : style.cardStroke, lineWidth: selected ? 1.5 : style.hairlineWidth))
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    let parentItemID: String
    let child: FolderChild
    let selected: Bool
    let blurred: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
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
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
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
                .fill(selected ? Color.accentColor.opacity(style.isDark ? 0.20 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : style.cardStroke, lineWidth: selected ? 1.75 : style.hairlineWidth))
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage(LauncherGlassStyle.depthKey) private var glassDepth = LauncherGlassStyle.defaultDepth
    let parentItemID: String
    let child: FolderChild
    let selected: Bool
    let blurred: Bool
    let onSelect: () -> Void
    let onOpen: () -> Void

    var body: some View {
        let style = SettingsSurfaceStyle(
            isDark: colorScheme == .dark,
            highContrast: contrast == .increased,
            reduceTransparency: reduceTransparency,
            depth: glassDepth)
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
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(style.hairlineColor, lineWidth: style.hairlineWidth))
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
                .fill(selected ? Color.accentColor.opacity(style.isDark ? 0.20 : 0.14) : style.cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(selected ? Color.accentColor : style.cardStroke, lineWidth: selected ? 1.5 : style.hairlineWidth))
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

    @State private var loaded: (id: String, image: NSImage)?

    var body: some View {
        let kind: PrivateVaultService.VaultKind = mainApp.status.privateVault.viewingHiddenVault ? .hidden : .standard
        let key = PrivateVaultThumbnailCache.cacheKey(
            itemID: itemID, entryID: entryID, maxPixel: Int(maxPixel), vaultKind: kind)
            + "|\(mainApp.status.vaultItemsRevision)"
        let taskID = "\(key)|\(mainApp.status.privateVault.isUnlocked)|\(mainApp.status.privateVault.viewingHiddenVault)"
        ZStack {
            Rectangle().fill(.quaternary.opacity(0.6))
            if isDirectory {
                Image(systemName: "folder.fill")
                    .font(.system(size: maxPixel > 150 ? 38 : 20))
                    .foregroundStyle(.blue)
            } else if let loaded, loaded.id == key {
                GeometryReader { proxy in
                    Image(nsImage: loaded.image)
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
        .task(id: taskID) {
            loaded = nil
            guard !isDirectory, mainApp.status.privateVault.isUnlocked else { return }
            if let warm = PrivateVaultThumbnailCache.cached(key: key) {
                loaded = (key, warm)
                return
            }
            let revision = mainApp.status.vaultItemsRevision
            guard let data = await mainApp.fetchVaultThumbnail(
                itemID: itemID, entryID: entryID, maxPixel: Int(maxPixel)),
                !Task.isCancelled, mainApp.status.privateVault.isUnlocked,
                mainApp.status.vaultItemsRevision == revision,
                mainApp.vaultItems.contains(where: { $0.id == itemID }),
                let decoded = NSImage(data: data)
            else { return }
            PrivateVaultThumbnailCache.store(decoded, key: key)
            loaded = (key, decoded)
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

struct VaultPageControls: View {
    let first: Int
    let next: Int
    let count: Int
    let show: (Int) -> Void

    var body: some View {
        if first > 0 || next < count {
            HStack(spacing: 12) {
                Button { show(max(0, first - VaultItemsPage.size)) } label: {
                    Label("Previous Page", systemImage: "chevron.left")
                }
                .disabled(first == 0)
                Text(verbatim: "\((first + 1).formatted())–\(next.formatted()) / \(count.formatted())")
                    .monospacedDigit()
                Button { show(next) } label: {
                    Label("Next Page", systemImage: "chevron.right")
                }
                .disabled(next >= count)
            }
            .labelStyle(.iconOnly)
            .controlSize(.small)
            .font(.caption)
            .padding(.vertical, 4)
        }
    }
}
