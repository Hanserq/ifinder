import CryptoKit
import Foundation
import Testing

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
}
