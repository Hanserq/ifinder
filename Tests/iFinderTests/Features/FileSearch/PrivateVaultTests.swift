import CoreGraphics
import CryptoKit
import Darwin
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import iFinder

@Suite("PrivateVaultCrypto & PrivateVaultService")
struct PrivateVaultTests {
    @MainActor
    private final class MemoryKeyBackend: PrivateVaultService.KeyBackend {
        var storedKey: SymmetricKey?
        var shouldAuthenticate = true

        func loadMasterKey() throws -> SymmetricKey? { storedKey }
        func saveMasterKey(_ key: SymmetricKey) throws { storedKey = key }
        func authenticate(reason: String) async -> Bool { shouldAuthenticate }
    }

    private func makeTempDir(_ name: String = UUID().uuidString) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "ifinder-vault-tests-\(name)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    @Test("The Settings proxy never initializes the vault, locks it or clears its files")
    func inertSettingsProxy() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = MemoryKeyBackend()
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let proxy = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, isProxy: true)
        #expect(!(await proxy.unlock()))
        #expect(!proxy.unlockWithRecoveryCode("invalid"))
        proxy.lock()
        #expect(backend.storedKey == nil)
        #expect(!FileManager.default.fileExists(atPath: vaultDir.path))
    }

    @MainActor
    @Test("Initialization and recovery contend on the same lock before touching the key backend")
    func serializedInitializationAndRecovery() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = MemoryKeyBackend()
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        let fd = Darwin.open(vaultDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(!(await service.unlock()))
        #expect(backend.storedKey == nil)
        #expect(!FileManager.default.fileExists(atPath: vaultDir.appending(path: "vault.meta.json").path))
        try #require(flock(fd, LOCK_UN) == 0)
        try #require(await service.unlock())
        let code = try #require(service.status.pendingRecoveryCode)
        let key = try #require(backend.storedKey)
        service.lock()
        backend.storedKey = nil
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(!service.unlockWithRecoveryCode(code))
        #expect(backend.storedKey == nil)
        try #require(flock(fd, LOCK_UN) == 0)
        try #require(service.unlockWithRecoveryCode(code))
        #expect(backend.storedKey == key)
    }

    @MainActor
    @Test("A post-rename sync failure keeps both the source and the published encrypted copy")
    func catalogSyncFailurePreservesBothCopies() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let file = root.appending(path: "fixture")
        try Data([1]).write(to: file)
        try #require(service.addFile(from: file, moveOriginal: false))
        try Data([2]).write(to: file)
        service.synchronizeCatalog = { _ in -1 }
        #expect(!service.addFile(from: file, moveOriginal: true))
        #expect(!service.status.isUnlocked)
        #expect(try Data(contentsOf: file) == Data([2]))
        service.synchronizeCatalog = { Darwin.fsync($0) }
        try #require(await service.unlock())
        try #require(service.status.items.count == 2)
        try #require(service.restore(id: service.status.items[0].id))
        #expect(try Data(contentsOf: root.appending(path: "fixture (restored)")) == Data([2]))
    }

    @MainActor
    @Test("Quick Look follows its vault and rejects stale IDs, while explicit Open survives launcher hide")
    func previewScopeFollowsVault() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock(fromLauncher: true))
        let file = root.appending(path: "fixture.png")
        try makeTinyPNGData().write(to: file)
        try #require(service.addFile(from: file, moveOriginal: true, targetVault: .hidden))
        service.revealHiddenVault()
        service.enterHiddenVault()
        let id = try #require(service.status.items.first?.id)
        var opens = 0
        var dismissals = 0
        service.onOpenViewer = { _, _, _, _ in opens += 1 }
        service.onDismissPreview = { dismissals += 1 }
        service.open(id: id, preview: true)
        service.exitHiddenVault()
        #expect(dismissals == 1)
        service.open(id: id, preview: true)
        #expect(opens == 1)
        #expect(await service.generateThumbnail(itemID: id, maxPixel: 96) == nil)
        service.enterHiddenVault()
        service.open(id: id, preview: true)
        service.lockFromLauncher()
        #expect(dismissals == 2)
        try #require(await service.unlock(fromLauncher: true))
        service.revealHiddenVault()
        service.enterHiddenVault()
        service.open(id: id)
        service.lockFromLauncher()
        #expect(opens == 3)
        #expect(dismissals == 2)
    }

    @Test("Chunked AES-GCM round-trips empty, small, and multi-chunk files")
    func chunkedCryptoRoundTrip() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = PrivateVaultCrypto.generateMasterKey()

        // 0-byte, small, and >4 MB multi-chunk payload
        let sizes = [0, 37, PrivateVaultCrypto.chunkSize, PrivateVaultCrypto.chunkSize + 1234]
        for size in sizes {
            let plain = Data((0..<size).map { UInt8($0 & 0xFF) })
            let src = dir.appending(path: "src-\(size)")
            let enc = dir.appending(path: "enc-\(size)")
            let dst = dir.appending(path: "dst-\(size)")
            try plain.write(to: src)

            let integrity = try PrivateVaultCrypto.encryptFile(from: src, to: enc, using: key)
            #expect(integrity.byteSize == Int64(size))
            if size > 0 {
                let chunk = try PrivateVaultCrypto.mediaChunk(
                    at: Int64(size - 1), length: Int64(size), from: enc, using: key)
                #expect(chunk.data == plain[Int(chunk.start)...])
                #expect(throws: (any Error).self) {
                    try PrivateVaultCrypto.mediaChunk(at: 0, length: Int64(size + 1), from: enc, using: key)
                }
            }
            try PrivateVaultCrypto.verifyEncryptedFile(at: enc, using: key, expected: integrity)

            let decIntegrity = try PrivateVaultCrypto.decryptFile(from: enc, to: dst, using: key)
            #expect(decIntegrity == integrity)
            #expect(try Data(contentsOf: dst) == plain)
        }
    }

    @Test("Tampered and truncated encrypted blobs fail integrity check")
    func detectsTamperAndTruncation() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = PrivateVaultCrypto.generateMasterKey()
        let src = dir.appending(path: "plain.bin")
        let enc = dir.appending(path: "blob")
        let dst = dir.appending(path: "out.bin")
        try Data("secret-vault-payload-12345".utf8).write(to: src)

        let integrity = try PrivateVaultCrypto.encryptFile(from: src, to: enc, using: key)
        var bytes = try Data(contentsOf: enc)
        bytes[bytes.count - 1] ^= 0xFF
        try bytes.write(to: enc)
        #expect(throws: Error.self) {
            try PrivateVaultCrypto.verifyEncryptedFile(at: enc, using: key, expected: integrity)
        }
        #expect(throws: Error.self) {
            try PrivateVaultCrypto.decryptFile(from: enc, to: dst, using: key)
        }

        // Truncation
        try Data(bytes.prefix(PrivateVaultCrypto.headerByteCount + 10)).write(to: enc)
        #expect(throws: Error.self) {
            try PrivateVaultCrypto.decryptFile(from: enc, to: dst, using: key)
        }
    }

    @Test("Recovery code wraps and unwraps master key; wrong code rejected")
    func recoveryCodeRoundTrip() throws {
        let key = PrivateVaultCrypto.generateMasterKey()
        let code = PrivateVaultCrypto.generateRecoveryCode()
        let record = try PrivateVaultCrypto.wrapMasterKey(key, recoveryCode: code)
        let unwrapped = try PrivateVaultCrypto.unwrapMasterKey(from: record, recoveryCode: code)
        #expect(PrivateVaultCrypto.keyData(unwrapped) == PrivateVaultCrypto.keyData(key))

        var bad = code
        bad = bad.replacingOccurrences(of: "A", with: "B")
        if bad == code { bad = "0" + String(code.dropFirst()) }
        #expect(throws: Error.self) {
            try PrivateVaultCrypto.unwrapMasterKey(from: record, recoveryCode: bad)
        }
    }

    @Test("Encrypted vault hides filenames/extensions, supports nested folders, restore, and two vaults")
    @MainActor
    func vaultLifecycleAndTwoVaultIsolation() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let srcDir = root.appending(path: "sources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)

        var purged: [(String, Bool)] = []
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        service.onItemVaulted = { path, isDir in purged.append((path, isDir)) }

        let unlocked = await service.unlock(fromLauncher: true)
        #expect(unlocked)
        #expect(service.status.pendingRecoveryCode != nil)
        let savedRecovery = service.status.pendingRecoveryCode!

        // Add single file
        let sampleFile = srcDir.appending(path: "top-secret-clip.mp4")
        let filePayload = Data("video-fixture-bytes-xyz".utf8)
        try filePayload.write(to: sampleFile)
        #expect(service.addFile(from: sampleFile, moveOriginal: true, targetVault: .standard))
        #expect(!FileManager.default.fileExists(atPath: sampleFile.path))
        #expect(purged.contains { $0.0 == sampleFile.standardizedFileURL.path && !$0.1 })

        // Add nested folder into hidden vault
        let folder = srcDir.appending(path: "HiddenPack", directoryHint: .isDirectory)
        let nested = folder.appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let nestedFile = nested.appending(path: "note.txt")
        let nestedPayload = Data("private-note-contents".utf8)
        try nestedPayload.write(to: nestedFile)
        #expect(service.addFile(from: folder, moveOriginal: true, targetVault: .hidden))
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        // Verify disk contains only opaque extensionless blobs and zero original filenames
        let blobs = try FileManager.default.contentsOfDirectory(
            at: vaultDir.appending(path: "blobs"), includingPropertiesForKeys: nil
        ).filter { $0.lastPathComponent != ".metadata_never_index" }
        #expect(blobs.count == 2)
        for blob in blobs {
            #expect(blob.pathExtension.isEmpty)
        }
        let manifestBytes = try Data(contentsOf: vaultDir.appending(path: "manifest.vault"))
        #expect(String(data: manifestBytes, encoding: .utf8)?.contains("top-secret-clip") != true)
        #expect(String(data: manifestBytes, encoding: .utf8)?.contains("HiddenPack") != true)
        let metaBytes = try Data(contentsOf: vaultDir.appending(path: "vault.meta.json"))
        #expect(String(data: metaBytes, encoding: .utf8)?.contains("top-secret-clip") != true)

        // Standard vault does NOT show or count hidden items
        #expect(service.status.items.count == 1)
        #expect(service.status.itemCount == 1)
        #expect(service.status.items[0].originalName == "top-secret-clip.mp4")

        // Reveal and enter hidden vault
        service.revealHiddenVault()
        service.enterHiddenVault()
        #expect(service.status.items.count == 1)
        #expect(service.status.items[0].originalName == "HiddenPack")
        let hiddenID = service.status.items[0].id

        // Restore nested folder and confirm byte-for-byte contents
        #expect(service.restore(id: hiddenID))
        #expect(FileManager.default.fileExists(atPath: nestedFile.path))
        #expect(try Data(contentsOf: nestedFile) == nestedPayload)

        // Lock via launcher close clears everything
        service.lockFromLauncher()
        #expect(!service.status.isUnlocked)
        #expect(service.status.items.isEmpty)
        #expect(!service.status.hiddenVaultRevealed)
        #expect(!service.status.viewingHiddenVault)

        // Simulate lost Keychain and recover using saved recovery code
        backend.storedKey = nil
        #expect(!(await service.unlock()))
        #expect(service.status.needsRecoveryCode)
        #expect(service.unlockWithRecoveryCode(savedRecovery))
        #expect(service.status.isUnlocked)
        #expect(service.status.items.count == 1)
        let standardID = service.status.items[0].id
        #expect(service.restore(id: standardID))
        #expect(try Data(contentsOf: sampleFile) == filePayload)
    }

    @Test("Legacy unencrypted manifest migrates cleanly and removes plaintext")
    @MainActor
    func legacyMigration() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)

        let legacyFile = vaultDir.appending(path: "legacy-id.txt")
        let payload = Data("legacy-plain-secret".utf8)
        try payload.write(to: legacyFile)
        let legacyItem = PrivateVaultService.Item(
            id: "legacy-1",
            originalName: "memo.txt",
            storedFileName: "legacy-id.txt",
            originalParentPath: root.path,
            byteSize: Int64(payload.count),
            addedAt: Date(),
            isDirectory: false,
            childCount: 0,
            vaultKind: .standard,
            isEncrypted: false)
        let legacyManifest = vaultDir.appending(path: "manifest.json")
        try JSONEncoder().encode([legacyItem]).write(to: legacyManifest)

        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        #expect(await service.unlock())

        // Wait briefly for background migration task
        for _ in 0..<40 {
            if service.status.migrationProgress == nil,
                service.status.items.first?.isEncrypted == true
            { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        #expect(service.status.items.first?.isEncrypted == true)
        #expect(!FileManager.default.fileExists(atPath: legacyFile.path))
        #expect(!FileManager.default.fileExists(atPath: legacyManifest.path))
        #expect(service.restore(id: "legacy-1"))
        #expect(try Data(contentsOf: root.appending(path: "memo.txt")) == payload)
        #expect(service.status.lastError?.localizedCaseInsensitiveContains("original folder identity") == true)
    }

    @Test("NSFWModelManager detects installed ONNX and Core ML packages locally")
    @MainActor
    func nsfwModelDiscoveryAndCosine() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = NSFWModelManager(modelsDirectory: dir)
        #expect(manager.status.installed.isEmpty)
        #expect(manager.status.coreMLReady.isEmpty)

        // Simulate downloaded ONNX file
        let nudeDir = manager.folder(for: .nudenet320n)
        try FileManager.default.createDirectory(at: nudeDir, withIntermediateDirectories: true)
        try Data([1, 2, 3, 4]).write(to: nudeDir.appending(path: "320n.onnx"))

        // Simulate Core ML package
        let marqoDir = manager.folder(for: .marqoNSFW384)
        try FileManager.default.createDirectory(
            at: marqoDir.appending(path: "marqo-nsfw-384.mlpackage", directoryHint: .isDirectory),
            withIntermediateDirectories: true)

        manager.refresh()
        #expect(manager.status.installed.contains(.nudenet320n))
        #expect(!manager.status.coreMLReady.contains(.nudenet320n))
        #expect(manager.status.installed.contains(.marqoNSFW384))
        #expect(manager.status.coreMLReady.contains(.marqoNSFW384))
        #expect(NSFWModelID.allCases.count == 4)

        let sim = NSFWContentScanner.cosine([1, 0, 0], [1, 0, 0])
        #expect(abs(sim - 1.0) < 0.0001)
        let ortho = NSFWContentScanner.cosine([1, 0], [0, 1])
        #expect(abs(ortho) < 0.0001)
    }

    @MainActor
    @Test("Restore preserves the complete tree, including hidden files and empty folders")
    func completeDirectory() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let folder = root.appending(path: "source")
        let empty = folder.appending(path: ".hidden/empty")
        try fm.createDirectory(at: empty, withIntermediateDirectories: true)
        let hidden = folder.appending(path: ".hidden/.note")
        let visible = folder.appending(path: "note")
        try Data([1]).write(to: hidden)
        try Data([2]).write(to: visible)
        try #require(await service.addFileAsync(from: folder, moveOriginal: true))
        #expect(!fm.fileExists(atPath: folder.path))
        service.lock()
        try #require(await service.unlock())
        let item = try #require(service.status.items.first)
        try #require(await service.restoreAsync(id: item.id))
        #expect(try Data(contentsOf: hidden) == Data([1]))
        #expect(try Data(contentsOf: visible) == Data([2]))
        #expect(try fm.contentsOfDirectory(atPath: empty.path).isEmpty)
    }

    @MainActor
    @Test("A failed catalog write cannot remove a source or fabricate an empty vault")
    func blockedCatalog() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vault = root.appending(path: "vault")
        let service = PrivateVaultService(vaultDirectory: vault, keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let file = root.appending(path: "note")
        try Data([3]).write(to: file)
        try fm.createDirectory(at: vault.appending(path: "manifest.vault"), withIntermediateDirectories: false)
        #expect(!service.addFile(from: file, moveOriginal: true))
        #expect(service.status.lastError != nil)
        #expect(try Data(contentsOf: file) == Data([3]))
        service.lock()
        #expect(!(await service.unlock()))
    }

    @MainActor
    @Test("Restore never clobbers an existing or previously restored file")
    func repeatedCollision() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let file = root.appending(path: "notes.txt")
        let occupied = root.appending(path: "notes (restored).txt")
        try Data([1]).write(to: file)
        try #require(service.addFile(from: file, moveOriginal: true))
        let item = try #require(service.status.items.first)
        try Data([2]).write(to: file)
        try Data([3]).write(to: occupied)
        try #require(service.restore(id: item.id))
        #expect(try Data(contentsOf: file) == Data([2]))
        #expect(try Data(contentsOf: occupied) == Data([3]))
        #expect(try Data(contentsOf: root.appending(path: "notes (restored 2).txt")) == Data([1]))
    }

    @MainActor
    @Test("A hidden batch survives relock and restores twenty identically named files to their own parents")
    func hiddenBatch() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        #expect(VaultShortcut.parse("PV ") == VaultShortcut(hidden: false, filter: ""))
        #expect(VaultShortcut.parse("pVh 27") == VaultShortcut(hidden: true, filter: "27"))
        #expect(VaultShortcut.parse("PVH") == nil)
        #expect(VaultShortcut.parse("pvhello ") == nil)
        #expect(throws: (any Error).self) { try PrivateVaultService.normalizedBatchFolder("../escape") }
        for n in 0..<20 {
            let parent = root.appending(path: String(n))
            try fm.createDirectory(at: parent, withIntermediateDirectories: false)
            let file = parent.appending(path: "clip.mp4")
            try Data([UInt8(n)]).write(to: file)
            try #require(await service.addFileAsync(
                from: file, moveOriginal: true, targetVault: .hidden, batchFolder: " 27 December "))
            #expect(!fm.fileExists(atPath: file.path))
        }
        service.lock()
        try #require(await service.unlock())
        #expect(service.status.items.isEmpty)
        service.revealHiddenVault()
        service.enterHiddenVault()
        let items = service.status.items
        #expect(items.count == 20)
        #expect(items.allSatisfy { $0.batchFolder == "27 December" && $0.vaultKind == .hidden })
        for item in items { try #require(await service.restoreAsync(id: item.id)) }
        for n in 0..<20 {
            #expect(try Data(contentsOf: root.appending(path: "\(n)/clip.mp4")) == Data([UInt8(n)]))
        }
    }

    @MainActor
    @Test("Links, changed sources, stale writers and damaged restores fail without losing data")
    func refuseUnsafeOperations() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let url = root.appending(path: "vault")
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: url, keyBackend: backend, observeSleep: false)
        let other = PrivateVaultService(vaultDirectory: url, keyBackend: backend, observeSleep: false)
        try #require(await service.unlock())
        try #require(await other.unlock())
        let folder = root.appending(path: "folder")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let source = folder.appending(path: "document.txt")
        let link = folder.appending(path: "reference")
        try Data([1]).write(to: source)
        try fm.createSymbolicLink(at: link, withDestinationURL: source)
        try #require(!service.addFile(from: folder, moveOriginal: true) && fm.fileExists(atPath: source.path))
        try fm.removeItem(at: link)
        try fm.linkItem(at: source, to: link)
        try #require(!service.addFile(from: folder, moveOriginal: true) && fm.fileExists(atPath: source.path))
        try fm.removeItem(at: link)
        let snapshot = try PrivateVaultStorage.Snapshot(source: folder)
        try Data([2,3]).write(to: source, options: .atomic)
        var rejected = false
        do { try snapshot.removeOriginal() } catch { rejected = true }
        try #require(rejected && (try? Data(contentsOf: source)) == Data([2,3]))
        try #require(service.addFile(from: source, moveOriginal: true))
        try Data([4]).write(to: link)
        try #require(!other.addFile(from: link, moveOriginal: true) && fm.fileExists(atPath: link.path))
        let item = try #require(service.status.items.first)
        let blob = url.appending(path: "blobs").appending(path: item.storedFileName)
        let good = try Data(contentsOf: blob)
        try Data(good.dropLast()).write(to: blob)
        try #require(!service.restore(id: item.id) && !fm.fileExists(atPath: source.path) && service.status.items.count == 1)
        try good.write(to: blob)
        try #require(service.restore(id: item.id) && (try? Data(contentsOf: source)) == Data([2,3]))
    }

    @MainActor
    @Test("Restore refuses a replacement parent, retains attributes and can be retried")
    func destinationIdentityAndMetadata() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let folder = root.appending(path: "original")
        let moved = root.appending(path: "moved")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appending(path: "test.txt")
        try Data([9]).write(to: file)
        let key = "com.apple.metadata:_kMDItemUserTags"
        let value = try PropertyListSerialization.data(fromPropertyList: ["Fixture"], format: .binary, options: 0)
        let result = value.withUnsafeBytes { setxattr(file.path, key, $0.baseAddress, value.count, 0, XATTR_NOFOLLOW) }
        try #require(result == 0)
        try #require(service.addFile(from: file, moveOriginal: true))
        service.lock()
        try #require(await service.unlock())
        let item = try #require(service.status.items.first)
        try fm.moveItem(at: folder, to: moved)
        #expect(!service.restore(id: item.id))
        #expect(!fm.fileExists(atPath: folder.path))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(!(await service.restoreAsync(id: item.id)))
        #expect(!fm.fileExists(atPath: file.path))
        try fm.removeItem(at: folder)
        try fm.moveItem(at: moved, to: folder)
        try #require(await service.restoreAsync(id: item.id))
        #expect(try PrivateVaultStorage.Metadata.readAttributes(file)[key] == value)
    }

    @MainActor
    @Test("Only authenticated, inactive restore scratch directories can be recovered")
    func recoverInterruptedRestore() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vault = root.appending(path: "vault")
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vault, keyBackend: backend, observeSleep: false)
        try #require(await service.unlock())
        let key = try #require(backend.storedKey)
        let stage = try PrivateVaultStorage.RestoreStage(parent: root, vault: vault, key: key)
        let partial = stage.folder.appending(path: "item")
        try Data([7]).write(to: partial)
        let unrelated = root.appending(path: ".ifinder-restore-" + UUID().uuidString)
        try fm.createDirectory(at: unrelated, withIntermediateDirectories: false)
        #expect(PrivateVaultStorage.recoverRestores(vault: vault, key: key))
        #expect(fm.fileExists(atPath: partial.path))
        #expect(!PrivateVaultStorage.recoverRestores(vault: vault, key: .init(size: .bits256)))
        #expect(fm.fileExists(atPath: partial.path))
        // Simulate a terminated worker releasing its OS lock without running deinit.
        try #require(flock(stage.descriptor, LOCK_UN) == 0)
        service.lock()
        try #require(await service.unlock())
        #expect(!fm.fileExists(atPath: stage.folder.path))
        #expect(!fm.fileExists(atPath: stage.record.path))
        #expect(fm.fileExists(atPath: unrelated.path))
    }

    @MainActor
    @Test("Cancelled operations keep the last good copy")
    func cancelledPublication() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let service = PrivateVaultService(
            vaultDirectory: root.appending(path: "vault"), keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())
        let file = root.appending(path: "source.txt")
        try Data([1]).write(to: file)
        try #require(service.addFile(from: file, moveOriginal: true))
        let item = try #require(service.status.items.first)
        let attempt = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await service.restoreAsync(id: item.id)
        }
        #expect(!(await attempt.value))
        #expect(!fm.fileExists(atPath: file.path))
        #expect(service.status.items.count == 1)
        try #require(service.restore(id: item.id))
        #expect(try Data(contentsOf: file) == Data([1]))
    }

    @MainActor
    @Test("Legacy records without parent identity fail closed in storage, support opt-in target, and warn on default restore")
    func legacyRecordWithoutParentIdentity() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let origA = root.appending(path: "origA", directoryHint: .isDirectory)
        let origB = root.appending(path: "origB", directoryHint: .isDirectory)
        let optIn = root.appending(path: "optIn", directoryHint: .isDirectory)
        for dir in [vaultDir, origA, origB, optIn] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let payloadA = Data("legacy-payload-a".utf8)
        let payloadB = Data("legacy-payload-b".utf8)
        try payloadA.write(to: vaultDir.appending(path: "old-a.txt"))
        try payloadB.write(to: vaultDir.appending(path: "old-b.txt"))
        let legacyItems = [
            PrivateVaultService.Item(
                id: "legacy-a", originalName: "a.txt", storedFileName: "old-a.txt",
                originalParentPath: origA.path, byteSize: Int64(payloadA.count), addedAt: Date(), isEncrypted: false),
            PrivateVaultService.Item(
                id: "legacy-b", originalName: "b.txt", storedFileName: "old-b.txt",
                originalParentPath: origB.path, byteSize: Int64(payloadB.count), addedAt: Date(), isEncrypted: false),
        ]
        try JSONEncoder().encode(legacyItems).write(to: vaultDir.appending(path: "manifest.json"))

        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        try #require(await service.unlock())
        for _ in 0..<40 {
            if service.status.migrationProgress == nil,
                service.status.items.count == 2,
                service.status.items.allSatisfy(\.isEncrypted)
            { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let itemA = try #require(service.status.items.first { $0.id == "legacy-a" })
        let itemB = try #require(service.status.items.first { $0.id == "legacy-b" })
        #expect(!itemA.hasOriginalParentIdentity)
        #expect(!itemB.hasOriginalParentIdentity)

        let key = try #require(backend.storedKey)
        do {
            _ = try PrivateVaultStorage.stageRestore(
                item: itemA, vault: vaultDir, blobs: vaultDir.appending(path: "blobs"), key: key)
            Issue.record("Expected unverifiedParent refusal")
        } catch PrivateVaultStorage.Failure.unverifiedParent {
            // Expected fail-closed behavior.
        }
        #expect(try fm.contentsOfDirectory(atPath: origA.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)

        // Explicit fail-closed service call keeps vault copy intact.
        #expect(!service.restore(id: itemA.id, to: nil, allowUnverifiedParent: false))
        #expect(service.status.lastError?.localizedCaseInsensitiveContains("original folder identity") == true)
        #expect(!(await service.restoreAsync(id: itemA.id, to: nil, allowUnverifiedParent: false)))
        #expect(service.status.items.contains { $0.id == itemA.id })

        // Opt-in destination cannot point inside the vault.
        #expect(!service.restore(id: itemA.id, to: vaultDir))
        #expect(service.status.items.contains { $0.id == itemA.id })

        // Opt-in destination restores safely without clobbering existing file or emitting a warning.
        let existing = optIn.appending(path: "a.txt")
        try Data("keep-me".utf8).write(to: existing)
        try #require(service.restore(id: itemA.id, to: optIn))
        #expect(service.status.lastError == nil)
        #expect(try Data(contentsOf: existing) == Data("keep-me".utf8))
        #expect(try Data(contentsOf: optIn.appending(path: "a (restored).txt")) == payloadA)
        #expect(!service.status.items.contains { $0.id == itemA.id })

        // Replacing the original parent on legacy-b still warns explicitly on default UI restore path.
        try fm.removeItem(at: origB)
        try fm.createDirectory(at: origB, withIntermediateDirectories: false)
        try #require(service.restore(id: itemB.id))
        #expect(try Data(contentsOf: origB.appending(path: "b.txt")) == payloadB)
        #expect(service.status.lastError?.localizedCaseInsensitiveContains("original folder identity") == true)
    }

    @MainActor
    @Test("Catalog failure after restore publication preserves encrypted copy and clears staging")
    func restoreCatalogFailurePreservesEncryptedCopy() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        defer { _ = Darwin.chmod(vaultDir.path, 0o700) }
        let service = PrivateVaultService(
            vaultDirectory: vaultDir, keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())

        let fileA = root.appending(path: "durable-a.txt")
        let payloadA = Data("durable-payload-a".utf8)
        try payloadA.write(to: fileA)
        try #require(service.addFile(from: fileA, moveOriginal: true))
        let itemA = try #require(service.status.items.first)
        let blobA = vaultDir.appending(path: "blobs").appending(path: itemA.storedFileName)
        let encryptedBytesA = try Data(contentsOf: blobA)

        // Real permission error on vault directory right after exclusive publish, before catalog commit.
        service.beforeRestoreCatalogCommit = {
            _ = Darwin.chmod(vaultDir.path, 0o500)
        }
        #expect(!service.restore(id: itemA.id))
        service.beforeRestoreCatalogCommit = nil
        _ = Darwin.chmod(vaultDir.path, 0o700)

        #expect(try Data(contentsOf: fileA) == payloadA)
        #expect(service.status.lastError?.contains(fileA.path) == true)
        #expect(service.status.lastError?.contains("encrypted copy is still intact") == true)
        #expect(service.status.items.contains { $0.id == itemA.id })
        #expect(try Data(contentsOf: blobA) == encryptedBytesA)
        #expect(try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".ifinder-restore-") }.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)

        service.lock()
        try #require(await service.unlock())
        let checkA = root.appending(path: "verified-a.txt")
        try service.decryptBlobToFile(blobID: itemA.storedFileName, to: checkA)
        #expect(try Data(contentsOf: checkA) == payloadA)

        // ENOSPC failure after exclusive publish maps cleanly and preserves encrypted copy.
        let fileB = root.appending(path: "durable-b.txt")
        try Data("durable-payload-b".utf8).write(to: fileB)
        try #require(service.addFile(from: fileB, moveOriginal: true))
        let itemB = try #require(service.status.items.first { $0.originalName == "durable-b.txt" })
        let blobB = vaultDir.appending(path: "blobs").appending(path: itemB.storedFileName)
        service.beforeRestoreCatalogCommit = { throw POSIXError(.ENOSPC) }
        #expect(!service.restore(id: itemB.id))
        service.beforeRestoreCatalogCommit = nil
        #expect(service.status.lastError?.contains("Not enough storage space") == true)
        #expect(service.status.lastError?.contains("encrypted copy is still intact") == true)
        #expect(fm.fileExists(atPath: blobB.path))
        #expect(service.status.items.contains { $0.id == itemB.id })
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)
    }

    @MainActor
    @Test("System errors map to actionable neutral messages and failed stages clean up completely")
    func systemErrorMappingAndCleanup() async throws {
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.ENOSPC)).contains("Not enough storage space"))
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EDQUOT)).contains("Not enough storage space"))
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EACCES)).contains("Permission was denied"))
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EPERM)).contains("Permission was denied"))
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EROFS)).contains("read-only"))
        #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EXDEV)).contains("same volume"))
        #expect(PrivateVaultStorage.errorMessage(for: CocoaError(.fileWriteOutOfSpace)).contains("Not enough storage space"))
        #expect(PrivateVaultStorage.errorMessage(for: CocoaError(.fileWriteNoPermission)).contains("Permission was denied"))
        #expect(PrivateVaultStorage.errorMessage(for: CocoaError(.fileReadNoPermission)).contains("Permission was denied"))
        #expect(PrivateVaultStorage.errorMessage(for: CocoaError(.fileWriteVolumeReadOnly)).contains("read-only"))

        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let parent = root.appending(path: "parent", directoryHint: .isDirectory)
        let readonlyParent = root.appending(path: "readonly-parent", directoryHint: .isDirectory)
        let lockedVault = readonlyParent.appending(path: "vault", directoryHint: .isDirectory)
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.createDirectory(at: readonlyParent, withIntermediateDirectories: true)
        defer {
            _ = Darwin.chmod(parent.path, 0o700)
            _ = Darwin.chmod(readonlyParent.path, 0o700)
        }

        // Non-writable parent directory fails unlock cleanly with actionable permission error and no partial header.
        _ = Darwin.chmod(readonlyParent.path, 0o500)
        let lockedService = PrivateVaultService(
            vaultDirectory: lockedVault, keyBackend: MemoryKeyBackend(), observeSleep: false)
        #expect(!(await lockedService.unlock()))
        #expect(lockedService.status.lastError?.contains("Permission was denied") == true)
        #expect(!fm.fileExists(atPath: lockedVault.appending(path: "vault.meta.json").path))
        _ = Darwin.chmod(readonlyParent.path, 0o700)

        // Restore into a 0o500 parent fails cleanly with zero staging dir or receipt leaked.
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        try #require(await service.unlock())
        let file = parent.appending(path: "doc.txt")
        try Data("perm-check".utf8).write(to: file)
        try #require(service.addFile(from: file, moveOriginal: true))
        let item = try #require(service.status.items.first)
        _ = Darwin.chmod(parent.path, 0o500)
        #expect(!service.restore(id: item.id))
        #expect(service.status.lastError?.contains("Permission was denied") == true)
        _ = Darwin.chmod(parent.path, 0o700)
        #expect(try fm.contentsOfDirectory(atPath: parent.path).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)
        #expect(service.status.items.contains { $0.id == item.id })

        // Recovery cleans up an interrupted stage even when a nested restored folder is 0o500.
        let key = try #require(backend.storedKey)
        let stage = try PrivateVaultStorage.RestoreStage(parent: root, vault: vaultDir, key: key)
        let readOnlySub = stage.folder.appending(path: "item/readonly-sub", directoryHint: .isDirectory)
        try fm.createDirectory(at: readOnlySub, withIntermediateDirectories: true)
        let leaf = readOnlySub.appending(path: "leaf.txt")
        try Data([5]).write(to: leaf)
        _ = Darwin.chmod(readOnlySub.path, 0o500)
        defer { _ = Darwin.chmod(readOnlySub.path, 0o700) }
        try #require(flock(stage.descriptor, LOCK_UN) == 0)
        #expect(PrivateVaultStorage.recoverRestores(vault: vaultDir, key: key))
        #expect(!fm.fileExists(atPath: stage.folder.path))
        #expect(!fm.fileExists(atPath: stage.record.path))
    }

    @MainActor
    @Test("Interrupted source removal keeps encrypted copy, purges the prefix, and reports clearly")
    func interruptedSourceRemovalReporting() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let folder = root.appending(path: "batch", directoryHint: .isDirectory)
        let restricted = folder.appending(path: "restricted", directoryHint: .isDirectory)
        let restored = root.appending(path: "restored", directoryHint: .isDirectory)
        try fm.createDirectory(at: restricted, withIntermediateDirectories: true)
        try fm.createDirectory(at: restored, withIntermediateDirectories: true)
        defer { _ = Darwin.chmod(restricted.path, 0o700) }

        let fileA = folder.appending(path: "a.txt")
        let fileB = restricted.appending(path: "b.txt")
        let payloadA = Data("alpha".utf8)
        let payloadB = Data("beta".utf8)
        try payloadA.write(to: fileA)
        try payloadB.write(to: fileB)
        _ = Darwin.chmod(restricted.path, 0o500)

        var vaultedPaths: [String] = []
        let service = PrivateVaultService(
            vaultDirectory: vaultDir, keyBackend: MemoryKeyBackend(), observeSleep: false)
        service.onItemVaulted = { path, _ in vaultedPaths.append(path) }
        try #require(await service.unlock())

        #expect(!service.addFile(from: folder, moveOriginal: true))
        #expect(vaultedPaths == [fileA.standardizedFileURL.path])
        #expect(service.status.items.count == 1)
        #expect(service.status.lastError?.hasPrefix("Saved an encrypted copy.") == true)
        #expect(service.status.lastError?.contains("1 removed, 3 remaining") == true)
        #expect(service.status.lastError?.contains("may still be visible") == true)
        #expect(service.status.lastError?.contains("Permission was denied") == true)
        #expect(try Data(contentsOf: fileB) == payloadB)

        _ = Darwin.chmod(restricted.path, 0o700)
        let item = try #require(service.status.items.first)
        try #require(service.restore(id: item.id, to: restored))
        #expect(try Data(contentsOf: restored.appending(path: "batch/a.txt")) == payloadA)
        #expect(try Data(contentsOf: restored.appending(path: "batch/restricted/b.txt")) == payloadB)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)
    }

    @MainActor
    @Test("Relock wipes temp files, invalidates open movies, and blocks competing or stale restore publication")
    func relockHygieneAndStaleStagedPublish() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        var lockedCallbackCount = 0
        var openedMovie: PrivateVaultMovie?
        service.onLocked = { lockedCallbackCount += 1 }
        service.onOpenViewer = { _, _, _, payload in
            if case .video(let movie) = payload { openedMovie = movie }
        }

        try #require(await service.unlock(fromLauncher: true))
        let clip = root.appending(path: "sample.mp4")
        try Data("synthetic-mp4-header-bytes".utf8).write(to: clip)
        try #require(service.addFile(from: clip, moveOriginal: true))
        let item = try #require(service.status.items.first)

        // Stray plaintext temp file must be cleared even by lockFromLauncher().
        let strayTemp = vaultDir.appending(path: ".tmp/legacy-preview.tmp")
        try Data("stray-plaintext".utf8).write(to: strayTemp)
        service.lockFromLauncher()
        #expect(!fm.fileExists(atPath: strayTemp.path))
        #expect(!service.status.isUnlocked)

        // Opening a movie registers it so lock(closingViewer: true) immediately invalidates its key.
        try #require(await service.unlock())
        service.open(id: item.id)
        let movie = try #require(openedMovie)
        #expect(!movie.isInvalidated)

        try Data("stray-plaintext-2".utf8).write(to: strayTemp)
        service.lock(closingViewer: true)
        #expect(lockedCallbackCount == 1)
        #expect(movie.isInvalidated)
        #expect(!fm.fileExists(atPath: strayTemp.path))
        #expect(service.status.items.isEmpty)
        #expect(service.status.pendingRecoveryCode == nil)
        #expect(await service.generateThumbnail(itemID: item.id, maxPixel: 64) == nil)
        #expect(throws: (any Error).self) {
            try service.decryptBlobToFile(blobID: item.storedFileName, to: root.appending(path: "should-not-exist"))
        }
        #expect(!fm.fileExists(atPath: root.appending(path: "should-not-exist").path))

        // Holding an external exclusive vault lock blocks restore BEFORE publishing any plaintext file.
        try #require(await service.unlock())
        let lockFD = Darwin.open(vaultDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(lockFD >= 0)
        try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        #expect(!service.restore(id: item.id))
        #expect(!fm.fileExists(atPath: clip.path))
        #expect(service.status.items.contains { $0.id == item.id })
        #expect(try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".ifinder-restore-") }.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)
        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        // Crypto refuses symlinks for both encryption source and decryption blob.
        let key = try #require(backend.storedKey)
        let target = root.appending(path: "real.bin")
        let sym = root.appending(path: "link.bin")
        let out = root.appending(path: "out.bin")
        try Data([1, 2, 3]).write(to: target)
        try fm.createSymbolicLink(at: sym, withDestinationURL: target)
        #expect(throws: (any Error).self) { try PrivateVaultCrypto.encryptFile(from: sym, to: out, using: key) }
        #expect(throws: (any Error).self) { try PrivateVaultCrypto.decryptFile(from: sym, to: out, using: key) }
        #expect(!fm.fileExists(atPath: out.path))

        // Once unlocked and uncontended, restore completes cleanly.
        try #require(service.restore(id: item.id))
        #expect(try Data(contentsOf: clip) == Data("synthetic-mp4-header-bytes".utf8))
    }

    @Test("Batch folder normalization rejects traversal, separators, control chars, and >255 UTF-8 bytes")
    func batchFolderNormalizationGuards() throws {
        #expect(try PrivateVaultService.normalizedBatchFolder(nil) == nil)
        #expect(try PrivateVaultService.normalizedBatchFolder("") == nil)
        #expect(try PrivateVaultService.normalizedBatchFolder("   \t\n  ") == nil)
        #expect(try PrivateVaultService.normalizedBatchFolder(" 27 December ") == "27 December")

        let nfc = "caf\u{00E9}"
        let nfd = "cafe\u{0301}"
        #expect(try PrivateVaultService.normalizedBatchFolder(nfc) == nfc)
        #expect(try PrivateVaultService.normalizedBatchFolder(nfd) == nfc)
        #expect(try PrivateVaultService.normalizedBatchFolder(String(repeating: "a", count: 255))?.utf8.count == 255)

        let invalidNames = [
            "a/b",
            ".",
            "..",
            "bad\nname",
            "bad\u{07}name",
            "bad\0name",
            String(repeating: "a", count: 256),
            String(repeating: "\u{00E9}", count: 128), // 128 chars == 256 UTF-8 bytes
        ]
        for name in invalidNames {
            #expect(throws: (any Error).self) {
                _ = try PrivateVaultService.normalizedBatchFolder(name)
            }
        }
    }

    @MainActor
    @Test("Wrong recovery code keeps needsRecoveryCode set and vault header untouched")
    func wrongRecoveryCodePreservesHeaderAndNeedsRecoveryState() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let backend = MemoryKeyBackend()
        let service = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)

        try #require(await service.unlock(fromLauncher: true))
        let validCode = try #require(service.status.pendingRecoveryCode)
        let file = root.appending(path: "recover-me.txt")
        let payload = Data("recovery-fixture-bytes".utf8)
        try payload.write(to: file)
        try #require(service.addFile(from: file, moveOriginal: true))

        let metaURL = vaultDir.appending(path: "vault.meta.json")
        let metaBefore = try Data(contentsOf: metaURL)
        service.lock()
        backend.storedKey = nil

        #expect(!(await service.unlock()))
        #expect(service.status.needsRecoveryCode)
        #expect(!service.status.isUnlocked)

        for badCode in ["WRONG-CODE-0000", ""] {
            #expect(!service.unlockWithRecoveryCode(badCode))
            #expect(!service.status.isUnlocked)
            #expect(service.status.needsRecoveryCode)
            #expect(service.status.lastError != nil)
            #expect(try Data(contentsOf: metaURL) == metaBefore)
        }

        try #require(service.unlockWithRecoveryCode(validCode))
        #expect(service.status.isUnlocked)
        #expect(!service.status.needsRecoveryCode)
        let item = try #require(service.status.items.first)
        try #require(service.restore(id: item.id))
        #expect(try Data(contentsOf: file) == payload)
    }

    private func makeTinyPNGData() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 0.1, green: 0.4, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let cgImage = try #require(ctx.makeImage())
        let data = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(
            data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        try #require(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @MainActor
    @Test("Thumbnails respect lock state, cancel on relock, and leave zero plaintext in vault")
    func thumbnailRespectsLockAndLeavesNoPlaintext() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let service = PrivateVaultService(
            vaultDirectory: vaultDir, keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())

        let photo = root.appending(path: "sample.png")
        try makeTinyPNGData().write(to: photo)
        try #require(service.addFile(from: photo, moveOriginal: true))

        let folder = root.appending(path: "Album", directoryHint: .isDirectory)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: folder.appending(path: "note.txt"))
        try #require(service.addFile(from: folder, moveOriginal: true))

        let photoItem = try #require(service.status.items.first { $0.originalName == "sample.png" })
        let folderItem = try #require(service.status.items.first { $0.originalName == "Album" })

        #expect(await service.generateThumbnail(itemID: photoItem.id, maxPixel: 64) != nil)
        #expect(await service.generateThumbnail(itemID: folderItem.id, maxPixel: 64) == nil)

        // Start duplicate thumbnail tasks, wait on an explicit barrier until decode is in flight,
        // confirm dedup runs decode once, then lock(closingViewer: true) so none may publish afterward.
        actor DecodeGate {
            var decodeCount = 0
            private var entered = false
            private var enterWaiter: CheckedContinuation<Void, Never>?
            private var releaseWaiter: CheckedContinuation<Void, Never>?
            private var released = false

            func enter() async {
                decodeCount += 1
                entered = true
                enterWaiter?.resume()
                enterWaiter = nil
                if released { return }
                await withCheckedContinuation { continuation in
                    releaseWaiter = continuation
                }
            }

            func waitUntilEntered() async {
                if entered { return }
                await withCheckedContinuation { continuation in
                    enterWaiter = continuation
                }
            }

            func release() {
                released = true
                releaseWaiter?.resume()
                releaseWaiter = nil
            }
        }
        let gate = DecodeGate()
        service.beforeThumbnailDecode = { await gate.enter() }
        let pending = (0..<4).map { _ in
            Task { @MainActor in
                await service.generateThumbnail(itemID: photoItem.id, maxPixel: 64)
            }
        }
        await gate.waitUntilEntered()
        #expect(await gate.decodeCount == 1)
        service.lock(closingViewer: true)
        await gate.release()
        service.beforeThumbnailDecode = nil
        for task in pending {
            #expect(await task.value == nil)
        }
        #expect(await service.generateThumbnail(itemID: photoItem.id, maxPixel: 64) == nil)

        // Vault and .tmp contain only opaque metadata/blobs — never plaintext previews or filenames.
        let allowedRootEntries: Set<String> = ["blobs", ".tmp", "vault.meta.json", "manifest.vault", ".metadata_never_index"]
        let rootEntries = Set(try fm.contentsOfDirectory(atPath: vaultDir.path))
        #expect(rootEntries.isSubset(of: allowedRootEntries))
        let tmpEntries = try fm.contentsOfDirectory(atPath: vaultDir.appending(path: ".tmp").path)
            .filter { $0 != ".metadata_never_index" }
        #expect(tmpEntries.isEmpty)
        let blobEntries = try fm.contentsOfDirectory(at: vaultDir.appending(path: "blobs"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != ".metadata_never_index" }
        #expect(blobEntries.count == 2)
        #expect(blobEntries.allSatisfy { $0.pathExtension.isEmpty })
    }

    @MainActor
    @Test("Contended restoreAsync and refused explicit destinations preserve catalog and encrypted blobs")
    func concurrentWriterAndExplicitDestinationRefusalsPreserveVault() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let readOnlyDest = root.appending(path: "readonly-dest", directoryHint: .isDirectory)
        let writableDest = root.appending(path: "writable-dest", directoryHint: .isDirectory)
        try fm.createDirectory(at: readOnlyDest, withIntermediateDirectories: true)
        try fm.createDirectory(at: writableDest, withIntermediateDirectories: true)
        defer { _ = Darwin.chmod(readOnlyDest.path, 0o700) }

        let service = PrivateVaultService(
            vaultDirectory: vaultDir, keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock())

        let source = root.appending(path: "report.txt")
        let payload = Data("locked-restore-fixture".utf8)
        try payload.write(to: source)
        try #require(service.addFile(from: source, moveOriginal: true))
        let item = try #require(service.status.items.first)
        let manifestURL = vaultDir.appending(path: "manifest.vault")
        let blobURL = vaultDir.appending(path: "blobs").appending(path: item.storedFileName)
        let manifestBefore = try Data(contentsOf: manifestURL)
        let blobBefore = try Data(contentsOf: blobURL)

        // Hold an exclusive vault lock while restoreAsync runs through finishRestore.
        let lockFD = Darwin.open(vaultDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(lockFD >= 0)
        try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        #expect(!(await service.restoreAsync(id: item.id)))
        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        #expect(service.status.lastError != nil)
        #expect(!fm.fileExists(atPath: source.path))
        #expect(try Data(contentsOf: manifestURL) == manifestBefore)
        #expect(try Data(contentsOf: blobURL) == blobBefore)
        #expect(service.status.items.contains { $0.id == item.id })
        #expect(try fm.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasPrefix(".ifinder-restore-") }.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
            .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)

        // Explicit destination pointing inside the vault via a symlink is refused cleanly.
        let symlinkToVault = root.appending(path: "vault-link")
        try fm.createSymbolicLink(at: symlinkToVault, withDestinationURL: vaultDir)
        #expect(!service.restore(id: item.id, to: symlinkToVault))
        #expect(!service.restore(id: item.id, to: symlinkToVault.appending(path: "blobs", directoryHint: .isDirectory)))
        #expect(try Data(contentsOf: blobURL) == blobBefore)
        #expect(service.status.items.contains { $0.id == item.id })

        // Explicit read-only destination (skip POSIX chmod check if running as root).
        if geteuid() != 0 {
            _ = Darwin.chmod(readOnlyDest.path, 0o500)
            #expect(!service.restore(id: item.id, to: readOnlyDest))
            #expect(service.status.lastError?.contains("Permission was denied") == true)
            _ = Darwin.chmod(readOnlyDest.path, 0o700)
            #expect(try fm.contentsOfDirectory(atPath: readOnlyDest.path).isEmpty)
            #expect(try fm.contentsOfDirectory(atPath: vaultDir.path)
                .filter { $0.hasPrefix(PrivateVaultStorage.RestoreReceipt.prefix) }.isEmpty)
            #expect(try Data(contentsOf: blobURL) == blobBefore)
            #expect(service.status.items.contains { $0.id == item.id })
        }

        // Valid explicit destination restores byte-for-byte.
        try #require(service.restore(id: item.id, to: writableDest))
        #expect(try Data(contentsOf: writableDest.appending(path: "report.txt")) == payload)
    }

    @MainActor
    @Test("Two services racing first-use preserve one key, ignore stale lock for recovery, detect mismatch on empty catalog, and keep recovery code on header sync error")
    func twoServiceFirstUseRaceAndKeyConsistency() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)

        @MainActor
        final class BarrierBackend: PrivateVaultService.KeyBackend {
            var storedKey: SymmetricKey?
            var saveCount = 0
            private var authArrived = 0
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func loadMasterKey() throws -> SymmetricKey? { storedKey }
            func saveMasterKey(_ key: SymmetricKey) throws {
                saveCount += 1
                storedKey = key
            }
            func authenticate(reason: String) async -> Bool {
                authArrived += 1
                if authArrived < 2 {
                    await withCheckedContinuation { waiters.append($0) }
                } else {
                    let pending = waiters
                    waiters.removeAll()
                    for waiter in pending { waiter.resume() }
                }
                return true
            }
        }

        let backend = BarrierBackend()
        let serviceA = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        let serviceB = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)

        async let unlockA = serviceA.unlock()
        async let unlockB = serviceB.unlock()
        let (okA, okB) = await (unlockA, unlockB)
        #expect(okA && okB)
        #expect(backend.saveCount == 1)
        let codes = [serviceA.status.pendingRecoveryCode, serviceB.status.pendingRecoveryCode].compactMap { $0 }
        #expect(codes.count == 1)
        let canonicalKey = try #require(backend.storedKey)
        serviceA.lock()
        serviceB.lock()

        // Lock contention must NOT set needsRecoveryCode even when vault.meta.json exists.
        let lockFD = Darwin.open(vaultDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        try #require(lockFD >= 0)
        try #require(flock(lockFD, LOCK_EX | LOCK_NB) == 0)
        let contended = PrivateVaultService(vaultDirectory: vaultDir, keyBackend: backend, observeSleep: false)
        #expect(!(await contended.unlock()))
        #expect(!contended.status.needsRecoveryCode)
        #expect(contended.status.pendingRecoveryCode == nil)
        #expect(backend.storedKey == canonicalKey)
        _ = flock(lockFD, LOCK_UN)
        Darwin.close(lockFD)

        // Mismatched Keychain key with an empty catalog (no manifest.vault) must trigger recovery without overwriting Keychain.
        let wrongKey = PrivateVaultCrypto.generateMasterKey()
        backend.storedKey = wrongKey
        #expect(!fm.fileExists(atPath: vaultDir.appending(path: "manifest.vault").path))
        #expect(!(await serviceA.unlock()))
        #expect(serviceA.status.needsRecoveryCode)
        #expect(backend.storedKey == wrongKey)
        #expect(backend.saveCount == 1)

        // Pre-existing Keychain key on a brand-new empty directory must refuse to overwrite Keychain.
        let emptyVaultDir = root.appending(path: "empty-vault", directoryHint: .isDirectory)
        let orphanService = PrivateVaultService(
            vaultDirectory: emptyVaultDir, keyBackend: backend, observeSleep: false)
        #expect(!(await orphanService.unlock()))
        #expect(!orphanService.status.needsRecoveryCode)
        #expect(backend.storedKey == wrongKey)
        #expect(backend.saveCount == 1)

        // Post-rename directory sync failure during saveMetaHeader must keep pendingRecoveryCode visible with explicit warning.
        let syncFailDir = root.appending(path: "sync-fail-vault", directoryHint: .isDirectory)
        let syncBackend = MemoryKeyBackend()
        let syncService = PrivateVaultService(
            vaultDirectory: syncFailDir, keyBackend: syncBackend, observeSleep: false)
        syncService.synchronizeCatalog = { _ in
            errno = EIO
            return -1
        }
        #expect(!(await syncService.unlock()))
        #expect(syncService.status.pendingRecoveryCode != nil)
        #expect(syncService.status.lastError?.contains("recovery code") == true)
        #expect(syncService.status.lastError?.contains("sync failed") == true)
    }

    @MainActor
    @Test("Settings-owned transient preview survives lockFromLauncher, closes on full lock, and clears on preview decrypt error")
    func previewOwnerAndDecryptErrorCleanup() async throws {
        let root = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let vaultDir = root.appending(path: "vault", directoryHint: .isDirectory)
        let service = PrivateVaultService(
            vaultDirectory: vaultDir, keyBackend: MemoryKeyBackend(), observeSleep: false)
        try #require(await service.unlock(fromLauncher: true))

        let photo = root.appending(path: "pic.png")
        try makeTinyPNGData().write(to: photo)
        try #require(service.addFile(from: photo, moveOriginal: true))
        let item = try #require(service.status.items.first)

        var dismissals = 0
        service.onDismissPreview = { dismissals += 1 }
        service.open(id: item.id, preview: true, owner: .settings)
        service.lockFromLauncher()
        #expect(dismissals == 0)

        service.lock(closingViewer: true)
        #expect(dismissals == 1)

        // Corrupt the blob so preview decrypt fails and verify the prior transient preview is dismissed.
        try #require(await service.unlock(fromLauncher: true))
        service.open(id: item.id, preview: true, owner: .launcher)
        let blobURL = vaultDir.appending(path: "blobs").appending(path: item.storedFileName)
        try Data("corrupt".utf8).write(to: blobURL)
        service.open(id: item.id, preview: true, owner: .launcher)
        #expect(dismissals == 2)
        #expect(service.status.lastError?.contains("Couldn’t decrypt") == true)
    }

    @MainActor
    @Test("Legacy unencrypted thumbnail rejects mismatched on-disk size, over-budget files, and symlinks")
    func legacyThumbnailRejectsSymlinkAndSizeMismatch() async throws {
        let root = try makeTempDir()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }

        let pngData = try makeTinyPNGData()
        let realFile = root.appending(path: "real.png")
        try pngData.write(to: realFile)
        let symPath = root.appending(path: "sym-item.png")
        try fm.createSymbolicLink(at: symPath, withDestinationURL: realFile)
        let oversizePath = root.appending(path: "size-mismatch.png")
        try (pngData + Data([0, 1, 2])).write(to: oversizePath)

        #expect(PrivateVaultService.readBoundedRegularFile(
            at: realFile, expectedLength: Int64(pngData.count), maxBytes: 40 * 1024 * 1024) == pngData)
        #expect(PrivateVaultService.readBoundedRegularFile(
            at: symPath, expectedLength: Int64(pngData.count), maxBytes: 40 * 1024 * 1024) == nil)
        #expect(PrivateVaultService.readBoundedRegularFile(
            at: oversizePath, expectedLength: Int64(pngData.count), maxBytes: 40 * 1024 * 1024) == nil)
        #expect(PrivateVaultService.readBoundedRegularFile(
            at: realFile, expectedLength: Int64(pngData.count), maxBytes: Int64(pngData.count - 1)) == nil)
    }
}
