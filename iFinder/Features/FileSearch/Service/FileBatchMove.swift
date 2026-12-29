import Darwin
import FileIndexing
import Foundation

/// Capture identity before opening a panel, then recheck it at the actual operation.
struct FileBatchSource: Sendable {
    struct Identity: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let type: mode_t
        let birth: Int
        let nanos: Int
        let changed: Int
        let changeNanos: Int

        init(_ info: stat) {
            device = info.st_dev
            inode = info.st_ino
            type = info.st_mode & S_IFMT
            birth = info.st_birthtimespec.tv_sec
            nanos = info.st_birthtimespec.tv_nsec
            changed = info.st_ctimespec.tv_sec
            changeNanos = info.st_ctimespec.tv_nsec
        }

        func sameDirectory(_ other: Self) -> Bool {
            type == S_IFDIR && other.type == S_IFDIR && device == other.device && inode == other.inode
                && birth == other.birth && nanos == other.nanos
        }
    }

    let url: URL
    let identity: Identity

    init?(_ result: FileSearchResult, policy: FileSearchPolicy, protectedRoot: URL) {
        let url = result.url
        let resolved = url.resolvingSymlinksInPath()
        var info = stat()
        guard url.isFileURL, url.host?.isEmpty != false, url.path != "/",
            PrivateVaultStorage.validComponent(url.lastPathComponent),
            policy.allowsHistory(at: result.id), !FileSearchPolicy.isInternalStorage(resolved.path),
            !PrivateVaultStorage.contains(protectedRoot, resolved),
            !PrivateVaultStorage.contains(resolved, protectedRoot),
            lstat(url.path, &info) == 0,
            info.st_mode & S_IFMT == (result.isDirectory ? S_IFDIR : S_IFREG),
            info.st_flags & UInt32(SF_DATALESS) == 0 else { return nil }
        self.url = url
        self.identity = Identity(info)
    }

    var isCurrent: Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && Identity(info) == identity
    }

    func overlaps(_ others: [Self]) -> Bool {
        others.contains { other in
            guard other.url != url else { return false }
            return (identity.type == S_IFDIR && PrivateVaultStorage.contains(url, other.url))
                || (other.identity.type == S_IFDIR && PrivateVaultStorage.contains(other.url, url))
        }
    }

    struct Destination: Sendable {
        let url: URL
        let identity: Identity

        init?(_ url: URL, protectedRoot: URL) {
            var info = stat()
            guard url.isFileURL, url.host?.isEmpty != false,
                !FileSearchPolicy.isInternalStorage(url.resolvingSymlinksInPath().path),
                !PrivateVaultStorage.contains(protectedRoot, url),
                lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
            self.url = url
            self.identity = Identity(info)
        }
    }

    /// Never fall back to copy-and-delete across volumes. Exclusive rename leaves the
    /// original in place on collision, a changed parent, a directory cycle or EXDEV.
    func move(to destination: Destination) -> Bool {
        guard !Task.isCancelled, !PrivateVaultStorage.contains(url, destination.url) else { return false }
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
        let sourceFD = Darwin.open(url.deletingLastPathComponent().path, flags)
        guard sourceFD >= 0 else { return false }
        defer { Darwin.close(sourceFD) }
        let destinationFD = Darwin.open(destination.url.path, flags)
        guard destinationFD >= 0 else { return false }
        defer { Darwin.close(destinationFD) }
        let name = url.lastPathComponent
        var info = stat()
        guard fstat(destinationFD, &info) == 0, destination.identity.sameDirectory(Identity(info)),
            fstatat(sourceFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
            Identity(info) == identity, !Task.isCancelled else { return false }
        return renameatx_np(sourceFD, name, destinationFD, name, UInt32(RENAME_EXCL)) == 0
    }
}
