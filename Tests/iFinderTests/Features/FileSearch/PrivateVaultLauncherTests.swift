import AppKit
import Carbon.HIToolbox
import Foundation
import Testing

@testable import iFinder

@Suite("Private Vault Launcher & Viewer")
struct PrivateVaultLauncherTests {
    private func makeItem(
        id: String,
        name: String,
        kind: PrivateVaultService.VaultKind = .standard,
        isDirectory: Bool = false,
        batchFolder: String? = nil,
        entries: [PrivateVaultService.DirectoryEntry] = [],
        directoryPaths: [String] = []
    ) -> PrivateVaultService.Item {
        PrivateVaultService.Item(
            id: id,
            originalName: name,
            storedFileName: "blob-\(id)",
            originalParentPath: "/tmp/synthetic",
            byteSize: 1024,
            addedAt: Date(timeIntervalSince1970: 1_700_000_000),
            isDirectory: isDirectory,
            childCount: entries.count,
            vaultKind: kind,
            isEncrypted: true,
            entries: entries,
            directoryPaths: directoryPaths,
            batchFolder: batchFolder)
    }

    @Test("Viewer window configuration floats above Settings and PalettePanel")
    @MainActor
    func viewerWindowConfiguration() {
        let config = PrivateVaultViewerController.windowConfiguration
        #expect(config.level == .dialog)
        #expect(config.level.rawValue > NSWindow.Level.palette.rawValue)
        #expect(config.level.rawValue > NSWindow.Level.normal.rawValue)
        #expect(config.collectionBehavior.contains(.canJoinAllSpaces))
        #expect(config.collectionBehavior.contains(.fullScreenAuxiliary))
        #expect(config.activatesIgnoringOtherApps)
        #expect(config.closesOnEscape)
    }

    @Test("AppWindowController applies optional window level and collection behavior without modal display")
    @MainActor
    func appWindowControllerOptions() {
        let controller = AppWindowController(
            title: "Vault Test",
            contentSize: CGSize(width: 480, height: 320),
            minimumSize: CGSize(width: 320, height: 240),
            resizable: true,
            activation: nil,
            closesOnEscape: true,
            windowLevel: .dialog,
            collectionBehavior: [.canJoinAllSpaces, .fullScreenAuxiliary],
            activatesIgnoringOtherApps: true)
        let built = controller.show(orderFront: false, contentViewController: {
            NSViewController()
        })
        defer { controller.close() }
        #expect(built)
        #expect(controller.nsWindow?.level == .dialog)
        #expect(controller.nsWindow?.collectionBehavior.contains(.canJoinAllSpaces) == true)
        #expect(controller.nsWindow?.collectionBehavior.contains(.fullScreenAuxiliary) == true)
    }

