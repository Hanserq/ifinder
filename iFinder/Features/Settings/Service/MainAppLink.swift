import AppKit

/// Settings' line to the main app: the work only the main app can do, and what only it knows.
@MainActor
@Observable
final class MainAppLink {
    private(set) var status = MainAppStatus()
    private(set) var vaultPage: VaultItemsPage?
    private(set) var scannerOffset = 0
    private(set) var scannerNext = 0
    var vaultItems: [PrivateVaultService.Item] {
        if let folder = vaultPage?.folder { return [folder] }
        return vaultPage?.listing.items ?? []
    }
    private(set) var vaultScanCandidates: [NSFWContentScanner.Candidate] = []

    @ObservationIgnored private let link: ProcessLink<SettingsWire.ToMainApp, SettingsWire.ToSettings>
    @ObservationIgnored private let mirror: SharedStateMirror
    @ObservationIgnored private unowned let core: AppCore
    private enum CloseState {
        case open
        case waiting((() -> Void)?)
        case ready
    }

    @ObservationIgnored private var calls: [UUID: CheckedContinuation<SettingsWire.Reply, Error>] = [:]
    @ObservationIgnored private var closeTimeout: Task<Void, Never>?
    @ObservationIgnored private var closeState = CloseState.open
    @ObservationIgnored private var vaultPaneVisible = false
    @ObservationIgnored private var scannerPaneVisible = false
    @ObservationIgnored private var vaultFilter = VaultPageFilter()
    @ObservationIgnored private var lastViewingHiddenVault: Bool?
    @ObservationIgnored private var fetchingVaultItemsRevision: UInt64?
    @ObservationIgnored private var vaultItemsFetchTask: Task<Void, Never>?
    @ObservationIgnored private var vaultItemsFetchToken: UInt64 = 0
    @ObservationIgnored private var loadedScannerCandidatesRevision: UInt64?
    @ObservationIgnored private var loadedScannerScanID: UUID?
    @ObservationIgnored private var fetchingScannerCandidatesRevision: UInt64?
    @ObservationIgnored private var scannerCandidatesFetchTask: Task<Void, Never>?
    @ObservationIgnored private var scannerCandidatesFetchToken: UInt64 = 0

    private var acceptsRequests: Bool {
        guard case .open = closeState else { return false }
        return link.isOpen
    }

    init(
        link: ProcessLink<SettingsWire.ToMainApp, SettingsWire.ToSettings>,
        mirror: (@escaping (SharedChange) -> Void) -> SharedStateMirror, core: AppCore
    ) {
        self.link = link
        self.mirror = mirror { [weak link] in link?.send(.changed($0)) }
        self.core = core
    }

    func start() {
        link.onReceive = { [weak self] message, _ in self?.receive(message) }
        // The main app quit, relaunched or crashed; without it, Settings edits nothing live.
        link.onClose = { [weak self] _ in self?.didClose() }
        core.moodModes.forwardToMain = { [weak self] command in
            guard let self, self.acceptsRequests else { return }
            self.link.send(.mood(command))
        }
        link.start()
        mirror.start()
        observeRecording()
    }

    func subscribe(_ domain: SharedDomain) {
        mirror.subscribe(domain)
    }

    func selectPane(_ tab: SettingsTab) {
        guard acceptsRequests else { return }
        link.send(.selectPane(tab))
    }

    func mainFootprintBytes() async -> UInt64? {
        guard case .physicalFootprint(let bytes) = try? await request(.physicalFootprint) else { return nil }
        return bytes
    }

    func setVaultPaneVisible(_ visible: Bool) {
        vaultPaneVisible = visible
        if !visible {
            resetVaultItems()
        }
        guard acceptsRequests else { return }
        link.send(.setVaultPaneVisible(visible))
        if visible { showVaultPage(vaultFilter) }
    }

    func setScannerPaneVisible(_ visible: Bool) {
        scannerPaneVisible = visible
        if !visible {
            resetScanCandidates()
        }
        guard acceptsRequests else { return }
        link.send(.setScannerPaneVisible(visible))
        if visible { showScannerPage(offset: 0) }
    }

