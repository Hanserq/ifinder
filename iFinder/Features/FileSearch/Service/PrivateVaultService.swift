import AVFoundation
import AppKit
import CryptoKit
import Darwin
import Foundation
import ImageIO
import LocalAuthentication
import UniformTypeIdentifiers
import os

/// Touch ID / login-password gated encrypted two-vault service (`standard` and `hidden`) stored
/// inside iFinder's Application Support (`PrivateVault/`). Encrypts file contents and metadata with
/// chunked AES-256-GCM (`IFV2`), stores opaque extensionless blobs, supports in-app folder trees,
/// and never hands decrypted files to Finder or QuickLook.
@MainActor
@Observable
final class PrivateVaultService {
    enum VaultKind: String, Codable, Equatable, Sendable {
        case standard
        case hidden
    }

    struct DirectoryEntry: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let relativePath: String
        let blobID: String
        let byteSize: Int64
        let sha256Hex: String

        var fileName: String {
            (relativePath as NSString).lastPathComponent
        }
    }

    struct Item: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let originalName: String
        let storedFileName: String
        let originalParentPath: String
        let byteSize: Int64
        let addedAt: Date
        let isDirectory: Bool
        let childCount: Int
        let vaultKind: VaultKind
        let isEncrypted: Bool
        let sha256Hex: String?
        let entries: [DirectoryEntry]
        let directoryPaths: [String]
        let batchFolder: String?
        let metadata: [String: PrivateVaultStorage.Metadata]

        init(
            id: String,
            originalName: String,
            storedFileName: String,
            originalParentPath: String,
            byteSize: Int64,
            addedAt: Date,
            isDirectory: Bool = false,
            childCount: Int = 0,
            vaultKind: VaultKind = .standard,
            isEncrypted: Bool = true,
            sha256Hex: String? = nil,
            entries: [DirectoryEntry] = [],
            directoryPaths: [String] = [],
            batchFolder: String? = nil,
            metadata: [String: PrivateVaultStorage.Metadata] = [:]
        ) {
            self.id = id
            self.originalName = originalName
            self.storedFileName = storedFileName
            self.originalParentPath = originalParentPath
            self.byteSize = byteSize
            self.addedAt = addedAt
            self.isDirectory = isDirectory
            self.childCount = childCount
            self.vaultKind = vaultKind
            self.isEncrypted = isEncrypted
            self.sha256Hex = sha256Hex
            self.entries = entries
            self.directoryPaths = directoryPaths
            self.batchFolder = batchFolder
            self.metadata = metadata
        }

        private enum CodingKeys: String, CodingKey {
            case id, originalName, storedFileName, originalParentPath, byteSize, addedAt
            case isDirectory, childCount, vaultKind, isEncrypted, sha256Hex, entries
            case directoryPaths, batchFolder, metadata
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            originalName = try c.decode(String.self, forKey: .originalName)
            storedFileName = try c.decode(String.self, forKey: .storedFileName)
            originalParentPath = try c.decode(String.self, forKey: .originalParentPath)
            byteSize = try c.decode(Int64.self, forKey: .byteSize)
            addedAt = try c.decode(Date.self, forKey: .addedAt)
            isDirectory = (try c.decodeIfPresent(Bool.self, forKey: .isDirectory)) ?? false
            childCount = (try c.decodeIfPresent(Int.self, forKey: .childCount)) ?? 0
            vaultKind = (try c.decodeIfPresent(VaultKind.self, forKey: .vaultKind)) ?? .standard
            isEncrypted = (try c.decodeIfPresent(Bool.self, forKey: .isEncrypted)) ?? false
            sha256Hex = try c.decodeIfPresent(String.self, forKey: .sha256Hex)
            entries = try c.decodeIfPresent([DirectoryEntry].self, forKey: .entries) ?? []
            directoryPaths = try c.decodeIfPresent([String].self, forKey: .directoryPaths) ?? []
            batchFolder = try c.decodeIfPresent(String.self, forKey: .batchFolder)
            metadata = try c.decodeIfPresent([String: PrivateVaultStorage.Metadata].self, forKey: .metadata) ?? [:]
        }

        var hasOriginalParentIdentity: Bool {
            PrivateVaultStorage.hasOriginalParentIdentity(self)
        }

        func withVaultKind(_ target: VaultKind) -> Item {
            Item(
                id: id,
                originalName: originalName,
                storedFileName: storedFileName,
                originalParentPath: originalParentPath,
                byteSize: byteSize,
                addedAt: addedAt,
                isDirectory: isDirectory,
                childCount: childCount,
                vaultKind: target,
                isEncrypted: isEncrypted,
                sha256Hex: sha256Hex,
                entries: entries, directoryPaths: directoryPaths, batchFolder: batchFolder, metadata: metadata)
        }
    }

    struct MetaHeader: Codable, Equatable, Sendable {
        let version: Int
        let wrappedKeyByRecovery: PrivateVaultCrypto.WrappedKeyRecord
        /// Optional AES-GCM verifier sealed under the master key so even an empty catalog
        /// detects a Keychain-vs-header key mismatch before unlocking.
        var keyVerifier: Data? = nil
    }

    enum PreviewOwner: Equatable, Sendable {
        case launcher
        case settings
    }

    struct Status: Codable, Equatable, Sendable {
        var isUnlocked = false
        var itemCount = 0
        var isEncryptedStorage = true
        var needsRecoveryCode = false
        var pendingRecoveryCode: String?
        var hiddenVaultRevealed = false
        var viewingHiddenVault = false
        var migrationProgress: String?
        var lastError: String?
        var vaultDirectoryPath = ""
        var batchProgress: VaultBatchProgress?
        var itemsRevision: UInt64 = 0
        var items: [Item] = []
    }

    /// Injectable key/auth backend so tests never touch the user's Keychain or Touch ID prompt.
    @MainActor
    protocol KeyBackend: AnyObject {
        func loadMasterKey() throws -> SymmetricKey?
        func saveMasterKey(_ key: SymmetricKey) throws
        func authenticate(reason: String) async -> Bool
    }

    final class LiveKeyBackend: KeyBackend {
        private let keychain: KeychainSecretStore
        private let account = "master-key-v1"

        init(keychain: KeychainSecretStore = .privateVault) {
            self.keychain = keychain
        }

        func loadMasterKey() throws -> SymmetricKey? {
            guard let stored = try keychain.secret(for: account),
                let raw = Data(base64Encoded: stored)
            else { return nil }
            return try PrivateVaultCrypto.keyFromData(raw)
        }

        func saveMasterKey(_ key: SymmetricKey) throws {
            let encoded = PrivateVaultCrypto.keyData(key).base64EncodedString()
            try keychain.setSecret(encoded, for: account)
        }

        func authenticate(reason: String) async -> Bool {
            let context = LAContext()
            var authError: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
                return false
            }
            return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason))
                ?? false
        }
    }

    enum OriginalRemoval: Sendable {
        case unlink
        case trash
    }

    let launcherSelection = FileBatchSelection<String>()
    private(set) var status = Status()
    private(set) var isAuthenticating = false
    /// Invoked after an item or folder moves into the vault so search indexes & recents purge it.
    @ObservationIgnored var onItemVaulted: ((_ originalPath: String, _ isDirectory: Bool) -> Void)?
    /// Opens an in-app viewer window for decrypted items (wired in main app; nil in pure tests).
    @ObservationIgnored var onOpenViewer: ((_ key: String, _ title: String, _ fileName: String, _ media: ViewerPayload) -> Void)?
    /// A transient Quick Look closes with its originating view. Explicit Open may outlive it.
    @ObservationIgnored var onDismissPreview: (() -> Void)?
    private struct ThumbnailKey: Hashable {
        let generation: UInt64
        let revision: UInt64
        let vaultKind: VaultKind
        let itemID: String
        let entryID: String?
        let maxPixel: Int
    }

    private struct ThumbnailWaiter {
        let id: UUID
        let bytes: Int64
        let continuation: CheckedContinuation<Bool, Never>
    }

    @ObservationIgnored private var previewState: (itemID: String, owner: PreviewOwner)?
    @ObservationIgnored private var previewGeneration: UInt64 = 0
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var openGeneration: UInt64 = 0
    @ObservationIgnored private var openTaskOwner: PreviewOwner?
    @ObservationIgnored private var activeThumbnailCount = 0
    @ObservationIgnored private var activeThumbnailBytes: Int64 = 0
    @ObservationIgnored private var thumbnailWaiters: [ThumbnailWaiter] = []
    @ObservationIgnored private var inFlightThumbnails: [ThumbnailKey: (id: UUID, task: Task<CGImage?, Never>)] = [:]
    /// Internal test seam invoked inside the detached thumbnail decode task before reading media.
    @ObservationIgnored var beforeThumbnailDecode: (@Sendable () async -> Void)?
    /// Full lock also closes standalone playback and clears the scanner.
    @ObservationIgnored var onLocked: (() -> Void)?

    enum ViewerPayload {
        case imageData(Data)
        case textContent(String)
        case video(PrivateVaultMovie)
        case pdfData(Data)
        case unsupported
    }

    @ObservationIgnored let vaultDirectory: URL
    @ObservationIgnored private let blobsDirectory: URL
    @ObservationIgnored private let tempDirectory: URL
    @ObservationIgnored private let metaURL: URL
    @ObservationIgnored private let encryptedManifestURL: URL
    @ObservationIgnored private let legacyManifestURL: URL
    @ObservationIgnored private let keyBackend: (any KeyBackend)?
    @ObservationIgnored private var masterKey: SymmetricKey?
    @ObservationIgnored private var catalogData: Data?
    @ObservationIgnored private var shareID: UUID?
    @ObservationIgnored private var shareStages: [PrivateVaultStorage.RestoreStage] = []
    @ObservationIgnored private var shareTask: Task<PrivateVaultStorage.RestoreStage, Error>?
    @ObservationIgnored private var restorations: Set<String> = []
    @ObservationIgnored private var restoreTasks: [String: Task<PrivateVaultStorage.RestoreStage, Error>] = [:]
    @ObservationIgnored private var thumbnailTasks: [UUID: Task<CGImage?, Never>] = [:]
    @ObservationIgnored private let activeMovies = NSHashTable<PrivateVaultMovie>.weakObjects()
    @ObservationIgnored private var allItems: [Item] = []
    @ObservationIgnored private var lockGeneration: UInt64 = 0
    @ObservationIgnored private var migrationTask: Task<Void, Never>?
    @ObservationIgnored private var sleepObserver: NotificationToken?
    @ObservationIgnored private var unlockedByLauncher = false
    /// Internal test seam invoked between exclusive restore publication and catalog commit.
    @ObservationIgnored var beforeRestoreCatalogCommit: (() throws -> Void)?
    @ObservationIgnored var synchronizeCatalog: (Int32) -> Int32 = { Darwin.fsync($0) }

    private static let logger = Logger(subsystem: "local.hanser.ifinder", category: "PrivateVault")
    private static let syncOpenDecryptThreshold: Int64 = 256 * 1024
    private static let manifestAAD = Data("ifinder-vault-manifest-v2".utf8)
    private static let metaVerifierAAD = Data("ifinder-vault-meta-v2".utf8)
    private static let metaVerifierPlaintext = Data("ifinder-vault-key-verifier-v2".utf8)
    private static let maxConcurrentThumbnails = 2
    private static let maxInFlightThumbnailBytes: Int64 = 40 * 1024 * 1024
    nonisolated private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "tiff", "tif", "bmp"
    ]
    nonisolated private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"
    ]
    nonisolated private static let textExtensions: Set<String> = [
        "txt", "md", "markdown", "log", "csv", "json", "xml", "swift", "py", "js", "ts"
    ]

    init(
        vaultDirectory: URL? = nil,
        keyBackend: (any KeyBackend)? = nil,
        observeSleep: Bool = true,
        isProxy: Bool = false
    ) {
        // The Settings process renders the main process's status. Even resolving AppPaths
        // creates directories, so a proxy must not resolve the live vault or install a key backend.
        let vaultDirectory = vaultDirectory ?? (isProxy
            ? URL(filePath: "/dev/null", directoryHint: .notDirectory)
            : AppPaths.applicationSupport().appending(path: "PrivateVault", directoryHint: .isDirectory))
        self.vaultDirectory = vaultDirectory
        self.blobsDirectory = vaultDirectory.appending(path: "blobs", directoryHint: .isDirectory)
        self.tempDirectory = vaultDirectory.appending(path: ".tmp", directoryHint: .isDirectory)
        self.metaURL = vaultDirectory.appending(path: "vault.meta.json", directoryHint: .notDirectory)
        self.encryptedManifestURL = vaultDirectory.appending(path: "manifest.vault", directoryHint: .notDirectory)
        self.legacyManifestURL = vaultDirectory.appending(path: "manifest.json", directoryHint: .notDirectory)
        self.keyBackend = isProxy ? nil : (keyBackend ?? LiveKeyBackend())
        guard !isProxy else { return }
        prepareDirectoriesAndWipeTemp()
        refreshLockedSummary()
        if observeSleep {
            let center = NSWorkspace.shared.notificationCenter
            let token = center.addObserver(
                forName: NSWorkspace.willSleepNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in self?.lock() }
            }
            sleepObserver = NotificationToken(token, center: center)
        }
    }

    // MARK: - Lock / Unlock

    func unlock(fromLauncher: Bool = false) async -> Bool {
        if status.isUnlocked {
            if fromLauncher { unlockedByLauncher = true }
            return true
        }
        guard let keyBackend, !isAuthenticating else { return false }
        let generation = lockGeneration
        isAuthenticating = true
        defer { isAuthenticating = false }

        let ok = await keyBackend.authenticate(
            reason: "Unlock iFinder Private Vault to view your hidden files and folders.")
        guard ok, generation == lockGeneration else {
            status.lastError = "Vault stayed locked."
            return false
        }
        return openVaultAfterAuth(fromLauncher: fromLauncher)
    }

    func unlockWithRecoveryCode(_ code: String, fromLauncher: Bool = false) -> Bool {
        guard let keyBackend, !isAuthenticating, !status.isUnlocked else { return false }
        do {
            let directory = try acquireVaultLock()
            defer { Darwin.close(directory) }
            guard let meta = loadMetaHeader(), meta.version == 2 else {
                throw PrivateVaultStorage.Failure.catalog
            }
            let recovered = try PrivateVaultCrypto.unwrapMasterKey(
                from: meta.wrappedKeyByRecovery, recoveryCode: code)
            if let verifier = meta.keyVerifier, !verifyKey(recovered, verifier: verifier) {
                throw PrivateVaultStorage.Failure.catalog
            }
            guard try finishUnlock(using: recovered, fromLauncher: fromLauncher) else { return false }
            do {
                try keyBackend.saveMasterKey(recovered)
            } catch {
                status.lastError = "Keep the recovery code. Keychain couldn’t save this vault key."
            }
            return true
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    func dismissPendingRecoveryCode() {
        status.pendingRecoveryCode = nil
    }

    func lock(closingViewer: Bool = true) {
        performLock(closingViewer: closingViewer, dismissingOwner: nil)
    }

    func lockFromLauncher() {
        guard unlockedByLauncher else { return }
        performLock(closingViewer: false, dismissingOwner: .launcher)
    }

    private func performLock(closingViewer: Bool, dismissingOwner: PreviewOwner?) {
        guard keyBackend != nil else { return }
        lockGeneration &+= 1
        launcherSelection.cancel()
        clearShare()
        status.batchProgress = nil
        migrationTask?.cancel()
        migrationTask = nil
        unlockedByLauncher = false
        masterKey = nil
        catalogData = nil
        openGeneration &+= 1
        openTask?.cancel()
        openTask = nil
        openTaskOwner = nil
        for task in restoreTasks.values { task.cancel() }
        invalidatePreviews(dismiss: true, owner: dismissingOwner)
        allItems = []
        status.isUnlocked = false
        status.vaultDirectoryPath = ""
        status.itemsRevision &+= 1
        status.items = []
        status.hiddenVaultRevealed = false
        status.viewingHiddenVault = false
        status.migrationProgress = nil
        status.pendingRecoveryCode = nil
        status.lastError = nil
        wipeAllTempFiles()
        if closingViewer {
            for movie in activeMovies.allObjects { movie.invalidate() }
            activeMovies.removeAllObjects()
            onLocked?()
        }
        refreshLockedSummary()
    }

    // MARK: - Two-Vault Navigation (`standard` & `hidden`)

    func revealHiddenVault() {
        guard status.isUnlocked else { return }
        status.hiddenVaultRevealed = true
    }

    func enterHiddenVault() {
        guard status.isUnlocked, status.hiddenVaultRevealed, !status.viewingHiddenVault else { return }
        invalidatePreviews()
        status.viewingHiddenVault = true
        publishVisibleItems()
    }

    func exitHiddenVault() {
        guard status.isUnlocked, status.viewingHiddenVault else { return }
        invalidatePreviews()
        status.viewingHiddenVault = false
        publishVisibleItems()
    }

    func hideHiddenVault() {
        if status.viewingHiddenVault { invalidatePreviews() }
        status.viewingHiddenVault = false
        status.hiddenVaultRevealed = false
        publishVisibleItems()
    }

    @discardableResult
    func moveItemToVaultKind(id: String, target: VaultKind) -> Bool {
        guard status.isUnlocked, status.items.contains(where: { $0.id == id }),
            let index = allItems.firstIndex(where: { $0.id == id && $0.isEncrypted }) else { return false }
        do {
            var updated = allItems
            updated[index] = updated[index].withVaultKind(target)
            try commit(updated)
            return true
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    nonisolated static func normalizedBatchFolder(_ name: String?) throws -> String? {
        guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        let normalized = trimmed.precomposedStringWithCanonicalMapping
        guard PrivateVaultStorage.validComponent(normalized), normalized.utf8.count <= 255,
            normalized.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PrivateVaultStorage.Failure.invalidName
        }
        return normalized
    }

    // MARK: - Add / Restore / Delete

    private struct ImportRequest: Sendable {
        let source: URL
        let kind: VaultKind
        let batchFolder: String?
        let blobs: URL
        let key: SymmetricKey
        let generation: UInt64

        func prepare() throws -> PrivateVaultStorage.Prepared {
            try PrivateVaultStorage.prepare(
                source: source, blobs: blobs, key: key, kind: kind, batchFolder: batchFolder)
        }
    }

    private func importRequest(source: URL, targetVault: VaultKind?, batchFolder: String?) throws -> ImportRequest {
        guard status.isUnlocked, let key = masterKey else { throw PrivateVaultStorage.Failure.locked }
        let resolved = source.standardizedFileURL
        try PrivateVaultStorage.validateSource(resolved, vault: vaultDirectory)
        try PrivateVaultStorage.validateFolder(blobsDirectory)
        let folder = try Self.normalizedBatchFolder(batchFolder)
        // Seed a committed empty catalog before the first blob. An interrupted first import
        // must not be confused with an existing populated vault whose catalog went missing.
        if catalogData == nil { try commit(allItems) }
        return ImportRequest(
            source: resolved, kind: targetVault ?? (status.viewingHiddenVault ? .hidden : .standard),
            batchFolder: folder, blobs: blobsDirectory, key: key, generation: lockGeneration)
    }

    @discardableResult
    func addFile(
        from source: URL, moveOriginal: Bool, targetVault: VaultKind? = nil,
        removal: OriginalRemoval = .unlink, batchFolder: String? = nil
    ) -> Bool {
        do {
            let request = try importRequest(source: source, targetVault: targetVault, batchFolder: batchFolder)
            return finishImport(
                try request.prepare(), generation: request.generation, moveOriginal: moveOriginal, removal: removal)
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    @discardableResult
    func addFileAsync(
        from source: URL, moveOriginal: Bool, targetVault: VaultKind? = nil, batchFolder: String? = nil
    ) async -> Bool {
        let ticket = lockGeneration
        do {
            let request = try importRequest(source: source, targetVault: targetVault, batchFolder: batchFolder)
            let task = Task.detached(priority: .userInitiated) { try request.prepare() }
            let prepared = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            return finishImport(prepared, generation: request.generation, moveOriginal: moveOriginal, removal: .unlink)
        } catch {
            if ticket == lockGeneration { status.lastError = PrivateVaultStorage.errorMessage(for: error) }
            return false
        }
    }

    private func finishImport(
        _ prepared: PrivateVaultStorage.Prepared, generation: UInt64, moveOriginal: Bool, removal: OriginalRemoval
    ) -> Bool {
        guard generation == lockGeneration, status.isUnlocked else {
            prepared.discardUncommitted()
            return false
        }
        do {
            try Task.checkCancellation()
            try prepared.snapshot.check()
            try commit([prepared.item] + allItems)
        } catch {
            if !(error is PublishedCatalogError) { prepared.discardUncommitted() }
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
        // The committed encrypted copy is now authoritative. Never roll it back if source
        // removal is interrupted, fails or discovers a concurrent change.
        guard moveOriginal else { return true }
        do {
            switch removal {
            case .unlink: try prepared.snapshot.removeOriginal()
            case .trash:
                try prepared.snapshot.check()
                try FileManager.default.trashItem(at: prepared.snapshot.source, resultingItemURL: nil)
            }
            onItemVaulted?(prepared.snapshot.source.path, prepared.item.isDirectory)
            return true
        } catch {
            if let partial = error as? PrivateVaultStorage.PartialRemovalError {
                for removedPath in partial.removedFilePaths {
                    onItemVaulted?(removedPath, false)
                }
                for removedDir in partial.removedDirectoryPaths {
                    onItemVaulted?(removedDir, true)
                }
                let removedCount = partial.removedFilePaths.count + partial.removedDirectoryPaths.count
                let survivingCount = partial.survivingFileCount + partial.survivingDirectoryCount
                status.lastError =
                    "Saved an encrypted copy. Removing the original did not finish (\(removedCount) removed, \(survivingCount) remaining), so the remaining items may still be visible—check the original before retrying. "
                    + PrivateVaultStorage.errorMessage(for: partial.underlying)
            } else {
                status.lastError =
                    "Saved an encrypted copy. Removing the original did not finish, so the original (or part of it) may still be visible—check it before retrying. "
                    + PrivateVaultStorage.errorMessage(for: error)
            }
            return false
        }
    }

    @discardableResult
    func restore(id: String) -> Bool {
        performRestore(id: id, destinationParent: nil, allowUnverifiedParent: true)
    }

    @discardableResult
    func restore(id: String, to destinationParent: URL?, allowUnverifiedParent: Bool = false) -> Bool {
        performRestore(id: id, destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
    }

    private func performRestore(id: String, destinationParent: URL?, allowUnverifiedParent: Bool) -> Bool {
        guard status.isUnlocked, let key = masterKey,
            let item = status.items.first(where: { $0.id == id && $0.isEncrypted }),
            restorations.insert(id).inserted else { return false }
        defer { restorations.remove(id) }
        do {
            try checkCurrentCatalog()
            let stage = try PrivateVaultStorage.stageRestore(
                item: item, vault: vaultDirectory, blobs: blobsDirectory, key: key,
                destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
            return try finishRestore(
                item: item, stage: stage,
                destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
        } catch {
            status.lastError = "Couldn’t restore item. " + PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    @discardableResult
    func restoreAsync(id: String) async -> Bool {
        await performRestoreAsync(id: id, destinationParent: nil, allowUnverifiedParent: true)
    }

    @discardableResult
    func restoreAsync(id: String, to destinationParent: URL?, allowUnverifiedParent: Bool = false) async -> Bool {
        await performRestoreAsync(
            id: id, destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
    }

    private func performRestoreAsync(
        id: String, destinationParent: URL?, allowUnverifiedParent: Bool
    ) async -> Bool {
        guard status.isUnlocked, let key = masterKey,
            let item = status.items.first(where: { $0.id == id && $0.isEncrypted }),
            restorations.insert(id).inserted else { return false }
        defer { restorations.remove(id) }
        let ticket = lockGeneration
        let revision = status.itemsRevision
        do {
            try checkCurrentCatalog()
            let vault = vaultDirectory
            let blobs = blobsDirectory
            let task = Task.detached(priority: .userInitiated) {
                try PrivateVaultStorage.stageRestore(
                    item: item, vault: vault, blobs: blobs, key: key,
                    destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
            }
            restoreTasks[id] = task
            defer { restoreTasks.removeValue(forKey: id) }
            let stage = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            guard ticket == lockGeneration, status.isUnlocked, status.itemsRevision == revision,
                status.items.contains(item) else { return false }
            return try finishRestore(
                item: item, stage: stage,
                destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
        } catch {
            if ticket == lockGeneration {
                status.lastError = "Couldn’t restore item. " + PrivateVaultStorage.errorMessage(for: error)
            }
            return false
        }
    }

    /// Hold the vault lock across session validation, exclusive publication and catalog commit so
    /// a competing writer cannot race between checking the catalog and updating it.
    private func finishRestore(
        item: Item, stage: PrivateVaultStorage.RestoreStage,
        destinationParent: URL?, allowUnverifiedParent: Bool
    ) throws -> Bool {
        let directory = try acquireVaultLock()
        defer { Darwin.close(directory) }
        try checkCurrentCatalog()
        guard allItems.contains(item) else { throw PrivateVaultStorage.Failure.stale }
        try Task.checkCancellation()
        let destination = try PrivateVaultStorage.publishRestore(
            stage, item: item, vault: vaultDirectory,
            destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
        do {
            try PrivateVaultStorage.synchronizeDirectory(destination.deletingLastPathComponent())
            let stageCleaned: Bool
            do {
                try stage.cleanup()
                stageCleaned = true
            } catch {
                stageCleaned = false
            }
            try beforeRestoreCatalogCommit?()
            // Keep the encrypted blobs through publication of both the restored file and catalog.
            try commitLocked(allItems.filter { $0.id != item.id }, vaultFD: directory)
            let blobFailures = removeBlobs(for: item)
            if destinationParent == nil && !item.hasOriginalParentIdentity {
                var message =
                    "Restored older vault item to \(destination.path). Its original folder identity wasn’t recorded, so verify the destination."
                if blobFailures > 0 {
                    message += " Some encrypted vault blob files could not be removed from disk."
                }
                status.lastError = message
            } else if !stageCleaned && status.lastError == nil {
                var message =
                    "Restored to \(destination.path), but temporary restore files could not be cleaned up yet. They will be cleared on the next unlock."
                if blobFailures > 0 {
                    message += " Some encrypted vault blob files could not be removed from disk."
                }
                status.lastError = message
            } else if blobFailures > 0 && status.lastError == nil {
                status.lastError =
                    "Restored to \(destination.path), but some encrypted vault blob files could not be removed from disk."
            }
            return true
        } catch {
            status.lastError =
                "Restored a copy to \(destination.path), but the vault catalog couldn’t be updated. The encrypted copy is still intact in the vault. "
                + PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    @discardableResult
    func delete(id: String) -> Bool {
        guard status.isUnlocked, !restorations.contains(id),
            let item = status.items.first(where: { $0.id == id && $0.isEncrypted })
        else { return false }
        do {
            try commit(allItems.filter { $0.id != id })
            if removeBlobs(for: item) > 0 {
                status.lastError = "Removed from vault catalog, but some encrypted vault blob files could not be removed from disk."
            }
            return true
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    // MARK: - In-App Viewing & Thumbnails (no Finder / no QuickLook daemon cache)

    private struct OpenTarget: Sendable {
        let itemID: String
        let viewerKey: String
        let resolvedName: String
        let sourceURL: URL
        let length: Int64
        let expectedSHA256: String?
        let isEncrypted: Bool
        let ext: String
        let key: SymmetricKey
    }

    private func resolveOpenTarget(id: String, entryID: String?) -> OpenTarget? {
        guard status.isUnlocked, let key = masterKey,
            let item = status.items.first(where: { $0.id == id })
        else { return nil }
        if item.isDirectory && entryID == nil { return nil } // Folders browse strictly inside iFinder UI.

        let resolvedName: String
        let sourceBlobURL: URL
        let length: Int64
        let expectedSHA256: String?
        let isEncryptedItem = item.isEncrypted
        if let entryID {
            guard let entry = item.entries.first(where: { $0.id == entryID }) else { return nil }
            if isEncryptedItem {
                guard PrivateVaultStorage.validComponent(entry.blobID) else {
                    status.lastError = PrivateVaultStorage.errorMessage(for: PrivateVaultStorage.Failure.catalog)
                    return nil
                }
            } else {
                guard PrivateVaultStorage.validComponent(item.storedFileName),
                    PrivateVaultStorage.validRelativePath(entry.relativePath) else {
                    status.lastError = PrivateVaultStorage.errorMessage(for: PrivateVaultStorage.Failure.catalog)
                    return nil
                }
            }
            length = entry.byteSize
            expectedSHA256 = entry.sha256Hex
            resolvedName = entry.fileName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: entry.blobID)
                : vaultDirectory.appending(path: item.storedFileName).appending(path: entry.relativePath)
        } else {
            guard PrivateVaultStorage.validComponent(item.storedFileName) else {
                status.lastError = PrivateVaultStorage.errorMessage(for: PrivateVaultStorage.Failure.catalog)
                return nil
            }
            length = item.byteSize
            expectedSHA256 = item.sha256Hex
            resolvedName = item.originalName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: item.storedFileName)
                : vaultDirectory.appending(path: item.storedFileName)
        }

        let ext = (resolvedName as NSString).pathExtension.lowercased()
        let viewerKey = "\(id)|\(entryID ?? "")"
        return OpenTarget(
            itemID: item.id, viewerKey: viewerKey, resolvedName: resolvedName,
            sourceURL: sourceBlobURL, length: length, expectedSHA256: expectedSHA256,
            isEncrypted: isEncryptedItem, ext: ext, key: key)
    }

    nonisolated private static func decryptVerifiedData(
        from sourceURL: URL,
        using key: SymmetricKey,
        expectedByteSize: Int64,
        expectedSHA256: String?,
        maxBytes: Int64
    ) throws -> Data {
        guard expectedByteSize >= 0, expectedByteSize <= maxBytes else {
            throw PrivateVaultCrypto.CryptoError.corruptChunk
        }
        let data = try PrivateVaultCrypto.decryptToData(
            from: sourceURL, using: key, maxBytes: maxBytes)
        guard Int64(data.count) == expectedByteSize else {
            throw PrivateVaultCrypto.CryptoError.verificationFailed
        }
        if let expectedSHA256 {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expectedSHA256 else {
                throw PrivateVaultCrypto.CryptoError.verificationFailed
            }
        }
        return data
    }

    nonisolated private static func decryptOpenData(for target: OpenTarget) throws -> Data {
        let maxBytes: Int64 = (Self.imageExtensions.contains(target.ext) || target.ext == "pdf")
            ? 64 * 1024 * 1024
            : 8 * 1024 * 1024
        return try decryptVerifiedData(
            from: target.sourceURL, using: target.key,
            expectedByteSize: target.length, expectedSHA256: target.expectedSHA256,
            maxBytes: maxBytes)
    }

    private static func openPayload(from data: Data, ext: String) -> ViewerPayload {
        if Self.imageExtensions.contains(ext) { return .imageData(data) }
        if ext == "pdf" { return .pdfData(data) }
        return .textContent(String(decoding: data, as: UTF8.self))
    }

    private static func needsMemoryDecrypt(_ target: OpenTarget) -> Bool {
        target.isEncrypted && (
            imageExtensions.contains(target.ext)
                || target.ext == "pdf"
                || textExtensions.contains(target.ext))
    }

    private func deliverOpenPayload(_ payload: ViewerPayload, for target: OpenTarget, preview: Bool, owner: PreviewOwner) {
        previewState = preview ? (target.itemID, owner) : nil
        onOpenViewer?(target.viewerKey, target.resolvedName, target.resolvedName, payload)
    }

    private func handleOpenError(_ error: Error, preview: Bool) {
        if preview, previewState != nil {
            previewState = nil
            onDismissPreview?()
        }
        status.lastError = "Couldn’t decrypt item for viewing: \(PrivateVaultStorage.errorMessage(for: error))"
    }

    private func openImmediate(_ target: OpenTarget, preview: Bool, owner: PreviewOwner) {
        if !target.isEncrypted {
            // Never hand a legacy plaintext URL to a player during migration.
            deliverOpenPayload(.unsupported, for: target, preview: preview, owner: owner)
        } else if Self.videoExtensions.contains(target.ext),
            let movie = PrivateVaultMovie(
                source: target.sourceURL, ext: target.ext, length: target.length, key: target.key)
        {
            activeMovies.add(movie)
            deliverOpenPayload(.video(movie), for: target, preview: preview, owner: owner)
        } else {
            deliverOpenPayload(.unsupported, for: target, preview: preview, owner: owner)
        }
    }

    private func finishAsyncOpen(
        _ target: OpenTarget, preview: Bool, owner: PreviewOwner,
        lockTicket: UInt64, revision: UInt64, openTicket: UInt64, previewTicket: UInt64
    ) async -> Bool {
        let worker = Task.detached(priority: .userInitiated) {
            try Self.decryptOpenData(for: target)
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard !Task.isCancelled, lockTicket == lockGeneration, status.isUnlocked,
                status.itemsRevision == revision, openTicket == openGeneration,
                previewTicket == previewGeneration,
                status.items.contains(where: { $0.id == target.itemID })
            else { return false }
            deliverOpenPayload(
                Self.openPayload(from: data, ext: target.ext),
                for: target, preview: preview, owner: owner)
            return true
        } catch is CancellationError {
            return false
        } catch {
            guard !Task.isCancelled, lockTicket == lockGeneration, status.isUnlocked,
                status.itemsRevision == revision, openTicket == openGeneration,
                previewTicket == previewGeneration
            else { return false }
            handleOpenError(error, preview: preview)
            return false
        }
    }

    func open(id: String, entryID: String? = nil, preview: Bool = false, owner: PreviewOwner = .launcher) {
        openGeneration &+= 1
        openTask?.cancel()
        openTask = nil
        openTaskOwner = nil
        guard let target = resolveOpenTarget(id: id, entryID: entryID) else { return }

        guard Self.needsMemoryDecrypt(target) else {
            openImmediate(target, preview: preview, owner: owner)
            return
        }

        if target.length <= Self.syncOpenDecryptThreshold {
            do {
                let data = try Self.decryptOpenData(for: target)
                deliverOpenPayload(
                    Self.openPayload(from: data, ext: target.ext),
                    for: target, preview: preview, owner: owner)
            } catch {
                handleOpenError(error, preview: preview)
            }
            return
        }

        let lockTicket = lockGeneration
        let revision = status.itemsRevision
        let openTicket = openGeneration
        let previewTicket = previewGeneration
        openTaskOwner = preview ? owner : nil
        openTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.openGeneration == openTicket {
                    self.openTask = nil
                    self.openTaskOwner = nil
                }
            }
            _ = await self.finishAsyncOpen(
                target, preview: preview, owner: owner,
                lockTicket: lockTicket, revision: revision,
                openTicket: openTicket, previewTicket: previewTicket)
        }
    }

    @discardableResult
    func openAsync(id: String, entryID: String? = nil, preview: Bool = false, owner: PreviewOwner = .launcher) async -> Bool {
        openGeneration &+= 1
        openTask?.cancel()
        openTask = nil
        openTaskOwner = nil
        guard let target = resolveOpenTarget(id: id, entryID: entryID) else { return false }

        guard Self.needsMemoryDecrypt(target) else {
            openImmediate(target, preview: preview, owner: owner)
            return true
        }

        let lockTicket = lockGeneration
        let revision = status.itemsRevision
        let openTicket = openGeneration
        let previewTicket = previewGeneration
        openTaskOwner = preview ? owner : nil
        defer {
            if openGeneration == openTicket {
                openTaskOwner = nil
            }
        }
        return await finishAsyncOpen(
            target, preview: preview, owner: owner,
            lockTicket: lockTicket, revision: revision,
            openTicket: openTicket, previewTicket: previewTicket)
    }

    func ownsPreview(_ owner: PreviewOwner) -> Bool {
        previewState?.owner == owner
    }

    private func invalidatePreviews(dismiss: Bool = true, owner: PreviewOwner? = nil) {
        previewGeneration &+= 1
        if owner == nil || openTaskOwner == owner {
            openGeneration &+= 1
            openTask?.cancel()
            openTask = nil
            openTaskOwner = nil
        }
        for entry in inFlightThumbnails.values { entry.task.cancel() }
        for task in thumbnailTasks.values { task.cancel() }
        let waiters = thumbnailWaiters
        thumbnailWaiters.removeAll()
        for waiter in waiters { waiter.continuation.resume(returning: false) }
        if let previewState, owner == nil || previewState.owner == owner {
            self.previewState = nil
            if dismiss { onDismissPreview?() }
        }
    }

    /// Scanner review shares the Vault's two decode slots. Validate after waiting for a
    /// slot and again after decoding so a replacement at the same path cannot be shown.
    func reviewThumbnail(_ candidate: NSFWContentScanner.Candidate) async -> NSImage? {
        let revision = status.itemsRevision
        let bytes = candidate.isVideo ? Int64(PrivateVaultCrypto.chunkSize) : candidate.byteSize
        guard status.isUnlocked, await acquireThumbnailBudget(bytes: bytes) else { return nil }
        defer { releaseThumbnailBudget(bytes: bytes) }
        guard !Task.isCancelled, status.isUnlocked, revision == status.itemsRevision,
            candidate.isCurrent else { return nil }
        let image = await NSFWContentScanner.makeReviewThumbnail(
            path: candidate.path, isVideo: candidate.isVideo, timestampMS: candidate.timestampMS)
        guard !Task.isCancelled, status.isUnlocked, revision == status.itemsRevision,
            candidate.isCurrent else { return nil }
        return image
    }

    private func canStartThumbnail(bytes: Int64) -> Bool {
        activeThumbnailCount < Self.maxConcurrentThumbnails
            && activeThumbnailBytes + bytes <= Self.maxInFlightThumbnailBytes
    }

    /// Limit concurrent source buffers, total in-flight bytes, and AVFoundation decoders across both windows.
    /// Queue only an identifier, byte reservation, and continuation—never a master key or decrypted bytes.
    private func acquireThumbnailBudget(bytes: Int64) async -> Bool {
        guard !Task.isCancelled, bytes >= 0, bytes <= Self.maxInFlightThumbnailBytes else { return false }
        if canStartThumbnail(bytes: bytes) {
            activeThumbnailCount += 1
            activeThumbnailBytes += bytes
            return true
        }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                thumbnailWaiters.append(ThumbnailWaiter(id: id, bytes: bytes, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let index = self.thumbnailWaiters.firstIndex(where: { $0.id == id }) else { return }
                self.thumbnailWaiters.remove(at: index).continuation.resume(returning: false)
            }
        }
    }

    private func releaseThumbnailBudget(bytes: Int64) {
        activeThumbnailCount = max(0, activeThumbnailCount - 1)
        activeThumbnailBytes = max(0, activeThumbnailBytes - bytes)
        while let next = thumbnailWaiters.first, canStartThumbnail(bytes: next.bytes) {
            thumbnailWaiters.removeFirst()
            activeThumbnailCount += 1
            activeThumbnailBytes += next.bytes
            next.continuation.resume(returning: true)
        }
    }

    nonisolated static func readBoundedRegularFile(
        at url: URL, expectedLength: Int64, maxBytes: Int64
    ) -> Data? {
        guard expectedLength >= 0, expectedLength <= maxBytes else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0,
            (info.st_mode & S_IFMT) == S_IFREG,
            info.st_size >= 0,
            info.st_size <= maxBytes,
            info.st_size == expectedLength
        else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        guard let data = try? handle.read(upToCount: Int(maxBytes) + 1),
            Int64(data.count) == expectedLength
        else { return nil }
        return data
    }

    /// A movie thumbnail uses the same encrypted range reader as playback.
    func generateThumbnail(itemID: String, entryID: String? = nil, maxPixel: CGFloat) async -> NSImage? {
        let generation = previewGeneration
        let revision = status.itemsRevision
        guard status.isUnlocked, maxPixel.isFinite, maxPixel > 0,
            let item = status.items.first(where: { $0.id == itemID })
        else { return nil }
        let name: String
        let sourceURL: URL
        let encrypted = item.isEncrypted
        let length: Int64
        let expectedSHA256: String?
        if let entryID {
            guard let entry = item.entries.first(where: { $0.id == entryID }) else { return nil }
            if encrypted {
                guard PrivateVaultStorage.validComponent(entry.blobID) else { return nil }
            } else {
                guard PrivateVaultStorage.validComponent(item.storedFileName),
                    PrivateVaultStorage.validRelativePath(entry.relativePath) else { return nil }
            }
            name = entry.fileName
            length = entry.byteSize
            expectedSHA256 = entry.sha256Hex
            sourceURL = encrypted
                ? blobURL(for: entry.blobID)
                : vaultDirectory.appending(path: item.storedFileName).appending(path: entry.relativePath)
        } else {
            guard !item.isDirectory, PrivateVaultStorage.validComponent(item.storedFileName) else { return nil }
            name = item.originalName
            length = item.byteSize
            expectedSHA256 = item.sha256Hex
            sourceURL = encrypted
                ? blobURL(for: item.storedFileName)
                : vaultDirectory.appending(path: item.storedFileName)
        }
        let ext = (name as NSString).pathExtension.lowercased()
        let isImage = Self.imageExtensions.contains(ext)
        let isVideo = encrypted && Self.videoExtensions.contains(ext)
        guard isImage || isVideo else { return nil }
        let reservedBytes: Int64
        if isImage {
            guard length > 0, length <= Self.maxInFlightThumbnailBytes else { return nil }
            reservedBytes = length
        } else {
            reservedBytes = min(max(length, 1), Int64(PrivateVaultCrypto.chunkSize))
        }
        let targetMax = Int(min(maxPixel, 720).rounded(.up))
        let dedupKey = ThumbnailKey(
            generation: generation, revision: revision,
            vaultKind: status.viewingHiddenVault ? .hidden : .standard,
            itemID: itemID,
            entryID: entryID,
            maxPixel: targetMax)

        let sharedTask: Task<CGImage?, Never>
        if let existing = inFlightThumbnails[dedupKey] {
            sharedTask = existing.task
        } else {
            let sharedID = UUID()
            let decodeHook = beforeThumbnailDecode
            let task = Task { @MainActor [weak self] () -> CGImage? in
                guard let self else { return nil }
                defer {
                    if self.inFlightThumbnails[dedupKey]?.id == sharedID {
                        self.inFlightThumbnails.removeValue(forKey: dedupKey)
                    }
                }
                guard await self.acquireThumbnailBudget(bytes: reservedBytes) else { return nil }
                defer { self.releaseThumbnailBudget(bytes: reservedBytes) }
                guard !Task.isCancelled, self.previewGeneration == generation, self.status.isUnlocked,
                    self.status.itemsRevision == revision,
                    let key = self.masterKey,
                    self.status.items.contains(where: { $0.id == itemID })
                else { return nil }

                let decodeID = UUID()
                let decodeTask = Task.detached(priority: .utility) { () -> CGImage? in
                    if Task.isCancelled { return nil }
                    if let decodeHook { await decodeHook() }
                    if Task.isCancelled { return nil }
                    if isImage {
                        let data: Data
                        if encrypted {
                            guard let plain = try? Self.decryptVerifiedData(
                                from: sourceURL, using: key,
                                expectedByteSize: length, expectedSHA256: expectedSHA256,
                                maxBytes: reservedBytes)
                            else { return nil }
                            data = plain
                        } else {
                            guard let plain = Self.readBoundedRegularFile(
                                at: sourceURL, expectedLength: length, maxBytes: reservedBytes)
                            else { return nil }
                            data = plain
                        }
                        if Task.isCancelled { return nil }
                        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                        let opts: [CFString: Any] = [
                            kCGImageSourceCreateThumbnailFromImageAlways: true,
                            kCGImageSourceCreateThumbnailWithTransform: true,
                            kCGImageSourceThumbnailMaxPixelSize: targetMax
                        ]
                        return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
                    }

                    if isVideo,
                        let movie = PrivateVaultMovie(source: sourceURL, ext: ext, length: length, key: key) {
                        defer { movie.invalidate() }
                        return await withTaskCancellationHandler {
                            guard !Task.isCancelled else { return nil }
                            let generator = AVAssetImageGenerator(asset: movie.asset)
                            generator.appliesPreferredTrackTransform = true
                            generator.maximumSize = CGSize(width: targetMax, height: targetMax)
                            let time = CMTime(seconds: 1.0, preferredTimescale: 600)
                            if let result = try? await generator.image(at: time).image {
                                return result
                            }
                            guard !Task.isCancelled else { return nil }
                            return try? await generator.image(at: .zero).image
                        } onCancel: {
                            movie.invalidate()
                        }
                    }
                    return nil
                }
                self.thumbnailTasks[decodeID] = decodeTask
                defer { self.thumbnailTasks.removeValue(forKey: decodeID) }
                return await withTaskCancellationHandler {
                    await decodeTask.value
                } onCancel: {
                    decodeTask.cancel()
                }
            }
            inFlightThumbnails[dedupKey] = (sharedID, task)
            sharedTask = task
        }

        let cgImage = await sharedTask.value
        guard !Task.isCancelled, previewGeneration == generation, status.isUnlocked,
            status.itemsRevision == revision,
            status.items.contains(where: { $0.id == itemID }), let cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }

    // MARK: - Search helper (used by Launcher `PV ` mode and Settings search)

    func filteredItems(query: String) -> [Item] {
        let base = status.items
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        let needle = trimmed.lowercased()
        return base.filter { item in
            if item.originalName.localizedCaseInsensitiveContains(needle)
                || item.batchFolder?.localizedCaseInsensitiveContains(needle) == true { return true }
            return item.entries.contains { $0.relativePath.lowercased().contains(needle) }
        }
    }

    /// Reads an item's decrypted bytes on disk check for tests & integrity verification.
    func decryptBlobToFile(blobID: String, to destination: URL) throws {
        guard status.isUnlocked, let key = masterKey else { throw PrivateVaultStorage.Failure.locked }
        guard PrivateVaultStorage.validComponent(blobID) else { throw PrivateVaultStorage.Failure.catalog }
        try PrivateVaultCrypto.decryptFile(from: blobURL(for: blobID), to: destination, using: key)
    }

    // MARK: - Internal Auth & Migration

    /// The caller owns this descriptor. Closing it releases the nonblocking lock.
    private func acquireVaultLock() throws -> Int32 {
        let fd = Darwin.open(vaultDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw PrivateVaultStorage.mapPOSIX(errno) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw PrivateVaultStorage.Failure.stale
        }
        return fd
    }

    private struct HeaderSyncError: Error {
        let underlying: Error
    }

    private func verifyKey(_ key: SymmetricKey, verifier: Data) -> Bool {
        (try? PrivateVaultCrypto.openData(verifier, using: key, aad: Self.metaVerifierAAD))
            == Self.metaVerifierPlaintext
    }

    private func openVaultAfterAuth(fromLauncher: Bool) -> Bool {
        guard let keyBackend else { return false }
        status.needsRecoveryCode = false
        do {
            try prepareBaseVaultDirectory()
            // Check for first use and mutate subdirs under the same lock as Keychain and header writes.
            let directory = try acquireVaultLock()
            defer { Darwin.close(directory) }
            try prepareDirectories()
            let fm = FileManager.default
            let headerExists = try PrivateVaultStorage.exists(metaURL)
            let catalogExists = try PrivateVaultStorage.exists(encryptedManifestURL)
            let blobs = try fm.contentsOfDirectory(atPath: blobsDirectory.path)
            if !catalogExists, blobs.contains(where: { $0 != ".metadata_never_index" }) {
                throw PrivateVaultStorage.Failure.catalog
            }
            if headerExists {
                guard let meta = loadMetaHeader(), meta.version == 2 else {
                    throw PrivateVaultStorage.Failure.catalog
                }
                guard let existing = try keyBackend.loadMasterKey() else {
                    status.needsRecoveryCode = true
                    status.lastError = "Enter your recovery code to unlock this vault."
                    return false
                }
                var keyVerified = false
                if let verifier = meta.keyVerifier {
                    guard verifyKey(existing, verifier: verifier) else {
                        status.needsRecoveryCode = true
                        status.lastError =
                            "The stored Keychain key doesn’t match this vault. Enter your recovery code to unlock it."
                        return false
                    }
                    keyVerified = true
                }
                do {
                    return try finishUnlock(using: existing, fromLauncher: fromLauncher)
                } catch PrivateVaultCrypto.CryptoError.corruptChunk where catalogExists && !keyVerified {
                    status.needsRecoveryCode = true
                    status.lastError =
                        "The stored Keychain key couldn’t unlock this vault. Enter your recovery code to unlock it."
                    return false
                }
            }
            // Never create a new key over an existing vault, even with a missing header.
            if catalogExists {
                guard let existing = try keyBackend.loadMasterKey() else {
                    throw PrivateVaultStorage.Failure.catalog
                }
                _ = try readCatalog(using: existing)
                try installRecoveryHeader(for: existing, vaultFD: directory)
                return try finishUnlock(using: existing, fromLauncher: fromLauncher)
            }
            if (try keyBackend.loadMasterKey()) != nil {
                status.lastError =
                    "Couldn’t create a new vault because a vault key already exists in Keychain. Restore your vault files or remove the existing Keychain item first."
                return false
            }
            let freshKey = PrivateVaultCrypto.generateMasterKey()
            try keyBackend.saveMasterKey(freshKey)
            guard try keyBackend.loadMasterKey() == freshKey else { throw PrivateVaultCrypto.CryptoError.invalidKey }
            try installRecoveryHeader(for: freshKey, vaultFD: directory)
            return try finishUnlock(using: freshKey, fromLauncher: fromLauncher)
        } catch let syncError as HeaderSyncError {
            status.lastError =
                "Save the recovery code shown now. The vault header was created, but directory sync failed—lock and unlock again to verify before adding files. "
                + PrivateVaultStorage.errorMessage(for: syncError.underlying)
            return false
        } catch {
            status.lastError = "Couldn’t unlock vault. " + PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    private func installRecoveryHeader(for key: SymmetricKey, vaultFD: Int32) throws {
        let code = PrivateVaultCrypto.generateRecoveryCode()
        let wrapped = try PrivateVaultCrypto.wrapMasterKey(key, recoveryCode: code)
        let verifier = try PrivateVaultCrypto.sealData(
            Self.metaVerifierPlaintext, using: key, aad: Self.metaVerifierAAD)
        let meta = MetaHeader(version: 2, wrappedKeyByRecovery: wrapped, keyVerifier: verifier)
        do {
            try saveMetaHeader(meta, vaultFD: vaultFD)
        } catch let syncError as HeaderSyncError {
            status.pendingRecoveryCode = code
            throw syncError
        }
        guard loadMetaHeader() == meta else { throw PrivateVaultStorage.Failure.catalog }
        status.pendingRecoveryCode = code
    }

    private func finishUnlock(using key: SymmetricKey, fromLauncher: Bool) throws -> Bool {
        let (encryptedItems, data) = try readCatalog(using: key)
        let legacy = try readLegacyManifest()
        let existing = Set(encryptedItems.map(\.id))
        let unmigrated = legacy.filter { !existing.contains($0.id) }
        guard Set(unmigrated.map(\.id)).count == unmigrated.count else { throw PrivateVaultStorage.Failure.catalog }
        masterKey = key
        catalogData = data
        unlockedByLauncher = fromLauncher
        status.isUnlocked = true
        status.needsRecoveryCode = false
        status.isEncryptedStorage = unmigrated.isEmpty
        status.vaultDirectoryPath = vaultDirectory.path
        status.hiddenVaultRevealed = false
        status.viewingHiddenVault = false
        status.lastError = nil
        if !PrivateVaultStorage.recoverRestores(vault: vaultDirectory, key: key) {
            status.lastError = "An interrupted restore could not be cleaned up. Reconnect its original volume and unlock again."
        }
        allItems = encryptedItems + unmigrated
        publishVisibleItems()
        if !unmigrated.isEmpty {
            startLegacyMigration(unmigrated, key: key)
        } else if !legacy.isEmpty {
            status.lastError = "An earlier migration left original files. Keep them until you verify your encrypted copies."
        } else if FileManager.default.fileExists(atPath: legacyManifestURL.path) {
            try? FileManager.default.removeItem(at: legacyManifestURL)
        }
        return true
    }

    private func startLegacyMigration(_ legacyItems: [Item], key: SymmetricKey) {
        let ticket = lockGeneration
        migrationTask?.cancel()
        status.migrationProgress = "Encrypting 0 of \(legacyItems.count) existing items…"
        let vault = vaultDirectory
        let blobs = blobsDirectory
        migrationTask = Task { [weak self] in
            guard let self, self.lockGeneration == ticket else { return }
            defer {
                if self.lockGeneration == ticket {
                    self.status.migrationProgress = nil
                    self.migrationTask = nil
                }
            }
            do {
                if self.catalogData == nil { try self.commit(self.allItems) }
                for (i, legacy) in legacyItems.enumerated() {
                    try Task.checkCancellation()
                    let source = vault.appending(path: legacy.storedFileName)
                    let work = Task.detached(priority: .utility) {
                        try PrivateVaultStorage.prepare(
                            source: source, blobs: blobs, key: key,
                            kind: legacy.vaultKind, batchFolder: legacy.batchFolder, legacy: legacy)
                    }
                    let prepared = try await withTaskCancellationHandler {
                        try await work.value
                    } onCancel: {
                        work.cancel()
                    }
                    do {
                        try Task.checkCancellation()
                        guard self.lockGeneration == ticket, self.status.isUnlocked,
                            let index = self.allItems.firstIndex(where: { $0.id == legacy.id && !$0.isEncrypted })
                        else { throw PrivateVaultStorage.Failure.locked }
                        try prepared.snapshot.check()
                        var candidate = self.allItems
                        candidate[index] = prepared.item
                        try self.commit(candidate)
                    } catch {
                        if !(error is PublishedCatalogError) { prepared.discardUncommitted() }
                        throw error
                    }
                    // The detached worker must never delete the only copy or publish after lock.
                    try prepared.snapshot.removeOriginal()
                    self.status.migrationProgress = "Encrypting \(i + 1) of \(legacyItems.count) existing items…"
                }
                guard try self.readLegacyManifest().isEmpty else { throw PrivateVaultStorage.Failure.catalog }
                try FileManager.default.removeItem(at: self.legacyManifestURL)
                self.status.isEncryptedStorage = true
            } catch {
                guard self.lockGeneration == ticket else { return }
                self.status.lastError =
                    "Migration paused. Preserve the original vault files. "
                    + PrivateVaultStorage.errorMessage(for: error)
            }
        }
    }

    // MARK: - Catalog transactions

    private struct PublishedCatalogError: LocalizedError {
        var errorDescription: String? {
            "Catalog confirmation failed after saving. Keep the original and unlock the vault again."
        }
    }

    private func readCatalog(using key: SymmetricKey) throws -> ([Item], Data?) {
        guard try PrivateVaultStorage.exists(encryptedManifestURL) else {
            let blobs = try FileManager.default.contentsOfDirectory(atPath: blobsDirectory.path)
            guard blobs.allSatisfy({ $0 == ".metadata_never_index" }) else { throw PrivateVaultStorage.Failure.catalog }
            return ([], nil)
        }
        let data = try Data(contentsOf: encryptedManifestURL)
        let plain = try PrivateVaultCrypto.openData(data, using: key, aad: Self.manifestAAD)
        let decoded = try JSONDecoder().decode([Item].self, from: plain).filter(\.isEncrypted)
        var ids = Set<String>()
        var blobs = Set<String>()
        for item in decoded {
            guard ids.insert(item.id).inserted,
                PrivateVaultStorage.validComponent(item.originalName),
                item.originalParentPath.hasPrefix("/"),
                item.isDirectory ? item.childCount == item.entries.count : item.entries.isEmpty,
                item.entries.allSatisfy({ PrivateVaultStorage.validRelativePath($0.relativePath) }),
                item.directoryPaths.allSatisfy(PrivateVaultStorage.validRelativePath)
            else { throw PrivateVaultStorage.Failure.catalog }
            let names = item.isDirectory ? item.entries.map(\.blobID) : [item.storedFileName]
            for name in names {
                guard PrivateVaultStorage.validComponent(name), blobs.insert(name).inserted else {
                    throw PrivateVaultStorage.Failure.catalog
                }
            }
        }
        return (decoded, data)
    }

    private func checkCurrentCatalog() throws {
        guard status.isUnlocked, masterKey != nil else { throw PrivateVaultStorage.Failure.locked }
        try PrivateVaultStorage.validateFolder(vaultDirectory)
        try PrivateVaultStorage.validateFolder(blobsDirectory)
        let onDisk = try PrivateVaultStorage.exists(encryptedManifestURL) ? Data(contentsOf: encryptedManifestURL) : nil
        guard onDisk == catalogData else { throw PrivateVaultStorage.Failure.stale }
    }

    /// Exclusively publish a verified encrypted catalog. A failure before rename leaves the old
    /// manifest untouched. After rename, keep both copies until the new catalog is confirmed.
    private func commit(_ candidate: [Item]) throws {
        guard masterKey != nil, status.isUnlocked else { throw PrivateVaultStorage.Failure.locked }
        let directory = try acquireVaultLock()
        defer { Darwin.close(directory) }
        try commitLocked(candidate, vaultFD: directory)
    }

    private func commitLocked(_ candidate: [Item], vaultFD: Int32) throws {
        guard let key = masterKey, status.isUnlocked else { throw PrivateVaultStorage.Failure.locked }
        let plain = try JSONEncoder().encode(candidate.filter(\.isEncrypted))
        let sealed = try PrivateVaultCrypto.sealData(plain, using: key, aad: Self.manifestAAD)
        try checkCurrentCatalog()
        let staged = vaultDirectory.appending(path: ".catalog-" + UUID().uuidString)
        let writer = try PrivateVaultCrypto.exclusiveWriter(at: staged)
        var writerClosed = false
        defer {
            if !writerClosed { try? writer.close() }
            try? FileManager.default.removeItem(at: staged)
        }
        try writer.write(contentsOf: sealed)
        try writer.synchronize()
        try writer.close()
        writerClosed = true
        let readBack = try Data(contentsOf: staged)
        guard readBack == sealed,
            try PrivateVaultCrypto.openData(readBack, using: key, aad: Self.manifestAAD) == plain
        else { throw PrivateVaultStorage.Failure.catalog }
        try checkCurrentCatalog()
        let flags = catalogData == nil ? UInt32(RENAME_EXCL) : 0
        guard renamex_np(staged.path, encryptedManifestURL.path, flags) == 0 else {
            throw PrivateVaultStorage.mapPOSIX(errno)
        }
        // A rename may already have published the catalog. Never discard its blobs
        // or unlink the only source if directory synchronization fails afterwards.
        guard synchronizeCatalog(vaultFD) == 0,
            (try? Data(contentsOf: encryptedManifestURL)) == sealed else {
            lock()
            throw PublishedCatalogError()
        }
        catalogData = sealed
        allItems = candidate
        status.lastError = nil
        publishVisibleItems()
    }

    private func readLegacyManifest() throws -> [Item] {
        guard try PrivateVaultStorage.exists(legacyManifestURL) else { return [] }
        let data = try Data(contentsOf: legacyManifestURL)
        let decoded = try JSONDecoder().decode([Item].self, from: data)
        let reserved = ["manifest.json", "manifest.vault", "vault.meta.json", "blobs", ".tmp"]
        return try decoded.filter { item in
            guard !item.isEncrypted, PrivateVaultStorage.validComponent(item.storedFileName),
                !reserved.contains(item.storedFileName.lowercased()),
                PrivateVaultStorage.validComponent(item.originalName), item.originalParentPath.hasPrefix("/")
            else { throw PrivateVaultStorage.Failure.catalog }
            return try PrivateVaultStorage.exists(vaultDirectory.appending(path: item.storedFileName))
        }
    }

    private func removeBlobs(for item: Item) -> Int {
        let fm = FileManager.default
        let names = item.isDirectory
            ? item.entries.map(\.blobID)
            : (item.storedFileName.isEmpty ? [] : [item.storedFileName])
        var failedCount = 0
        for name in names {
            guard PrivateVaultStorage.validComponent(name) else {
                Self.logger.error("Skipped removing vault blob with invalid identifier")
                failedCount += 1
                continue
            }
            do {
                try fm.removeItem(at: blobURL(for: name))
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                continue
            } catch let error as POSIXError where error.code == .ENOENT {
                continue
            } catch {
                let nsError = error as NSError
                if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                    continue
                }
                Self.logger.error("Failed to remove vault blob file (\(nsError.domain, privacy: .public) code \(nsError.code))")
                failedCount += 1
            }
        }
        return failedCount
    }

    private func publishVisibleItems() {
        if launcherSelection.share.isPresented { launcherSelection.cancel() }
        clearShare()
        let targetKind: VaultKind = status.viewingHiddenVault ? .hidden : .standard
        status.itemsRevision &+= 1
        status.items = allItems.filter { $0.vaultKind == targetKind }
        if let previewState, !status.items.contains(where: { $0.id == previewState.itemID }) {
            invalidatePreviews()
        }
        status.itemCount = allItems.filter { $0.vaultKind == .standard }.count
    }

    private func refreshLockedSummary() {
        status.itemCount = 0
        status.isEncryptedStorage = !FileManager.default.fileExists(atPath: legacyManifestURL.path)
    }

    private func loadMetaHeader() -> MetaHeader? {
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? JSONDecoder().decode(MetaHeader.self, from: data)
    }

    private func saveMetaHeader(_ meta: MetaHeader, vaultFD: Int32) throws {
        let data = try JSONEncoder().encode(meta)
        let stage = vaultDirectory.appending(path: ".header-" + UUID().uuidString)
        let writer = try PrivateVaultCrypto.exclusiveWriter(at: stage)
        var writerClosed = false
        defer {
            if !writerClosed { try? writer.close() }
            try? FileManager.default.removeItem(at: stage)
        }
        try writer.write(contentsOf: data)
        try writer.synchronize()
        try writer.close()
        writerClosed = true
        guard renamex_np(stage.path, metaURL.path, UInt32(RENAME_EXCL)) == 0 else {
            throw PrivateVaultStorage.mapPOSIX(errno)
        }
        guard synchronizeCatalog(vaultFD) == 0 else {
            let code = errno
            throw HeaderSyncError(underlying: PrivateVaultStorage.mapPOSIX(code == 0 ? EIO : code))
        }
    }

    private func blobURL(for blobID: String) -> URL {
        blobsDirectory.appending(path: blobID, directoryHint: .notDirectory)
    }

    private func prepareBaseVaultDirectory() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: vaultDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try PrivateVaultStorage.validateFolder(vaultDirectory)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: vaultDirectory.path)
    }

    private func prepareDirectories() throws {
        let fm = FileManager.default
        try prepareBaseVaultDirectory()
        for dir in [vaultDirectory, blobsDirectory, tempDirectory] {
            if dir != vaultDirectory {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try PrivateVaultStorage.validateFolder(dir)
                try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            }
            let marker = dir.appending(path: ".metadata_never_index")
            if !fm.fileExists(atPath: marker.path) {
                fm.createFile(atPath: marker.path, contents: Data())
            }
        }
        var mutableTemp = tempDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? mutableTemp.setResourceValues(values)
    }

    private func prepareDirectoriesAndWipeTemp() {
        do {
            try prepareBaseVaultDirectory()
            guard let fd = try? acquireVaultLock() else { return }
            defer { Darwin.close(fd) }
            try prepareDirectories()
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return
        }
        wipeAllTempFiles()
    }

    private func wipeAllTempFiles() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: tempDirectory, includingPropertiesForKeys: nil)
        else { return }
        for url in entries where url.lastPathComponent != ".metadata_never_index" {
            try? fm.removeItem(at: url)
        }
    }
}

/// AVFoundation retains its resource loader delegate weakly. The viewer (or thumbnail
/// task) owns this object for the playback lifetime. Only the serial queue reads frames.
final class PrivateVaultMovie: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    let asset: AVURLAsset
    private let queue = DispatchQueue(label: "ifinder.vault.media")
    private let source: URL
    private let length: Int64
    private let type: String
    private let session: OSAllocatedUnfairLock<SymmetricKey?>

    private static func movieType(for ext: String) -> UTType? {
        if let type = UTType(filenameExtension: ext), type.conforms(to: .movie) {
            return type
        }
        switch ext.lowercased() {
        case "mp4": return .mpeg4Movie
        case "mov": return .quickTimeMovie
        case "m4v": return UTType("com.apple.m4v-video")
        default: return nil
        }
    }

    init?(source: URL, ext: String, length: Int64, key: SymmetricKey) {
        guard length > 0, let type = Self.movieType(for: ext),
            let url = URL(string: "ifinder-vault://local/\(UUID().uuidString).\(ext)") else { return nil }
        self.source = source
        self.length = length
        self.type = type.identifier
        self.session = OSAllocatedUnfairLock(initialState: key)
        self.asset = AVURLAsset(url: url)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: queue)
    }

    var isInvalidated: Bool {
        session.withLock { $0 == nil }
    }

    func invalidate() {
        session.withLock { $0 = nil }
        asset.cancelLoading()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = type
            info.contentLength = length
            info.isByteRangeAccessSupported = true
        }
        do {
            if let data = request.dataRequest {
                var offset = data.currentOffset
                guard offset >= 0, offset <= length, data.requestedOffset >= 0,
                    data.requestedOffset <= offset, data.requestedLength >= 0 else {
                    throw URLError(.badServerResponse)
                }
                let end = data.requestsAllDataToEndOfResource ? length :
                    data.requestedOffset + min(length - data.requestedOffset, Int64(data.requestedLength))
                while offset < end {
                    guard !request.isCancelled, let key = session.withLock({ $0 }) else {
                        throw URLError(.cancelled)
                    }
                    let chunk = try PrivateVaultCrypto.mediaChunk(
                        at: offset, length: length, from: source, using: key)
                    let next = min(end, chunk.start + Int64(chunk.data.count))
                    guard !request.isCancelled, session.withLock({ $0 != nil }) else {
                        throw URLError(.cancelled)
                    }
                    data.respond(with: chunk.data[Int(offset - chunk.start)..<Int(next - chunk.start)])
                    offset = next
                }
            }
            request.finishLoading()
        } catch {
            if !request.isCancelled { request.finishLoading(with: error) }
        }
        return true
    }
}

struct VaultBatchProgress: Codable, Sendable, Equatable {
    let id: UUID
    var processed: Int
    let total: Int
}

struct VaultBatchRequest: Codable, Sendable {
    enum Action: Codable, Sendable, Equatable {
        case share
        case restore
        case move(URL)
    }

    var id = UUID()
    let revision: UInt64
    let ids: [String]
    let action: Action
}

struct VaultBatchReport: Codable, Sendable {
    var completed: [String] = []
    var shareURLs: [URL] = []
}

extension PrivateVaultService {
    /// The owner retains the authenticated receipts until the originating picker finishes.
    /// Only the current request can release them; stale, mismatched, or already-cleared IDs
    /// are ignored safely without disturbing an active share. Never accept cleanup paths over IPC.
    func finishShare(_ id: UUID) {
        guard shareID == id else { return }
        clearShare()
    }

    private func clearShare() {
        shareTask?.cancel()
        shareTask = nil
        shareID = nil
        for stage in shareStages {
            do { try stage.cleanup() }
            catch { status.lastError = String(localized: "Temporary files will be removed on the next unlock.") }
        }
        shareStages.removeAll()
    }

    func performBatch(_ request: VaultBatchRequest) async -> VaultBatchReport {
        var report = VaultBatchReport()
        let ids = request.ids
        guard !Task.isCancelled, status.isUnlocked, status.itemsRevision == request.revision,
            status.batchProgress == nil, shareID == nil, status.migrationProgress == nil,
            !ids.isEmpty, Set(ids).count == ids.count,
            Set(ids).isSubset(of: Set(status.items.lazy.filter(\.isEncrypted).map(\.id)))
        else { return report }
        let sharing = request.action == .share
        if sharing { shareID = request.id }
        status.batchProgress = .init(id: request.id, processed: 0, total: ids.count)
        defer {
            if status.batchProgress?.id == request.id { status.batchProgress = nil }
        }
        var revision = request.revision
        for id in ids {
            guard !Task.isCancelled, status.isUnlocked, status.itemsRevision == revision,
                let item = status.items.first(where: { $0.id == id && $0.isEncrypted })
            else { break }
            if sharing {
                guard let url = await prepareShare(item, request: request) else { break }
                report.shareURLs.append(url)
                report.completed.append(id)
            } else {
                let parent: URL?
                if case .move(let folder) = request.action { parent = folder } else { parent = nil }
                // Unknown legacy parent identities require the explicit destination picker.
                if await restoreAsync(id: id, to: parent, allowUnverifiedParent: false) {
                    report.completed.append(id)
                    revision &+= 1
                }
            }
            guard status.batchProgress?.id == request.id else { break }
            status.batchProgress?.processed += 1
        }
        if sharing && (Task.isCancelled || report.completed.count != ids.count ||
            shareID != request.id || status.itemsRevision != revision) {
            finishShare(request.id)
            return VaultBatchReport()
        }
        return report
    }

    private func prepareShare(_ item: Item, request: VaultBatchRequest) async -> URL? {
        guard let key = masterKey, shareID == request.id else { return nil }
        do {
            try checkCurrentCatalog()
            let vault = vaultDirectory
            let blobs = blobsDirectory
            let worker = Task.detached(priority: .userInitiated) {
                try PrivateVaultStorage.stageRestore(
                    item: item, vault: vault, blobs: blobs, key: key,
                    destinationParent: FileManager.default.temporaryDirectory, forSharing: true)
            }
            shareTask = worker
            defer { if shareID == request.id { shareTask = nil } }
            let stage = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, shareID == request.id, status.isUnlocked,
                status.itemsRevision == request.revision, status.items.contains(item),
                stage.receipt.matches() else {
                try? stage.cleanup()
                return nil
            }
            do {
                try checkCurrentCatalog()
            } catch {
                try? stage.cleanup()
                throw error
            }
            shareStages.append(stage)
            return stage.folder.appending(path: "item", directoryHint: .isDirectory)
                .appending(path: item.originalName, directoryHint: item.isDirectory ? .isDirectory : .notDirectory)
        } catch {
            if shareID == request.id, !Task.isCancelled {
                status.lastError = String(localized: "Couldn’t prepare the selected files for sharing.")
            }
            return nil
        }
    }
}
