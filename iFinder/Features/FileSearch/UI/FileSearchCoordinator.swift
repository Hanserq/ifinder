import AppKit
import AVFoundation
import Darwin
import SwiftUI
import FileIndexing

@MainActor
final class FileSearchCoordinator {
    private let settings: AppSettings
    private let appIndex: AppIndex
    private let session: FileSearchSession
    private let indexer: FileIndexer
    private let palette: PaletteState
    private let paletteCoordinator: PaletteCoordinator
    private let windowController: PaletteWindowController
    private var sceneTask: Task<Void, Never>?
    private var playbackTask: Task<Void, Never>?
    private var sceneWindow: AppWindowController?
    private var sharePicker: NSSharingServicePicker?
    private unowned let core: AppCore

    init(
        settings: AppSettings, appIndex: AppIndex, session: FileSearchSession,
        indexer: FileIndexer, palette: PaletteState, paletteCoordinator: PaletteCoordinator,
        windowController: PaletteWindowController, core: AppCore
    ) {
        self.settings = settings
        self.appIndex = appIndex
        self.session = session
        self.indexer = indexer
        self.palette = palette
        self.paletteCoordinator = paletteCoordinator
        self.windowController = windowController
        self.core = core
        indexer.onIndexChanged = { [weak self, weak session, weak indexer] in
            if indexer?.hasIndex != true { self?.clearScenes() }
            if let self, indexer?.hasIndex == true {
                self.core.fileSearchHistory.restrict(to: self.currentPolicy())
                if self.settings.fileContentSearchEnabled { self.applyContentSettings() }
            } else if let self, indexer?.status == .needsAccess {
                self.core.fileSearchHistory.restrict(to: nil)
                self.core.contentIndex.apply(enabled: false, policy: self.currentPolicy(), modelPath: "")
            }
            session?.refresh(clearResults: indexer?.hasIndex != true)
        }
        indexer.onRecentChanged = { [weak session] in session?.refreshRecent() }
        indexer.onFoldersChanged = { [weak self] folders in
            self?.core.contentIndex.refreshFolders(folders)
        }
    }

    func applyEnabled() {
        appIndex.setCommandsVisible([.searchFiles], settings.fileSearchEnabled)
        if settings.fileSearchEnabled {
            indexer.apply(currentPolicy())
        }
        core.fileSearchHistory.restrict(to: settings.fileSearchEnabled ? currentPolicy() : nil)
        indexer.setEnabled(settings.fileSearchEnabled)
        applyContentSettings()
        guard !settings.fileSearchEnabled else { return }
        clearScenes()
        session.cancel()
        if palette.mode == .fileSearch { palette.prepare(mode: .launcher) }
    }

    func applyPolicy() {
        clearScenes()
        let policy = currentPolicy()
        core.fileSearchHistory.restrict(to: settings.fileSearchEnabled ? policy : nil)
        indexer.apply(policy)
        if settings.fileSearchEnabled { session.refresh(clearResults: true) }
        core.contentIndex.apply(
            enabled: settings.fileSearchEnabled && settings.fileContentSearchEnabled && indexer.status != .needsAccess,
            policy: policy,
            modelPath: settings.fileContentModelPath,
            allowBattery: settings.fileContentIndexOnBattery)
    }

    func applyContentSettings() {
        core.contentIndex.apply(
            enabled: settings.fileSearchEnabled && settings.fileContentSearchEnabled && indexer.status != .needsAccess,
            policy: currentPolicy(),
            modelPath: settings.fileContentModelPath,
            allowBattery: settings.fileContentIndexOnBattery)
        session.refresh(clearResults: true)
    }