    /// State goes first, so the main app acts on what the pane just changed.
    func send(_ action: SettingsAction) {
        guard acceptsRequests else { return }
        mirror.flush()
        if action.presentsWindow { yieldFocusToMainApp() }
        link.send(.perform(action))
    }

    /// macOS lets an app come forward only when the active one hands over focus, as this one does.
    private func yieldFocusToMainApp() {
        NSRunningApplication(processIdentifier: getppid())?.activate(from: .current)
    }

    @discardableResult
    func callMCP(_ call: MCPSettingsCall) async throws -> MCPServerStatus? {
        guard case .mcp(let status) = try await request(.mcp(call)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return status
    }

    func callExtensions(_ call: ExtensionCall) async throws {
        guard case .extensions = try await request(.extensions(call)) else {
            throw CocoaError(.coderReadCorrupt)
        }
    }

    #if DEBUG
        func extensionLog(for extensionID: String) async throws -> ExtensionDeveloperLog? {
            guard case .extensionLog(let log) = try await request(.extensionLog(extensionID)) else {
                throw CocoaError(.coderReadCorrupt)
            }
            return log
        }
    #endif

    func prepareBackup(at url: URL) async throws -> BackupPreview {
        guard case .backupPreview(let preview) = try await request(.backup(.prepare(url))) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return preview
    }

    func runBackup(_ call: BackupSettingsCall) async throws -> BackupReport {
        guard case .backupReport(let message) = try await request(.backup(call)) else {
            throw CocoaError(.coderReadCorrupt)
        }
        return message
    }

    func performVaultBatch(_ batch: VaultBatchRequest) async -> VaultBatchReport {
        guard vaultPaneVisible, status.privateVault.isUnlocked, vaultPage?.revision == batch.revision,
            Set(batch.ids).isSubset(of: Set(vaultItems.map(\.id)))
        else { return VaultBatchReport() }
        guard case .vaultBatch(let report) = try? await request(.vaultBatch(batch)) else {
            if batch.action == .share { finishVaultShare(batch.id) }
            return VaultBatchReport()
        }
        guard vaultPaneVisible, status.privateVault.isUnlocked, !Task.isCancelled else {
            if batch.action == .share { finishVaultShare(batch.id) }
            return VaultBatchReport()
        }
        if batch.action == .share && status.vaultItemsRevision != batch.revision {
            finishVaultShare(batch.id)
            return VaultBatchReport()
        }
        return report
    }

    func finishVaultShare(_ id: UUID) {
        guard acceptsRequests else { return }
        link.send(.finishVaultShare(id))
    }

    func fetchVaultThumbnail(itemID: String, entryID: String?, maxPixel: Int) async -> Data? {
        let revision = status.vaultItemsRevision
        if vaultPage?.revision != revision, fetchingVaultItemsRevision == revision,
            let fetchTask = vaultItemsFetchTask
        {
            await fetchTask.value
        }
        guard !Task.isCancelled, vaultPage?.revision == revision, vaultPaneVisible,
            status.privateVault.isUnlocked,
            case .vaultThumbnail(let data) = try? await request(
                .vaultThumbnail(revision: revision, itemID: itemID, entryID: entryID, maxPixel: maxPixel)),
            vaultPaneVisible, status.privateVault.isUnlocked, vaultPage?.revision == revision,
            status.vaultItemsRevision == revision
        else { return nil }
        return data
    }

    func fetchScanCandidateThumbnail(path: String, isVideo: Bool, timestampMS: Int64?) async -> Data? {
        let revision = status.vaultScannerCandidatesRevision
        if loadedScannerCandidatesRevision != revision, fetchingScannerCandidatesRevision == revision,
            let fetchTask = scannerCandidatesFetchTask
        {
            await fetchTask.value
        }
        guard !Task.isCancelled, scannerPaneVisible, status.privateVault.isUnlocked,
            loadedScannerCandidatesRevision == revision,
            case .vaultThumbnail(let data) = try? await request(
                .scanCandidateThumbnail(revision: revision, path: path, isVideo: isVideo, timestampMS: timestampMS)),
            scannerPaneVisible, status.privateVault.isUnlocked,
            loadedScannerCandidatesRevision == revision, status.vaultScannerCandidatesRevision == revision
        else { return nil }
        return data
    }

    private func request(_ call: SettingsWire.Call) async throws -> SettingsWire.Reply {
        try Task.checkCancellation()
        guard acceptsRequests else { throw SettingsWire.Failure.disconnected }
        mirror.flush()
        let id = UUID()
        let reply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                calls[id] = continuation
                link.send(.call(id, call))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id) }
        }
        try Task.checkCancellation()
        switch reply {
        case .cancelled: throw CancellationError()
        case .failure(let message): throw SettingsWire.Failure(errorDescription: message)
        default: return reply
        }
    }

    private func cancel(_ id: UUID) {
        link.send(.cancelCall(id))
        calls.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func didClose() {
        resetVaultItems()
        resetScanCandidates()
        let pending = calls.values
        calls.removeAll()
        for call in pending { call.resume(throwing: SettingsWire.Failure.disconnected) }
        if case .open = closeState {
            core.terminate()
        } else {
            finishClosing()
        }
    }

    func open(_ url: URL) {
        link.send(.openURL(url))
    }

    func beginClosing() {
        guard case .open = closeState else { return }
        closeState = .waiting(nil)
        resetVaultItems()
        resetScanCandidates()
        mirror.flush()
        link.send(.closing)
        closeTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            self?.finishClosing()
        }
    }

    func prepareToClose(_ completion: @escaping () -> Void) -> Bool {
        guard link.isOpen else { return false }
        beginClosing()
        guard case .waiting(let registered) = closeState else { return false }
        if registered == nil { closeState = .waiting(completion) }
        return true
    }

    private func finishClosing() {
        guard case .waiting(let completion) = closeState else { return }
        closeState = .ready
        closeTimeout?.cancel()
        closeTimeout = nil
        completion?()
    }

    private func receive(_ message: SettingsWire.ToSettings) {
        switch message {
        case .show(let id, let request):
            guard acceptsRequests else { return }
            core.settingsCoordinator.show(request)
            link.send(.activate(id))
        case .mood(let state):
            core.moodModes.adopt(state)
        case .changed(let change):
            mirror.apply(change)
        case .reply(let id, let reply):
            calls.removeValue(forKey: id)?.resume(returning: reply)
        case .readyToClose:
            finishClosing()
        case .status(let status):
            self.status = status
            core.settingsSession?.adoptCommands(status)
            core.hotKeys.capture.hyperRoute = status.hyperKey.route
            core.hotKeys.modifierTapMonitor.adoptNeedsAccessibility(status.modifierTapsNeedAccessibility)
            syncVaultCollections(for: status)
        }
    }

    private func resetVaultItems() {
        vaultItemsFetchToken &+= 1
        vaultItemsFetchTask?.cancel()
        vaultItemsFetchTask = nil
        fetchingVaultItemsRevision = nil
        vaultPage = nil
        vaultFilter = VaultPageFilter()
        lastViewingHiddenVault = nil
    }

    private func resetScanCandidates() {
        scannerCandidatesFetchToken &+= 1
        scannerCandidatesFetchTask?.cancel()
        scannerCandidatesFetchTask = nil
        loadedScannerCandidatesRevision = nil
        loadedScannerScanID = nil
        fetchingScannerCandidatesRevision = nil
        scannerOffset = 0
        scannerNext = 0
        if !vaultScanCandidates.isEmpty { vaultScanCandidates = [] }
    }

    private func syncVaultCollections(for status: MainAppStatus) {
        guard status.privateVault.isUnlocked else {
            resetVaultItems()
            resetScanCandidates()
            return
        }
        let viewingHidden = status.privateVault.viewingHiddenVault
        let vaultKindChanged = lastViewingHiddenVault != nil && lastViewingHiddenVault != viewingHidden
        lastViewingHiddenVault = viewingHidden
        if vaultKindChanged {
            vaultPage = nil
            if vaultPaneVisible {
                showVaultPage(vaultFilter, offset: 0)
            }
        } else if vaultPaneVisible, vaultPage?.revision != status.vaultItemsRevision,
            fetchingVaultItemsRevision != status.vaultItemsRevision
        {
            showVaultPage(vaultFilter, offset: vaultPage?.offset ?? 0)
        }
        if scannerPaneVisible, loadedScannerCandidatesRevision != status.vaultScannerCandidatesRevision,
            fetchingScannerCandidatesRevision != status.vaultScannerCandidatesRevision
        {
            showScannerPage(offset: scannerOffset)
        }
    }

    func showVaultPage(_ filter: VaultPageFilter, offset: Int = 0) {
        vaultFilter = filter
        guard vaultPaneVisible, status.privateVault.isUnlocked else { return }
        let viewingHidden = status.privateVault.viewingHiddenVault
        let vaultKindChanged = lastViewingHiddenVault != nil && lastViewingHiddenVault != viewingHidden
        lastViewingHiddenVault = viewingHidden
        vaultItemsFetchToken &+= 1
        let token = vaultItemsFetchToken
        vaultItemsFetchTask?.cancel()
        vaultItemsFetchTask = nil
        let revision = status.vaultItemsRevision
        // Keep the current page visible during same-unlock mutations so refreshes don't flash empty.
        if vaultKindChanged || vaultPage?.filter != filter {
            vaultPage = nil
        }
        fetchingVaultItemsRevision = revision
        vaultItemsFetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.vaultItemsFetchToken == token {
                    self.fetchingVaultItemsRevision = nil
                    self.vaultItemsFetchTask = nil
                }
            }
            if !filter.query.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled, self.vaultItemsFetchToken == token,
                case .vaultItems(let page) = try? await self.request(
                    .vaultItems(revision: revision, filter: filter, offset: offset)),
                !Task.isCancelled, self.vaultItemsFetchToken == token,
                self.vaultPaneVisible, self.status.privateVault.isUnlocked,
                self.status.privateVault.viewingHiddenVault == viewingHidden,
                self.status.vaultItemsRevision == revision, page.revision == revision,
                page.filter == self.vaultFilter
            else { return }
            self.vaultPage = page
        }
    }

    func showScannerPage(offset: Int) {
        guard scannerPaneVisible, status.privateVault.isUnlocked else { return }
        scannerCandidatesFetchToken &+= 1
        let token = scannerCandidatesFetchToken
        scannerCandidatesFetchTask?.cancel()
        scannerCandidatesFetchTask = nil
        let revision = status.vaultScannerCandidatesRevision
        let count = status.vaultScannerCandidateCount
        let scanID = status.vaultScanner.scanID
        guard count > 0 else {
            fetchingScannerCandidatesRevision = nil
            loadedScannerCandidatesRevision = revision
            loadedScannerScanID = scanID
            scannerOffset = 0
            scannerNext = 0
            if !vaultScanCandidates.isEmpty { vaultScanCandidates = [] }
            return
        }
        if loadedScannerScanID != scanID {
            loadedScannerCandidatesRevision = nil
            scannerOffset = 0
            scannerNext = 0
            if !vaultScanCandidates.isEmpty { vaultScanCandidates = [] }
        }
        let limit = VaultItemsPage.size
        let first = min(max(offset, 0), (count - 1) / limit * limit)
        fetchingScannerCandidatesRevision = revision
        scannerCandidatesFetchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.scannerCandidatesFetchToken == token {
                    self.fetchingScannerCandidatesRevision = nil
                    self.scannerCandidatesFetchTask = nil
                }
            }
            guard case .vaultScanCandidates(let page) = try? await self.request(
                .vaultScanCandidates(revision: revision, offset: first, limit: limit)),
                !Task.isCancelled, self.scannerCandidatesFetchToken == token,
                self.scannerPaneVisible, self.status.privateVault.isUnlocked,
                self.status.vaultScannerCandidatesRevision == revision,
                self.status.vaultScanner.scanID == scanID, page.revision == revision,
                page.candidates.count <= limit,
                page.nextOffset == first + page.candidates.count, page.nextOffset <= page.totalCount
            else { return }
            self.loadedScannerCandidatesRevision = revision
            self.loadedScannerScanID = scanID
            self.scannerOffset = first
            self.scannerNext = page.nextOffset
            self.vaultScanCandidates = page.candidates
        }
    }

    private func observeRecording() {
        guard acceptsRequests else { return }
        let isRecording = withObservationTracking {
            core.hotKeys.recordingAction != nil
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeRecording() }
        }
        link.send(.recordingShortcut(isRecording))
    }
}
