import AppKit
import FileIndexing

/// The main app's side of Settings: it starts Settings' own process and serves it while it runs.
@MainActor
final class SettingsProcessController {
    private struct HyperKeyInspection {
        var takeover: HyperKeyDiagnostics.Takeover?
        var diagnostics: HyperKeyDiagnostics?
    }

    private static let maxPageBytes = 4 << 20
    private static let maxSinglePageBytes = 28 << 20

    private unowned let core: AppCore
    private let vaultImports = VaultImportCoordinator()
    private var link: ProcessLink<SettingsWire.ToSettings, SettingsWire.ToMainApp>?
    private var mirror: SharedStateMirror?
    @Observable
    final class Selection {
        var tab: SettingsTab = .general
    }

    private let selection = Selection()
    private var lastStatus: MainAppStatus?
    private var lastMoodState: MoodSettingsState?
    private var lastVaultUnlocked = false
    private var vaultPaneOpen = false
    private var scannerPaneOpen = false
    private var vaultScannerCandidatesRevision: UInt64 = 0
    private var vaultScannerCandidatesSnapshot: [NSFWContentScanner.Candidate]?
    private var settingsShareID: UUID?
    private var openedVaultPreviewKey: String?
    /// Read only when the pane asks, as the in-process pane did: the scans are not free.
    private var hyperKeyInspection = HyperKeyInspection()
    private var calls: [UUID: Task<Void, Never>] = [:]
    private var unsavedMCPServers: Set<UUID> = []
    /// Bumped as each process ends, so its status observer cannot outlive it.
    private var generation = 0
    private var pendingShow: (id: UUID, request: SettingsRequest)?
    private var hasShown = false
    private var isClosing = false
    private var stagedBackup: (preview: BackupPreview, staging: BackupStaging)?

    init(core: AppCore) {
        self.core = core
    }

    func show(_ request: SettingsRequest) {
        guard let link else { return launch(request) }
        let id = UUID()
        pendingShow = (id, request)
        guard !isClosing else { return }
        mirror?.flush()
        link.send(.show(id, request))
    }

    func focus() -> Bool {
        guard link != nil else { return false }
        if pendingShow == nil { show(SettingsRequest()) }
        return true
    }

    private func launch(_ request: SettingsRequest) {
        let link: ProcessLink<SettingsWire.ToSettings, SettingsWire.ToMainApp>
        do {
            link = try .spawn(.settings)
        } catch is LaunchedExecutable.Replaced {
            offerRelaunch()
            return
        } catch {
            core.showMessage(String(localized: "Couldn't open Settings"), tone: .danger)
            return
        }
        let mirror = core.makeSharedStateMirror { [weak link] in link?.send(.changed($0)) }
        link.onReceive = { [weak self] message, _ in self?.receive(message) }
        link.onClose = { [weak self] error in self?.didClose(error: error) }
        self.link = link
        selection.tab = request.tab ?? .general
        self.mirror = mirror
        link.start()
        mirror.start()
        observeMood()
        observeVaultLock()
        show(request)
        observeStatus()
    }

    private func offerRelaunch() {
        Task {
            guard
                await core.confirm(
                    title: String(localized: "Relaunch iFinder?"),
                    message: String(
                        localized: """
                            iFinder was updated while it was running. \
                            Open Settings again after it relaunches.
                            """),
                    symbol: "arrow.down.circle", confirmTitle: String(localized: "Relaunch"), tone: .neutral,
                    confirmRole: .standard, dismissTitle: String(localized: "Later"))
            else { return }
            core.relaunch()
        }
    }

