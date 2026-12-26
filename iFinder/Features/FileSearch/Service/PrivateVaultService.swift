import AVFoundation
import AppKit
import CryptoKit
import Foundation
import ImageIO
import LocalAuthentication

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
            entries: [DirectoryEntry] = []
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
        }

        private enum CodingKeys: String, CodingKey {
            case id, originalName, storedFileName, originalParentPath, byteSize, addedAt
            case isDirectory, childCount, vaultKind, isEncrypted, sha256Hex, entries
        }

        init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(String.self, forKey: .id)
            originalName = try c.decode(String.self, forKey: .originalName)
            storedFileName = try c.decode(String.self, forKey: .storedFileName)
            originalParentPath = try c.decode(String.self, forKey: .originalParentPath)
            byteSize = try c.decode(Int64.self, forKey: .byteSize)
            addedAt = try c.decode(Date.self, forKey: .addedAt)
            isDirectory = (try? c.decodeIfPresent(Bool.self, forKey: .isDirectory)) ?? false
            childCount = (try? c.decodeIfPresent(Int.self, forKey: .childCount)) ?? 0
            vaultKind = (try? c.decodeIfPresent(VaultKind.self, forKey: .vaultKind)) ?? .standard
            isEncrypted = (try? c.decodeIfPresent(Bool.self, forKey: .isEncrypted)) ?? false
            sha256Hex = try? c.decodeIfPresent(String.self, forKey: .sha256Hex)
            entries = (try? c.decodeIfPresent([DirectoryEntry].self, forKey: .entries)) ?? []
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
                entries: entries)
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
        case tempFile(URL, cleanup: @Sendable () -> Void)
    }

    @ObservationIgnored let vaultDirectory: URL
    @ObservationIgnored private let blobsDirectory: URL
    @ObservationIgnored private let tempDirectory: URL
    @ObservationIgnored private let metaURL: URL
    @ObservationIgnored private let encryptedManifestURL: URL
    @ObservationIgnored private let legacyManifestURL: URL
    @ObservationIgnored private let keyBackend: any KeyBackend
    @ObservationIgnored private var masterKey: SymmetricKey?
    @ObservationIgnored private var allItems: [Item] = []
    @ObservationIgnored private var lockGeneration: UInt64 = 0
    @ObservationIgnored private var migrationTask: Task<Void, Never>?
    @ObservationIgnored private var sleepObserver: NotificationToken?
    @ObservationIgnored private var activeTempFiles: Set<URL> = []
    @ObservationIgnored private var unlockedByLauncher = false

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
        isAuthenticating = true
        defer { isAuthenticating = false }

        let ok = await keyBackend.authenticate(
            reason: "Unlock iFinder Private Vault to view your hidden files and folders.")
        guard ok else {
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
            try? keyBackend.saveMasterKey(recovered)
            masterKey = recovered
            status.needsRecoveryCode = false
            return finishUnlock(using: recovered, fromLauncher: fromLauncher)
        } catch {
            status.lastError = error.localizedDescription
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
        allItems = []
        status.isUnlocked = false
        status.vaultDirectoryPath = ""
        status.items = []
        status.hiddenVaultRevealed = false
        status.viewingHiddenVault = false
        status.migrationProgress = nil
        status.pendingRecoveryCode = nil
        status.lastError = nil
        if closingViewer {
            wipeAllTempFiles()
            onLocked?()
        } else {
            wipeInactiveTempFiles()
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

    func moveItemToVaultKind(id: String, target: VaultKind) {
        guard status.isUnlocked, let index = allItems.firstIndex(where: { $0.id == id }) else { return }
        allItems[index] = allItems[index].withVaultKind(target)
        saveEncryptedManifest()
        publishVisibleItems()
    }

    // MARK: - Add / Restore / Delete

    @discardableResult
    func addFile(
        from source: URL,
        moveOriginal: Bool,
        targetVault: VaultKind? = nil,
        removal: OriginalRemoval = .unlink
    ) -> Bool {
        guard status.isUnlocked, let key = masterKey else {
            status.lastError = "Unlock Private Vault before adding items."
            return false
        }
        let destinationVault = targetVault ?? (status.viewingHiddenVault ? .hidden : .standard)
        let fm = FileManager.default
        let resolvedSource = source.standardizedFileURL
        let resolvedVault = vaultDirectory.standardizedFileURL
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: resolvedSource.path, isDirectory: &isDir) else {
            status.lastError = "Item not found."
            return false
        }
        let directory = isDir.boolValue
        if directory && (resolvedSource.path == resolvedVault.path
            || resolvedVault.path.hasPrefix(resolvedSource.path + "/")
            || resolvedSource.path.hasPrefix(resolvedVault.path + "/"))
        {
            status.lastError = "Can’t move the Private Vault folder into itself."
            return false
        }

        prepareDirectoriesAndWipeTemp()
        var createdBlobURLs: [URL] = []
        do {
            let item: Item
            if directory {
                let (entries, totalBytes) = try encryptDirectory(
                    at: resolvedSource, using: key, tracking: &createdBlobURLs)
                item = Item(
                    id: UUID().uuidString,
                    originalName: resolvedSource.lastPathComponent,
                    storedFileName: "",
                    originalParentPath: resolvedSource.deletingLastPathComponent().path,
                    byteSize: totalBytes,
                    addedAt: Date(),
                    isDirectory: true,
                    childCount: entries.count,
                    vaultKind: destinationVault,
                    isEncrypted: true,
                    sha256Hex: nil,
                    entries: entries)
            } else {
                let blobID = UUID().uuidString
                let blobURL = blobURL(for: blobID)
                let integrity = try PrivateVaultCrypto.encryptFile(
                    from: resolvedSource, to: blobURL, using: key)
                createdBlobURLs.append(blobURL)
                try PrivateVaultCrypto.verifyEncryptedFile(
                    at: blobURL, using: key, expected: integrity)
                item = Item(
                    id: UUID().uuidString,
                    originalName: resolvedSource.lastPathComponent,
                    storedFileName: blobID,
                    originalParentPath: resolvedSource.deletingLastPathComponent().path,
                    byteSize: integrity.byteSize,
                    addedAt: Date(),
                    isDirectory: false,
                    childCount: 0,
                    vaultKind: destinationVault,
                    isEncrypted: true,
                    sha256Hex: integrity.sha256Hex,
                    entries: [])
            }

            allItems.insert(item, at: 0)
            saveEncryptedManifest()

            if moveOriginal {
                switch removal {
                case .unlink:
                    try fm.removeItem(at: resolvedSource)
                case .trash:
                    try fm.trashItem(at: resolvedSource, resultingItemURL: nil)
                }
                onItemVaulted?(resolvedSource.path, directory)
            }

            publishVisibleItems()
            status.lastError = nil
            return true
        } catch {
            for blob in createdBlobURLs { try? fm.removeItem(at: blob) }
            status.lastError = "Couldn’t encrypt item into vault: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func restore(id: String) -> Bool {
        guard status.isUnlocked, let key = masterKey,
            let index = allItems.firstIndex(where: { $0.id == id })
        else { return false }
        let item = allItems[index]
        let fm = FileManager.default
        let targetDir = URL(filePath: item.originalParentPath, directoryHint: .isDirectory)
        var target = targetDir.appending(path: item.originalName)
        if fm.fileExists(atPath: target.path) {
            if item.isDirectory {
                target = targetDir.appending(path: "\(item.originalName) (restored)")
            } else {
                let stem = target.deletingPathExtension().lastPathComponent
                let ext = target.pathExtension
                target = targetDir.appending(
                    path: ext.isEmpty ? "\(stem) (restored)" : "\(stem) (restored).\(ext)")
            }
        }
        do {
            try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)
            if item.isEncrypted {
                if item.isDirectory {
                    try fm.createDirectory(at: target, withIntermediateDirectories: true)
                    for entry in item.entries {
                        let dest = target.appending(path: entry.relativePath)
                        try fm.createDirectory(
                            at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let integrity = try PrivateVaultCrypto.decryptFile(
                            from: blobURL(for: entry.blobID), to: dest, using: key)
                        guard integrity.sha256Hex == entry.sha256Hex else {
                            try? fm.removeItem(at: target)
                            throw PrivateVaultCrypto.CryptoError.verificationFailed
                        }
                    }
                } else {
                    let integrity = try PrivateVaultCrypto.decryptFile(
                        from: blobURL(for: item.storedFileName), to: target, using: key)
                    if let expected = item.sha256Hex, integrity.sha256Hex != expected {
                        try? fm.removeItem(at: target)
                        throw PrivateVaultCrypto.CryptoError.verificationFailed
                    }
                }
                removeBlobs(for: item)
            } else {
                let legacyURL = vaultDirectory.appending(
                    path: item.storedFileName, directoryHint: item.isDirectory ? .isDirectory : .notDirectory)
                try fm.moveItem(at: legacyURL, to: target)
            }

            allItems.remove(at: index)
            saveEncryptedManifest()
            publishVisibleItems()
            status.lastError = nil
            return true
        } catch {
            status.lastError = "Couldn’t restore item: \(error.localizedDescription)"
            return false
        }
    }

    @discardableResult
    func delete(id: String) -> Bool {
        guard status.isUnlocked, let index = allItems.firstIndex(where: { $0.id == id }) else {
            return false
        }
        let item = allItems[index]
        if item.isEncrypted {
            removeBlobs(for: item)
        } else {
            let legacyURL = vaultDirectory.appending(
                path: item.storedFileName, directoryHint: item.isDirectory ? .isDirectory : .notDirectory)
            try? FileManager.default.removeItem(at: legacyURL)
        }
        allItems.remove(at: index)
        saveEncryptedManifest()
        publishVisibleItems()
        status.lastError = nil
        return true
    }

    // MARK: - In-App Viewing & Thumbnails (no Finder / no QuickLook daemon cache)

    func open(id: String, entryID: String? = nil) {
        guard status.isUnlocked, let key = masterKey,
            let item = allItems.first(where: { $0.id == id })
        else { return }
        if item.isDirectory && entryID == nil { return } // Folders browse strictly inside iFinder UI.

        let resolvedName: String
        let sourceBlobURL: URL
        let isEncryptedItem = item.isEncrypted
        if let entryID {
            guard let entry = item.entries.first(where: { $0.id == entryID }) else { return }
            resolvedName = entry.fileName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: entry.blobID)
                : vaultDirectory.appending(path: item.storedFileName).appending(path: entry.relativePath)
        } else {
            resolvedName = item.originalName
            sourceBlobURL = isEncryptedItem
                ? blobURL(for: item.storedFileName)
                : vaultDirectory.appending(path: item.storedFileName)
        }

        let ext = (resolvedName as NSString).pathExtension.lowercased()
        let viewerKey = "\(id)|\(entryID ?? "")"
        do {
            if Self.imageExtensions.contains(ext) {
                let data = isEncryptedItem
                    ? try PrivateVaultCrypto.decryptToData(from: sourceBlobURL, using: key)
                    : try Data(contentsOf: sourceBlobURL)
                onOpenViewer?(viewerKey, resolvedName, resolvedName, .imageData(data))
            } else if Self.textExtensions.contains(ext) {
                let data = isEncryptedItem
                    ? try PrivateVaultCrypto.decryptToData(
                        from: sourceBlobURL, using: key, maxBytes: 8 * 1024 * 1024)
                    : try Data(contentsOf: sourceBlobURL)
                onOpenViewer?(viewerKey, resolvedName, resolvedName, .textContent(String(decoding: data, as: UTF8.self)))
            } else {
                prepareDirectories()
                let tempURL = makeTempURL(ext: ext)
                if isEncryptedItem {
                    try PrivateVaultCrypto.decryptFile(from: sourceBlobURL, to: tempURL, using: key)
                } else {
                    try FileManager.default.copyItem(at: sourceBlobURL, to: tempURL)
                }
                activeTempFiles.insert(tempURL)
                onOpenViewer?(
                    viewerKey,
                    resolvedName,
                    resolvedName,
                    .tempFile(tempURL) { [weak self] in
                        Task { @MainActor [weak self] in self?.releaseTempFile(tempURL) }
                    })
            }
        } catch {
            status.lastError = "Couldn’t decrypt item for viewing: \(error.localizedDescription)"
        }
    }

    func releaseTempFile(_ url: URL) {
        activeTempFiles.remove(url)
        try? FileManager.default.removeItem(at: url)
    }

    /// Generates an in-memory thumbnail directly from an encrypted blob (images stay 100% in RAM;
    /// videos decrypt briefly to `.tmp/`, extract 1 frame via AVFoundation, and immediately delete).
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
        let tempURL = Self.videoExtensions.contains(ext) ? makeTempURL(ext: ext) : nil
        let targetMax = Int(maxPixel.rounded(.up))

        let cgImage = await Task.detached(priority: .utility) { () -> CGImage? in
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
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: targetMax
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary)
            }

            if let tempURL {
                defer { try? FileManager.default.removeItem(at: tempURL) }
                if encrypted {
                    guard (try? PrivateVaultCrypto.decryptFile(from: sourceURL, to: tempURL, using: key)) != nil
                    else { return nil }
                } else {
                    guard (try? FileManager.default.copyItem(at: sourceURL, to: tempURL)) != nil
                    else { return nil }
                }
                let asset = AVURLAsset(url: tempURL)
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: targetMax, height: targetMax)
                let time = CMTime(seconds: 1.0, preferredTimescale: 600)
                if let result = try? await generator.image(at: time).image {
                    return result
                }
                return try? await generator.image(at: .zero).image
            }
            return nil
        }.value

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
            if item.originalName.lowercased().contains(needle) { return true }
            return item.entries.contains { $0.relativePath.lowercased().contains(needle) }
        }
    }

    /// Reads an item's decrypted bytes on disk check for tests & integrity verification.
    func decryptBlobToFile(blobID: String, to destination: URL) throws {
        guard let key = masterKey else { throw PrivateVaultCrypto.CryptoError.invalidKey }
        try PrivateVaultCrypto.decryptFile(from: blobURL(for: blobID), to: destination, using: key)
    }

    // MARK: - Internal Auth & Migration

    private func openVaultAfterAuth(fromLauncher: Bool) -> Bool {
        prepareDirectoriesAndWipeTemp()
        do {
            if let existingKey = try keyBackend.loadMasterKey() {
                return finishUnlock(using: existingKey, fromLauncher: fromLauncher)
            }
            if loadMetaHeader() != nil {
                // Keychain item is missing (e.g., after rebuild or migration); ask for recovery code.
                status.needsRecoveryCode = true
                status.lastError = "Enter your recovery code to unlock this vault."
                return false
            }
            // First-time setup: generate master key + recovery code.
            let freshKey = PrivateVaultCrypto.generateMasterKey()
            let recoveryCode = PrivateVaultCrypto.generateRecoveryCode()
            let wrapped = try PrivateVaultCrypto.wrapMasterKey(freshKey, recoveryCode: recoveryCode)
            let meta = MetaHeader(version: 2, wrappedKeyByRecovery: wrapped)
            try saveMetaHeader(meta)
            try? keyBackend.saveMasterKey(freshKey)
            status.pendingRecoveryCode = recoveryCode
            status.needsRecoveryCode = false
            return finishUnlock(using: freshKey, fromLauncher: fromLauncher)
        } catch {
            status.lastError = "Couldn’t unlock vault key: \(error.localizedDescription)"
            return false
        }
    }

    private func finishUnlock(using key: SymmetricKey, fromLauncher: Bool) -> Bool {
        masterKey = key
        unlockedByLauncher = fromLauncher
        status.isUnlocked = true
        status.isEncryptedStorage = true
        status.vaultDirectoryPath = vaultDirectory.path
        status.hiddenVaultRevealed = false
        status.viewingHiddenVault = false
        status.lastError = nil

        let encryptedItems = loadEncryptedManifest(using: key)
        let legacyItems = loadLegacyPlainManifest()
        let unmigratedLegacy = legacyItems.filter { legacy in
            !encryptedItems.contains(where: { $0.id == legacy.id })
        }
        allItems = encryptedItems + unmigratedLegacy
        publishVisibleItems()

        if !unmigratedLegacy.isEmpty {
            startLegacyMigration(unmigratedLegacy, key: key)
        }
        return true
    }

    private func startLegacyMigration(_ legacyItems: [Item], key: SymmetricKey) {
        let ticket = lockGeneration
        migrationTask?.cancel()
        status.migrationProgress = "Encrypting 0 of \(legacyItems.count) existing items…"

        let vaultDir = self.vaultDirectory
        let blobsDir = self.blobsDirectory

        migrationTask = Task { [weak self] in
            var migratedCount = 0
            let total = legacyItems.count
            for legacy in legacyItems {
                guard !Task.isCancelled else { return }
                let result = await Task.detached(priority: .utility) { () -> Item? in
                    Self.migrateSingleLegacyItem(legacy, vaultDir: vaultDir, blobsDir: blobsDir, key: key)
                }.value
                guard !Task.isCancelled else { return }
                await MainActor.run { [weak self] in
                    guard let self, self.lockGeneration == ticket, self.status.isUnlocked else { return }
                    if let encrypted = result,
                        let idx = self.allItems.firstIndex(where: { $0.id == legacy.id })
                    {
                        self.allItems[idx] = encrypted
                        self.saveEncryptedManifest()
                        migratedCount += 1
                        self.status.migrationProgress = "Encrypting \(migratedCount) of \(total) existing items…"
                        self.publishVisibleItems()
                    }
                }
            }
            await MainActor.run { [weak self] in
                guard let self, self.lockGeneration == ticket, self.status.isUnlocked else { return }
                let remainingUnencrypted = self.allItems.filter { !$0.isEncrypted }
                if remainingUnencrypted.isEmpty {
                    try? FileManager.default.removeItem(at: self.legacyManifestURL)
                    self.status.migrationProgress = nil
                } else {
                    self.status.migrationProgress = nil
                    self.status.lastError =
                        "\(remainingUnencrypted.count) item(s) stayed unencrypted because migration failed."
                }
                self.migrationTask = nil
            }
        }
    }

    private nonisolated static func migrateSingleLegacyItem(
        _ legacy: Item,
        vaultDir: URL,
        blobsDir: URL,
        key: SymmetricKey
    ) -> Item? {
        let fm = FileManager.default
        let legacyURL = vaultDir.appending(
            path: legacy.storedFileName, directoryHint: legacy.isDirectory ? .isDirectory : .notDirectory)
        guard fm.fileExists(atPath: legacyURL.path) else { return nil }
        var created: [URL] = []
        do {
            if legacy.isDirectory {
                let (entries, totalBytes) = try encryptDirectoryStatic(
                    at: legacyURL, blobsDir: blobsDir, using: key, tracking: &created)
                let migrated = Item(
                    id: legacy.id,
                    originalName: legacy.originalName,
                    storedFileName: "",
                    originalParentPath: legacy.originalParentPath,
                    byteSize: totalBytes,
                    addedAt: legacy.addedAt,
                    isDirectory: true,
                    childCount: entries.count,
                    vaultKind: legacy.vaultKind,
                    isEncrypted: true,
                    sha256Hex: nil,
                    entries: entries)
                try fm.removeItem(at: legacyURL)
                return migrated
            } else {
                let blobID = UUID().uuidString
                let dest = blobsDir.appending(path: blobID)
                let integrity = try PrivateVaultCrypto.encryptFile(
                    from: legacyURL, to: dest, using: key)
                created.append(dest)
                try PrivateVaultCrypto.verifyEncryptedFile(
                    at: dest, using: key, expected: integrity)
                let migrated = Item(
                    id: legacy.id,
                    originalName: legacy.originalName,
                    storedFileName: blobID,
                    originalParentPath: legacy.originalParentPath,
                    byteSize: integrity.byteSize,
                    addedAt: legacy.addedAt,
                    isDirectory: false,
                    childCount: 0,
                    vaultKind: legacy.vaultKind,
                    isEncrypted: true,
                    sha256Hex: integrity.sha256Hex,
                    entries: [])
                try fm.removeItem(at: legacyURL)
                return migrated
            }
        } catch {
            for url in created { try? fm.removeItem(at: url) }
            return nil
        }
    }

    private func encryptDirectory(
        at root: URL,
        using key: SymmetricKey,
        tracking created: inout [URL]
    ) throws -> ([DirectoryEntry], Int64) {
        try Self.encryptDirectoryStatic(at: root, blobsDir: blobsDirectory, using: key, tracking: &created)
    }

    private nonisolated static func encryptDirectoryStatic(
        at root: URL,
        blobsDir: URL,
        using key: SymmetricKey,
        tracking created: inout [URL]
    ) throws -> ([DirectoryEntry], Int64) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let enumerator = fm.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
        else { return ([], 0) }
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        let rootPrefix = resolvedRoot.path.hasSuffix("/") ? resolvedRoot.path : resolvedRoot.path + "/"
        var entries: [DirectoryEntry] = []
        var totalBytes: Int64 = 0
        for case let entryURL as URL in enumerator {
            guard let values = try? entryURL.resourceValues(forKeys: Set(keys)),
                values.isSymbolicLink != true,
                values.isRegularFile == true
            else { continue }
            let resolvedEntry = entryURL.resolvingSymlinksInPath().standardizedFileURL
            let relative: String
            if resolvedEntry.path.hasPrefix(rootPrefix) {
                relative = String(resolvedEntry.path.dropFirst(rootPrefix.count))
            } else {
                let rootParts = resolvedRoot.pathComponents
                let entryParts = resolvedEntry.pathComponents
                if entryParts.count > rootParts.count,
                    Array(entryParts.prefix(rootParts.count)) == rootParts
                {
                    relative = entryParts.dropFirst(rootParts.count).joined(separator: "/")
                } else {
                    relative = resolvedEntry.lastPathComponent
                }
            }
            let blobID = UUID().uuidString
            let dest = blobsDir.appending(path: blobID)
            let integrity = try PrivateVaultCrypto.encryptFile(from: entryURL, to: dest, using: key)
            created.append(dest)
            try PrivateVaultCrypto.verifyEncryptedFile(at: dest, using: key, expected: integrity)
            entries.append(
                DirectoryEntry(
                    id: UUID().uuidString,
                    relativePath: relative,
                    blobID: blobID,
                    byteSize: integrity.byteSize,
                    sha256Hex: integrity.sha256Hex))
            totalBytes += integrity.byteSize
        }
        entries.sort { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        return (entries, totalBytes)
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
        let legacy = loadLegacyPlainManifest()
        if !legacy.isEmpty {
            status.itemCount = legacy.count
            status.isEncryptedStorage = false
            return
        }
        let hasMeta = loadMetaHeader() != nil
        status.isEncryptedStorage = hasMeta || !FileManager.default.fileExists(atPath: legacyManifestURL.path)
        // Do not leak item counts from the encrypted manifest while locked.
        status.itemCount = 0
    }

    private func loadEncryptedManifest(using key: SymmetricKey) -> [Item] {
        guard let sealed = try? Data(contentsOf: encryptedManifestURL),
            let plain = try? PrivateVaultCrypto.openData(sealed, using: key, aad: Self.manifestAAD),
            let decoded = try? JSONDecoder().decode([Item].self, from: plain)
        else { return [] }
        return decoded
    }

    private func saveEncryptedManifest() {
        guard let key = masterKey else { return }
        prepareDirectories()
        guard let plain = try? JSONEncoder().encode(allItems),
            let sealed = try? PrivateVaultCrypto.sealData(plain, using: key, aad: Self.manifestAAD)
        else { return }
        try? sealed.write(to: encryptedManifestURL, options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: encryptedManifestURL.path)
    }

    private func loadLegacyPlainManifest() -> [Item] {
        guard let data = try? Data(contentsOf: legacyManifestURL),
            let decoded = try? JSONDecoder().decode([Item].self, from: data)
        else { return [] }
        let fm = FileManager.default
        return decoded.filter {
            let url = vaultDirectory.appending(
                path: $0.storedFileName, directoryHint: $0.isDirectory ? .isDirectory : .notDirectory)
            return fm.fileExists(atPath: url.path)
        }
    }

    private func loadMetaHeader() -> MetaHeader? {
        guard let data = try? Data(contentsOf: metaURL) else { return nil }
        return try? JSONDecoder().decode(MetaHeader.self, from: data)
    }

    private func saveMetaHeader(_ meta: MetaHeader) throws {
        prepareDirectories()
        let data = try JSONEncoder().encode(meta)
        try data.write(to: metaURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metaURL.path)
    }

    private func blobURL(for blobID: String) -> URL {
        blobsDirectory.appending(path: blobID, directoryHint: .notDirectory)
    }

    private func makeTempURL(ext: String) -> URL {
        let name = ext.isEmpty ? UUID().uuidString : "\(UUID().uuidString).\(ext)"
        return tempDirectory.appending(path: name, directoryHint: .notDirectory)
    }

    private func prepareDirectories() {
        let fm = FileManager.default
        for dir in [vaultDirectory, blobsDirectory, tempDirectory] {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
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
        prepareDirectories()
        wipeAllTempFiles()
    }

    private func wipeAllTempFiles() {
        activeTempFiles.removeAll()
        wipeInactiveTempFiles()
    }

    private func wipeInactiveTempFiles() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: tempDirectory, includingPropertiesForKeys: nil)
        else { return }
        for url in entries where url.lastPathComponent != ".metadata_never_index" {
            if activeTempFiles.contains(url) { continue }
            try? fm.removeItem(at: url)
        }
    }
}