    private func currentPolicy() -> FileSearchPolicy {
        FileSearchPolicy(
            scopes: settings.fileSearchScopes,
            ignorePatterns: settings.fileSearchEffectiveIgnorePatterns,
            includesHiddenFiles: settings.fileSearchIncludesHiddenFiles,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
    }

    var showsFilesInLauncher: Bool {
        settings.fileSearchEnabled && settings.fileSearchShowInLauncher
    }

    var favoriteFiles: [FileSearchResult] {
        guard settings.fileSearchEnabled else { return [] }
        let policy = currentPolicy()
        return core.favorites.files(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
            .filter { policy.allowsHistory(at: $0.id) }
    }

    /// Borrows the screen's session, so Search Files then opens on the request already answered.
    func searchFromLauncher(_ query: String) {
        guard showsFilesInLauncher, FileSearchQuery.answersLauncher(query) else {
            session.cancel()
            return
        }
        session.search(query)
    }

    /// Checks the switch before reading the session, so with it off the launcher observes nothing.
    func launcherFiles(for query: String) -> [FileSearchResult] {
        guard settings.fileSearchEnabled, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return []
        }
        let results = showsFilesInLauncher && FileSearchQuery.answersLauncher(query) ? session.results : []
        return FileSearchQuery.launcherResults(query, favorites: favoriteFiles, indexed: results)
    }

    func applyLauncherFiles() {
        guard palette.mode == .launcher else { return }
        searchFromLauncher(palette.query)
    }

    func rebuildIndex() {
        indexer.rebuild()
    }

    func openFullDiskAccessSettings() {
        paletteCoordinator.hidePalette(restoreFocus: false)
        Permissions.openFullDiskAccessSettings()
    }

    /// `query` is the fallback row's: the screen opens already narrowed to what was typed.
    func show(query: String = "") {
        guard settings.fileSearchEnabled else { return }
        indexer.refreshAccess(probeRoots: true)
        paletteCoordinator.togglePalette(mode: .fileSearch, seeding: query.isEmpty ? nil : query)
    }

    private func clearScenes() {
        sceneTask?.cancel()
        playbackTask?.cancel()
        sceneWindow?.close()
        core.videoScenes.clear()
    }

    func toggleIndexing(_ file: FileSearchResult) {
        if core.videoScenes.contains(file) {
            core.videoScenes.forget(file)
            sceneWindow?.close()
            session.refresh(clearResults: true)
            core.showMessage(String(localized: "Video removed from scene search"))
            return
        }
        guard sceneTask == nil else {
            core.showMessage(String(localized: "Another video is being indexed"))
            return
        }
        core.showProgress(String(localized: "Indexing video on this Mac…")) { [weak self] in
            self?.sceneTask?.cancel()
        }
        sceneTask = Task { [weak self] in
            guard let self else { return }
            defer { sceneTask = nil }
            do {
                try await core.videoScenes.add(file)
                session.refresh()
                core.showMessage(String(localized: "Video searchable until you quit"))
            } catch is CancellationError {
                core.hideProgress()
            } catch VideoSceneCatalog.Failure.capacity {
                core.showMessage(String(localized: "Remove a video before adding another"), tone: .danger)
            } catch VideoSceneCatalog.Failure.empty {
                core.showMessage(String(localized: "No searchable scenes found"))
            } catch {
                core.showMessage(String(localized: "Couldn’t index this video"), tone: .danger)
            }
        }
    }

    private func play(_ file: FileSearchResult, at moment: FileSearchResult.Moment) {
        playbackTask?.cancel()
        playbackTask = Task { [weak self] in
            guard let self else { return }
            let valid: Bool
            if core.videoScenes.contains(file) {
                valid = await core.videoScenes.isCurrent(file)
                if !valid {
                    core.videoScenes.forget(file)
                    session.refresh(clearResults: true)
                }
            } else {
                let url = file.url
                valid = await Task.detached(priority: .userInitiated) {
                    FileSearchLocalMedia.withoutMaterializing {
                        FileSearchLocalMedia.isLocalRegularFile(url)
                    }
                }.value
            }
            guard !Task.isCancelled else { return }
            guard valid, settings.fileSearchEnabled, currentPolicy().allowsHistory(at: file.id) else {
                core.showMessage(String(localized: "Video changed or unavailable"), tone: .danger)
                return
            }
            paletteCoordinator.hidePalette(restoreFocus: false)
            sceneWindow?.close()
            let window = AppWindowController(
                title: file.name + " · " + moment.timestamp,
                contentSize: CGSize(width: 800, height: 450),
                minimumSize: CGSize(width: 400, height: 225), resizable: true,
                activation: core.activationPolicy, closesOnEscape: true)
            sceneWindow = window
            window.show { ScenePlayback(url: file.url, startMS: moment.startMS) }
        }
    }

    func clearHistory() {
        core.fileSearchHistory.clear()
        session.refresh(clearResults: true)
        core.showMessage(String(localized: "Cleared file search history"))
    }

    func open(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        if let moment = result.moment, moment.isVideoMoment {
            return play(result, at: moment)
        }
        if let moment = result.moment,
            let pageNumber = moment.pageNumber,
            result.url.pathExtension.lowercased() == "pdf"
        {
            return openPDFPage(result, pageNumber: pageNumber)
        }
        paletteCoordinator.hidePalette(restoreFocus: false)
        Task {
            do {
                _ = try await NSWorkspace.shared.open(
                    result.url, configuration: NSWorkspace.OpenConfiguration())
            } catch {
                await core.showNotice(
                    title: String(localized: "Couldn’t Open \(result.name)"),
                    message: error.localizedDescription,
                    symbol: result.isDirectory ? "folder" : "doc", tone: .danger)
            }
        }
    }

    private func openPDFPage(_ file: FileSearchResult, pageNumber: Int) {
        guard FileSearchLocalMedia.isLocalRegularFile(file.url) else {
            core.showMessage(String(localized: "File changed or unavailable"), tone: .danger)
            return
        }
        paletteCoordinator.hidePalette(restoreFocus: false)
        sceneWindow?.close()
        let window = AppWindowController(
            title: file.name + " · p. \(pageNumber)",
            contentSize: CGSize(width: 820, height: 680),
            minimumSize: CGSize(width: 420, height: 320), resizable: true,
            activation: core.activationPolicy, closesOnEscape: true)
        sceneWindow = window
        window.show { PDFPageViewer(url: file.url, pageNumber: pageNumber) }
    }

    func showInFinder(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        paletteCoordinator.hidePalette(restoreFocus: false)
        AppLauncher.showInFinder(result.url)
    }

    func toggleQuickLook(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        let title: String? = result.moment.map { moment in
            "\(result.name) · \(moment.badgeText)"
        }
        let startMS = result.moment?.isVideoMoment == true ? result.moment?.startMS : nil
        windowController.quickLook.toggle(
            result.url, title: title, startMS: startMS,
            blurred: settings.fileSearchBlurPreviews)
    }

    func moveToVault(_ result: FileSearchResult) {
        Task { @MainActor in
            let vault = core.privateVault
            let wasLocked = !vault.status.isUnlocked
            if wasLocked {
                guard await vault.unlock(fromLauncher: true) else {
                    core.showMessage(vault.status.lastError ?? "Vault stayed locked", tone: .danger)
                    return
                }
            }
            if vault.status.pendingRecoveryCode != nil {
                palette.query = ""
                palette.resetVaultNavigation()
                vault.hideHiddenVault()
                palette.push(mode: .privateVault)
                return
            }
            defer { if wasLocked { vault.lockFromLauncher() } }
            guard await core.confirm(
                title: "Move “\(result.name)” to Private Vault?",
                message: "After verifying the encrypted copy, iFinder removes the original from its current folder. Restore it from Private Vault to bring it back.",
                symbol: "lock.shield", confirmTitle: "Move to Private Vault") else { return }
            core.showProgress("Moving to Private Vault…")
            let success = await vault.addFileAsync(from: result.url, moveOriginal: true, targetVault: .standard)
            core.hideProgress()
            if success {
                session.remove(result)
                core.showMessage(String(localized: "Moved to Private Vault"))
            } else {
                core.showMessage(vault.status.lastError ?? "Couldn’t move item to vault", tone: .danger)
            }
        }
    }

    @discardableResult
    func quickLookSelected() -> Bool {
        let rows = session.results
        let index = palette.clampedSelection(rowCount: rows.count)
        guard rows.indices.contains(index) else { return false }
        let result = rows[index]
        guard QuickLookPolicy.supports(result.url, isDirectory: result.isDirectory) else { return false }
        toggleQuickLook(result)
        return true
    }

    /// macOS's own share sheet, anchored to the palette's trailing edge so the row stays beside it.
    func share(_ result: FileSearchResult) {
        sharePicker?.delegate = nil
        sharePicker?.close()
        sharePicker = nil
        let url = result.url
        let resolved = url.resolvingSymlinksInPath()
        let protectedRoot = core.privateVault.vaultDirectory.deletingLastPathComponent()
        let policy = currentPolicy()
        guard url.isFileURL, url.host?.isEmpty != false, url.path != "/",
            PrivateVaultStorage.validComponent(url.lastPathComponent),
            policy.allowsHistory(at: result.id),
            !FileSearchPolicy.isInternalStorage(url.path),
            !FileSearchPolicy.isInternalStorage(resolved.path),
            !PrivateVaultStorage.contains(protectedRoot, url),
            !PrivateVaultStorage.contains(url, protectedRoot),
            !PrivateVaultStorage.contains(protectedRoot, resolved),
            !PrivateVaultStorage.contains(resolved, protectedRoot),
            let source = FileBatchSource(result, policy: policy, protectedRoot: protectedRoot),
            source.isCurrent,
            let provider = NSItemProvider(contentsOf: source.url),
            let anchor = paletteCoordinator.anchorView
        else { return }
        let picker = NSSharingServicePicker(items: [provider])
        sharePicker = picker
        picker.show(
            relativeTo: CGRect(
                x: anchor.bounds.maxX, y: anchor.bounds.midY, width: 0, height: 0),
            of: anchor, preferredEdge: .maxX)
    }

    func copyPath(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        Paster.copyPlainText(result.id)
        core.showMessage(String(localized: "Copied path"))
    }

    func copyName(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        Paster.copyPlainText(result.name)
        core.showMessage(String(localized: "Copied name"))
    }

    /// The file itself rather than its path, so Finder and Mail paste a copy of it.
    func copyFile(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        PasteboardFiles.write(result.url, to: .general)
        core.showMessage(String(localized: "Copied file"))
    }

    func pasteFile(_ result: FileSearchResult) {
        core.fileSearchHistory.record(result)
        Paster.pasteFile(result.url, into: paletteCoordinator.dismissForPaste())
    }

    func trash(_ result: FileSearchResult) {
        let url = result.url
        let isDirectory = result.isDirectory
        let pathID = result.id
        let policy = currentPolicy()
        let protectedRoot = core.privateVault.vaultDirectory.deletingLastPathComponent()
        Task {
            do {
                let allowed = try await Task.detached(priority: .userInitiated) { () -> Bool in
                    let resolved = url.resolvingSymlinksInPath()
                    var info = stat()
                    guard url.isFileURL, url.host?.isEmpty != false, url.path != "/",
                        PrivateVaultStorage.validComponent(url.lastPathComponent),
                        policy.allowsHistory(at: pathID),
                        !FileSearchPolicy.isInternalStorage(url.path),
                        !FileSearchPolicy.isInternalStorage(resolved.path),
                        !PrivateVaultStorage.contains(protectedRoot, url),
                        !PrivateVaultStorage.contains(url, protectedRoot),
                        !PrivateVaultStorage.contains(protectedRoot, resolved),
                        !PrivateVaultStorage.contains(resolved, protectedRoot),
                        lstat(url.path, &info) == 0,
                        (info.st_mode & S_IFMT) == (isDirectory ? S_IFDIR : S_IFREG)
                    else { return false }
                    let expected = FileBatchSource.Identity(info)
                    var recheck = stat()
                    guard lstat(url.path, &recheck) == 0,
                        FileBatchSource.Identity(recheck) == expected
                    else { return false }
                    try FileManager.default.trashItem(at: url, resultingItemURL: nil)
                    return true
                }.value
                guard allowed else {
                    core.showMessage(
                        String(localized: "This item can’t be moved to Trash."), tone: .danger)
                    return
                }
                core.videoScenes.forget(result)
                core.fileSearchHistory.remove(path: result.id)
                session.remove(result)
                core.showMessage(String(localized: "Moved to Trash"))
            } catch {
                await core.showNotice(
                    title: String(localized: "Couldn’t Move \(result.name) to Trash"),
                    message: error.localizedDescription,
                    symbol: "trash", tone: .danger)
            }
        }
    }
}

extension FileSearchCoordinator {
    func performBatch(_ action: FileBatchAction) {
        let selection = session.batch
        let rows = session.results.filter { selection.checked.contains($0.url) }
        guard session.state == .ready, !rows.isEmpty, rows.count == selection.checked.count,
            let anchor = paletteCoordinator.anchorView else { return }
        let revision = session.revision
        let policy = currentPolicy()
        let protectedRoot = core.privateVault.vaultDirectory.deletingLastPathComponent()
        selection.run { [self] in
            @MainActor
            func valid() -> Bool {
                !Task.isCancelled && palette.mode == .fileSearch && palette.isVisible
                    && settings.fileSearchEnabled && session.revision == revision
                    && currentPolicy() == policy
            }
            let sources = await Task.detached(priority: .userInitiated) {
                rows.compactMap { FileBatchSource($0, policy: policy, protectedRoot: protectedRoot) }
            }.value
            guard valid() else { return }
            switch action {
            case .share:
                let allCurrent = await Task.detached(priority: .userInitiated) {
                    sources.count == rows.count && sources.allSatisfy(\.isCurrent)
                }.value
                guard valid() else { return }
                guard allCurrent else {
                    selection.summary = String(localized: "Some files changed. Check your selection.")
                    return
                }
                if let shared = await selection.share.present(sources.map(\.url), from: anchor), valid() {
                    selection.finish(shared ? sources.map(\.url) : [], total: rows.count)
                }
            case .move:
                guard let url = FileBatchSelection<URL>.chooseDestination(String(localized: "Move Here")),
                    valid() else { return }
                guard let destination = FileBatchSource.Destination(url, protectedRoot: protectedRoot) else {
                    selection.summary = String(localized: "Choose another folder.")
                    return
                }
                var moved: [URL] = []
                for source in sources {
                    guard valid(), session.results.contains(where: { $0.url == source.url }) else { break }
                    let worker = Task.detached(priority: .userInitiated) {
                        !source.overlaps(sources) && source.move(to: destination)
                    }
                    let success = await withTaskCancellationHandler {
                        await worker.value
                    } onCancel: { worker.cancel() }
                    selection.progress += 1
                    guard success, let row = rows.first(where: { $0.url == source.url }) else { continue }
                    moved.append(source.url)
                    core.fileSearchHistory.removePrefix(path: row.id)
                    core.videoScenes.forgetPath(row.id, isDirectory: row.isDirectory)
                    core.contentIndex.purgePath(row.id, isDirectory: row.isDirectory)
                    session.remove(row)
                }
                selection.finish(moved, total: rows.count)
                if !moved.isEmpty { indexer.rebuild() }
                if moved.count < rows.count, !Task.isCancelled {
                    selection.summary = String(localized: "\(moved.count) moved. Check names, access and volume.")
                }
            case .restore:
                break
            }
        }
    }
}