    private func receive(_ message: SettingsWire.ToMainApp) {
        switch message {
        case .changed(let change): mirror?.apply(change)
        case .selectPane(let tab):
            guard !isClosing, selection.tab != tab else { return }
            selection.tab = tab
            send(makeStatus())
        case .recordingShortcut(let recording): core.hotKeys.isRecordingInSettings = recording
        case .finishVaultShare(let id):
            if settingsShareID == id { endSettingsShare() }
        case .setVaultPaneVisible(let visible):
            guard !isClosing else { return }
            vaultPaneOpen = visible
            if !visible {
                endSettingsShare()
                closeSettingsVaultPreview()
            }
            send(makeStatus())
        case .setScannerPaneVisible(let visible):
            guard !isClosing else { return }
            scannerPaneOpen = visible
            if !visible { clearScannerSnapshot() }
            send(makeStatus())
        case .perform(let action): perform(action)
        case .mood(let command):
            guard !isClosing else { return }
            let service = core.moodModes
            switch command {
            case .add(let mode): service.addMode(mode)
            case .update(let mode): service.updateMode(mode)
            case .delete(let id): service.deleteMode(id: id)
            case .reset: service.resetDefaults()
            case .activate(let id): Task { await service.activate(modeID: id) }
            case .restore: Task { await service.restore() }
            case .discardRestore: service.discardRestoreState()
            }
        case .call(let id, let call): start(call, id: id)
        case .cancelCall(let id):
            calls.removeValue(forKey: id)?.cancel()
            if stagedBackup?.preview.id == id { discardStagedBackup() }
        case .openURL(let url): core.handleOpenURL(url)
        case .activate(let id):
            hasShown = true
            if pendingShow?.id == id { pendingShow = nil }
            activateSettings()
        case .closing:
            vaultImports.stop()
            endSettingsShare()
            closeSettingsVaultPreview()
            mirror?.flush()
            isClosing = true
            link?.send(.readyToClose)
        }
    }

    /// This app received the click or key that asked for Settings, so only it may pass focus on.
    private func activateSettings() {
        guard let pid = link?.childProcessIdentifier,
            let settings = NSRunningApplication(processIdentifier: pid)
        else { return }
        settings.activate(from: .current)
    }

    private func didClose(error: Error?) {
        let reopen = hasShown || isClosing ? pendingShow?.request : nil
        let showFailure = !isClosing && (error != nil || !hasShown)
        pendingShow = nil
        hasShown = false
        isClosing = false
        link = nil
        mirror = nil
        lastStatus = nil
        lastMoodState = nil
        lastVaultUnlocked = false
        vaultPaneOpen = false
        scannerPaneOpen = false
        clearScannerSnapshot()
        endSettingsShare()
        closeSettingsVaultPreview()
        vaultImports.reset()
        if core.hasInitializedVaultScanner { core.vaultScanner.clearResults() }
        hyperKeyInspection = HyperKeyInspection()
        calls.values.forEach { $0.cancel() }
        calls = [:]
        discardStagedBackup()
        for id in unsavedMCPServers { core.mcpCoordinator.discardUnsaved(id) }
        unsavedMCPServers.removeAll()
        generation += 1
        // A Settings process that died mid-recording would otherwise leave every shortcut off.
        core.hotKeys.isRecordingInSettings = false
        if let reopen {
            launch(reopen)
        } else if showFailure {
            core.showMessage(
                SettingsWire.Failure.disconnected.localizedDescription, tone: .danger)
        }
    }

    // MARK: - Actions

