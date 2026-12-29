import FileIndexing
import SwiftUI

struct FileSearchScreen: PaletteScreen {
    let session: FileSearchSession
    let core: AppCore
    let vm: PaletteState
    let openActions: () -> Void

    private var metrics: InterfaceMetrics { core.settings.interfaceSize.metrics }

    var rows: [FileSearchResult] { session.results }

    private var isShowingRecents: Bool {
        vm.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var indexer: FileIndexer { core.fileIndexer }

    private var needsAccess: Bool { indexer.status == .needsAccess }
    private var needsScope: Bool { indexer.status == .needsScope }

    /// ↵ on the access hint opens the one pane that can fix it.
    var actsWithoutRows: Bool { needsAccess }

    var primaryActionTitle: String {
        if needsAccess { return String(localized: "Open Privacy Settings") }
        guard let result = result(at: vm.selection) else { return String(localized: "Open File") }
        return result.openActionTitle
    }

    private func result(at selection: Int) -> FileSearchResult? {
        rows.indices.contains(selection) ? rows[selection] : nil
    }

    func hasActions(at selection: Int) -> Bool { result(at: selection) != nil }

    func actions(at selection: Int) -> PopoverMenuContent? {
        guard let result = result(at: selection) else { return nil }
        return FileSearchActionsMenu.content(result: result, core: core, target: vm.pasteTarget)
    }

    func activate(at selection: Int) {
        if needsAccess {
            core.fileSearchCoordinator.openFullDiskAccessSettings()
            return
        }
        guard let result = result(at: selection) else { return }
        core.fileSearchCoordinator.open(result)
    }

    func secondary(at selection: Int) -> Bool {
        guard let result = result(at: selection) else { return false }
        core.fileSearchCoordinator.showInFinder(result)
        return true
    }

    func perform(_ shortcut: PaletteShortcut, at selection: Int) -> Bool {
        guard let result = result(at: selection) else { return false }
        return FileSearchActionsMenu.perform(shortcut, result: result, core: core)
    }

    func tab(at selection: Int, backwards: Bool) -> Bool {
        let filters = FileSearchFilter.allCases
        let current = filters.firstIndex(of: vm.fileSearchFilter) ?? 0
        let step = backwards ? -1 : 1
        let next = (current + step + filters.count) % filters.count
        vm.fileSearchFilter = filters[next]
        return true
    }

    func move(_ delta: Int, axis: PaletteAxis, from selection: Int) -> Int? {
        guard !rows.isEmpty else { return nil }
        switch axis {
        case .vertical:
            guard vm.fileSearchViewMode == .grid else { return nil }
            let geometry = PaletteGridGeometry(counts: [rows.count], columns: FileSearchGrid.columns)
            return delta > 0 ? geometry.down(from: selection) : geometry.up(from: selection)
        case .horizontal:
            guard vm.fileSearchViewMode == .grid, vm.isBrowsingResults else { return nil }
            return min(max(selection + delta, 0), rows.count - 1)
        }
    }

    func body(selection: Int, scroll: ScrollIntent) -> AnyView {
        let choices = rows.map(\.url)
        return AnyView(
            VStack(spacing: 0) {
                if !choices.isEmpty || session.batch.busy || session.batch.summary != nil {
                    FileBatchBar(selection: session.batch, choices: choices,
                                 onFocus: { vm.isBrowsingResults = true },
                                 perform: core.fileSearchCoordinator.performBatch)
                        .disabled(session.state != .ready && !session.batch.busy)
                }
                content(selection: selection, scroll: scroll)
            }
            .onChange(of: choices) { _, updated in
                if updated.isEmpty, session.state == .ready, !session.batch.busy,
                    session.batch.summary == nil
                {
                    session.batch.cancel()
                } else {
                    session.batch.retain(updated)
                }
            }
            .onDisappear { session.batch.cancel() })
    }

    @ViewBuilder
    private func content(selection: Int, scroll: ScrollIntent) -> some View {
        if rows.isEmpty {
            emptyState
        } else {
            let selected = result(at: selection)
            let heading = isShowingRecents
                ? String(localized: "Recent (Last 3 Days)")
                : String(localized: "Results")
            let clearAction: (() -> Void)? = isShowingRecents
                ? { core.fileSearchCoordinator.clearHistory() }
                : nil
            GeometryReader { proxy in
                let paneWidth =
                    vm.fileSearchViewMode == .grid
                    ? max(metrics.scaled(460), (proxy.size.width * 0.60).rounded())
                    : min(metrics.size.fileSearchListWidth, (proxy.size.width * 0.40).rounded())
                HStack(spacing: 0) {
                    Group {
                        if vm.fileSearchViewMode == .grid {
                            FileSearchGrid(
                                title: heading, batch: session.batch,
                                results: rows,
                                selectedID: selected?.id,
                                scroll: scroll,
                                blurred: core.settings.fileSearchBlurPreviews,
                                onClearHistory: clearAction,
                                onSelect: { result in
                                    session.batch.click(result.url, among: rows.map(\.url))
                                    vm.selection = rows.firstIndex(of: result) ?? 0
                                    vm.isBrowsingResults = true
                                },
                                onActivate: { core.fileSearchCoordinator.open($0) },
                                onActions: { result in
                                    if let index = rows.firstIndex(of: result) { vm.selection = index }
                                    vm.isBrowsingResults = true
                                    openActions()
                                },
                                onDropped: { core.paletteCoordinator.dragLanded() }
                            )
                        } else {
                            FileSearchList(
                                title: heading, batch: session.batch,
                                results: rows,
                                selectedID: selected?.id,
                                scroll: scroll,
                                onClearHistory: clearAction,
                                onSelect: { result in
                                    session.batch.click(result.url, among: rows.map(\.url))
                                    vm.selection = rows.firstIndex(of: result) ?? 0
                                    vm.isBrowsingResults = true
                                },
                                onActivate: { core.fileSearchCoordinator.open($0) },
                                onActions: { result in
                                    if let index = rows.firstIndex(of: result) { vm.selection = index }
                                    vm.isBrowsingResults = true
                                    openActions()
                                },
                                onDropped: { core.paletteCoordinator.dragLanded() }
                            )
                        }
                    }
                    .frame(width: paneWidth)
                    Rectangle()
                        .fill(Theme.Colors.separator.opacity(0.65))
                        .frame(width: 0.5)
                    FileSearchPreview(
                        result: selected,
                        blurred: core.settings.fileSearchBlurPreviews,
                        onToggleBlur: { core.settings.fileSearchBlurPreviews.toggle() },
                        onQuickLook: { core.fileSearchCoordinator.toggleQuickLook($0) })
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    /// Nothing is said while a query runs: the rows it replaces would only flash a message.
    @ViewBuilder
    private var emptyState: some View {
        if needsScope {
            EmptyResults(
                text: String(localized: "No folders selected"),
                detail: String(
                    localized: "Choose folders in Settings ▸ File Search to start indexing."),
                systemImage: "folder.badge.plus")
        } else if needsAccess {
            EmptyResults(
                text: String(localized: "Folder access required"),
                detail: String(
                    localized: """
                        The selected folder can’t be read. Press ↵ to open Privacy & Security, \
                        or choose another folder in Settings ▸ File Search.
                        """),
                systemImage: "lock.shield")
        } else if !indexer.hasIndex, case .building(let items) = indexer.status {
            EmptyResults(
                text: String(localized: "Indexing selected folders…"),
                detail: String(
                    localized: "\(items.formatted()) items so far. Results appear when it finishes."),
                systemImage: "externaldrive")
        } else if !indexer.hasIndex, indexer.status == .failed {
            EmptyResults(
                text: String(localized: "Couldn’t build the file index"),
                detail: String(localized: "Try Rebuild Index in Settings ▸ File Search."),
                systemImage: "exclamationmark.triangle")
        } else if session.state != .ready {
            Color.clear
        } else if isShowingRecents {
            EmptyResults(
                text: String(localized: "No recent files from the last 3 days"),
                detail: String(localized: "Type to search indexed files, documents, images, and videos. Press Tab to cycle types."))
        } else {
            EmptyResults(text: vm.fileSearchFilter.emptyMessage)
        }
    }
}

@MainActor
enum FileSearchActionsMenu {
    private static var activeMediaTasks: [URL: (id: UUID, task: Task<Void, Never>)] = [:]

    static func cancelMediaActions() {
        let tasks = activeMediaTasks.values.map(\.task)
        activeMediaTasks.removeAll()
        for task in tasks { task.cancel() }
    }

    private static func runMediaAction(
        source: URL,
        core: AppCore,
        work: @escaping @Sendable (URL) throws -> [URL],
        successMessage: @escaping @MainActor ([URL]) -> String
    ) {
        guard activeMediaTasks[source] == nil else {
            core.showMessage(String(localized: "Already processing \(source.lastPathComponent)"))
            return
        }
        let id = UUID()
        let task = Task(priority: .userInitiated) { @MainActor in
            let worker = Task.detached(priority: .userInitiated) {
                Result { try work(source) }
            }
            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            if activeMediaTasks[source]?.id == id {
                activeMediaTasks.removeValue(forKey: source)
            }
            guard !Task.isCancelled else { return }
            switch outcome {
            case .success(let outs):
                guard !outs.isEmpty else {
                    core.showMessage(String(localized: "No output files were created."), tone: .danger)
                    return
                }
                NSWorkspace.shared.activateFileViewerSelecting(outs)
                core.showMessage(successMessage(outs))
            case .failure(let err):
                core.showMessage(err.localizedDescription, tone: .danger)
            }
        }
        activeMediaTasks[source] = (id, task)
    }

    static func content(
        result: FileSearchResult, core: AppCore, target: PasteTarget?,
        favorites: FavoriteActions? = nil
    ) -> PopoverMenuContent {
        let coordinator = core.fileSearchCoordinator
        let favorites =
            favorites
            ?? FavoriteActions(
                isFavorite: core.favorites.isFavorite(result), toggle: { core.favorites.toggle(result) })
        let quickLook =
            QuickLookPolicy.supports(result.url, isDirectory: result.isDirectory)
            ? [
                PopoverMenuItem(
                    title: String(localized: "Quick Look"), systemImage: "eye", shortcut: "⌘Y"
                ) { coordinator.toggleQuickLook(result) }
            ] : []
        let scenes: [PopoverMenuItem]
        if core.videoScenes.contains(result) {
            scenes = [
                PopoverMenuItem(
                    title: String(localized: "Remove from Scene Search"), systemImage: "film.stack"
                ) { coordinator.toggleIndexing(result) }
            ]
        } else if core.videoScenes.allows(result) {
            scenes = [
                PopoverMenuItem(
                    title: String(localized: "Index Video for This Session"), systemImage: "film.stack"
                ) { coordinator.toggleIndexing(result) }
            ]
        } else {
            scenes = []
        }
        let moreMoments = result.additionalMoments.map { moment in
            PopoverMenuItem(
                title: "Play \(moment.timestamp) · \(moment.excerpt.prefix(48))", systemImage: "play.circle"
            ) { coordinator.open(result.selecting(moment)) }
        }
        let isProcessingMedia = activeMediaTasks[result.url] != nil
        let mediaItems: [PopoverMenuItem]
        if !result.isDirectory && LocalMediaActionsService.canProcessImage(result.url) {
            mediaItems = [
                PopoverMenuItem(
                    title: String(localized: "Compress Image"),
                    systemImage: "arrow.down.right.and.arrow.up.left",
                    isEnabled: !isProcessingMedia, startsSection: true
                ) {
                    runMediaAction(
                        source: result.url, core: core,
                        work: { [try LocalMediaActionsService.compressImage(at: $0)] },
                        successMessage: { String(localized: "Saved \($0[0].lastPathComponent)") })
                },
                PopoverMenuItem(
                    title: String(localized: "Strip Image Metadata"), systemImage: "eye.slash",
                    isEnabled: !isProcessingMedia
                ) {
                    runMediaAction(
                        source: result.url, core: core,
                        work: { [try LocalMediaActionsService.stripMetadata(at: $0)] },
                        successMessage: { String(localized: "Saved \($0[0].lastPathComponent)") })
                }
            ]
        } else if !result.isDirectory && LocalMediaActionsService.canProcessPDF(result.url) {
            mediaItems = [
                PopoverMenuItem(
                    title: String(localized: "Split PDF into Pages"),
                    systemImage: "scissors", isEnabled: !isProcessingMedia, startsSection: true
                ) {
                    runMediaAction(
                        source: result.url, core: core,
                        work: { try LocalMediaActionsService.splitPDF(at: $0) },
                        successMessage: { String(localized: "Split into \($0.count) PDF pages") })
                }
            ]
        } else {
            mediaItems = []
        }
        let items =
            [
                PopoverMenuItem(
                    title: result.openActionTitle,
                    systemImage: result.moment?.iconName ?? (result.isDirectory ? "folder" : "doc"),
                    shortcut: "↵"
                ) { coordinator.open(result) },
                PopoverMenuItem(
                    title: String(localized: "Show in Finder"), systemImage: "folder", shortcut: "⌘↵"
                ) { coordinator.showInFinder(result) }
            ] + moreMoments + scenes + quickLook + [
                PopoverMenuItem(title: String(localized: "Share…"), systemImage: "square.and.arrow.up") {
                    coordinator.share(result)
                }
            ] + mediaItems + favorites.items + [
                PopoverMenuItem(
                    title: String(localized: "Copy File"), systemImage: "doc.on.clipboard",
                    startsSection: true,
                    shortcut: "⇧⌘C"
                ) { coordinator.copyFile(result) },
                PopoverMenuItem(
                    title: target.map { String(localized: "Paste File to \($0.name)") }
                        ?? String(localized: "Paste File"),
                    icon: .paste(target, fallback: "doc.on.clipboard"), shortcut: "⇧⌘V"
                ) { coordinator.pasteFile(result) },
                PopoverMenuItem(
                    title: String(localized: "Copy Name"), systemImage: "doc.on.clipboard", shortcut: "⌥⌘C"
                ) { coordinator.copyName(result) },
                PopoverMenuItem(
                    title: String(localized: "Copy Path"), systemImage: "doc.on.clipboard", shortcut: "⌃⌘C"
                ) { coordinator.copyPath(result) },
                PopoverMenuItem(
                    title: String(localized: "Move to Private Vault"), systemImage: "lock.shield",
                    isEnabled: !result.isDirectory, startsSection: true
                ) { coordinator.moveToVault(result) },
                PopoverMenuItem(
                    title: String(localized: "Move to Trash"), systemImage: "trash",
                    shortcut: "⌃X", isDestructive: true
                ) { coordinator.trash(result) },
                PopoverMenuItem(
                    title: String(localized: "Clear Search History"), systemImage: "clock.arrow.circlepath"
                ) { coordinator.clearHistory() }
            ]
        return PopoverMenuContent(header: result.name, items: items)
    }

    /// No ⌃⇧X: there is no "all" to trash, only the one row.
    static func perform(_ shortcut: PaletteShortcut, result: FileSearchResult, core: AppCore) -> Bool {
        let coordinator = core.fileSearchCoordinator
        switch shortcut {
        case .toggleFavorite: core.favorites.toggle(result)
        case .quickLook where QuickLookPolicy.supports(result.url, isDirectory: result.isDirectory):
            coordinator.toggleQuickLook(result)
        case .copyFile: coordinator.copyFile(result)
        case .copyName: coordinator.copyName(result)
        case .copyPath: coordinator.copyPath(result)
        case .pasteFile: coordinator.pasteFile(result)
        // Trashing is undoable, so it asks nothing first, as the clipboard's delete does.
        case .delete: coordinator.trash(result)
        default: return false
        }
        return true
    }
}
