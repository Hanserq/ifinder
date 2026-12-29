import AppKit
import Darwin
import FileIndexing
import Foundation
import Testing

@testable import iFinder

extension FileSearchSuite {
    @Suite("File Batch & Vault Wire")
    struct FileBatchAndVaultWireTests {
        private func makePolicy(root: URL, includesHiddenFiles: Bool = false) -> FileSearchPolicy {
            FileSearchPolicy(
                scopes: [root.path],
                ignorePatterns: ["ignored_dir"],
                includesHiddenFiles: includesHiddenFiles,
                homeDirectory: root)
        }

        private func makeKeyEvent(
            keyCode: UInt16,
            characters: String,
            charactersIgnoringModifiers: String,
            modifiers: NSEvent.ModifierFlags,
            isARepeat: Bool = false
        ) throws -> NSEvent {
            try #require(
                NSEvent.keyEvent(
                    with: .keyDown,
                    location: .zero,
                    modifierFlags: modifiers,
                    timestamp: 0,
                    windowNumber: 0,
                    context: nil,
                    characters: characters,
                    charactersIgnoringModifiers: charactersIgnoringModifiers,
                    isARepeat: isARepeat,
                    keyCode: keyCode))
        }

        // MARK: - FileBatchSource

        @Test func sourceRejectsInvalidURLsInternalPathsProtectedRootsAndSymlinks() throws {
            let scratch = try ScratchDirectory("batch-source-reject")
            let root = scratch.url.resolvingSymlinksInPath()
            let vault = root.appending(path: "ProtectedVault", directoryHint: .isDirectory)
            let insideVault = vault.appending(path: "secret.txt")
            let internalDir = root.appending(path: "PrivateVault", directoryHint: .isDirectory)
            let internalFile = internalDir.appending(path: "meta.json")
            let restoreDir = root.appending(path: ".ifinder-restore-1234", directoryHint: .isDirectory)
            let restoreFile = restoreDir.appending(path: "staged.txt")
            let contentIndexDir = root.appending(path: "ContentIndex", directoryHint: .isDirectory)
            let contentIndexFile = contentIndexDir.appending(path: "db.sqlite")
            let regularFile = root.appending(path: "ok.txt")
            let symlinkFile = root.appending(path: "link.txt")
            let symlinkToVault = root.appending(path: "link-to-vault.txt")
            let datalessFile = root.appending(path: "dataless.txt")
            let hiddenFile = root.appending(path: ".hidden")

            let fm = FileManager.default
            for dir in [vault, internalDir, restoreDir, contentIndexDir] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            for file in [insideVault, internalFile, restoreFile, contentIndexFile, regularFile, datalessFile, hiddenFile] {
                try Data("payload".utf8).write(to: file)
            }
            try fm.createSymbolicLink(at: symlinkFile, withDestinationURL: regularFile)
            try fm.createSymbolicLink(at: symlinkToVault, withDestinationURL: insideVault)

            let policy = makePolicy(root: root)

            // Valid regular file succeeds.
            let validResult = FileSearchResult(url: regularFile, isDirectory: false, homeDirectory: root)
            let validSource = try #require(FileBatchSource(validResult, policy: policy, protectedRoot: vault))
            #expect(validSource.isCurrent)

            // Type mismatch (file vs directory) fails.
            let wrongKind = FileSearchResult(url: regularFile, isDirectory: true, homeDirectory: root)
            #expect(FileBatchSource(wrongKind, policy: policy, protectedRoot: vault) == nil)

            // Non-file URL, host-bearing file URL, and root URL fail.
            let webURL = try #require(URL(string: "https://example.com/file.txt"))
            #expect(
                FileBatchSource(
                    FileSearchResult(url: webURL, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault) == nil)
            let remoteFileURL = try #require(URL(string: "file://other-host/tmp/file.txt"))
            #expect(
                FileBatchSource(
                    FileSearchResult(url: remoteFileURL, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault) == nil)
            #expect(
                FileBatchSource(
                    FileSearchResult(url: URL(filePath: "/"), isDirectory: true, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault) == nil)

            // Internal storage, hidden files, protected root, and ancestor of protected root fail.
            let rejected: [(URL, Bool)] = [
                (insideVault, false),
                (vault, true),
                (root, true),
                (internalFile, false),
                (restoreFile, false),
                (contentIndexFile, false),
                (symlinkFile, false),
                (symlinkToVault, false),
                (hiddenFile, false)
            ]
            for (url, isDir) in rejected {
                let result = FileSearchResult(url: url, isDirectory: isDir, homeDirectory: root)
                #expect(
                    FileBatchSource(result, policy: policy, protectedRoot: vault) == nil,
                    "Expected rejection for \(url.path)")
            }

