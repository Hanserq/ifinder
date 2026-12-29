import CryptoKit
import Darwin
import Foundation
import os

/// The file portion of a transaction never changes the catalog. An import prepares and checks
/// every encrypted copy first. Only the owner of the committed catalog can remove sources.
nonisolated enum PrivateVaultStorage {
    typealias Item = PrivateVaultService.Item
    typealias Entry = PrivateVaultService.DirectoryEntry

    enum Failure: Error, LocalizedError {
        case invalidName, unavailable, unsupported, changed, catalog, occupied, stale, locked, metadata, parent
        case unverifiedParent, outOfSpace, permissionDenied, readOnly, crossVolume

        var errorDescription: String? {
            switch self {
            case .metadata: "This item has permissions or metadata that cannot be moved safely. The original was kept."
            case .parent: "The original folder is missing or has been replaced. Reconnect the original volume and retry."
            case .unverifiedParent: "Original folder identity wasn’t recorded for this older vault item. Choose a restore folder or confirm restoring to the current path."
            case .outOfSpace: "Not enough storage space to finish this operation. Free space and retry; your existing files were kept."
            case .permissionDenied: "Permission was denied for this location. Check folder permissions and retry; your existing files were kept."
            case .readOnly: "This location is read-only. Choose a writable location or remount this volume; your existing files were kept."
            case .crossVolume: "The destination must stay on the same volume as the restore staging folder."
            case .invalidName: "Use a single folder name without / or control characters, up to 255 bytes."
            case .unavailable: "The vault cannot read this location. Check the folder and its permissions."
            case .unsupported: "Download cloud files first. Links, special files, resource forks and nested volumes cannot be moved safely."
            case .changed: "The source changed during import. Check the original before trying again."
            case .catalog: "The vault catalog could not be verified. Keep the current vault and recovery code."
            case .occupied: "Could not reserve an unused destination for this item."
            case .stale: "The vault has changed on disk. Lock and unlock it before making more changes."
            case .locked: "Unlock the vault to continue."
            }
        }
    }

    static func mapPOSIX(_ code: Int32) -> Error {
        switch code {
        case ENOSPC, EDQUOT: Failure.outOfSpace
        case EACCES, EPERM: Failure.permissionDenied
        case EROFS: Failure.readOnly
        case EXDEV: Failure.crossVolume
        default: POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    static func errorMessage(for error: Error) -> String {
        if let partial = error as? PartialRemovalError {
            return errorMessage(for: partial.underlying)
        }
        if let failure = error as? Failure, let message = failure.errorDescription {
            return message
        }
        if let posix = error as? POSIXError {
            let mapped = mapPOSIX(posix.code.rawValue)
            if let failure = mapped as? Failure, let message = failure.errorDescription {
                return message
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            let mapped = mapPOSIX(Int32(nsError.code))
            if let failure = mapped as? Failure, let message = failure.errorDescription {
                return message
            }
        }
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileWriteOutOfSpaceError:
                return Failure.outOfSpace.errorDescription!
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError:
                return Failure.permissionDenied.errorDescription!
            case NSFileWriteVolumeReadOnlyError:
                return Failure.readOnly.errorDescription!
            default:
                break
            }
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            let message = errorMessage(for: underlying)
            if message != underlying.localizedDescription { return message }
        }
        return error.localizedDescription
    }

    static func hasOriginalParentIdentity(_ item: Item) -> Bool {
        item.metadata[""]?.parentInode != nil
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.utf8.contains(0)
    }

    static func validRelativePath(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { validComponent(String($0)) }
    }

    static func contains(_ root: URL, _ child: URL) -> Bool {
        let rootPath = root.resolvingSymlinksInPath().standardizedFileURL.path
        let childPath = child.resolvingSymlinksInPath().standardizedFileURL.path
        return rootPath == "/" || childPath == rootPath || childPath.hasPrefix(rootPath + "/")
    }

    static func validateSource(_ source: URL, vault: URL) throws {
        guard source.isFileURL, source.host?.isEmpty != false, validComponent(source.lastPathComponent),
            !contains(vault, source), !contains(source, vault)
        else { throw Failure.unsupported }
    }

    /// lstat includes links, unlike FileManager.fileExists on a dangling link.
    static func exists(_ url: URL) throws -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        if errno == ENOENT { return false }
        throw mapPOSIX(errno)
    }

    static func synchronizeDirectory(_ url: URL) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw mapPOSIX(errno) }
        defer { Darwin.close(fd) }
        guard Darwin.fsync(fd) == 0 else { throw mapPOSIX(errno) }
    }

    static func validateFolder(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { throw Failure.unavailable }
            throw mapPOSIX(errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.unavailable }
    }

    struct Metadata: Codable, Equatable, Sendable {
        let permissions: Int
        let modified: Date
        let created: Date
        // Optional for catalogs saved before metadata and destination checks were added.
        var attributes: [String: Data]?
        var parentInode: UInt64?
        var volume: String?
        var hidden: Bool?

        static func readAttributes(_ url: URL) throws -> [String: Data] {
            // The catalog is encrypted but memory-resident. Bound metadata independently of file size.
            let size = listxattr(url.path, nil, 0, XATTR_NOFOLLOW)
            if size == 0 || (size < 0 && errno == ENOTSUP) { return [:] }
            guard size > 0, size <= 65536 else { throw Failure.metadata }
            var names = [CChar](repeating: 0, count: size)
            guard listxattr(url.path, &names, size, XATTR_NOFOLLOW) == size else { throw Failure.changed }
            var result: [String: Data] = [:]
            var budget = 256 * 1024
            for raw in names.split(separator: 0) {
                guard let name = String(bytes: raw.map({ UInt8(bitPattern: $0) }), encoding: .utf8),
                    name != "com.apple.ResourceFork", name != "com.apple.system.Security",
                    name != "com.apple.decmpfs",
                    result[name] == nil else { throw Failure.metadata }
                // macOS assigns provenance on creation. Replaying it onto a new file is unsupported.
                if name == "com.apple.provenance" { continue }
                let count = getxattr(url.path, name, nil, 0, 0, XATTR_NOFOLLOW)
                guard count >= 0, count <= budget else { throw Failure.metadata }
                var value = Data(count: count)
                let read = value.withUnsafeMutableBytes {
                    getxattr(url.path, name, $0.baseAddress, count, 0, XATTR_NOFOLLOW)
                }
                guard read == count else { throw Failure.changed }
                budget -= count
                result[name] = value
            }
            return result
        }

        func apply(to url: URL) throws {
            for (name, data) in attributes ?? [:] {
                let written = data.withUnsafeBytes {
                    setxattr(url.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW)
                }
                guard written == 0 else { throw Failure.metadata }
            }
            if let attributes, !attributes.isEmpty {
                let actual = try Self.readAttributes(url)
                guard attributes.allSatisfy({ actual[$0.key] == $0.value }) else { throw Failure.metadata }
            }
            if hidden == true {
                var path = url
                var values = URLResourceValues()
                values.isHidden = true
                try path.setResourceValues(values)
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions & 0o777, .modificationDate: modified, .creationDate: created],
                ofItemAtPath: url.path)
        }
    }

    struct Stamp: Equatable, Sendable {
        let flags: UInt32
        let device: dev_t
        let inode: ino_t
        let mode: mode_t
        let size: Int64
        let modification: Int
        let nanos: Int
        let change: Int
        let changeNanos: Int
        let birth: Int
        var directory: Bool { mode & S_IFMT == S_IFDIR }
        var metadata: Metadata {
            Metadata(
                permissions: Int(mode & 0o777),
                modified: Date(timeIntervalSince1970: Double(modification) + Double(nanos) / 1e9),
                created: Date(timeIntervalSince1970: Double(birth)), hidden: flags & UInt32(UF_HIDDEN) != 0)
        }

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw Failure.unavailable }
            let kind = info.st_mode & S_IFMT
            guard info.st_flags & UInt32(SF_DATALESS) == 0,
                kind == S_IFDIR || (kind == S_IFREG && info.st_nlink == 1)
            else { throw Failure.unsupported }
            if kind == S_IFREG {
                let fork = getxattr(url.path, "com.apple.ResourceFork", nil, 0, 0, XATTR_NOFOLLOW)
                guard fork == 0 || (fork < 0 && (errno == ENOATTR || errno == ENOTSUP)) else {
                    throw Failure.unsupported
                }
            }
            // Do not silently replace extended access controls with normal POSIX permissions.
            guard info.st_uid == geteuid(), info.st_mode & 0o7000 == 0,
                info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0
            else { throw Failure.metadata }
            if let acl = acl_get_link_np(url.path, ACL_TYPE_EXTENDED) {
                defer { acl_free(UnsafeMutableRawPointer(acl)) }
                var entry: acl_entry_t?
                guard acl_get_entry(acl, Int32(ACL_FIRST_ENTRY.rawValue), &entry) != 0, errno == EINVAL else {
                    throw Failure.metadata
                }
            } else if errno != ENOENT && errno != ENOTSUP {
                throw Failure.metadata
            }
            flags = info.st_flags
            device = info.st_dev
            inode = info.st_ino
            mode = info.st_mode
            size = info.st_size
            modification = info.st_mtimespec.tv_sec
            nanos = info.st_mtimespec.tv_nsec
            change = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
            birth = info.st_birthtimespec.tv_sec
        }
    }

    struct PartialRemovalError: Error, Sendable {
        let removedFilePaths: [String]
        let removedDirectoryPaths: [String]
        let survivingFileCount: Int
        let survivingDirectoryCount: Int
        let underlying: Error
    }

    struct Snapshot: Equatable, Sendable {
        let source: URL
        let root: Stamp
        let children: [String: Stamp]

        init(source: URL) throws {
            self.source = source
            let root = try Stamp(source)
            self.root = root
            var children: [String: Stamp] = [:]
            var stack: [(URL, String)] = root.directory ? [(source, "")] : []
            while let (directory, prefix) = stack.popLast() {
                try Task.checkCancellation()
                // Do not skip dotfiles, package contents or empty directories. Any unsupported
                // member aborts the whole operation before a source can be removed.
                for url in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    let stamp = try Stamp(url)
                    guard stamp.device == root.device else { throw Failure.unsupported }
                    let path = prefix + url.lastPathComponent
                    guard validRelativePath(path), children.updateValue(stamp, forKey: path) == nil else {
                        throw Failure.unsupported
                    }
                    if stamp.directory { stack.append((url, path + "/")) }
                }
            }
            self.children = children
        }

        func check() throws {
            guard try Snapshot(source: source) == self else { throw Failure.changed }
        }

        /// Never recursively delete the source. Only remove verified files followed by empty
        /// directories. New children cause rmdir to fail and retain the complete encrypted copy.
        func removeOriginal() throws {
            let totalFiles = root.directory ? children.values.filter { !$0.directory }.count : 1
            let totalDirectories = root.directory ? children.values.filter(\.directory).count + 1 : 0
            var removedFiles: [String] = []
            var removedDirectories: [String] = []
            do {
                try check()
                if !root.directory {
                    try unlinkFile(source, stamp: root)
                    return
                }
                let filePaths = children.filter { !$0.value.directory }.keys.sorted()
                for path in filePaths {
                    guard let stamp = children[path] else { throw Failure.changed }
                    let target = source.appending(path: path)
                    try unlinkFile(target, stamp: stamp)
                    removedFiles.append(target.path)
                }
                let folders = children.filter { $0.value.directory }.keys.sorted { $0.utf8.count > $1.utf8.count }
                for path in folders {
                    guard let stamp = children[path] else { throw Failure.changed }
                    let target = source.appending(path: path)
                    try removeDirectory(target, stamp: stamp)
                    removedDirectories.append(target.path)
                }
                try removeDirectory(source, stamp: root)
                removedDirectories.append(source.path)
            } catch {
                if root.directory {
                    throw PartialRemovalError(
                        removedFilePaths: removedFiles,
                        removedDirectoryPaths: removedDirectories,
                        survivingFileCount: max(0, totalFiles - removedFiles.count),
                        survivingDirectoryCount: max(0, totalDirectories - removedDirectories.count),
                        underlying: error)
                }
                throw error
            }
        }

        private func unlinkFile(_ url: URL, stamp: Stamp) throws {
            guard try Stamp(url) == stamp else { throw Failure.changed }
            guard Darwin.unlink(url.path) == 0 else { throw mapPOSIX(errno) }
        }

        private func removeDirectory(_ url: URL, stamp: Stamp) throws {
            let now = try Stamp(url)
            guard now.directory, now.device == stamp.device, now.inode == stamp.inode else { throw Failure.changed }
            guard Darwin.rmdir(url.path) == 0 else { throw mapPOSIX(errno) }
        }
    }

    struct Prepared: Sendable {
        let snapshot: Snapshot
        let item: Item
        let writes: [URL]

        func discardUncommitted() {
            for file in writes { try? FileManager.default.removeItem(at: file) }
        }
    }

    static func prepare(
        source: URL, blobs: URL, key: SymmetricKey, kind: PrivateVaultService.VaultKind,
        batchFolder: String?, legacy: Item? = nil
    ) throws -> Prepared {
        let snapshot = try Snapshot(source: source)
        var writes: [URL] = []
        var completed = false
        defer {
            if !completed {
                for file in writes { try? FileManager.default.removeItem(at: file) }
            }
        }
        func encrypt(_ url: URL, stamp: Stamp, relativePath: String) throws -> Entry {
            try Task.checkCancellation()
            guard try Stamp(url) == stamp else { throw Failure.changed }
            let id = UUID().uuidString
            let blob = blobs.appending(path: id)
            let check = try PrivateVaultCrypto.encryptFile(from: url, to: blob, using: key)
            writes.append(blob)
            guard check.byteSize == stamp.size, try Stamp(url) == stamp else { throw Failure.changed }
            try PrivateVaultCrypto.verifyEncryptedFile(at: blob, using: key, expected: check)
            return Entry(
                id: UUID().uuidString, relativePath: relativePath, blobID: id,
                byteSize: check.byteSize, sha256Hex: check.sha256Hex)
        }

        var entries: [Entry] = []
        var directories: [String] = []
        var file: Entry?
        var metadataBudget = 8 * 1024 * 1024
        func capture(_ url: URL, stamp: Stamp) throws -> Metadata {
            var record = stamp.metadata
            let attributes = try Metadata.readAttributes(url)
            for (name, value) in attributes { metadataBudget -= name.utf8.count + value.count }
            guard metadataBudget >= 0 else { throw Failure.metadata }
            record.attributes = attributes.isEmpty ? nil : attributes
            return record
        }
        var rootMetadata = try capture(source, stamp: snapshot.root)
        if legacy == nil {
            let parent = source.deletingLastPathComponent()
            var info = stat()
            guard lstat(parent.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Failure.parent }
            rootMetadata.parentInode = info.st_ino
            rootMetadata.volume = try parent.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        }
        var metadata = ["": rootMetadata]
        if snapshot.root.directory {
            for (path, stamp) in snapshot.children.sorted(by: { $0.key < $1.key }) {
                metadata[path] = try capture(source.appending(path: path), stamp: stamp)
                if stamp.directory {
                    directories.append(path)
                } else {
                    entries.append(try encrypt(source.appending(path: path), stamp: stamp, relativePath: path))
                }
            }
        } else {
            file = try encrypt(source, stamp: snapshot.root, relativePath: source.lastPathComponent)
        }
        try snapshot.check()
        let item = Item(
            id: legacy?.id ?? UUID().uuidString,
            originalName: legacy?.originalName ?? source.lastPathComponent,
            storedFileName: file?.blobID ?? "",
            originalParentPath: legacy?.originalParentPath ?? source.deletingLastPathComponent().path,
            byteSize: file?.byteSize ?? entries.reduce(0) { $0 + $1.byteSize },
            addedAt: legacy?.addedAt ?? Date(), isDirectory: snapshot.root.directory,
            childCount: entries.count, vaultKind: kind, isEncrypted: true,
            sha256Hex: file?.sha256Hex, entries: entries,
            directoryPaths: directories, batchFolder: batchFolder, metadata: metadata)
        try synchronizeDirectory(blobs)
        completed = true
        return Prepared(snapshot: snapshot, item: item, writes: writes)
    }

    private static func resolveRestoreParent(item: Item, destinationParent: URL?) -> URL {
        (destinationParent ?? URL(filePath: item.originalParentPath, directoryHint: .isDirectory))
            .standardizedFileURL
    }

    private static func checkParent(
        _ parent: URL, item: Item, vault: URL? = nil,
        expectedInode: ino_t? = nil, expectedVolume: String? = nil,
        allowUnverifiedParent: Bool = false, isExplicitDestination: Bool = false
    ) throws {
        var info = stat()
        guard lstat(parent.path, &info) == 0 else {
            if errno == ENOENT { throw Failure.parent }
            throw mapPOSIX(errno)
        }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw Failure.parent }
        if let vault, contains(vault, parent) { throw Failure.unsupported }
        if isExplicitDestination {
            if let expectedInode, expectedInode != info.st_ino { throw Failure.parent }
            if let expectedVolume,
                try parent.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString != expectedVolume {
                throw Failure.parent
            }
            return
        }
        if let inode = item.metadata[""]?.parentInode {
            guard inode == info.st_ino else { throw Failure.parent }
        } else if !allowUnverifiedParent {
            throw Failure.unverifiedParent
        }
        if let volume = item.metadata[""]?.volume {
            guard try parent.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString == volume else {
                throw Failure.parent
            }
        }
    }

    /// A receipt is written before the first plaintext byte. Keep the scratch directory
    /// locked until publication or cleanup so a second instance cannot reap a live restore.
    struct RestoreReceipt: Codable, Sendable {
        let path: String
        let device: dev_t
        let inode: ino_t
        let birth: Int
        let nanos: Int

        static let prefix = ".restore-receipt-"

        init(directory: URL, descriptor: Int32) throws {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_uid == geteuid(),
                info.st_mode & 0o777 == 0o700 else { throw Failure.unavailable }
            path = directory.path
            device = info.st_dev
            inode = info.st_ino
            birth = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
        }

        func matches() -> Bool {
            var info = stat()
            return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFDIR
                && info.st_uid == geteuid() && info.st_mode & 0o777 == 0o700
                && info.st_dev == device && info.st_ino == inode
                && info.st_birthtimespec.tv_sec == birth && info.st_birthtimespec.tv_nsec == nanos
        }

        private static func makeDirectoriesWritable(under root: URL) {
            var stack: [URL] = [root]
            let uid = geteuid()
            while let current = stack.popLast() {
                var info = stat()
                guard lstat(current.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == uid
                else { continue }
                if info.st_mode & 0o700 != 0o700 {
                    _ = Darwin.chmod(current.path, (info.st_mode & 0o777) | 0o700)
                }
                if let children = try? FileManager.default.contentsOfDirectory(
                    at: current, includingPropertiesForKeys: nil)
                {
                    stack.append(contentsOf: children)
                }
            }
        }

        func clean(record: URL) throws {
            guard matches() else { throw Failure.changed }
            let fm = FileManager.default
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            let entries = try fm.contentsOfDirectory(atPath: path)
            guard entries.allSatisfy({ $0 == "item" }) else { throw Failure.changed }
            if !entries.isEmpty {
                let stagedItem = folder.appending(path: "item")
                do {
                    try fm.removeItem(at: stagedItem)
                } catch {
                    // Restored directories may already carry read-only permissions (e.g. 0o500).
                    // Relax owned staging directories only, without following symlinks, then retry once.
                    Self.makeDirectoriesWritable(under: stagedItem)
                    try fm.removeItem(at: stagedItem)
                }
            }
            guard Darwin.rmdir(path) == 0 else { throw mapPOSIX(errno) }
            try fm.removeItem(at: record)
        }
    }

    /// The only records considered are authenticated by the unlocked vault and bound
    /// to their exact filename. Never sweep a user's directory by name or prefix.
    static func recoverRestores(vault: URL, key: SymmetricKey) -> Bool {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: vault.path) else { return false }
        var complete = true
        for name in names where name.hasPrefix(RestoreReceipt.prefix) {
            let record = vault.appending(path: name)
            do {
                let id = String(name.dropFirst(RestoreReceipt.prefix.count))
                guard UUID(uuidString: id) != nil else { throw Failure.catalog }
                let sealed = try Data(contentsOf: record)
                let data = try PrivateVaultCrypto.openData(sealed, using: key, aad: Data(name.utf8))
                let receipt = try JSONDecoder().decode(RestoreReceipt.self, from: data)
                let folder = URL(filePath: receipt.path, directoryHint: .isDirectory)
                guard folder.lastPathComponent == ".ifinder-restore-" + id, receipt.matches() else {
                    throw Failure.changed
                }
                let fd = Darwin.open(receipt.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard fd >= 0 else { throw Failure.unavailable }
                defer { Darwin.close(fd) }
                if flock(fd, LOCK_EX | LOCK_NB) != 0 {
                    if errno == EWOULDBLOCK { continue }
                    throw Failure.unavailable
                }
                try receipt.clean(record: record)
            } catch { complete = false }
        }
        return complete
    }

    final class RestoreStage: Sendable {
        let receipt: RestoreReceipt
        let record: URL
        let descriptor: Int32
        let parentInode: ino_t
        let parentVolume: String?
        private let lifecycle = OSAllocatedUnfairLock(initialState: (cleaned: false, closed: false))
        var folder: URL { URL(filePath: receipt.path, directoryHint: .isDirectory) }

        init(parent: URL, vault: URL, key: SymmetricKey) throws {
            let parentURL = parent.standardizedFileURL
            var parentInfo = stat()
            guard lstat(parentURL.path, &parentInfo) == 0 else {
                if errno == ENOENT { throw Failure.parent }
                throw mapPOSIX(errno)
            }
            guard parentInfo.st_mode & S_IFMT == S_IFDIR else { throw Failure.parent }
            let parentVolume = try? parentURL.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            let id = UUID().uuidString
            let name = RestoreReceipt.prefix + id
            let record = vault.appending(path: name)
            let staging = parentURL.appending(path: ".ifinder-restore-" + id, directoryHint: .isDirectory)
            guard Darwin.mkdir(staging.path, 0o700) == 0 else { throw mapPOSIX(errno) }
            let fd = Darwin.open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            let openErr = errno
            var created = false
            var writer: FileHandle?
            do {
                guard fd >= 0 else { throw mapPOSIX(openErr) }
                guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw mapPOSIX(errno) }
                let receipt = try RestoreReceipt(directory: staging, descriptor: fd)
                let sealed = try PrivateVaultCrypto.sealData(
                    JSONEncoder().encode(receipt), using: key, aad: Data(name.utf8))
                let handle = try PrivateVaultCrypto.exclusiveWriter(at: record)
                writer = handle
                created = true
                try handle.write(contentsOf: sealed)
                try handle.synchronize()
                try handle.close()
                writer = nil
                // Ensure an interrupted plaintext stage has a durable recovery record.
                try PrivateVaultStorage.synchronizeDirectory(vault)
                self.receipt = receipt
                self.record = record
                self.descriptor = fd
                self.parentInode = parentInfo.st_ino
                self.parentVolume = parentVolume
            } catch {
                if let writer { try? writer.close() }
                if fd >= 0 { Darwin.close(fd) }
                _ = Darwin.rmdir(staging.path)
                if created { try? FileManager.default.removeItem(at: record) }
                throw error
            }
        }

        func cleanup() throws {
            let alreadyCleaned = lifecycle.withLock { $0.cleaned }
            if alreadyCleaned { return }
            try receipt.clean(record: record)
            let shouldClose = lifecycle.withLock { state -> Bool in
                state.cleaned = true
                if state.closed { return false }
                state.closed = true
                return true
            }
            if shouldClose { Darwin.close(descriptor) }
        }

        deinit {
            let state = lifecycle.withLock { current -> (cleaned: Bool, closed: Bool) in
                let snapshot = current
                current.closed = true
                return snapshot
            }
            if !state.cleaned { try? receipt.clean(record: record) }
            if !state.closed { Darwin.close(descriptor) }
        }
    }

    /// Stage on the destination volume, then publish in a single exclusive rename. Never
    /// merge with an existing folder or replace a file, even if it appeared during decryption.
    static func stageRestore(
        item: Item, vault: URL, blobs: URL, key: SymmetricKey,
        destinationParent: URL? = nil, allowUnverifiedParent: Bool = false, forSharing: Bool = false
    ) throws -> RestoreStage {
        let fm = FileManager.default
        let isExplicitDestination = destinationParent != nil
        if let destinationParent {
            guard destinationParent.isFileURL, destinationParent.host?.isEmpty != false else {
                throw Failure.unsupported
            }
        }
        let parent = resolveRestoreParent(item: item, destinationParent: destinationParent)
        guard item.isEncrypted, parent.path.hasPrefix("/"),
            validComponent(item.originalName), !contains(vault, parent)
        else { throw isExplicitDestination ? Failure.unsupported : Failure.catalog }
        try checkParent(
            parent, item: item, vault: vault,
            allowUnverifiedParent: allowUnverifiedParent,
            isExplicitDestination: isExplicitDestination)
        let stage = try RestoreStage(parent: parent, vault: vault, key: key)
        let staging = stage.folder.appending(path: "item")
        let file: URL
        if forSharing {
            // The recovery receipt owns exactly "item". Keep even a named share inside
            // that subtree so interrupted shares use the same authenticated cleanup.
            try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            file = staging.appending(path: item.originalName, directoryHint: item.isDirectory ? .isDirectory : .notDirectory)
        } else {
            file = staging
        }

        func decrypt(_ id: String, into dest: URL, bytes: Int64, digest: String?) throws {
            try Task.checkCancellation()
            guard validComponent(id) else { throw Failure.catalog }
            let result = try PrivateVaultCrypto.decryptFile(from: blobs.appending(path: id), to: dest, using: key)
            guard result.byteSize == bytes, let digest, result.sha256Hex == digest else {
                throw PrivateVaultCrypto.CryptoError.verificationFailed
            }
        }

        if item.isDirectory {
            try fm.createDirectory(at: file, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            for path in item.directoryPaths {
                guard validRelativePath(path) else { throw Failure.catalog }
                try fm.createDirectory(at: file.appending(path: path), withIntermediateDirectories: true)
            }
            for child in item.entries {
                guard validRelativePath(child.relativePath) else { throw Failure.catalog }
                let destination = file.appending(path: child.relativePath)
                try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try decrypt(child.blobID, into: destination, bytes: child.byteSize, digest: child.sha256Hex)
            }
        } else {
            try decrypt(item.storedFileName, into: file, bytes: item.byteSize, digest: item.sha256Hex)
        }
        for (path, attributes) in item.metadata.sorted(by: { $0.key.utf8.count > $1.key.utf8.count }) {
            guard path.isEmpty || validRelativePath(path) else { throw Failure.catalog }
            let destination = path.isEmpty ? file : file.appending(path: path)
            try attributes.apply(to: destination)
        }
        if item.isDirectory {
            for path in item.directoryPaths.sorted(by: { $0.utf8.count > $1.utf8.count }) {
                try Task.checkCancellation()
                try synchronizeDirectory(file.appending(path: path))
            }
            try synchronizeDirectory(file)
        }
        try Task.checkCancellation()
        return stage
    }

    static func publishRestore(
        _ stage: RestoreStage, item: Item, vault: URL? = nil,
        destinationParent: URL? = nil, allowUnverifiedParent: Bool = false
    ) throws -> URL {
        let isExplicitDestination = destinationParent != nil
        let parent = resolveRestoreParent(item: item, destinationParent: destinationParent)
        try checkParent(
            parent, item: item, vault: vault,
            expectedInode: stage.parentInode, expectedVolume: stage.parentVolume,
            allowUnverifiedParent: allowUnverifiedParent,
            isExplicitDestination: isExplicitDestination)
        guard stage.receipt.matches(), stage.folder.deletingLastPathComponent().path == parent.path else {
            throw Failure.changed
        }
        let file = stage.folder.appending(path: "item")
        let name = item.originalName as NSString
        let ext = item.isDirectory || name.pathExtension.isEmpty ? "" : "." + name.pathExtension
        let stem = ext.isEmpty ? item.originalName : name.deletingPathExtension
        for attempt in 0..<10_000 {
            try Task.checkCancellation()
            let suffix = attempt < 2 ? " (restored)" : " (restored \(attempt))"
            var prefix = stem
            while !prefix.isEmpty && (prefix + suffix + ext).utf8.count > 255 { prefix.removeLast() }
            let restored = prefix.isEmpty ? "Restored " + UUID().uuidString : prefix + suffix + ext
            let destination = parent.appending(path: attempt == 0 ? item.originalName : restored)
            if renamex_np(file.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            if errno != EEXIST && errno != ENOTEMPTY { throw mapPOSIX(errno) }
        }
        throw Failure.occupied
    }
}