    @Test("Viewer key handling matches File Search Quick Look controls")
    @MainActor
    func viewerKeyActions() {
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_Escape, modifiers: [], asciiCharacter: nil,
                hasPlayer: false, isEditableTextResponder: false) == .close)
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_ANSI_Y, modifiers: [.command], asciiCharacter: "y",
                hasPlayer: false, isEditableTextResponder: false) == .close)
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_Space, modifiers: [], asciiCharacter: " ",
                hasPlayer: false, isEditableTextResponder: false) == .close)
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_Space, modifiers: [], asciiCharacter: " ",
                hasPlayer: false, isEditableTextResponder: true) == nil)
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_LeftArrow, modifiers: [], asciiCharacter: nil,
                hasPlayer: true, isEditableTextResponder: false) == .seek(seconds: -5))
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_RightArrow, modifiers: [.shift], asciiCharacter: nil,
                hasPlayer: true, isEditableTextResponder: false) == .seek(seconds: 15))
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_ANSI_J, modifiers: [], asciiCharacter: "j",
                hasPlayer: true, isEditableTextResponder: false) == .seek(seconds: -10))
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_ANSI_K, modifiers: [], asciiCharacter: "k",
                hasPlayer: true, isEditableTextResponder: false) == .togglePlayPause)
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_ANSI_L, modifiers: [], asciiCharacter: "l",
                hasPlayer: true, isEditableTextResponder: false) == .seek(seconds: 10))
        #expect(
            PrivateVaultViewerController.keyAction(
                keyCode: kVK_ANSI_K, modifiers: [], asciiCharacter: "k",
                hasPlayer: false, isEditableTextResponder: false) == nil)
    }

    @Test("Launcher thumbnail cache stores, hits, and purges cleanly")
    @MainActor
    func launcherThumbnailCache() {
        PrivateVaultLauncherThumbnailCache.purge()
        let key = PrivateVaultLauncherThumbnailCache.cacheKey(
            itemID: "item-1", entryID: "entry-2", maxPixel: 420)
        #expect(key == "item-1|entry-2@420")
        #expect(PrivateVaultLauncherThumbnailCache.cached(key: key) == nil)

        let image = NSImage(size: NSSize(width: 8, height: 8))
        PrivateVaultLauncherThumbnailCache.store(image, key: key)
        #expect(PrivateVaultLauncherThumbnailCache.cached(key: key) === image)

        PrivateVaultLauncherThumbnailCache.purge()
        #expect(PrivateVaultLauncherThumbnailCache.cached(key: key) == nil)
    }

    @Test("Locked vault builds zero rows and hides the Hidden Vault portal")
    @MainActor
    func lockedRowsAreEmpty() {
        let locked = PrivateVaultService.Status(
            isUnlocked: false,
            hiddenVaultRevealed: true,
            viewingHiddenVault: false,
            items: [makeItem(id: "1", name: "sample.png")])
        let rows = PrivateVaultScreen.buildRows(
            status: locked, batchFolder: nil, folderID: nil, folderSubpath: "", query: "")
        #expect(rows.isEmpty)
    }

    @Test("Hidden Vault portal appears only when revealed and viewing standard vault root")
    @MainActor
    func hiddenVaultPortalGating() {
        let standardItem = makeItem(id: "s1", name: "alpha.txt", kind: .standard)
        let hiddenItem = makeItem(id: "h1", name: "beta.txt", kind: .hidden)

        let concealed = PrivateVaultService.Status(
            isUnlocked: true, hiddenVaultRevealed: false, viewingHiddenVault: false,
            items: [standardItem, hiddenItem])
        let concealedRows = PrivateVaultScreen.buildRows(
            status: concealed, batchFolder: nil, folderID: nil, folderSubpath: "", query: "")
        #expect(concealedRows.map(\.id) == ["item:s1"])

        let revealed = PrivateVaultService.Status(
            isUnlocked: true, hiddenVaultRevealed: true, viewingHiddenVault: false,
            items: [standardItem, hiddenItem])
        let revealedRows = PrivateVaultScreen.buildRows(
            status: revealed, batchFolder: nil, folderID: nil, folderSubpath: "", query: "")
        #expect(revealedRows.map(\.id) == ["portal:hidden-vault", "item:s1"])

        let insideBatchRows = PrivateVaultScreen.buildRows(
            status: revealed, batchFolder: "BatchA", folderID: nil, folderSubpath: "", query: "")
        #expect(insideBatchRows.isEmpty)

        let insideHidden = PrivateVaultService.Status(
            isUnlocked: true, hiddenVaultRevealed: true, viewingHiddenVault: true,
            items: [standardItem, hiddenItem])
        let hiddenRows = PrivateVaultScreen.buildRows(
            status: insideHidden, batchFolder: nil, folderID: nil, folderSubpath: "", query: "")
        #expect(hiddenRows.map(\.id) == ["item:h1"])
    }

    @Test("Row builder includes batch folders and nested folder children")
    @MainActor
    func batchAndFolderRows() {
        let entry = PrivateVaultService.DirectoryEntry(
            id: "e1", relativePath: "sub/doc.pdf", blobID: "b1", byteSize: 512, sha256Hex: "abc")
        let folder = makeItem(
            id: "f1", name: "Archive", isDirectory: true,
            entries: [entry], directoryPaths: ["sub"])
        let batched = makeItem(id: "i1", name: "photo.png", batchFolder: "Import 1")
        let status = PrivateVaultService.Status(
            isUnlocked: true, items: [folder, batched])

        let rootRows = PrivateVaultScreen.buildRows(
            status: status, batchFolder: nil, folderID: nil, folderSubpath: "", query: "")
        #expect(rootRows.map(\.id) == ["batch:Import 1", "item:f1"])

        let nestedTop = PrivateVaultScreen.buildRows(
            status: status, batchFolder: nil, folderID: "f1", folderSubpath: "", query: "")
        #expect(nestedTop.map(\.id) == ["dir:sub"])

        let nestedSub = PrivateVaultScreen.buildRows(
            status: status, batchFolder: nil, folderID: "f1", folderSubpath: "sub", query: "")
        #expect(nestedSub.map(\.id) == ["e1"])
    }

    @Test("3-column grid navigation matches File Search geometry")
    @MainActor
    func gridNavigation() {
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: 1, axis: .vertical, from: 1, rowCount: 5,
                viewMode: .grid, isBrowsingResults: true) == 4)
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: 1, axis: .vertical, from: 2, rowCount: 5,
                viewMode: .grid, isBrowsingResults: true) == 4)
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: -1, axis: .vertical, from: 4, rowCount: 5,
                viewMode: .grid, isBrowsingResults: true) == 1)
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: 1, axis: .horizontal, from: 0, rowCount: 5,
                viewMode: .grid, isBrowsingResults: true) == 1)
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: 1, axis: .horizontal, from: 0, rowCount: 5,
                viewMode: .grid, isBrowsingResults: false) == nil)
        #expect(
            PrivateVaultScreen.nextSelection(
                delta: 1, axis: .vertical, from: 0, rowCount: 5,
                viewMode: .list, isBrowsingResults: true) == nil)
    }

    @Test("Quick Look toggling opens closed viewer, closes matching viewer, and ignores folders")
    @MainActor
    func quickLookToggleBehavior() {
        let entry = PrivateVaultService.DirectoryEntry(
            id: "e1", relativePath: "note.txt", blobID: "b1", byteSize: 32, sha256Hex: "def")
        let fileRow = PrivateVaultScreen.Row(
            id: "item:i1", title: "photo.png", subtitle: "1 KB", symbol: "photo", tint: .secondary,
            kind: .vaultItem(makeItem(id: "i1", name: "photo.png")))
        let folderRow = PrivateVaultScreen.Row(
            id: "item:f1", title: "Docs", subtitle: "Folder", symbol: "folder.fill", tint: .secondary,
            kind: .vaultItem(makeItem(id: "f1", name: "Docs", isDirectory: true)))
        let nestedFileRow = PrivateVaultScreen.Row(
            id: "e1", title: "note.txt", subtitle: "32 B", symbol: "doc.text", tint: .secondary,
            kind: .folderFile(parentItemID: "f1", entry: entry))

        var opened: [(String, String?)] = []
        var closedCount = 0
        var showingKey: String?

        let folderHandled = PrivateVaultScreen.toggleQuickLook(
            row: folderRow,
            isShowing: { showingKey == $0 },
            open: { opened.append(($0, $1)); showingKey = PrivateVaultScreen.viewerKey(itemID: $0, entryID: $1) },
            close: { closedCount += 1; showingKey = nil })
        #expect(!folderHandled)
        #expect(opened.isEmpty)

        let openFile = PrivateVaultScreen.toggleQuickLook(
            row: fileRow,
            isShowing: { showingKey == $0 },
            open: { opened.append(($0, $1)); showingKey = PrivateVaultScreen.viewerKey(itemID: $0, entryID: $1) },
            close: { closedCount += 1; showingKey = nil })
        #expect(openFile)
        #expect(opened.count == 1)
        #expect(opened[0].0 == "i1")
        #expect(opened[0].1 == nil)
        #expect(showingKey == "i1|")

        let closeFile = PrivateVaultScreen.toggleQuickLook(
            row: fileRow,
            isShowing: { showingKey == $0 },
            open: { opened.append(($0, $1)); showingKey = PrivateVaultScreen.viewerKey(itemID: $0, entryID: $1) },
            close: { closedCount += 1; showingKey = nil })
        #expect(closeFile)
        #expect(closedCount == 1)
        #expect(showingKey == nil)

        let openNested = PrivateVaultScreen.toggleQuickLook(
            row: nestedFileRow,
            isShowing: { showingKey == $0 },
            open: { opened.append(($0, $1)); showingKey = PrivateVaultScreen.viewerKey(itemID: $0, entryID: $1) },
            close: { closedCount += 1; showingKey = nil })
        #expect(openNested)
        #expect(showingKey == "f1|e1")
    }

    @Test("Primary action titles match each vault row kind and lock state")
    @MainActor
    func primaryActionTitles() {
        let entry = PrivateVaultService.DirectoryEntry(
            id: "e1", relativePath: "note.txt", blobID: "b1", byteSize: 32, sha256Hex: "def")
        let portal = PrivateVaultScreen.Row(
            id: "portal:hidden-vault", title: "Hidden Vault", subtitle: "",
            symbol: "folder.badge.gearshape", tint: .indigo, kind: .hiddenVaultPortal)
        let batch = PrivateVaultScreen.Row(
            id: "batch:B1", title: "B1", subtitle: "",
            symbol: "folder.fill", tint: .secondary, kind: .batchFolder("B1"))
        let folder = PrivateVaultScreen.Row(
            id: "item:f1", title: "Docs", subtitle: "",
            symbol: "folder.fill", tint: .secondary,
            kind: .vaultItem(makeItem(id: "f1", name: "Docs", isDirectory: true)))
        let file = PrivateVaultScreen.Row(
            id: "item:i1", title: "photo.png", subtitle: "",
            symbol: "photo", tint: .secondary,
            kind: .vaultItem(makeItem(id: "i1", name: "photo.png")))
        let subfolder = PrivateVaultScreen.Row(
            id: "dir:sub", title: "sub", subtitle: "",
            symbol: "folder.fill", tint: .secondary,
            kind: .subfolder(parentItemID: "f1", fullSubpath: "sub", name: "sub"))
        let folderFile = PrivateVaultScreen.Row(
            id: "e1", title: "note.txt", subtitle: "",
            symbol: "doc.text", tint: .secondary,
            kind: .folderFile(parentItemID: "f1", entry: entry))

        #expect(PrivateVaultScreen.primaryActionTitle(for: nil, isUnlocked: false) == "Unlock")
        #expect(PrivateVaultScreen.primaryActionTitle(for: nil, isUnlocked: true) == "Open")
        #expect(PrivateVaultScreen.primaryActionTitle(for: portal, isUnlocked: true) == "Open Hidden Vault")
        #expect(PrivateVaultScreen.primaryActionTitle(for: batch, isUnlocked: true) == "Open Folder")
        #expect(PrivateVaultScreen.primaryActionTitle(for: folder, isUnlocked: true) == "Open Folder")
        #expect(PrivateVaultScreen.primaryActionTitle(for: file, isUnlocked: true) == "Open in iFinder")
        #expect(PrivateVaultScreen.primaryActionTitle(for: subfolder, isUnlocked: true) == "Open Folder")
        #expect(PrivateVaultScreen.primaryActionTitle(for: folderFile, isUnlocked: true) == "Open in iFinder")
    }
}
