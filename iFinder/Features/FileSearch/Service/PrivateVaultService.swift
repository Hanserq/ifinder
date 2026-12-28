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

    private(set) var status = Status()
    private(set) var isAuthenticating = false
    /// Invoked after an item or folder moves into the vault so search indexes & recents purge it.
    @ObservationIgnored var onItemVaulted: ((_ originalPath: String, _ isDirectory: Bool) -> Void)?
    /// Opens an in-app viewer window for decrypted items (wired in main app; nil in pure tests).
    @ObservationIgnored var onOpenViewer: ((_ key: String, _ title: String, _ fileName: String, _ media: ViewerPayload) -> Void)?
    /// Invoked whenever the vault locks so any open viewer window closes immediately.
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
    @ObservationIgnored private let keyBackend: any KeyBackend
    @ObservationIgnored private var masterKey: SymmetricKey?
    @ObservationIgnored private var catalogData: Data?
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

    private static let manifestAAD = Data("ifinder-vault-manifest-v2".utf8)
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
        vaultDirectory: URL = AppPaths.applicationSupport()
            .appending(path: "PrivateVault", directoryHint: .isDirectory),
        keyBackend: (any KeyBackend)? = nil,
        observeSleep: Bool = true
    ) {
        self.vaultDirectory = vaultDirectory
        self.blobsDirectory = vaultDirectory.appending(path: "blobs", directoryHint: .isDirectory)
        self.tempDirectory = vaultDirectory.appending(path: ".tmp", directoryHint: .isDirectory)
        self.metaURL = vaultDirectory.appending(path: "vault.meta.json", directoryHint: .notDirectory)
        self.encryptedManifestURL = vaultDirectory.appending(path: "manifest.vault", directoryHint: .notDirectory)
        self.legacyManifestURL = vaultDirectory.appending(path: "manifest.json", directoryHint: .notDirectory)
        self.keyBackend = keyBackend ?? LiveKeyBackend()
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
        guard !isAuthenticating else { return false }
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
        guard let meta = loadMetaHeader() else {
            status.lastError = "No encrypted vault metadata found."
            return false
        }
        do {
            let recovered = try PrivateVaultCrypto.unwrapMasterKey(
                from: meta.wrappedKeyByRecovery, recoveryCode: code)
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
        lockGeneration &+= 1
        migrationTask?.cancel()
        migrationTask = nil
        unlockedByLauncher = false
        masterKey = nil
        catalogData = nil
        for task in restoreTasks.values { task.cancel() }
        for task in thumbnailTasks.values { task.cancel() }
        thumbnailTasks.removeAll()
        allItems = []
        status.isUnlocked = false
        status.vaultDirectoryPath = ""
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

    func lockFromLauncher() {
        guard unlockedByLauncher else { return }
        lock(closingViewer: false)
    }

    // MARK: - Two-Vault Navigation (`standard` & `hidden`)

    func revealHiddenVault() {
        guard status.isUnlocked else { return }
        status.hiddenVaultRevealed = true
    }

    func enterHiddenVault() {
        guard status.isUnlocked, status.hiddenVaultRevealed else { return }
        status.viewingHiddenVault = true
        publishVisibleItems()
    }

    func exitHiddenVault() {
        guard status.isUnlocked else { return }
        status.viewingHiddenVault = false
        publishVisibleItems()
    }

    func hideHiddenVault() {
        status.viewingHiddenVault = false
        status.hiddenVaultRevealed = false
        publishVisibleItems()
    }

    @discardableResult
    func moveItemToVaultKind(id: String, target: VaultKind) -> Bool {
        guard status.isUnlocked, let index = allItems.firstIndex(where: { $0.id == id && $0.isEncrypted }) else { return false }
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
            status.lastError =
                "Saved an encrypted copy. Removing the original did not finish, so the original (or part of it) may still be visible—check it before retrying. "
                + PrivateVaultStorage.errorMessage(for: error)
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
            let item = allItems.first(where: { $0.id == id && $0.isEncrypted }),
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
            let item = allItems.first(where: { $0.id == id && $0.isEncrypted }),
            restorations.insert(id).inserted else { return false }
        defer { restorations.remove(id) }
        let ticket = lockGeneration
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
            guard ticket == lockGeneration, status.isUnlocked else { return false }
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
        let directory = Darwin.open(vaultDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw PrivateVaultStorage.mapPOSIX(errno) }
        defer { Darwin.close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw PrivateVaultStorage.Failure.stale }
        defer { flock(directory, LOCK_UN) }
        try checkCurrentCatalog()
        guard allItems.contains(item) else { throw PrivateVaultStorage.Failure.stale }
        try Task.checkCancellation()
        let destination = try PrivateVaultStorage.publishRestore(
            stage, item: item, vault: vaultDirectory,
            destinationParent: destinationParent, allowUnverifiedParent: allowUnverifiedParent)
        let stageCleaned: Bool
        do {
            try stage.cleanup()
            stageCleaned = true
        } catch {
            stageCleaned = false
        }
        do {
            try beforeRestoreCatalogCommit?()
            // Keep the encrypted blobs through publication of both the restored file and catalog.
            try commitLocked(allItems.filter { $0.id != item.id }, vaultFD: directory)
            removeBlobs(for: item)
            if destinationParent == nil && !item.hasOriginalParentIdentity {
                status.lastError =
                    "Restored older vault item to \(destination.path). Its original folder identity wasn’t recorded, so verify the destination."
            } else if !stageCleaned && status.lastError == nil {
                status.lastError =
                    "Restored to \(destination.path), but temporary restore files could not be cleaned up yet. They will be cleared on the next unlock."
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
            let item = allItems.first(where: { $0.id == id && $0.isEncrypted })
        else { return false }
        do {
            try commit(allItems.filter { $0.id != id })
            removeBlobs(for: item)
            return true
        } catch {
            status.lastError = PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    // MARK: - In-App Viewing & Thumbnails (no Finder / no QuickLook daemon cache)

    func open(id: String, entryID: String? = nil) {
        guard status.isUnlocked, let key = masterKey,
            let item = allItems.first(where: { $0.id == id })
        else { return }
        if item.isDirectory && entryID == nil { return } // Folders browse strictly inside iFinder UI.

        let resolvedName: String
        let sourceBlobURL: URL
        let length: Int64
        let isEncryptedItem = item.isEncrypted
        if let entryID {
            guard let entry = item.entries.first(where: { $0.id == entryID }) else { return }
            length = entry.byteSize
            resolvedName = entry.fileName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: entry.blobID)
                : vaultDirectory.appending(path: item.storedFileName).appending(path: entry.relativePath)
        } else {
            length = item.byteSize
            resolvedName = item.originalName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: item.storedFileName)
                : vaultDirectory.appending(path: item.storedFileName)
        }

        let ext = (resolvedName as NSString).pathExtension.lowercased()
        let viewerKey = "\(id)|\(entryID ?? "")"
        do {
            let payload: ViewerPayload
            if !isEncryptedItem {
                // Never hand a legacy plaintext URL to a player during migration.
                payload = .unsupported
            } else if Self.imageExtensions.contains(ext) || ext == "pdf" {
                let data = try PrivateVaultCrypto.decryptToData(from: sourceBlobURL, using: key)
                payload = ext == "pdf" ? .pdfData(data) : .imageData(data)
            } else if Self.textExtensions.contains(ext) {
                let data = try PrivateVaultCrypto.decryptToData(
                    from: sourceBlobURL, using: key, maxBytes: 8 * 1024 * 1024)
                payload = .textContent(String(decoding: data, as: UTF8.self))
            } else if Self.videoExtensions.contains(ext),
                let movie = PrivateVaultMovie(source: sourceBlobURL, ext: ext, length: length, key: key) {
                activeMovies.add(movie)
                payload = .video(movie)
            } else {
                payload = .unsupported
            }
            onOpenViewer?(viewerKey, resolvedName, resolvedName, payload)
        } catch {
            status.lastError = "Couldn’t decrypt item for viewing: \(PrivateVaultStorage.errorMessage(for: error))"
        }
    }

    /// A movie thumbnail uses the same encrypted range reader as playback.
    func generateThumbnail(itemID: String, entryID: String? = nil, maxPixel: CGFloat) async -> NSImage? {
        guard status.isUnlocked, let key = masterKey,
            let item = allItems.first(where: { $0.id == itemID })
        else { return nil }
        let generation = lockGeneration
        let name: String
        let sourceURL: URL
        let encrypted = item.isEncrypted
        if let entryID {
            guard let entry = item.entries.first(where: { $0.id == entryID }) else { return nil }
            name = entry.fileName
            sourceURL = encrypted
                ? blobURL(for: entry.blobID)
                : vaultDirectory.appending(path: item.storedFileName).appending(path: entry.relativePath)
        } else {
            guard !item.isDirectory else { return nil }
            name = item.originalName
            sourceURL = encrypted
                ? blobURL(for: item.storedFileName)
                : vaultDirectory.appending(path: item.storedFileName)
        }
        let ext = (name as NSString).pathExtension.lowercased()
        let length = item.entries.first { $0.id == entryID }?.byteSize ?? item.byteSize
        let targetMax = Int(maxPixel.rounded(.up))
        let taskID = UUID()

        let task = Task.detached(priority: .utility) { () -> CGImage? in
            if Task.isCancelled { return nil }
            if Self.imageExtensions.contains(ext) {
                let data: Data
                if encrypted {
                    guard let plain = try? PrivateVaultCrypto.decryptToData(
                        from: sourceURL, using: key, maxBytes: 40 * 1024 * 1024)
                    else { return nil }
                    data = plain
                } else {
                    guard let plain = try? Data(contentsOf: sourceURL) else { return nil }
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

            if encrypted, Self.videoExtensions.contains(ext),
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
        thumbnailTasks[taskID] = task
        defer { thumbnailTasks.removeValue(forKey: taskID) }
        let cgImage = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }

        guard lockGeneration == generation, status.isUnlocked, let cgImage else { return nil }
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

    private func openVaultAfterAuth(fromLauncher: Bool) -> Bool {
        do {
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
                return try finishUnlock(using: existing, fromLauncher: fromLauncher)
            }
            // Never create a new key over an existing vault, even with a missing header.
            if catalogExists {
                guard let existing = try keyBackend.loadMasterKey() else {
                    throw PrivateVaultStorage.Failure.catalog
                }
                _ = try readCatalog(using: existing)
                try installRecoveryHeader(for: existing)
                return try finishUnlock(using: existing, fromLauncher: fromLauncher)
            }
            let freshKey = PrivateVaultCrypto.generateMasterKey()
            try keyBackend.saveMasterKey(freshKey)
            guard try keyBackend.loadMasterKey() == freshKey else { throw PrivateVaultCrypto.CryptoError.invalidKey }
            try installRecoveryHeader(for: freshKey)
            return try finishUnlock(using: freshKey, fromLauncher: fromLauncher)
        } catch {
            status.needsRecoveryCode = loadMetaHeader() != nil
            status.lastError = "Couldn’t unlock vault. " + PrivateVaultStorage.errorMessage(for: error)
            return false
        }
    }

    private func installRecoveryHeader(for key: SymmetricKey) throws {
        let code = PrivateVaultCrypto.generateRecoveryCode()
        let wrapped = try PrivateVaultCrypto.wrapMasterKey(key, recoveryCode: code)
        let meta = MetaHeader(version: 2, wrappedKeyByRecovery: wrapped)
        try saveMetaHeader(meta)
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
        let directory = Darwin.open(vaultDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw PrivateVaultStorage.mapPOSIX(errno) }
        defer { Darwin.close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw PrivateVaultStorage.Failure.stale }
        defer { flock(directory, LOCK_UN) }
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
        _ = Darwin.fsync(vaultFD)
        guard (try? Data(contentsOf: encryptedManifestURL)) == sealed else {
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

    private func removeBlobs(for item: Item) {
        let fm = FileManager.default
        if item.isDirectory {
            for entry in item.entries {
                try? fm.removeItem(at: blobURL(for: entry.blobID))
            }
        } else if !item.storedFileName.isEmpty {
            try? fm.removeItem(at: blobURL(for: item.storedFileName))
        }
    }

    private func publishVisibleItems() {
        let targetKind: VaultKind = status.viewingHiddenVault ? .hidden : .standard
        status.items = allItems.filter { $0.vaultKind == targetKind }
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

    private func saveMetaHeader(_ meta: MetaHeader) throws {
        try prepareDirectories()
        let data = try JSONEncoder().encode(meta)
        let writer = try PrivateVaultCrypto.exclusiveWriter(at: metaURL)
        var finished = false
        defer {
            if !finished {
                try? writer.close()
                try? FileManager.default.removeItem(at: metaURL)
            }
        }
        try writer.write(contentsOf: data)
        try writer.synchronize()
        try writer.close()
        finished = true
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaURL.path)
        let dirFD = Darwin.open(vaultDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            Darwin.close(dirFD)
        }
    }

    private func blobURL(for blobID: String) -> URL {
        blobsDirectory.appending(path: blobID, directoryHint: .notDirectory)
    }

    private func prepareDirectories() throws {
        let fm = FileManager.default
        for dir in [vaultDirectory, blobsDirectory, tempDirectory] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try PrivateVaultStorage.validateFolder(dir)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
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
        do { try prepareDirectories() } catch { status.lastError = PrivateVaultStorage.errorMessage(for: error); return }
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