    private func perform(_ action: SettingsAction) {
        switch action {
        case .previewTool(let example):
            guard !isClosing else { return }
            core.paletteCoordinator.showPalette(mode: .launcher, seeding: example.rawValue)
        case .resetLauncherRanking:
            core.launcherRanking.resetAll()
            send(makeStatus())
        case .inspectHyperKey(let diagnostics):
            inspectHyperKey(diagnostics: diagnostics)
        case .relaunchForHyperKey:
            if core.hyperKey.status == .needsKeyboardAccess { core.relaunch() }
        case .restartHyperKey:
            core.hyperKey.restart()
            inspectHyperKey(diagnostics: true)
        case .setICloudSyncEnabled(let enabled):
            core.cloudSyncCoordinator.setEnabled(enabled)
        case .setICloudSyncIncluded(let category, let included):
            core.cloudSyncCoordinator.setIncluded(included, for: category)
        case .refreshICloudSync:
            core.cloudSyncCoordinator.refresh()
        case .renameThisMac(let name):
            core.cloudSyncCoordinator.renameThisMac(name)
        case .removeSyncDevice(let id):
            core.cloudSyncCoordinator.removeDevice(id)
        case .deleteICloudData:
            Task { await core.cloudSyncCoordinator.deleteCloudData() }
        case .editCustomCommand(let id):
            core.customCommandCoordinator.editCustomCommand(id.flatMap(core.customCommands.command(id:)))
        case .deleteCustomCommand(let id):
            core.customCommandCoordinator.removeCustomCommand(id: id)
        case .editQuicklink(let id):
            core.quicklinkCoordinator.editQuicklink(id.flatMap(core.quicklinks.quicklink(id:)))
        case .deleteQuicklink(let id):
            Task { await core.quicklinkCoordinator.removeQuicklink(id: id) }
        case .editSnippet(let id):
            core.snippetCoordinator.editSnippet(id.flatMap(core.snippetsStore.record(id:)))
        case .createRoom:
            core.roomCoordinator.createRoom()
        case .editRoomWindows(let id):
            guard let room = core.rooms.room(id: id) else { return }
            core.roomCoordinator.editWindows(of: room)
        case .deleteRoom(let id):
            core.roomCoordinator.removeRoom(id: id)
        case .enterRoom(let id):
            core.roomCoordinator.enterRoom(id: id)
        case .runWindowLayout(let id):
            core.windowLayoutCoordinator.runWindowLayout(id: id)
        case .deleteWindowLayout(let id):
            core.windowLayoutCoordinator.deleteWindowLayout(id: id)
        case .deleteCustomWindowSize(let id):
            core.customWindowSizeCoordinator.removeCustomWindowSize(id: id)
        case .deleteCustomQuickAction(let id):
            core.quickActionCoordinator.removeCustomQuickAction(id: id)
        case .setShortcut(let action, let binding):
            if case .moodMode(let id) = action, binding != nil,
                !core.moodModes.modes.contains(where: { $0.id == id }) { return }
            core.hotKeys.setBinding(binding, for: action)
        case .clearClipboardHistory:
            core.clipboardCoordinator.clearHistory()
        case .rebuildFileIndex:
            core.fileSearchCoordinator.rebuildIndex()
        case .refreshFileAccess:
            core.fileIndexer.refreshAccess(probeRoots: true)
        case .scanContentIndex:
            core.contentIndex.scanNow()
        case .setContentIndexPaused(let paused):
            core.contentIndex.setPaused(paused)
        case .clearContentIndex:
            core.contentIndex.clearIndex()
        case .downloadEmbeddingModel(let model):
            core.embeddingModels.download(model)
        case .cancelEmbeddingModelDownload:
            core.embeddingModels.cancelDownload()
        case .removeEmbeddingModel(let model):
            core.embeddingModels.remove(model)
        case .refreshEmbeddingModels:
            core.embeddingModels.refresh()
        case .unlockVault:
            Task { _ = await core.privateVault.unlock() }
        case .unlockVaultWithRecovery(let code):
            _ = core.privateVault.unlockWithRecoveryCode(code)
        case .dismissVaultRecoveryCode:
            core.privateVault.dismissPendingRecoveryCode()
        case .lockVault:
            openedVaultPreviewKey = nil
            vaultImports.reset()
            core.privateVault.lock()
        case .revealHiddenVault:
            core.privateVault.revealHiddenVault()
        case .enterHiddenVault:
            core.privateVault.revealHiddenVault()
            core.privateVault.enterHiddenVault()
        case .exitHiddenVault:
            core.privateVault.exitHiddenVault()
        case .moveVaultItemToKind(let id, let target):
            core.privateVault.moveItemToVaultKind(id: id, target: target)
        case .importVaultItems(let request):
            vaultImports.start(request, vault: core.privateVault, scanner: core.vaultScanner)
        case .cancelVaultImport:
            vaultImports.stop()
        case .dismissVaultImport:
            vaultImports.dismiss()
        case .openVaultItem(let id, let entryID):
            if openedVaultPreviewKey == "\(id)|\(entryID ?? "")" {
                openedVaultPreviewKey = nil
            }
            core.privateVault.open(id: id, entryID: entryID)
        case .toggleVaultQuickLook(let id, let entryID):
            let key = "\(id)|\(entryID ?? "")"
            if core.privateVaultViewer.isShowing(key: key) {
                if openedVaultPreviewKey == key { openedVaultPreviewKey = nil }
                core.privateVaultViewer.close()
            } else {
                openedVaultPreviewKey = key
                core.privateVault.open(id: id, entryID: entryID, preview: true, owner: .settings)
            }
        case .closeVaultQuickLook:
            closeSettingsVaultPreview()
        case .revealVaultItem:
            break
        case .restoreVaultItem(let id):
            guard vaultImports.progress?.isRunning != true else { return }
            Task { _ = await core.privateVault.restoreAsync(id: id) }
        case .deleteVaultItem(let id):
            _ = core.privateVault.delete(id: id)
        case .downloadNSFWModel(let model):
            core.nsfwModels.download(model)
        case .cancelNSFWModelDownload:
            core.nsfwModels.cancelDownload()
        case .removeNSFWModel(let model):
            core.nsfwModels.remove(model)
        case .refreshNSFWModels:
            core.nsfwModels.refresh()
        case .startVaultScan(let folderPath, let engine, let sensitivity):
            guard core.privateVault.status.isUnlocked, vaultImports.progress?.isRunning != true else { return }
            vaultImports.dismiss()
            core.vaultScanner.startScan(
                folder: URL(filePath: folderPath, directoryHint: .isDirectory),
                engine: engine, sensitivity: sensitivity)
        case .cancelVaultScan:
            if core.hasInitializedVaultScanner { core.vaultScanner.cancel() }
        case .clearVaultScanResults:
            if core.hasInitializedVaultScanner { core.vaultScanner.clearResults() }
        case .reloadCalendar:
            core.calendarCoordinator.applyEnabled()
        case .downloadDictationModel(let model):
            Task { await core.dictationCoordinator.downloadModel(model) }
        case .removeDictationModel(let model):
            Task { await core.dictationCoordinator.removeModel(model) }
        case .cancelDictationDownload:
            core.dictationModels.cancelDownload()
        case .refreshDictationModels:
            core.dictationModels.refreshInstalledModels()
        case .refreshInstalledAI(let kind):
            if kind == .codex {
                core.chatGPTSubscription.refresh()
            } else {
                core.installedAI.refresh(kind: kind)
            }
        case .installedAILaunchChanged(let kind):
            core.aiSettings.noteLaunchChanged(for: kind)
        case .discardUnsavedMCPServer(let id):
            core.mcpCoordinator.discardUnsaved(id)
            unsavedMCPServers.remove(id)
        case .setSettingsFile(.stop):
            core.stopSettingsFile()
        case .setSettingsFile(.start(let importing)):
            core.startSettingsFile(importing: importing)
        case .discardBackup(let id):
            if stagedBackup?.preview.id == id { discardStagedBackup() }
        case .showOnboarding:
            core.onboardingCoordinator.showOnboarding()
        }
    }

