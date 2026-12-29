import Foundation

/// What the main app and Settings' own process say to each other over their link.
enum SettingsWire {
    enum ToSettings: Codable, Sendable {
        case show(UUID, SettingsRequest)
        case mood(MoodSettingsState)
        case changed(SharedChange)
        case status(MainAppStatus)
        case reply(UUID, Reply)
        case readyToClose
    }

    enum ToMainApp: Codable, Sendable {
        case changed(SharedChange)
        /// Sent at once, never debounced: the main app's shortcuts go quiet before a key lands.
        case recordingShortcut(Bool)
        case selectPane(SettingsTab)
        case setVaultPaneVisible(Bool)
        case finishVaultShare(UUID)
        case setScannerPaneVisible(Bool)
        case perform(SettingsAction)
        case mood(MoodSettingsCommand)
        case call(UUID, Call)
        case cancelCall(UUID)
        /// LaunchServices may hand either instance a link; only the main app acts on one.
        case openURL(URL)
        /// The window is up; macOS lets only the app the user just addressed bring it forward.
        case activate(UUID)
        case closing
    }

    enum Call: Codable, Sendable {
        case physicalFootprint
        case mcp(MCPSettingsCall)
        case backup(BackupSettingsCall)
        case extensions(ExtensionCall)
        case vaultBatch(VaultBatchRequest)
        case vaultThumbnail(revision: UInt64, itemID: String, entryID: String?, maxPixel: Int)
        case scanCandidateThumbnail(revision: UInt64, path: String, isVideo: Bool, timestampMS: Int64?)
        case vaultItems(revision: UInt64, filter: VaultPageFilter, offset: Int)
        case vaultScanCandidates(revision: UInt64, offset: Int, limit: Int)
        #if DEBUG
            case extensionLog(String)
        #endif
    }

    enum Reply: Codable, Sendable {
        case physicalFootprint(UInt64?)
        case mcp(MCPServerStatus?)
        case backupPreview(BackupPreview)
        case backupReport(BackupReport)
        case extensions
        case vaultBatch(VaultBatchReport)
        case vaultThumbnail(Data?)
        case vaultItems(VaultItemsPage)
        case vaultScanCandidates(VaultScanCandidatesPage)
        #if DEBUG
            case extensionLog(ExtensionDeveloperLog?)
        #endif
        case failure(String)
        case cancelled
    }

    struct Failure: LocalizedError {
        let errorDescription: String?

        static var disconnected: Self {
            Self(errorDescription: String(localized: "Lost the connection to iFinder."))
        }
    }
}

enum MCPSettingsCall: Codable, Sendable {
    case signIn(MCPServer, MCPOAuth.Credentials)
    case signOut(UUID)
    case test(MCPServer, MCPSecretStore.Secrets)
    case save(MCPServer, MCPSecretStore.Secrets)
    case remove(UUID)
}

enum BackupSettingsCall: Codable, Sendable {
    case prepare(URL)
    case apply(UUID, Set<BackupCategory>)
    case export(URL, Set<BackupCategory>)
    case importRaycast(URL, passphrase: String, options: RaycastImportOptions)
}

struct BackupPreview: Codable, Sendable {
    let id: UUID
    let manifest: BackupManifest
    let customCommands: Int
    let globalShortcuts: Int
}

struct VaultPageFilter: Codable, Sendable, Equatable {
    var query = ""
    var batch: String?
    var folderID: String?
    var subpath = ""
}

struct VaultItemsPage: Codable, Sendable {
    static let size = 64
    let filter: VaultPageFilter
    let offset: Int
    let revision: UInt64
    let totalCount: Int
    let nextOffset: Int
    let listing: VaultListing
    var folder: PrivateVaultService.Item?
    var children: [VaultListing.Child] = []

    /// Filter before paging, including folder paths. Never send file attributes, blob
    /// names, hashes or whole directory trees to the secondary process.
    static func project(
        _ status: PrivateVaultService.Status, filter: VaultPageFilter, offset: Int
    ) -> Self {
        func summary(_ item: PrivateVaultService.Item) -> PrivateVaultService.Item {
            .init(id: item.id, originalName: item.originalName, storedFileName: "",
                  originalParentPath: item.originalParentPath, byteSize: item.byteSize,
                  addedAt: item.addedAt, isDirectory: item.isDirectory, childCount: item.childCount,
                  vaultKind: item.vaultKind, isEncrypted: item.isEncrypted, batchFolder: item.batchFolder)
        }
        func start(_ count: Int) -> Int {
            min(max(0, offset), max(0, count - 1) / size * size)
        }
        if status.isUnlocked, let id = filter.folderID,
            let folder = status.items.first(where: {
                $0.id == id && $0.isDirectory && $0.vaultKind == (status.viewingHiddenVault ? .hidden : .standard)
            })
        {
            let rows = VaultListing.children(of: folder, at: filter.subpath, query: filter.query)
            let first = start(rows.count)
            let end = min(first + size, rows.count)
            let children = rows[first..<end].map { child -> VaultListing.Child in
                guard case .file(let entry) = child.kind else { return child }
                return .init(id: child.id, name: child.name, byteSize: child.byteSize,
                             kind: .file(.init(id: entry.id, relativePath: entry.relativePath, blobID: "",
                                               byteSize: entry.byteSize, sha256Hex: "")))
            }
            return Self(filter: filter, offset: first, revision: status.itemsRevision, totalCount: rows.count,
                        nextOffset: end, listing: .init(), folder: summary(folder), children: children)
        }
        let rows = VaultListing(status: status, batchFolder: filter.batch, query: filter.query)
        let count = rows.batches.count + rows.items.count
        let first = start(count)
        let end = min(first + size, count)
        let batches = rows.batches.dropFirst(first).prefix(size)
        let items = rows.items.dropFirst(max(0, first - rows.batches.count)).prefix(size - batches.count)
        return Self(filter: filter, offset: first, revision: status.itemsRevision, totalCount: count,
                    nextOffset: end, listing: .init(batches: Array(batches), items: items.map(summary)))
    }
}

struct VaultScanCandidatesPage: Codable, Sendable {
    let revision: UInt64
    let totalCount: Int
    let nextOffset: Int
    let candidates: [NSFWContentScanner.Candidate]
}