            // `chflags(..., SF_DATALESS)` may be ignored by APFS even when returning 0; verify only if the flag sticks.
            if chflags(datalessFile.path, UInt32(SF_DATALESS)) == 0 {
                defer { chflags(datalessFile.path, 0) }
                var info = stat()
                if lstat(datalessFile.path, &info) == 0, info.st_flags & UInt32(SF_DATALESS) != 0 {
                    let datalessResult = FileSearchResult(url: datalessFile, isDirectory: false, homeDirectory: root)
                    #expect(FileBatchSource(datalessResult, policy: policy, protectedRoot: vault) == nil)
                }
            }
        }

        @Test func sourceOverlapsDetectsParentChildWithoutPrefixFalsePositives() throws {
            let scratch = try ScratchDirectory("batch-source-overlap")
            let root = scratch.url.resolvingSymlinksInPath()
            let vault = root.appending(path: "Vault", directoryHint: .isDirectory)
            let dirA = root.appending(path: "alpha", directoryHint: .isDirectory)
            let dirAB = root.appending(path: "alpha2", directoryHint: .isDirectory)
            let child = dirA.appending(path: "nested.txt")
            let sibling = dirAB.appending(path: "other.txt")
            let fm = FileManager.default
            try fm.createDirectory(at: dirA, withIntermediateDirectories: true)
            try fm.createDirectory(at: dirAB, withIntermediateDirectories: true)
            try Data("a".utf8).write(to: child)
            try Data("b".utf8).write(to: sibling)
            let policy = makePolicy(root: root)

            let srcDir = try #require(
                FileBatchSource(
                    FileSearchResult(url: dirA, isDirectory: true, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            let srcChild = try #require(
                FileBatchSource(
                    FileSearchResult(url: child, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            let srcDir2 = try #require(
                FileBatchSource(
                    FileSearchResult(url: dirAB, isDirectory: true, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            let srcSibling = try #require(
                FileBatchSource(
                    FileSearchResult(url: sibling, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))

            #expect(srcDir.overlaps([srcChild]))
            #expect(srcChild.overlaps([srcDir]))
            #expect(!srcDir.overlaps([srcDir]))
            #expect(!srcDir.overlaps([srcDir2]))
            #expect(!srcDir.overlaps([srcSibling]))
            #expect(!srcChild.overlaps([srcSibling]))
        }

        @Test func sourceMoveEnforcesExclusiveRenameCycleGuardIdentityAndEXDEVMapping() async throws {
            let scratch = try ScratchDirectory("batch-source-move")
            let root = scratch.url.resolvingSymlinksInPath()
            let vault = root.appending(path: "Vault", directoryHint: .isDirectory)
            let sourceDir = root.appending(path: "src", directoryHint: .isDirectory)
            let subDir = sourceDir.appending(path: "sub", directoryHint: .isDirectory)
            let destDir = root.appending(path: "dest", directoryHint: .isDirectory)
            let symlinkDest = root.appending(path: "dest-link", directoryHint: .isDirectory)
            let internalDest = root.appending(path: "PrivateVault", directoryHint: .isDirectory)
            let fm = FileManager.default
            for dir in [vault, subDir, destDir, internalDest] {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try fm.createSymbolicLink(at: symlinkDest, withDestinationURL: destDir)

            let policy = makePolicy(root: root)

            // Destination validation rejects symlinks, internal paths, protected root, and regular files.
            #expect(FileBatchSource.Destination(symlinkDest, protectedRoot: vault) == nil)
            #expect(FileBatchSource.Destination(internalDest, protectedRoot: vault) == nil)
            #expect(FileBatchSource.Destination(vault.appending(path: "sub"), protectedRoot: vault) == nil)
            let destination = try #require(FileBatchSource.Destination(destDir, protectedRoot: vault))

            // Directory cycle: moving `src` into `src/sub` must refuse.
            let dirSource = try #require(
                FileBatchSource(
                    FileSearchResult(url: sourceDir, isDirectory: true, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            let cycleDest = try #require(FileBatchSource.Destination(subDir, protectedRoot: vault))
            #expect(!dirSource.move(to: cycleDest))
            #expect(fm.fileExists(atPath: sourceDir.path))

            // Collision: RENAME_EXCL leaves both original and destination untouched.
            let colliding = sourceDir.appending(path: "report.txt")
            let existing = destDir.appending(path: "report.txt")
            try Data("origin".utf8).write(to: colliding)
            try Data("existing".utf8).write(to: existing)
            let collidingSource = try #require(
                FileBatchSource(
                    FileSearchResult(url: colliding, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            #expect(!collidingSource.move(to: destination))
            #expect(try Data(contentsOf: colliding) == Data("origin".utf8))
            #expect(try Data(contentsOf: existing) == Data("existing".utf8))

            // Identity check: replacing source with a symlink before move fails without moving the link.
            let swapped = sourceDir.appending(path: "swap.txt")
            let replacement = sourceDir.appending(path: "target.txt")
            try Data("before".utf8).write(to: swapped)
            try Data("after".utf8).write(to: replacement)
            let swappedSource = try #require(
                FileBatchSource(
                    FileSearchResult(url: swapped, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            try fm.removeItem(at: swapped)
            try fm.createSymbolicLink(at: swapped, withDestinationURL: replacement)
            #expect(!swappedSource.isCurrent)
            #expect(!swappedSource.move(to: destination))
            #expect(!fm.fileExists(atPath: destDir.appending(path: "swap.txt").path))

            // Replaced destination directory fails `sameDirectory` check.
            let replaceableDest = root.appending(path: "replaceable", directoryHint: .isDirectory)
            try fm.createDirectory(at: replaceableDest, withIntermediateDirectories: true)
            let capturedDest = try #require(FileBatchSource.Destination(replaceableDest, protectedRoot: vault))
            try fm.removeItem(at: replaceableDest)
            try fm.createDirectory(at: replaceableDest, withIntermediateDirectories: true)
            #expect(!collidingSource.move(to: capturedDest))
            #expect(fm.fileExists(atPath: colliding.path))

            // Normal move succeeds cleanly.
            let movable = sourceDir.appending(path: "clean.txt")
            try Data("clean".utf8).write(to: movable)
            let movableSource = try #require(
                FileBatchSource(
                    FileSearchResult(url: movable, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            #expect(movableSource.move(to: destination))
            #expect(!fm.fileExists(atPath: movable.path))
            #expect(try Data(contentsOf: destDir.appending(path: "clean.txt")) == Data("clean".utf8))

            // Cancelled task skips the rename entirely.
            let cancelledFile = sourceDir.appending(path: "cancel.txt")
            try Data("stay".utf8).write(to: cancelledFile)
            let cancelledSource = try #require(
                FileBatchSource(
                    FileSearchResult(url: cancelledFile, isDirectory: false, homeDirectory: root),
                    policy: policy,
                    protectedRoot: vault))
            let moveTask = Task { () -> Bool in
                withUnsafeCurrentTask { $0?.cancel() }
                return cancelledSource.move(to: destination)
            }
            #expect(!(await moveTask.value))
            #expect(fm.fileExists(atPath: cancelledFile.path))

            // Note: `FileBatchSource.move(to:)` calls `renameatx_np` directly without an injectable seam,
            // so cross-volume EXDEV cannot be simulated in a single-volume scratch dir without touching
            // external mounts; verify our POSIX error mapping contract explicitly.
            #expect(PrivateVaultStorage.mapPOSIX(EXDEV) is PrivateVaultStorage.Failure)
            #expect(PrivateVaultStorage.errorMessage(for: POSIXError(.EXDEV)).contains("same volume"))
        }

        // MARK: - FileBatchSelection

        @MainActor
        @Test func selectionHandlesKeysRangeRetainAndIdempotentCancel() async throws {
            let choices = ["a", "b", "c", "d", "e"]
            let selection = FileBatchSelection<String>()

            // Escape does nothing before selection mode is active.
            let esc = try makeKeyEvent(
                keyCode: 53, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", modifiers: [])
            #expect(!selection.handleKey(esc, focused: "a", choices: choices, browsing: true))

            // French AZERTY Cmd+Q (`keyCode == 0`, `chars == "q"`) must NOT trigger Select All.
            let azertyCmdQ = try makeKeyEvent(
                keyCode: 0, characters: "q", charactersIgnoringModifiers: "q", modifiers: [.command])
            #expect(!selection.handleKey(azertyCmdQ, focused: "a", choices: choices, browsing: true))
            #expect(!selection.enabled)
            #expect(selection.checked.isEmpty)

            // Cmd+Shift+A must NOT trigger Select All.
            let cmdShiftA = try makeKeyEvent(
                keyCode: 0, characters: "A", charactersIgnoringModifiers: "a", modifiers: [.command, .shift])
            #expect(!selection.handleKey(cmdShiftA, focused: "a", choices: choices, browsing: true))
            #expect(selection.checked.isEmpty)

            // Cmd+A while not browsing is ignored.
            let usCmdA = try makeKeyEvent(
                keyCode: 0, characters: "a", charactersIgnoringModifiers: "a", modifiers: [.command])
            #expect(!selection.handleKey(usCmdA, focused: "a", choices: choices, browsing: false))
            #expect(selection.checked.isEmpty)

            // US QWERTY Cmd+A selects all.
            #expect(selection.handleKey(usCmdA, focused: "a", choices: choices, browsing: true))
            #expect(selection.enabled)
            #expect(selection.checked == Set(choices))

            // Escape cancels once enabled and clears selection.
            #expect(selection.handleKey(esc, focused: "a", choices: choices, browsing: true))
            #expect(!selection.enabled)
            #expect(selection.checked.isEmpty)

            // AZERTY Cmd+A (`keyCode == 12`, `chars == "a"`) also selects all.
            let azertyCmdA = try makeKeyEvent(
                keyCode: 12, characters: "a", charactersIgnoringModifiers: "a", modifiers: [.command])
            #expect(selection.handleKey(azertyCmdA, focused: "a", choices: choices, browsing: true))
            #expect(selection.checked == Set(choices))
            selection.cancel()

            // Shift+Space enters selection mode and toggles focused item; key repeat is consumed without toggling off.
            let shiftSpace = try makeKeyEvent(
                keyCode: 49, characters: " ", charactersIgnoringModifiers: " ", modifiers: [.shift])
            #expect(selection.handleKey(shiftSpace, focused: "b", choices: choices, browsing: true))
            #expect(selection.enabled)
            #expect(selection.checked == ["b"])

            let shiftSpaceRepeat = try makeKeyEvent(
                keyCode: 49, characters: " ", charactersIgnoringModifiers: " ",
                modifiers: [.shift], isARepeat: true)
            #expect(selection.handleKey(shiftSpaceRepeat, focused: "b", choices: choices, browsing: true))
            #expect(selection.checked == ["b"])

            // Shift-range extends forward from anchor "b" to "d", then backward to "a".
            selection.toggle("d", among: choices, range: true)
            #expect(selection.checked == ["b", "c", "d"])
            selection.toggle("a", among: choices, range: true)
            #expect(selection.checked == ["a", "b", "c", "d"])

            // `retain` drops removed IDs and clears the anchor when it disappears.
            selection.cancel()
            selection.toggle("a", among: choices)
            selection.toggle("b", among: choices)
            selection.retain(["a", "c", "d", "e"])
            #expect(selection.checked == ["a"])
            // Because anchor "b" was dropped, Shift-range toggles only "e" instead of filling "c" and "d".
            selection.toggle("e", among: ["a", "c", "d", "e"], range: true)
            #expect(selection.checked == ["a", "e"])

            // `finish` keeps failed items checked and disables only when all complete.
            selection.toggle("c", among: ["a", "c", "d", "e"])
            selection.finish(["a", "c"], total: 3)
            #expect(selection.enabled)
            #expect(selection.checked == ["e"])
            #expect(selection.summary != nil)
            selection.finish(["e"], total: 1)
            #expect(!selection.enabled)
            #expect(selection.checked.isEmpty)

            // `cancel()` cancels an active task cleanly and is safe to call repeatedly.
            selection.selectAll(["x", "y"])
            var started = false
            var cancelled = false
            selection.run {
                started = true
                do {
                    try await Task.sleep(for: .seconds(5))
                } catch {
                    cancelled = Task.isCancelled
                }
            }
            #expect(selection.busy)
            for _ in 0..<200 where !started {
                await Task.yield()
            }
            #expect(started)
            selection.cancel()
            selection.cancel()
            #expect(!selection.enabled)
            #expect(selection.checked.isEmpty)
            #expect(selection.summary == nil)
            for _ in 0..<200 where !cancelled {
                await Task.yield()
            }
            #expect(cancelled)
            #expect(!selection.share.isPresented)
        }

        // MARK: - SettingsWire.VaultItemsPage

        @Test func vaultItemsPageStripsPrivateFieldsAndEnforcesLockScopeAndPaging() throws {
            let entry = PrivateVaultService.DirectoryEntry(
                id: "entry-1",
                relativePath: "sub/notes.pdf",
                blobID: "secret-entry-blob",
                byteSize: 2048,
                sha256Hex: "entry-sha256-secret")
            let meta = PrivateVaultStorage.Metadata(
                permissions: 0o600,
                modified: Date(timeIntervalSince1970: 1_700_000_000),
                created: Date(timeIntervalSince1970: 1_700_000_000),
                attributes: ["com.apple.quarantine": Data("q".utf8)],
                parentInode: 999,
                volume: "VOL-UUID",
                hidden: true)
            let fileItem = PrivateVaultService.Item(
                id: "file-1",
                originalName: "tax.pdf",
                storedFileName: "secret-file-blob",
                originalParentPath: "/Users/example/Documents",
                byteSize: 4096,
                addedAt: Date(timeIntervalSince1970: 1_700_000_000),
                isDirectory: false,
                childCount: 0,
                vaultKind: .standard,
                isEncrypted: true,
                sha256Hex: "file-sha256-secret",
                batchFolder: "Batch A",
                metadata: ["": meta])
            let folderItem = PrivateVaultService.Item(
                id: "folder-1",
                originalName: "Archive",
                storedFileName: "secret-folder-blob",
                originalParentPath: "/Users/example/Desktop",
                byteSize: 2048,
                addedAt: Date(timeIntervalSince1970: 1_700_000_001),
                isDirectory: true,
                childCount: 1,
                vaultKind: .standard,
                isEncrypted: true,
                sha256Hex: "folder-sha256-secret",
                entries: [entry],
                directoryPaths: ["sub"],
                metadata: ["": meta])
            let hiddenItem = PrivateVaultService.Item(
                id: "hidden-1",
                originalName: "private.txt",
                storedFileName: "secret-hidden-blob",
                originalParentPath: "/Users/example/Private",
                byteSize: 128,
                addedAt: Date(timeIntervalSince1970: 1_700_000_002),
                vaultKind: .hidden,
                isEncrypted: true,
                sha256Hex: "hidden-sha256-secret")

            // Locked vault returns nothing.
            let locked = PrivateVaultService.Status(
                isUnlocked: false, viewingHiddenVault: false, itemsRevision: 3, items: [fileItem, folderItem])
            let lockedPage = VaultItemsPage.project(locked, filter: .init(), offset: 0)
            #expect(lockedPage.totalCount == 0)
            #expect(lockedPage.listing.items.isEmpty)
            #expect(lockedPage.listing.batches.isEmpty)
            #expect(lockedPage.folder == nil)

            // Unlocked standard listing strips storedFileName, sha256Hex, entries, directoryPaths, metadata, and hides `.hidden` items.
            let unlocked = PrivateVaultService.Status(
                isUnlocked: true, viewingHiddenVault: false, itemsRevision: 7,
                items: [fileItem, folderItem, hiddenItem])
            let rootPage = VaultItemsPage.project(unlocked, filter: .init(), offset: 0)
            #expect(rootPage.revision == 7)
            #expect(rootPage.listing.batches.map(\.name) == ["Batch A"])
            #expect(rootPage.listing.items.map(\.id) == ["folder-1"])
            let summaryFolder = try #require(rootPage.listing.items.first)
            #expect(summaryFolder.storedFileName.isEmpty)
            #expect(summaryFolder.sha256Hex == nil)
            #expect(summaryFolder.entries.isEmpty)
            #expect(summaryFolder.directoryPaths.isEmpty)
            #expect(summaryFolder.metadata.isEmpty)

            // Batch filter strips file item fields cleanly.
            let batchPage = VaultItemsPage.project(unlocked, filter: .init(batch: "Batch A"), offset: 0)
            #expect(batchPage.listing.items.map(\.id) == ["file-1"])
            let summaryFile = try #require(batchPage.listing.items.first)
            #expect(summaryFile.storedFileName.isEmpty)
            #expect(summaryFile.sha256Hex == nil)
            #expect(summaryFile.metadata.isEmpty)
            #expect(summaryFile.originalName == "tax.pdf")
            #expect(summaryFile.originalParentPath == "/Users/example/Documents")
            #expect(summaryFile.byteSize == 4096)

            // Folder drill-down strips both folder summary and child entry blobID/sha256Hex.
            let childPage = VaultItemsPage.project(
                unlocked, filter: .init(folderID: "folder-1", subpath: "sub"), offset: 0)
            let projectedFolder = try #require(childPage.folder)
            #expect(projectedFolder.storedFileName.isEmpty)
            #expect(projectedFolder.sha256Hex == nil)
            #expect(projectedFolder.entries.isEmpty)
            #expect(projectedFolder.metadata.isEmpty)
            #expect(childPage.children.count == 1)
            if case .file(let projectedEntry) = childPage.children[0].kind {
                #expect(projectedEntry.id == "entry-1")
                #expect(projectedEntry.relativePath == "sub/notes.pdf")
                #expect(projectedEntry.byteSize == 2048)
                #expect(projectedEntry.blobID.isEmpty)
                #expect(projectedEntry.sha256Hex.isEmpty)
            } else {
                Issue.record("Expected projected file child")
            }

            // Hidden vault sees only hidden items.
            let hiddenStatus = PrivateVaultService.Status(
                isUnlocked: true, viewingHiddenVault: true, itemsRevision: 8,
                items: [fileItem, folderItem, hiddenItem])
            let hiddenPage = VaultItemsPage.project(hiddenStatus, filter: .init(), offset: 0)
            #expect(hiddenPage.listing.items.map(\.id) == ["hidden-1"])
            #expect(hiddenPage.listing.items[0].storedFileName.isEmpty)
            #expect(hiddenPage.listing.items[0].sha256Hex == nil)

            // Paging respects `VaultItemsPage.size` and clamps out-of-range offsets.
            let many = (0..<70).map { index in
                PrivateVaultService.Item(
                    id: "item-\(index)",
                    originalName: "doc-\(index).txt",
                    storedFileName: "blob-\(index)",
                    originalParentPath: "/Users/example",
                    byteSize: Int64(index),
                    addedAt: Date(timeIntervalSince1970: 1_700_000_000),
                    sha256Hex: "sha-\(index)")
            }
            let pagedStatus = PrivateVaultService.Status(isUnlocked: true, itemsRevision: 9, items: many)
            let firstPage = VaultItemsPage.project(pagedStatus, filter: .init(), offset: -5)
            #expect(firstPage.offset == 0)
            #expect(firstPage.totalCount == 70)
            #expect(firstPage.nextOffset == VaultItemsPage.size)
            #expect(firstPage.listing.items.count == VaultItemsPage.size)
            #expect(firstPage.listing.items.allSatisfy { $0.storedFileName.isEmpty && $0.sha256Hex == nil })

            let lastPage = VaultItemsPage.project(pagedStatus, filter: .init(), offset: 999)
            #expect(lastPage.offset == VaultItemsPage.size)
            #expect(lastPage.nextOffset == 70)
            #expect(lastPage.listing.items.count == 6)
        }
    }
}