    private func start(_ call: SettingsWire.Call, id: UUID) {
        guard let link, !isClosing, calls[id] == nil else { return }
        calls[id] = Task { [weak self, weak link] in
            guard let self, let link else { return }
            let reply: SettingsWire.Reply
            do {
                try Task.checkCancellation()
                switch call {
                case .physicalFootprint:
                    reply = .physicalFootprint(SystemHealthProbe.physicalFootprintBytes())
                case .mcp(let call): reply = try await performMCP(call)
                case .backup(let call): reply = try await performBackup(call, id: id)
                case .extensions(let call): reply = try performExtensions(call)
                case .vaultBatch(let batch):
                    guard vaultPaneOpen, vaultImports.progress?.isRunning != true,
                        batch.ids.count <= VaultItemsPage.size, settingsShareID == nil,
                        core.privateVault.status.isUnlocked, core.privateVault.status.itemsRevision == batch.revision
                    else { throw CancellationError() }
                    if batch.action == .share { settingsShareID = batch.id }
                    let report = await core.privateVault.performBatch(batch)
                    guard !Task.isCancelled, !isClosing, self.link === link, vaultPaneOpen,
                        core.privateVault.status.isUnlocked,
                        batch.action != .share || (settingsShareID == batch.id &&
                            core.privateVault.status.itemsRevision == batch.revision)
                    else {
                        if settingsShareID == batch.id { endSettingsShare() }
                        throw CancellationError()
                    }
                    if batch.action == .share, report.shareURLs.isEmpty, settingsShareID == batch.id {
                        endSettingsShare()
                    }
                    reply = .vaultBatch(report)
                case .vaultThumbnail(let revision, let itemID, let entryID, let maxPixel):
                    guard vaultPaneOpen, !Task.isCancelled, core.privateVault.status.isUnlocked,
                        revision == core.privateVault.status.itemsRevision,
                        core.privateVault.status.items.contains(where: { $0.id == itemID })
                    else { throw CancellationError() }
                    let image = await core.privateVault.generateThumbnail(
                        itemID: itemID, entryID: entryID, maxPixel: CGFloat(maxPixel))
                    let jpeg = image.flatMap { img -> Data? in
                        guard let tiff = img.tiffRepresentation,
                            let rep = NSBitmapImageRep(data: tiff)
                        else { return nil }
                        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.78])
                    }
                    guard vaultPaneOpen, !Task.isCancelled, core.privateVault.status.isUnlocked,
                        revision == core.privateVault.status.itemsRevision,
                        core.privateVault.status.items.contains(where: { $0.id == itemID })
                    else { throw CancellationError() }
                    reply = .vaultThumbnail(jpeg)
                case .scanCandidateThumbnail(let revision, let path, let isVideo, let timestampMS):
                    let requestGeneration = generation
                    let vaultItemsRevision = core.privateVault.status.itemsRevision
                    guard scannerPaneOpen, !isClosing, revision == vaultScannerCandidatesRevision,
                        core.privateVault.status.isUnlocked, core.hasInitializedVaultScanner,
                        let candidate = core.vaultScanner.status.candidates.first(where: { $0.path == path }),
                        vaultScannerCandidatesSnapshot?.contains(candidate) == true,
                        candidate.isVideo == isVideo, candidate.timestampMS == timestampMS,
                        candidate.byteSize == candidate.identity.byteSize
                    else { throw CancellationError() }
                    let scanID = core.vaultScanner.status.scanID
                    let expectedIdentity = candidate.identity
                    let candidateURL = URL(filePath: path, directoryHint: .notDirectory)
                    let image = await core.privateVault.reviewThumbnail(candidate)
                    @MainActor
                    func candidateStillValid() -> Bool {
                        guard self.link === link, !isClosing, generation == requestGeneration,
                            scannerPaneOpen, !Task.isCancelled,
                            revision == vaultScannerCandidatesRevision,
                            core.privateVault.status.isUnlocked,
                            core.privateVault.status.itemsRevision == vaultItemsRevision,
                            core.hasInitializedVaultScanner,
                            core.vaultScanner.status.scanID == scanID,
                            let current = core.vaultScanner.status.candidates.first(where: { $0.path == path }),
                            current == candidate,
                            current.identity == expectedIdentity,
                            current.byteSize == candidate.byteSize,
                            current.isVideo == isVideo,
                            current.timestampMS == timestampMS,
                            vaultScannerCandidatesSnapshot?.contains(candidate) == true
                        else { return false }
                        return true
                    }
                    guard candidateStillValid() else { throw CancellationError() }
                    let diskMatches = await Task.detached(priority: .utility) {
                        ContentFileIdentity.read(at: candidateURL) == expectedIdentity
                    }.value
                    guard diskMatches, candidateStillValid() else { throw CancellationError() }
                    let jpeg = image.flatMap { img -> Data? in
                        guard let tiff = img.tiffRepresentation,
                            let rep = NSBitmapImageRep(data: tiff)
                        else { return nil }
                        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.72])
                    }
                    guard candidateStillValid() else { throw CancellationError() }
                    reply = .vaultThumbnail(jpeg)
                case .vaultItems(let revision, let filter, let offset):
                    let status = core.privateVault.status
                    guard vaultPaneOpen, status.isUnlocked, status.itemsRevision == revision
                    else { throw CancellationError() }
                    reply = .vaultItems(VaultItemsPage.project(status, filter: filter, offset: offset))
                case .vaultScanCandidates(let revision, let offset, let limit):
                    guard core.privateVault.status.isUnlocked,
                        scannerPaneOpen,
                        revision == vaultScannerCandidatesRevision,
                        let snapshot = vaultScannerCandidatesSnapshot, core.hasInitializedVaultScanner,
                        core.vaultScanner.status.candidates == snapshot
                    else { throw CancellationError() }
                    let (slice, nextOffset) = try Self.makeSlice(
                        from: snapshot, offset: offset, limit: min(limit, VaultItemsPage.size))
                    guard core.privateVault.status.isUnlocked,
                        scannerPaneOpen,
                        revision == vaultScannerCandidatesRevision
                    else { throw CancellationError() }
                    reply = .vaultScanCandidates(
                        VaultScanCandidatesPage(
                            revision: revision, totalCount: snapshot.count,
                            nextOffset: nextOffset, candidates: slice))
                #if DEBUG
                    case .extensionLog(let extensionID):
                        reply = .extensionLog(core.extensions.developerLog(for: extensionID))
                #endif
                }
            } catch is CancellationError {
                reply = .cancelled
            } catch {
                reply = .failure(error.localizedDescription)
            }
            calls[id] = nil
            guard self.link === link, !isClosing else { return }
            mirror?.flush()
            switch call {
            case .physicalFootprint: break
            case .mcp, .extensions, .vaultBatch: send(makeStatus())
            case .backup, .vaultThumbnail, .scanCandidateThumbnail, .vaultItems, .vaultScanCandidates: break
            #if DEBUG
                case .extensionLog: break
            #endif
            }
            link.send(.reply(id, reply))
        }
    }

    private func performMCP(_ call: MCPSettingsCall) async throws -> SettingsWire.Reply {
        let coordinator = core.mcpCoordinator
        switch call {
        case .signIn(let server, let credentials):
            if core.mcpSettings.server(id: server.id) == nil { unsavedMCPServers.insert(server.id) }
            try await coordinator.signIn(server, credentials: credentials)
        case .signOut(let id):
            try coordinator.signOut(id)
        case .test(let server, let secrets):
            return .mcp(await coordinator.test(server, secrets: secrets))
        case .save(let server, let secrets):
            try coordinator.save(server, secrets: secrets)
            unsavedMCPServers.remove(server.id)
        case .remove(let id):
            try coordinator.remove(id)
        }
        return .mcp(nil)
    }

    private func performExtensions(_ call: ExtensionCall) throws -> SettingsWire.Reply {
        switch call {
        case .save(let id, let record, let secrets):
            try core.extensionCoordinator.saveSettings(record, secrets: secrets, for: id)
        case .uninstall(let id):
            try core.extensionCoordinator.uninstall(id)
        }
        return .extensions
    }

    private func performBackup(_ call: BackupSettingsCall, id: UUID) async throws -> SettingsWire.Reply {
        switch call {
        case .prepare(let file):
            let generation = generation
            let (staging, preview) = try await BackupActions.openBackup(at: file, id: id)
            guard generation == self.generation, !Task.isCancelled, !isClosing else {
                staging.discard()
                throw CancellationError()
            }
            discardStagedBackup()
            stagedBackup = (preview, staging)
            return .backupPreview(preview)
        case .apply(let id, let categories):
            guard let stagedBackup, stagedBackup.preview.id == id else { throw CancellationError() }
            self.stagedBackup = nil
            defer { stagedBackup.staging.discard() }
            let selected = categories.intersection(stagedBackup.preview.manifest.categories)
            let summary = await Task {
                await BackupApplier.apply(selected, from: stagedBackup.staging.bundle, to: core)
            }.value
            return .backupReport(BackupActions.report(summary))
        case .export(let destination, let categories):
            let result = try await BackupActions.exportBackup(
                core: core, categories: categories, to: destination)
            return .backupReport(BackupReport(message: BackupActions.exportText(result)))
        case .importRaycast(let url, let passphrase, let options):
            let result = try await Task {
                try await BackupActions.importRaycast(
                    core: core, file: url, passphrase: passphrase, options: options)
            }.value
            return .backupReport(result)
        }
    }

    private func discardStagedBackup() {
        stagedBackup?.staging.discard()
        stagedBackup = nil
    }

    private func inspectHyperKey(diagnostics: Bool) {
        let manager = core.hyperKey
        let report = diagnostics ? manager.diagnostics() : nil
        hyperKeyInspection = HyperKeyInspection(
            takeover: report?.takeover ?? manager.takeover(), diagnostics: report)
        send(makeStatus())
    }

    private func endSettingsShare() {
        if let id = settingsShareID { core.privateVault.finishShare(id) }
        settingsShareID = nil
    }

    private func clearScannerSnapshot() {
        guard vaultScannerCandidatesSnapshot != nil else { return }
        vaultScannerCandidatesSnapshot = nil
        vaultScannerCandidatesRevision &+= 1
    }

    private func closeSettingsVaultPreview() {
        if let key = openedVaultPreviewKey, core.privateVault.ownsPreview(.settings),
            core.privateVaultViewer.isShowing(key: key) {
            core.privateVaultViewer.close()
        }
        openedVaultPreviewKey = nil
    }

    private static func makeSlice<T: Encodable>(
        from items: [T], offset: Int, limit: Int
    ) throws -> (slice: [T], nextOffset: Int) {
        guard offset >= 0, offset < items.count, limit > 0 else {
            return ([], min(max(offset, 0), items.count))
        }
        let encoder = JSONEncoder()
        var result: [T] = []
        var totalBytes = 0
        var index = offset
        let upper = min(items.count, offset + limit)
        while index < upper {
            let encodedSize = try encoder.encode(items[index]).count
            if result.isEmpty && encodedSize > maxSinglePageBytes {
                throw SettingsWire.Failure(
                    errorDescription: String(localized: "A vault folder entry is too large to display in Settings."))
            }
            if !result.isEmpty && totalBytes + encodedSize > maxPageBytes {
                break
            }
            result.append(items[index])
            totalBytes += encodedSize
            index += 1
        }
        return (result, index)
    }

    // MARK: - Status

    /// Coalesced, so a download's progress costs a message a tick rather than one per byte.
    /// Keep mode edits and launcher changes in sync without duplicating the engine in Settings.
    private func observeMood() {
        guard let link, !isClosing else { return }
        let generation = generation
        let state = withObservationTracking {
            core.moodModes.settingsState
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.observeMood()
            }
        }
        guard state != lastMoodState else { return }
        lastMoodState = state
        link.send(.mood(state))
    }

    /// Lock transitions bypass the 100 ms status coalesce so Settings clears decrypted state at once.
    private func observeVaultLock() {
        guard !isClosing else { return }
        let generation = generation
        let unlocked = withObservationTracking {
            core.privateVault.status.isUnlocked
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                self.observeVaultLock()
            }
        }
        let lockedNow = lastVaultUnlocked && !unlocked
        lastVaultUnlocked = unlocked
        if lockedNow {
            endSettingsShare()
            openedVaultPreviewKey = nil
            vaultImports.reset()
            clearScannerSnapshot()
            send(makeStatus())
        }
    }

    private func observeStatus() {
        let generation = generation
        if !core.privateVault.status.isUnlocked {
            if vaultImports.progress != nil { vaultImports.reset() }
            clearScannerSnapshot()
        }
        let status = withObservationTracking {
            makeStatus()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(100))
                guard let self, self.generation == generation else { return }
                observeStatus()
            }
        }
        send(status)
    }

    private func send(_ status: MainAppStatus) {
        guard let link, !isClosing, status != lastStatus else { return }
        lastStatus = status
        link.send(.status(status))
    }

    private func makeStatus() -> MainAppStatus {
        let tab = selection.tab
        let rawVault = core.privateVault.status
        var summaryVault = rawVault
        summaryVault.items = []
        let vaultCount = rawVault.isUnlocked && vaultPaneOpen ? rawVault.items.count : 0
        var summaryScanner = NSFWContentScanner.Status()
        var candidateCount = 0
        if rawVault.isUnlocked && core.hasInitializedVaultScanner {
            let rawScanner = core.vaultScanner.status
            summaryScanner = rawScanner
            summaryScanner.candidates = []
            if scannerPaneOpen {
                if vaultScannerCandidatesSnapshot != rawScanner.candidates {
                    vaultScannerCandidatesSnapshot = rawScanner.candidates
                    vaultScannerCandidatesRevision &+= 1
                }
                candidateCount = rawScanner.candidates.count
            } else {
                clearScannerSnapshot()
            }
        } else {
            clearScannerSnapshot()
        }
        var status = MainAppStatus(
            hiddenCommands: core.appIndex.hiddenCommands,
            unlistedCommands: core.appIndex.unlistedCommands,
            launcherRankingIsEmpty: core.launcherRanking.isEmpty,
            hyperKey: MainAppStatus.HyperKey(
                status: core.hyperKey.status, route: core.hotKeys.capture.hyperRoute,
                takeover: hyperKeyInspection.takeover, diagnostics: hyperKeyInspection.diagnostics),
            modifierTapsNeedAccessibility: core.hotKeys.modifierTapMonitor.needsAccessibility,
            snippetsNeedAccessibility: core.hasInitializedSnippetListener
                && core.snippetListener.status == .needsAccessibility,
            fileIndex: core.hasInitializedFileIndexer ? core.fileIndexer.status : .off,
            contentIndex: core.hasInitializedContentIndex ? core.contentIndex.status : .init(),
            embeddingModels: core.hasInitializedEmbeddingModels ? core.embeddingModels.status : .init(),
            nsfwModels: core.hasInitializedNSFWModels ? core.nsfwModels.status : .init(),
            vaultScanner: summaryScanner,
            privateVault: summaryVault,
            vaultImport: rawVault.isUnlocked ? vaultImports.progress : nil,
            vaultItemsRevision: rawVault.itemsRevision,
            vaultItemsCount: vaultCount,
            vaultScannerCandidatesRevision: vaultScannerCandidatesRevision,
            vaultScannerCandidateCount: candidateCount
        )
        switch tab {
        case .iCloudSync:
            let cloud = core.cloudSyncCoordinator
            status.cloudSync = MainAppStatus.CloudSync(
                status: cloud.status, stopReason: cloud.stopReason, counts: cloud.counts,
                waiting: cloud.waiting, setup: cloud.setup,
                thisMac: cloud.devices.name, otherDevices: cloud.otherDevices)
        case .dictation:
            let models = core.dictationModels
            let progress = models.downloadProgress
            status.dictationModels = MainAppStatus.DictationModels(
                installed: models.installedModels, downloading: models.downloading,
                received: progress?.received, total: progress?.total, removing: models.removing,
                transcribing: models.transcribing)
        case .ai:
            status.mcpStatuses = Dictionary(
                uniqueKeysWithValues: core.mcpSettings.servers.map {
                    ($0.id, core.mcpCoordinator.status(of: $0.id))
                })
            status.mcpAuthentication = core.mcpOAuth.statuses
        case .extensions, .widgets:
            status.extensions = core.installedExtensions.records
        default: break
        }
        return status
    }
}
