import AppKit

/// Composition root for the main app and Settings; each resource keeps its own owner.
@MainActor
@Observable
final class AppCore {
    static let shared = AppCore()

    /// The child keeps its own pane lifecycle. Only stores a pane actually read join its mirror.
    @ObservationIgnored private(set) var settingsSession: SettingsCore?
    @ObservationIgnored private(set) lazy var launcherRanking = LauncherRankingStore()
    @ObservationIgnored private(set) lazy var appIndex: AppIndex = {
        let index = AppIndex(ranking: launcherRanking, aliases: aliases)
        if let settingsSession {
            index.start(settings: settings)
            settingsSession.attach(index)
        }
        return index
    }()
    @ObservationIgnored private(set) lazy var customCommands = observingDefaults(CustomCommandStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var quicklinks: QuicklinkStore = {
        let store = QuicklinkStore()
        if settingsSession != nil { store.load() }
        return store
    }()
    @ObservationIgnored private(set) lazy var windowLayouts = observingDefaults(WindowLayoutStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var customWindowSizes = observingDefaults(CustomWindowSizeStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var rooms = observingDefaults(RoomStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var roomMinimums = RoomMinimumSizeStore()
    @ObservationIgnored private(set) lazy var roomParking = RoomParkingLedger(
        fileURL: ProcessRole.current == .settings
            ? URL(filePath: "/dev/null/room-parking.json", directoryHint: .notDirectory)
            : AppPaths.applicationSupport().appendingPathComponent("room-parking.json"))
    @ObservationIgnored private(set) lazy var roomSession = RoomSession()
    @ObservationIgnored private(set) var hasInitializedClipboardStore = false
    @ObservationIgnored private(set) lazy var clipboardStore: ClipboardStore = {
        hasInitializedClipboardStore = true
        return ClipboardStore(
            directory: ProcessRole.current == .settings
                ? URL(filePath: "/dev/null/clipboard", directoryHint: .notDirectory)
                : nil,
            opensDatabase: false)
    }()
    @ObservationIgnored private var clipboardTextIndexer: ClipboardTextIndexer?
    @ObservationIgnored private(set) lazy var clipboardManager = ClipboardManager(
        store: clipboardStore, settings: settings)
    @ObservationIgnored private(set) lazy var snippetsStore = SnippetsStore(
        repository: Self.snippetsRepository(for: settings))
    @ObservationIgnored private(set) var hasInitializedSnippetListener = false
    @ObservationIgnored private(set) lazy var snippetListener: SnippetKeywordListener = {
        hasInitializedSnippetListener = true
        let listener = SnippetKeywordListener(syntheticEventTag: Paster.ifinderEventTag)
        if ProcessRole.current == .main {
            listener.healthTicker = healthTicker
        }
        return listener
    }()
    @ObservationIgnored private var hasInitializedTextInjector = false
    @ObservationIgnored private(set) lazy var textInjector: TextInjector = {
        hasInitializedTextInjector = true
        return TextInjector(clipboardManager: clipboardManager, settings: settings)
    }()
    let hotKeys = HotKeyManager()
    @ObservationIgnored private var hasInitializedDictationAudioDucker = false
    @ObservationIgnored private(set) lazy var dictationAudioDucker: DictationAudioDucker = {
        hasInitializedDictationAudioDucker = true
        return DictationAudioDucker(
            fileURL: ProcessRole.current == .settings
                ? URL(filePath: "/dev/null/dictation-volume.json", directoryHint: .notDirectory)
                : AppPaths.applicationSupport().appending(path: "dictation-volume.json"))
    }()
    @ObservationIgnored private(set) lazy var dictationModels =
        DictationModelStore(idleRelease: settings.dictationIdleRelease)
    @ObservationIgnored private(set) lazy var hyperKey = HyperKeyManager(
        settings: settings, hotKeys: hotKeys)
    @ObservationIgnored private(set) lazy var windowMover = WindowMover()
    @ObservationIgnored private(set) lazy var spaceSwitcher = SpaceSwitcher()
    @ObservationIgnored private var hasInitializedInputSourceSwitcher = false
    @ObservationIgnored private(set) lazy var inputSourceSwitcher: InputSourceSwitcher = {
        hasInitializedInputSourceSwitcher = true
        return InputSourceSwitcher()
    }()
    let settings = AppSettings()
    /// Mirrors settings into settings.json; nil while the Backup pane's switch is off.
    @ObservationIgnored private var settingsFile: SettingsFileRepository?
    @ObservationIgnored private(set) lazy var settingsBindings = makeSettingsBindings()
    @ObservationIgnored private var appearanceObservation: NSKeyValueObservation?
    /// The last verdict `trackChatRoute` acted on; nil until it has read one.
    @ObservationIgnored private var chatsRunTheirOwnTools: Bool?
    @ObservationIgnored private let iconStyle = IconStyleMonitor()
    @ObservationIgnored private(set) lazy var favorites = observingDefaults(FavoritesStore()) { $0.reload() }
    let visibility = VisibilityStore()
    let aliases = AliasStore()
    @ObservationIgnored private(set) lazy var fallbacks = observingDefaults(FallbackStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var calcHistory = CalculatorHistoryStore()
    @ObservationIgnored private(set) lazy var currencyRates = CurrencyRateStore()
    @ObservationIgnored private(set) lazy var regionNumberFormat = RegionNumberFormatMonitor()
    @ObservationIgnored private(set) lazy var calendarStore = observingDefaults(
        CalendarStore(settings: settings, readsEvents: ProcessRole.current == .main)
    ) { $0.reloadHiddenCalendars() }
    @ObservationIgnored private(set) lazy var meetingClock = MeetingClock()
    @ObservationIgnored private var hasInitializedEmojiIndex = false
    @ObservationIgnored private(set) lazy var emojiIndex: EmojiIndex = {
        hasInitializedEmojiIndex = true
        return EmojiIndex()
    }()
    @ObservationIgnored private(set) lazy var frequentEmoji = FrequentEmojiStore()
    @ObservationIgnored private(set) lazy var pinnedEmoji = PinnedEmojiStore()
    @ObservationIgnored private(set) lazy var runningApps = RunningAppsMonitor()
    @ObservationIgnored private(set) lazy var palette = PaletteState()
    @ObservationIgnored private(set) lazy var widgets = WidgetCoordinator(core: self)
    private(set) var hasInitializedFileIndexer = false
    @ObservationIgnored private(set) lazy var fileIndexer: FileIndexer = {
        hasInitializedFileIndexer = true
        return FileIndexer()
    }()
    private(set) var hasInitializedContentIndex = false
    @ObservationIgnored private(set) lazy var contentIndex: ContentIndexService = {
        hasInitializedContentIndex = true
        return ContentIndexService()
    }()
    private(set) var hasInitializedEmbeddingModels = false
    @ObservationIgnored private(set) lazy var embeddingModels: EmbeddingModelManager = {
        hasInitializedEmbeddingModels = true
        let manager = EmbeddingModelManager()
        if ProcessRole.current == .main {
            manager.onModelsChanged = { [weak self] in
                self?.fileSearchCoordinator.applyContentSettings()
            }
        }
        return manager
    }()
    private(set) var hasInitializedNSFWModels = false
    @ObservationIgnored private(set) lazy var nsfwModels: NSFWModelManager = {
        hasInitializedNSFWModels = true
        return NSFWModelManager()
    }()
    @ObservationIgnored private(set) lazy var fileSearchHistory = FileSearchHistoryStore()
    @ObservationIgnored private(set) lazy var privateVault = PrivateVaultService(isProxy: ProcessRole.current == .settings)
    @ObservationIgnored private var vaultIdleTask: Task<Void, Never>?
    /// Posted on warning/critical memory pressure so UI-owned caches (e.g. PrivateVaultThumbnailCache) can purge.
    nonisolated static let memoryPressureNotification = Notification.Name("ifinder.memoryPressure")

    @ObservationIgnored private var memoryPressure: DispatchSourceMemoryPressure?
    private func observeMemoryPressure() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                IconCache.invalidateStyled()
                ImageThumbnail.purgeAll()
                FilePreviewThumbnail.purgeAll()
                VideoFrameThumbnailCache.purge()
                PrivateVaultLauncherThumbnailCache.purge()
                NotificationCenter.default.post(name: Self.memoryPressureNotification, object: nil)
                guard let self, ProcessRole.current == .main else { return }
                if self.hasInitializedWindowController {
                    self.windowController.releaseHiddenPanel()
                }
                if self.hasInitializedEmojiIndex, self.palette.mode != .emoji {
                    self.emojiIndex.stop()
                }
                if self.hasInitializedContentIndex {
                    let scanning = self.hasInitializedVaultScanner && self.vaultScanner.status.isScanning
                    if !self.contentIndex.status.isRunning && !scanning {
                        Task { await self.contentIndex.gemmaEngine.unload() }
                    }
                }
            }
        }
        memoryPressure = source
        source.resume()
    }

    // A standalone viewer can outlive its launcher unlock. Keep its timeout until it closes.
    func updateVaultIdleWatch() {
        guard privateVault.status.isUnlocked
            || (hasInitializedPrivateVaultViewer && privateVaultViewer.isOpen)
        else {
            vaultIdleTask?.cancel()
            vaultIdleTask = nil
            return
        }
        guard vaultIdleTask == nil else { return }
        vaultIdleTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self else { return }
                guard self.privateVault.status.isUnlocked
                    || (self.hasInitializedPrivateVaultViewer && self.privateVaultViewer.isOpen)
                else {
                    self.vaultIdleTask = nil
                    return
                }
                let events: [CGEventType] = [.keyDown, .mouseMoved, .leftMouseDown, .rightMouseDown,
                    .scrollWheel, .leftMouseDragged, .flagsChanged]
                if events.allSatisfy({
                    CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) >= 300
                }) {
                    self.privateVault.lock()
                }
            }
        }
    }

    @ObservationIgnored private(set) var hasInitializedPrivateVaultViewer = false
    @ObservationIgnored private(set) lazy var privateVaultViewer: PrivateVaultViewerController = {
        hasInitializedPrivateVaultViewer = true
        let viewer = PrivateVaultViewerController()
        if hasInitializedWindowController {
            windowController.attachPrivateVaultViewer(viewer)
        }
        return viewer
    }()
    private(set) var hasInitializedVaultScanner = false
    @ObservationIgnored private(set) lazy var vaultScanner: NSFWContentScanner = {
        hasInitializedVaultScanner = true
        return NSFWContentScanner(
            gemmaEngine: contentIndex.gemmaEngine,
            nsfwModels: nsfwModels,
            embeddingModelPathProvider: { [unowned settings = self.settings] in
                settings.fileContentModelPath
            })
    }()
    @ObservationIgnored private(set) lazy var webSuggest = WebSuggestService()
    @ObservationIgnored private(set) lazy var launcherUtilities = LauncherUtilitiesService()
    @ObservationIgnored private(set) lazy var timer = TimerService()
    @ObservationIgnored private(set) lazy var timerNotch = TimerNotchController(service: timer)
    @ObservationIgnored private(set) lazy var moodModes = MoodModeService()
    @ObservationIgnored private(set) lazy var bluetoothHUD = BluetoothCycleHUDController(
        settings: settings, placement: .top)
    @ObservationIgnored private(set) lazy var bluetoothSwitcher = BluetoothAudioSwitcher(
        onPresentHUD: { [weak self] state in self?.bluetoothHUD.show(state) })
    @ObservationIgnored private(set) lazy var screenOCR = ScreenOCRService(
        showMessage: { [weak self] in self?.showMessage($0, tone: $1) })
    @ObservationIgnored private(set) lazy var screenOCROverlay = ScreenOCROverlayController(
        service: screenOCR)
    @ObservationIgnored private(set) lazy var videoScenes = VideoSceneCatalog(files: fileIndexer.index)
    @ObservationIgnored private(set) lazy var fileSearch = FileSearchSession(
        index: fileIndexer.index,
        videos: videoScenes,
        contentSearch: { [unowned contentIndex = self.contentIndex] query, filter in
            await contentIndex.search(query: query, filter: filter)
        },
        recentHistory: { [unowned fileSearchHistory = self.fileSearchHistory] filter in
            fileSearchHistory.recent(filter: filter)
        },
        projectDirs: { [unowned settings = self.settings] in
            settings.fileSearchProjectDirs
        })
    @ObservationIgnored private(set) lazy var dictionary = DictionarySession()
    @ObservationIgnored private(set) lazy var menuSearch = MenuSearchSession()
    @ObservationIgnored private(set) lazy var windowSwitch = WindowSwitchSession()
    @ObservationIgnored private(set) lazy var activationPolicy = ActivationPolicy()
    @ObservationIgnored private(set) lazy var uninstall = UninstallSession()
    private nonisolated static let noteSelectionKey = "notesActiveFileName"
    @ObservationIgnored private(set) lazy var notesStore = NotesStore(
        repository: Self.notesRepository(for: settings),
        loadSelection: {
            UserDefaults.standard.string(forKey: Self.noteSelectionKey).map(NoteID.init(rawValue:))
        },
        saveSelection: { UserDefaults.standard.set($0?.rawValue, forKey: Self.noteSelectionKey) })
    @ObservationIgnored private(set) lazy var chatHistory = ChatHistoryStore(
        directory: ProcessRole.current == .settings
            ? URL(filePath: "/dev/null/ai-chats", directoryHint: .notDirectory)
            : AppPaths.applicationSupport())
    @ObservationIgnored private var hasInitializedAIChats = false
    @ObservationIgnored private(set) lazy var aiChats: AIChatSurfacesState = {
        hasInitializedAIChats = true
        return AIChatSurfacesState(history: chatHistory)
    }()
    @ObservationIgnored private(set) lazy var aiSettings = observingDefaults(
        AISettingsStore(
            environmentStore: .keychain,
            isAppleIntelligenceAvailable: { AppleIntelligenceProvider.status().isAvailable })
    ) { $0.reload() }
    @ObservationIgnored private(set) lazy var mcpSettings = observingDefaults(MCPSettingsStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var mcpOAuth = MCPOAuthManager()
    @ObservationIgnored private(set) lazy var mcp = MCPServerManager(oauth: mcpOAuth)
    @ObservationIgnored private(set) lazy var quickActionSettings = observingDefaults(QuickActionSettingsStore()) { $0.reload() }
    @ObservationIgnored private(set) lazy var customQuickActions: CustomQuickActionStore = {
        let store = CustomQuickActionStore()
        if settingsSession != nil { store.load() }
        return store
    }()
    @ObservationIgnored private(set) lazy var chatPresets = ChatPresetStore { [settings] in settings.aiEnabled }
    @ObservationIgnored private(set) lazy var chatGPTSubscription = ChatGPTSubscriptionManager()
    @ObservationIgnored private(set) lazy var installedAI = InstalledAIManager()
    @ObservationIgnored private(set) lazy var planUsage = PlanUsageMonitor()
    @ObservationIgnored private var appliedLaunchRevisions: [InstalledAIKind: Int] = [:]

    /// Settings' own process only: its line to the main app, which panes read and ask through.
    @ObservationIgnored private(set) var mainApp: MainAppLink?

    /// Set when a layout editor should open with Settings; the pane consumes it.
    var pendingWindowLayoutEdit: WindowLayoutEditRequest?
    /// The extension whose page should open with Settings; the pane consumes it.
    var pendingExtensionEdit: String?

    @ObservationIgnored private(set) lazy var snippetCoordinator = SnippetCoordinator(
        store: snippetsStore, listener: snippetListener, injector: textInjector,
        clipboardStore: clipboardStore, appIndex: appIndex, settings: settings,
        windowController: windowController, paletteCoordinator: paletteCoordinator,
        palette: palette,
        showMessage: { [unowned self] in self.showMessage($0, tone: $1) }, core: self)
    @ObservationIgnored private(set) lazy var dictationCoordinator = DictationCoordinator(
        settings: settings, hotKeys: hotKeys, models: dictationModels, injector: textInjector,
        audioDucker: dictationAudioDucker,
        confirmEnable: { [unowned self] in
            await self.confirm(
                title: String(localized: "Enable Dictation?"),
                message: String(
                    localized: """
                        Dictation needs microphone access. To paste into other apps, allow iFinder \
                        under “\(Permissions.appControlName)”. Audio is processed on this Mac.
                        """),
                symbol: "waveform", confirmTitle: String(localized: "Continue"), tone: .neutral,
                confirmRole: .standard)
        },
        showMessage: { [unowned self] in self.showMessage($0, tone: $1) })
    @ObservationIgnored private(set) lazy var quicklinkCoordinator = QuicklinkCoordinator(
        store: quicklinks, settings: settings,
        appIndex: appIndex, hotKeys: hotKeys, favorites: favorites,
        visibility: visibility, ranking: launcherRanking, aliases: aliases, palette: palette,
        clipboardHistory: { [unowned self] in self.snippetCoordinator.clipboardHistoryForExpansion() },
        effects: QuicklinkCoordinator.Effects(
            isPaletteVisible: { [unowned self] in self.windowController.isVisible },
            showPalette: { [unowned self] in self.paletteCoordinator.showPalette(mode: $0) },
            hidePalette: { [unowned self] in self.paletteCoordinator.hidePalette(restoreFocus: $0) },
            previousTarget: { [unowned self] in self.windowController.previousTarget },
            captureContext: { [unowned self] in
                self.textInjector.captureExpansionContext(target: $0, clipboardHistory: $1)
            },
            copySelection: { [unowned self] in await self.textInjector.copySelection(from: $0) },
            handlesDeepLink: { [unowned self] in self.deepLinkCoordinator.handles($0) },
            openDeepLink: { [unowned self] in self.deepLinkCoordinator.open($0, source: $1) },
            sendToMainApp: { [unowned self] action in
                guard let mainApp = self.mainApp else { return false }
                mainApp.send(action)
                return true
            },
            confirm: { [unowned self] title, message, symbol, confirmTitle, tone, role in
                await self.confirm(
                    title: title, message: message, symbol: symbol, confirmTitle: confirmTitle,
                    tone: tone, confirmRole: role)
            },
            showMessage: { [unowned self] in self.showMessage($0, tone: $1) },
            showNotice: { [unowned self] in
                await self.showNotice(title: $0, message: $1, symbol: $2, tone: $3)
            },
            reportFailure: { [unowned self] in
                await self.reportFailure(title: $0, message: $1, symbol: $2, recovery: $3)
            }))

    @ObservationIgnored private(set) lazy var paletteCoordinator = PaletteCoordinator(
        palette: palette, settings: settings, widgets: widgets, appIndex: appIndex,
        fileSearch: fileSearch, menuSearch: menuSearch, windowSwitch: windowSwitch,
        windowController: windowController)
    /// Its own window and lifecycle: neither coordinator shows or closes the other's surface.
    @ObservationIgnored private(set) lazy var settingsCoordinator = SettingsCoordinator(core: self)
    @ObservationIgnored private(set) lazy var onboardingCoordinator = OnboardingCoordinator(
        core: self)
    @ObservationIgnored private(set) lazy var systemActionCoordinator = SystemActionCoordinator(
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var uninstallCoordinator = UninstallCoordinator(
        session: uninstall, palette: palette, paletteCoordinator: paletteCoordinator,
        appIndex: appIndex, runningApps: runningApps, hotKeys: hotKeys, favorites: favorites,
        visibility: visibility, ranking: launcherRanking, aliases: aliases,
        operation: UninstallOperation(
            confirm: { [unowned self] title, message in
                await self.confirm(
                    title: title, message: message, symbol: "trash",
                    confirmTitle: String(localized: "Move to Trash"))
            },
            quit: AppLauncher.quitAwaitingExit,
            moveToTrash: UninstallRunner.moveToTrash,
            showNotice: { [unowned self] title, message in
                await self.showNotice(title: title, message: message, symbol: "trash", tone: .danger)
            },
            showMessage: { [unowned self] in self.showMessage($0) }),
        core: self)
    @ObservationIgnored private(set) lazy var windowCommandCoordinator = WindowCommandCoordinator(
        settings: settings, paletteCoordinator: paletteCoordinator, windowMover: windowMover,
        spaceSwitcher: spaceSwitcher, customSizes: customWindowSizes)
    @ObservationIgnored private(set) lazy var customWindowSizeCoordinator =
        CustomWindowSizeCoordinator(
            store: customWindowSizes, settings: settings, appIndex: appIndex, hotKeys: hotKeys,
            favorites: favorites, visibility: visibility, ranking: launcherRanking,
            aliases: aliases, core: self)
    @ObservationIgnored private(set) lazy var windowShortcutPresetCoordinator =
        WindowShortcutPresetCoordinator(hotKeys: hotKeys, core: self)
    @ObservationIgnored private(set) lazy var windowLayoutCoordinator = WindowLayoutCoordinator(
        store: windowLayouts, settings: settings, appIndex: appIndex, hotKeys: hotKeys,
        favorites: favorites, visibility: visibility, ranking: launcherRanking, aliases: aliases,
        paletteCoordinator: paletteCoordinator, settingsCoordinator: settingsCoordinator,
        core: self)
    @ObservationIgnored private(set) lazy var roomCoordinator = RoomCoordinator(
        store: rooms, minimums: roomMinimums, ledger: roomParking, session: roomSession,
        settings: settings, appIndex: appIndex, hotKeys: hotKeys, favorites: favorites,
        visibility: visibility, ranking: launcherRanking, aliases: aliases, palette: palette,
        paletteCoordinator: paletteCoordinator,
        hud: RoomHUDController(settings: settings, presenter: pillPresenter), core: self)
    @ObservationIgnored private(set) lazy var customCommandCoordinator = CustomCommandCoordinator(
        store: customCommands, settings: settings, appIndex: appIndex,
        paletteCoordinator: paletteCoordinator, settingsCoordinator: settingsCoordinator,
        hotKeys: hotKeys, favorites: favorites, visibility: visibility,
        ranking: launcherRanking, aliases: aliases, activationPolicy: activationPolicy, core: self)
    @ObservationIgnored private(set) lazy var appleShortcutCoordinator = AppleShortcutCoordinator(
        settings: settings, appIndex: appIndex, hotKeys: hotKeys, favorites: favorites,
        visibility: visibility, ranking: launcherRanking, aliases: aliases,
        paletteCoordinator: paletteCoordinator, core: self)
    /// Window state, not preferences: they ride `UserDefaults` like the active note's filename.
    private nonisolated static let noteFormattingBarKey = "notesFormattingBarExpanded"
    private nonisolated static let noteWindowFitsKey = "notesWindowFitsNote"
    @ObservationIgnored private(set) lazy var notesCoordinator = NotesCoordinator(
        store: notesStore,
        settings: settings,
        appIndex: appIndex,
        core: self,
        isFormattingBarExpanded: UserDefaults.standard.bool(forKey: Self.noteFormattingBarKey),
        saveFormattingBarExpanded: {
            UserDefaults.standard.set($0, forKey: Self.noteFormattingBarKey)
        },
        fitsWindowToNote: UserDefaults.standard.object(forKey: Self.noteWindowFitsKey) as? Bool ?? true,
        saveFitsWindowToNote: { UserDefaults.standard.set($0, forKey: Self.noteWindowFitsKey) })

    @ObservationIgnored private(set) lazy var launcherCoordinator = LauncherCoordinator(
        ranking: launcherRanking, windowController: windowController,
        paletteCoordinator: paletteCoordinator,
        settingsCoordinator: settingsCoordinator,
        customCommandCoordinator: customCommandCoordinator,
        systemActionCoordinator: systemActionCoordinator,
        quicklinkCoordinator: quicklinkCoordinator,
        windowCommandCoordinator: windowCommandCoordinator,
        windowLayoutCoordinator: windowLayoutCoordinator,
        snippetCoordinator: snippetCoordinator, fileSearchCoordinator: fileSearchCoordinator,
        menuSearchCoordinator: menuSearchCoordinator,
        windowSwitchCoordinator: windowSwitchCoordinator,
        notesCoordinator: notesCoordinator,
        calendarCoordinator: calendarCoordinator,
        core: self)
    @ObservationIgnored private(set) lazy var fallbackCoordinator = FallbackCoordinator(
        store: fallbacks, quicklinks: quicklinks, settings: settings, visibility: visibility,
        core: self)
    @ObservationIgnored private(set) lazy var clipboardCoordinator = ClipboardCoordinator(
        clipboardStore: clipboardStore, clipboardManager: clipboardManager, settings: settings,
        appIndex: appIndex, palette: palette, windowController: windowController,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var emojiCoordinator = EmojiCoordinator(
        index: emojiIndex, frequentEmoji: frequentEmoji, settings: settings, appIndex: appIndex,
        palette: palette, paletteCoordinator: paletteCoordinator)
    @ObservationIgnored private(set) lazy var calculatorCoordinator = CalculatorCoordinator(
        calcHistory: calcHistory, paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var calendarCoordinator = CalendarCoordinator(
        store: calendarStore, clock: meetingClock, appIndex: appIndex, settings: settings,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var fileSearchCoordinator = FileSearchCoordinator(
        settings: settings, appIndex: appIndex, session: fileSearch, indexer: fileIndexer,
        palette: palette, paletteCoordinator: paletteCoordinator,
        windowController: windowController, core: self)
    @ObservationIgnored private(set) lazy var menuSearchCoordinator = MenuSearchCoordinator(
        settings: settings, appIndex: appIndex, session: menuSearch, palette: palette,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var windowSwitchCoordinator = WindowSwitchCoordinator(
        settings: settings, appIndex: appIndex, session: windowSwitch, palette: palette,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var cameraCoordinator = CameraCoordinator(core: self)
    @ObservationIgnored private(set) lazy var dictionaryCoordinator = DictionaryCoordinator(
        paletteCoordinator: paletteCoordinator)
    @ObservationIgnored private(set) lazy var quickActionCoordinator = QuickActionCoordinator(
        settings: settings, store: quickActionSettings, customActions: customQuickActions,
        injector: textInjector, appIndex: appIndex, hotKeys: hotKeys, favorites: favorites,
        visibility: visibility, ranking: launcherRanking, aliases: aliases,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var cloudSyncCoordinator = CloudSyncCoordinator(core: self)
    @ObservationIgnored private(set) lazy var mcpCoordinator = MCPCoordinator(
        settings: settings, store: mcpSettings, manager: mcp, core: self)
    /// Its own window and lifecycle, like Settings; Quick AI is the palette's half of the feature.
    @ObservationIgnored private(set) lazy var aiChatCoordinator = AIChatCoordinator(
        chats: aiChats, settings: settings, appIndex: appIndex,
        paletteCoordinator: paletteCoordinator, settingsCoordinator: settingsCoordinator,
        core: self)
    @ObservationIgnored private(set) lazy var planUsageCoordinator = PlanUsageCoordinator(
        monitor: planUsage, settings: settings, aiSettings: aiSettings, installedAI: installedAI,
        subscription: chatGPTSubscription, core: self)
    @ObservationIgnored private(set) lazy var quickAICoordinator = QuickAICoordinator(
        chats: aiChats, settings: settings, palette: palette,
        paletteCoordinator: paletteCoordinator, core: self)
    @ObservationIgnored private(set) lazy var deepLinkCoordinator = DeepLinkCoordinator(
        scheme: AppURLScheme.current, settings: settings, hotKeys: hotKeys,
        settingsCoordinator: settingsCoordinator, core: self)

    /// Main app only: Settings reads the records through `MainAppStatus`.
    @ObservationIgnored private(set) lazy var installedExtensions = InstalledExtensionStore()
    @ObservationIgnored private lazy var extensionFiles = ExtensionFileAccess(
        installed: installedExtensions,
        confirmTrash: { [unowned self] url in
            await dialogs.confirm(
                title: String(localized: "Move “\(url.lastPathComponent)” to Trash?"), message: url.path,
                symbol: "trash", tone: .danger, confirmTitle: String(localized: "Move to Trash"),
                confirmRole: .destructive)
        },
        chooseApplication: { [unowned self] file, names, defaultIndex in
            await dialogs.chooseApplication(for: file, names: names, defaultIndex: defaultIndex)
        })
    @ObservationIgnored private(set) lazy var extensionAuthorization = ExtensionAuthorizationManager(
        installed: installedExtensions,
        presentDeviceCode: { [unowned self] code, url, onCancel in
            dialogs.presentDeviceCode(code, at: url, onCancel: onCancel)
        }
    ) { [weak self] id in
        self?.extensionCoordinator.clearSnapshots(for: id)
    }
    @ObservationIgnored private lazy var extensionClipboard = ExtensionClipboard(
        pasteboard: .general, directory: AppPaths.caches().appending(path: "ExtensionClipboard"))
    /// Main app only: Settings' process reads the switches but never runs an extension.
    @ObservationIgnored private(set) lazy var extensions: ExtensionManager = ExtensionManager(
        installed: installedExtensions,
        snapshots: extensionSnapshots,
        hostCalls: ExtensionHostCallRunner(
            closePalette: { [unowned self] in paletteCoordinator.hidePalette() },
            openPermissionSettings: { [unowned self] in
                paletteCoordinator.hidePalette(restoreFocus: false)
                settingsCoordinator.showSettings(tab: .permissions)
            },
            openSettings: { [unowned self] in openExtensionSettings($0) },
            launch: { [unowned self] in
                extensionCoordinator.launch($0, arguments: $1, context: $2, inBackground: $3)
            },
            setSubtitle: { [unowned self] in extensionCoordinator.setSubtitle($1, for: $0) },
            invalidateMenuBar: { [unowned self] in extensionCoordinator.invalidateMenuBarSnapshot($0) },
            showMessage: { [unowned self] in showMessage($0) },
            presentConfirmation: { [unowned self] title, message, destructiveLabel, onChoice in
                dialogs.presentDestructiveConfirmation(
                    title: title, message: message, destructiveLabel: destructiveLabel, onChoice: onChoice)
            },
            presentToast: { [unowned self] toast, announce, onDismiss in
                let id = UUID()
                messageHUD.showToast(toast, id: id, announce: announce, onDismiss: onDismiss)
                return { [unowned self] in messageHUD.dismissToast(id) }
            },
            deadlines: extensionDeadlines,
            power: extensionPower,
            authorization: extensionAuthorization,
            files: extensionFiles,
            pasteTarget: { [unowned self] in paletteCoordinator.pasteTarget },
            paste: { [unowned self] in extensionCoordinator.paste($0, into: $1) },
            selectedText: { [unowned self] in extensionCoordinator.selectedText },
            clipboard: extensionClipboard,
            filePasteTarget: { [unowned self] in extensionCoordinator.filePasteTarget(for: $0, action: $1) },
            processes: ExtensionProcessController(
                protectedProcessIDs: { [weak self] in self?.extensions.workerProcessIdentifiers ?? [] },
                confirm: { [unowned self] title, targets, action in
                    await dialogs.choose(
                        title: title, message: targets, symbol: nil, tone: .danger,
                        options: [
                            DialogAction(title: action, role: .destructive),
                            DialogAction(title: String(localized: "Cancel"), role: .cancel)
                        ],
                        defaultIndex: 1) == 0
                })),
        openSettings: { [unowned self] in openExtensionSettings($0) },
        showMessage: { [unowned self] in showMessage($0, tone: $1) })
    /// Both processes read the launcher subtitles; only the main app writes.
    @ObservationIgnored private(set) lazy var extensionSnapshots = ExtensionSnapshotStore(
        readOnly: ProcessRole.current == .settings)
    @ObservationIgnored private(set) lazy var extensionDeadlines = ExtensionDeadlineScheduler { [weak self] in
        self?.extensionCoordinator.updateCountdowns()
    }
    @ObservationIgnored private(set) lazy var extensionPower: ExtensionPowerScheduler = {
        let power = ExtensionPowerScheduler(
            runningBundleIDs: { [runningApps] in runningApps.runningBundleIDs })
        runningApps.onBundleIDsChange = { [weak power] in power?.reconcile() }
        return power
    }()
    /// Both processes: Settings lists the commands, and only the main app runs them.
    @ObservationIgnored private(set) var hasInitializedExtensionCoordinator = false
    @ObservationIgnored private(set) lazy var extensionCoordinator: ExtensionCoordinator = {
        hasInitializedExtensionCoordinator = true
        let coordinator = ExtensionCoordinator(
            settings: settings, appIndex: appIndex, palette: palette,
            paletteCoordinator: paletteCoordinator, files: extensionFiles,
            quickLook: windowController.quickLook, core: self)
        if ProcessRole.current == .main {
            track(
                coordinator, { _ = $0.bundles },
                reproject: { $0.extensionCoordinator.applyBackground() })
        }
        return coordinator
    }()

    @ObservationIgnored private var hasInitializedWindowController = false
    @ObservationIgnored private lazy var windowController: PaletteWindowController = {
        hasInitializedWindowController = true
        return PaletteWindowController(core: self)
    }()
    /// Every pill shares this panel, so a later one replaces the earlier rather than stacking.
    @ObservationIgnored private lazy var pillPresenter = HUDPresenter(
        anchor: .edgeInset(Theme.Size.hudEdgeOffset), dwell: Theme.Duration.messageHUD,
        screen: { [settings] in settings.openOnCursorScreen ? .underCursor : .primary })
    @ObservationIgnored private lazy var messageHUD = MessageHUDController(
        settings: settings, presenter: pillPresenter)
    private(set) var isShowingDialog = false
    /// A link that launched the app can arrive before `start` wires anything; it waits, then runs.
    @ObservationIgnored private var pendingURLs: [URL]? = []
    var isDimmingPaletteForDialog: Bool { isShowingDialog && windowController.isVisible }
    @ObservationIgnored private lazy var dialogs = DialogController(
        settings: settings,
        onPresentationChanged: { [weak self] isPresenting in
            guard let self else { return }
            isShowingDialog = isPresenting
        })
    @ObservationIgnored private lazy var healthTicker = HealthTicker()
    /// Resolved once by AppKit, so it is what this process shows until it relaunches.
    private let launchLocalization = Bundle.main.preferredLocalizations.first
    private var relaunchRequested = false

    private init() {}

    private func observingDefaults<Store>(_ store: Store, reload: @escaping (Store) -> Void) -> Store {
        settingsSession?.onDefaultsChange { reload(store) }
        return store
    }

    func start(launchedByUser: Bool) {
        Signposts.interval("AppCore.start") {
            NSApp.setActivationPolicy(.accessory)
            dictationAudioDucker.recover()
            load()
            loadHotKeys()
            pinnedEmoji.onPersistenceFailure = { [weak self] in
                self?.showMessage(String(localized: "Couldn't save Emoji & Symbols pins"), tone: .danger)
            }

            clipboardCoordinator.applyEnabled()
            privateVault.onItemVaulted = { [weak self] path, isDirectory in
                guard let self else { return }
                self.contentIndex.purgePath(path, isDirectory: isDirectory)
                self.videoScenes.forgetPath(path, isDirectory: isDirectory)
                self.fileSearchHistory.removePrefix(path: path)
                let removed = self.favorites.files(homeDirectory: FileManager.default.homeDirectoryForCurrentUser)
                    .filter { $0.id == path || (isDirectory && $0.id.hasPrefix(path + "/")) }
                self.favorites.remove(keys: Set(removed.map(\.favoriteKey)))
                self.fileSearch.refresh(clearResults: true)
                self.fileIndexer.rebuild()
                FilePreviewThumbnail.purgePreviews()
                ImageThumbnail.purgePreviews()
                VideoFrameThumbnailCache.purge()
            }
            privateVault.onOpenViewer = { [weak self] key, title, fileName, payload in
                guard let self else { return }
                self.privateVaultViewer.show(
                    key: key, title: title, fileName: fileName, payload: payload, activation: self.activationPolicy)
                self.updateVaultIdleWatch()
            }
            privateVault.onDismissPreview = { [weak self] in
                guard let self, self.hasInitializedPrivateVaultViewer else { return }
                self.privateVaultViewer.close()
            }
            track(privateVault, { _ = $0.status.isUnlocked }, reproject: { $0.updateVaultIdleWatch() })
            updateVaultIdleWatch()
            privateVault.onLocked = { [weak self] in
                guard let self else { return }
                self.palette.resetVaultNavigation()
                if self.palette.mode == .privateVault { self.palette.returnToLauncher(clearQuery: true) }
                if self.hasInitializedPrivateVaultViewer { self.privateVaultViewer.close() }
                if self.hasInitializedVaultScanner { self.vaultScanner.clearResults() }
            }
            fileSearchCoordinator.applyPolicy()
            fileSearchCoordinator.applyEnabled()
            windowSwitchCoordinator.applyEnabled()
            menuSearchCoordinator.applyEnabled()
            notesCoordinator.applyEnabled()
            aiChatCoordinator.applyEnabled()
            planUsageCoordinator.applyEnabled()
            mcpCoordinator.applyEnabled()
            customQuickActions.onChange = { [weak self] _ in
                self?.quickActionCoordinator.applyCustomQuickActionsPresence()
            }
            quickActionCoordinator.applyEnabled()
            customCommands.onChange = { [weak self] _ in
                self?.customCommandCoordinator.applyCustomCommandsPresence()
            }
            customCommandCoordinator.applyCustomCommandsPresence()
            applyWindowCommandsPresence()
            customWindowSizes.onChange = { [weak self] _ in
                self?.customWindowSizeCoordinator.applyCustomWindowSizesPresence()
            }
            customWindowSizeCoordinator.applyCustomWindowSizesPresence()
            windowLayouts.onChange = { [weak self] _ in
                self?.windowLayoutCoordinator.applyWindowLayoutsPresence()
            }
            windowLayoutCoordinator.applyWindowLayoutsPresence()
            rooms.onChange = { [weak self] _ in self?.roomCoordinator.applyRoomsPresence() }
            roomCoordinator.applyRoomsPresence()
            // A crash can leave windows parked off-screen; they come home before anything else.
            roomCoordinator.recoverParkedWindows()
            quicklinks.onChange = { [weak self] _ in
                self?.quicklinkCoordinator.applyQuicklinksPresence()
            }
            quicklinkCoordinator.applyQuicklinksPresence()
            appleShortcutCoordinator.applyPresence()
            var lastLibraryRefresh = ContinuousClock.now
            paletteCoordinator.onLauncherShown = { [weak self] in
                guard let self, ContinuousClock.now - lastLibraryRefresh >= .seconds(2) else { return }
                lastLibraryRefresh = .now
                self.appleShortcutCoordinator.refresh()
                if self.settings.extensionsEnabled || self.hasInitializedExtensionCoordinator {
                    self.extensionCoordinator.refresh()
                }
            }
            paletteCoordinator.onScreenOpening = { [weak self] mode in
                switch mode {
                case .launcher, .calculatorHistory: self?.currencyRates.prepareCache()
                case .emoji: self?.emojiIndex.start(languages: SystemLanguages.preferred)
                case .menuSearch: self?.menuSearchCoordinator.load()
                case .switchWindows: self?.windowSwitchCoordinator.load()
                case .rooms, .roomWindows: self?.roomCoordinator.load()
                default: break
                }
            }
            calendarCoordinator.applyEnabled()
            if settings.extensionsEnabled {
                extensionCoordinator.applySettings()
                extensionClipboard.startCleanup()
            }
            emojiCoordinator.applyEnabled()

            hyperKey.healthTicker = healthTicker
            hotKeys.modifierTapMonitor.healthTicker = healthTicker

            hotKeys.onTogglePalette = { [weak self] in self?.paletteCoordinator.togglePalette() }
            hotKeys.onDictationPressed = { [weak self] in self?.dictationCoordinator.pressed() }
            hotKeys.onDictationReleased = { [weak self] in self?.dictationCoordinator.released() }
            hotKeys.onDictationCancelled = { [weak self] in self?.dictationCoordinator.cancel() }
            hotKeys.onRunCommand = { [weak self] id in self?.launcherCoordinator.runCommand(id) }
            hotKeys.onRunCustomCommand = { [weak self] id in
                self?.customCommandCoordinator.runCustomCommand(id: id)
            }
            hotKeys.onRunSystemAction = { [weak self] id in
                self?.systemActionCoordinator.runSystemAction(id: id)
            }
            hotKeys.onRunWindowCommand = { [weak self] id in
                self?.windowCommandCoordinator.runWindowCommand(id: id)
            }
            hotKeys.onRunWindowLayout = { [weak self] id in
                self?.windowLayoutCoordinator.runWindowLayout(id: id)
            }
            hotKeys.onEnterRoom = { [weak self] id in self?.roomCoordinator.enterRoom(id: id) }
            hotKeys.onRunCustomWindowSize = { [weak self] id in
                self?.windowCommandCoordinator.runCustomWindowSize(id: id)
            }
            hotKeys.onActivateMoodMode = { [weak self] id in
                guard let self else { return }
                Task { await self.moodModes.activate(modeID: id) }
            }
            hotKeys.onOpenQuicklink = { [weak self] id in
                self?.quicklinkCoordinator.openQuicklinkFromHotKey(id: id)
            }
            hotKeys.onRunQuickAction = { [weak self] id in
                self?.quickActionCoordinator.run(id: id)
            }
            hotKeys.onRunAppleShortcut = { [weak self] id in
                self?.appleShortcutCoordinator.run(id: id)
            }
            hotKeys.onRunExtensionCommand = { [weak self] id in self?.extensionCoordinator.run(id) }
            hotKeys.onExpandSnippet = { [weak self] id in
                self?.snippetCoordinator.expandSnippetFromHotKey(id: id)
            }
            appIndex.onScan = { [weak self] in
                guard let self else { return }
                hotKeys.removeAppBindings(where: appIndex.isUninstalled)
                // After the first scan, so the file's apps and panes have entries to match.
                if settings.settingsFileEnabled, settingsFile == nil {
                    startSettingsFile(importing: true)
                } else {
                    let issues = settingsBindings.launcher.applyInstalled()
                    if settingsFile != nil { reportSettingsFileIssues(issues) }
                }
                cloudSyncCoordinator.appIndexDidScan()
            }
            hotKeys.allowsAction = { [weak self] in self?.allowsHotKeyAction($0) ?? false }
            SystemActionRunner.onAsyncFailure = { [weak self] id, failure in
                self?.systemActionCoordinator.presentSystemActionFailure(id: id, failure: failure)
            }
            hotKeys.activate()
            trackHotKeyAllowance()
            // After `hotKeys.start`: Secure Input equivalents are built from the loaded bindings.
            hyperKey.onProblem = { [weak self] in self?.showMessage($0, tone: .danger) }
            hyperKey.start()

            timer.onMessage = { [weak self] message in self?.showMessage(message) }
            timerNotch.start()
            moodModes.onRemovedModeIDs = { [weak self] ids in
                for id in ids { self?.hotKeys.setBinding(nil, for: .moodMode(id: id)) }
            }
            moodModes.awakeUntil = { [weak self] in self?.launcherUtilities.awakeUntil }
            moodModes.lockPrivateVault = { [weak self] in
                self?.privateVault.lock(closingViewer: true)
            }
            moodModes.setKeepAwake = { [weak self] minutes in
                self?.launcherUtilities.setKeepAwake(minutes: minutes)
            }
            moodModes.showMessage = { [weak self] message, tone in
                self?.showMessage(message, tone: tone)
            }
            launcherUtilities.timer = timer
            launcherUtilities.bluetoothSwitcher = bluetoothSwitcher
            launcherUtilities.moodModes = moodModes
            launcherUtilities.screenOCROverlay = screenOCROverlay
            launcherUtilities.isToolVisible = { [weak self] id in
                guard let self else { return true }
                return self.palette.invokedTool == id || self.visibility.isItemVisible(CommandCatalog.makeEntry(id))
            }

            snippetsStore.onSnapshot = { [weak self] snapshot in
                guard let self else { return }
                self.snippetCoordinator.applySnippetsLauncherPresence()
                self.snippetListener.update(snapshot.records)
                self.hotKeys.removeSnippetBindings(keeping: snapshot.fileIDs)
            }
            // Off out of the box, so an unused feature costs no load, watcher or tap.
            if settings.snippetsEnabled { snippetCoordinator.startSnippetKeywordListener() }
            // Unconditional: a disabled feature has to take its command rows down with it.
            snippetCoordinator.applySnippetsLauncherPresence()

            observeFeatureSwitches()

            if !OnboardingState.hasOnboarded {
                onboardingCoordinator.showOnboarding()
            } else if launchedByUser {
                paletteCoordinator.showPalette(mode: .launcher)
            }
        }
        openPendingURLs()
    }

    /// Both roles apply the same window preferences and shortcut formatting.
    func attachSettings(_ session: SettingsCore, link: MainAppLink) {
        settingsSession = session
        mainApp = link
        loadPresentation()
        hotKeys.onBindingEdit = { [weak link] action, binding in
            link?.send(.setShortcut(action, binding))
        }
        hotKeys.reloadBindings()
    }

    private func load() {
        loadPresentation()
        appIndex.start(settings: settings)
        Task { await appIndex.refresh() }
        configureInstalledAI()
        // Before hotKeys.load even when off, because pruning reads both stores.
        customQuickActions.load()
        quicklinks.load()
        if settings.snippetsEnabled { Task { await snippetsStore.start() } }
        track({ _ = $0.snippetsFolder }, reproject: { $0.applySnippetsFolder() })
    }

    func configureInstalledAI() {
        installedAI.launchSettings = { [aiSettings] in aiSettings.launch(for: $0) }
        chatGPTSubscription.launchSettings = { [aiSettings] in aiSettings.launch(for: .codex) }
    }

    private func loadPresentation() {
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 250])
        applyAppearance()
        applyMotion()
        applyIconStyle()
        observeEffectiveAppearance()
        observeMemoryPressure()
        hotKeys.displayName = { [weak self] action in self?.hotKeyDisplayName(for: action) }
        hotKeys.dictationEnabled = settings.dictationEnabled
        hotKeys.dictationHoldToTalk = settings.dictationMode == .pushToTalk
        KeyShortcut.displayedHyperChord = { [settings] in
            guard settings.hyperKey != .none else { return nil }
            return KeyShortcut.hyperChord(includesShift: settings.hyperKeyIncludesShift)
        }
        observeSharedSettings()
    }

    private func loadHotKeys() {
        hotKeys.load(
            customCommandIDs: Set(customCommands.commands.map(\.id)),
            quicklinkIDs: quicklinks.isAvailable ? Set(quicklinks.quicklinks.map(\.id)) : nil,
            windowLayoutIDs: Set(windowLayouts.layouts.map(\.id)),
            windowRoomIDs: Set(rooms.rooms.map(\.id)),
            customWindowSizeIDs: Set(customWindowSizes.sizes.map(\.id)),
            quickActionIDs: customQuickActions.isAvailable ? Set(customQuickActions.actions.map(\.id)) : nil,
            moodModeIDs: Set(moodModes.modes.map(\.id)))
    }

    private func openPendingURLs() {
        let waiting = pendingURLs ?? []
        pendingURLs = nil
        waiting.forEach(handleOpenURL)
    }

    func handleReopen() {
        if settingsCoordinator.focusExisting() { return }
        if aiChatCoordinator.focusExisting() { return }
        if onboardingCoordinator.focusExisting() { return }
        if customCommandCoordinator.focusOutputWindow() { return }
        paletteCoordinator.showPalette(mode: .launcher, restoreAnyMode: true)
    }

    func handleOpenURL(_ url: URL) {
        if pendingURLs != nil {
            pendingURLs?.append(url)
            return
        }
        guard deepLinkCoordinator.handles(url) else { return }
        deepLinkCoordinator.open(url)
    }

    func allowsHotKeyAction(_ action: HotKeyAction) -> Bool {
        guard visibility.allowsHotKey(action) else { return false }
        // A disabled feature drops its commands from the launcher; their shortcuts go too.
        switch action {
        case .dictation: return settings.dictationEnabled
        case .command(let id): return appIndex.isCommandEnabled(id)
        case .windowCommand, .customWindowSize, .windowLayout, .windowRoom:
            return settings.windowManagementEnabled
        case .customCommand(let id):
            return settings.customCommandsEnabled && customCommands.command(id: id)?.isEnabled == true
        // Snippets load after `start()`; observing `snippets` re-registers them once they arrive.
        case .snippet(let id):
            return settings.snippetsEnabled && snippetsStore.record(id: id)?.snippet.isEnabled == true
        case .quickAction: return settings.quickActionsEnabled && customQuickActions.isAvailable
        case .quicklink(let id):
            return settings.quicklinksEnabled && quicklinks.quicklink(id: id)?.isEnabled == true
        case .appleShortcut: return settings.appleShortcutsEnabled
        case .extensionCommand: return settings.extensionsEnabled
        case .moodMode(let id): return moodModes.modes.contains { $0.id == id }
        case .togglePalette, .app, .settingsPane, .systemAction: return true
        }
    }

    /// The store-backed half of the conflict message; `HotKeyManager` names the catalogs itself.
    private func hotKeyDisplayName(for action: HotKeyAction) -> String? {
        switch action {
        case .app(let bundleID):
            return appIndex.apps.first { $0.kind == .application && $0.bundleID == bundleID }?.name
        case .settingsPane(let bundleID):
            return appIndex.apps.first { $0.kind == .systemSettings && $0.bundleID == bundleID }?
                .name
        case .customCommand(let id):
            return customCommands.command(id: id)?.name
        case .quicklink(let id):
            return quicklinks.quicklink(id: id)?.name
        case .quickAction(let id):
            return customQuickActions.action(id: id)?.name
        case .windowLayout(let id):
            return windowLayouts.layout(id: id)?.name
        case .windowRoom(let id):
            return rooms.room(id: id)?.name
        case .customWindowSize(let id):
            return customWindowSizes.size(id: id)?.name
        case .moodMode(let id):
            return moodModes.modes.first { $0.id == id }?.name
        case .appleShortcut(let id):
            return appleShortcutCoordinator.name(of: id)
        case .extensionCommand(let id):
            return extensionCoordinator.name(of: id)
        case .snippet(let id):
            return snippetsStore.record(id: id)?.snippet.name
        case .togglePalette, .dictation, .command, .systemAction, .windowCommand:
            return nil
        }
    }

    func flushNotesForTermination() async {
        await notesCoordinator.prepareForTermination()
    }

    func stopDictationForTermination() async {
        if settings.dictationEnabled { dictationCoordinator.prepareForTermination() }
        if hasInitializedDictationAudioDucker {
            dictationAudioDucker.restoreImmediately()
            await dictationAudioDucker.waitForTransition()
        }
        await dictationModels.stop()
    }

    /// Idempotent: both switches are tracked, and either one flipping re-runs the whole decision.
    func applyClipboardTextSearch() {
        guard settings.clipboardEnabled, settings.clipboardTextSearchEnabled else {
            clipboardStore.onItemsChanged = nil
            clipboardStore.onSearchResultsChanged = nil
            clipboardStore.setTextSearchEnabled(false)
            clipboardTextIndexer?.stop()
            return
        }
        guard clipboardStore.setTextSearchEnabled(true) else {
            showMessage(
                String(localized: "Couldn't enable text recognition for clipboard history."),
                tone: .danger)
            return
        }
        clipboardStore.setTextSearchActive(palette.isVisible)
        // Kept across a disable: the indexer reschedules itself once a cancelled run winds down.
        let indexer =
            clipboardTextIndexer
            ?? ClipboardTextIndexer(store: clipboardStore, canRun: { ClipboardTextIndexer.isSystemIdle })
        clipboardTextIndexer = indexer
        clipboardStore.onItemsChanged = { [weak indexer] in indexer?.schedule() }
        clipboardStore.onSearchResultsChanged = { [weak self] query, previous, current in
            self?.clipboardCoordinator.followSearchResults(query: query, previous: previous, current: current)
        }
        indexer.start()
    }

    func relaunch() {
        guard !relaunchRequested else { return }
        relaunchRequested = true
        terminate()
    }

    /// AppKit's termination loop must start outside a Swift task or dispatch callback.
    func terminate() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { NSApp.terminate(nil) }
        }
    }

    func prepareForTermination() {
        if settings.dictationEnabled { dictationCoordinator.prepareForTermination() }
        settingsFile?.flush()
        cloudSyncCoordinator.flush()
        clipboardTextIndexer?.stop()
        if hasInitializedClipboardStore, clipboardStore.isOpen {
            clipboardStore.onItemsChanged = nil
            clipboardStore.onSearchResultsChanged = nil
            clipboardStore.close()
        }
        if hasInitializedEmojiIndex { emojiIndex.stop() }
        // Caps Lock first: its remap is the one teardown that outlives the process.
        hyperKey.prepareForTermination()
        extensionPower.stop()
        windowLayoutCoordinator.prepareForTermination()
        roomCoordinator.prepareForTermination()
        if hasInitializedInputSourceSwitcher { inputSourceSwitcher.endSession() }
        if hasInitializedTextInjector { textInjector.prepareForTermination() }
        if hasInitializedSnippetListener { snippetListener.stop() }
        snippetsStore.stop()
        if hasInitializedAIChats { aiChats.reset() }
        chatGPTSubscription.stop()
        mcpOAuth.stop()
        mcp.stop()
        installedAI.stop()
        if relaunchRequested { RelaunchRunner.relaunchAfterExit(Bundle.main.bundleURL) }
    }

    /// Only the tool whose own path or variables changed is checked again; the rest keep running.
    private func applyInstalledLaunches() {
        let revisions = aiSettings.launchRevisions
        let enabled =
            settings.aiEnabled || settings.quickActionsEnabled
            ? aiSettings.enabledInstalledProviders : []
        for kind in InstalledAIKind.allCases where appliedLaunchRevisions[kind] != revisions[kind] {
            guard enabled.contains(kind) else { continue }
            if kind == .codex {
                chatGPTSubscription.stop()
                chatGPTSubscription.refresh()
            } else {
                installedAI.refresh(kind: kind)
            }
        }
        appliedLaunchRevisions = revisions
    }

    @discardableResult
    func applyInstalledAILifecycle() -> Task<Void, Never> {
        let enabledKinds =
            settings.aiEnabled || settings.quickActionsEnabled
            ? aiSettings.enabledInstalledProviders : []
        var tasks: [Task<Void, Never>] = []
        if enabledKinds.contains(.codex) {
            tasks.append(
                chatGPTSubscription.phase == .idle
                    ? chatGPTSubscription.refresh()
                    : chatGPTSubscription.currentRefreshTask())
        } else {
            chatGPTSubscription.stop()
        }
        tasks.append(installedAI.ensure(enabledKinds: enabledKinds))
        return Task { for task in tasks { await task.value } }
    }

    /// Permissive guardrails: the text transformed is the reader's own, which `.default` refuses.
    func quickActionProvider(for action: QuickAction) throws -> any AIProvider {
        quickActionSettings.repairModel(
            against: aiSettings.connections, fallback: aiSettings.defaultModel)
        guard let selection = quickActionSettings.model(for: action) ?? aiSettings.defaultModel
        else {
            throw AIProviderError.unavailable(
                String(localized: "Choose a model in Settings \u{2192} Quick Actions."))
        }
        return try AIProviderFactory.make(
            selection: selection, settings: aiSettings, subscription: chatGPTSubscription,
            installedAI: installedAI,
            guardrails: .permissiveContentTransformations)
    }

    // MARK: - Feature switches

    /// Both roles: what a shown surface or a recorder's conflict check reads.
    private func observeSharedSettings() {
        track({ _ = $0.appearance }, reproject: { $0.applyAppearance() })
        track({ _ = $0.animationsEnabled }, reproject: { $0.applyMotion() })
        track({ _ = $0.iconStyle }, reproject: { $0.applyIconStyle() })
        track(
            {
                _ = $0.dictationEnabled
                _ = $0.dictationMode
            },
            reproject: {
                $0.hotKeys.dictationHoldToTalk = $0.settings.dictationMode == .pushToTalk
                $0.hotKeys.dictationEnabled = $0.settings.dictationEnabled
            })
    }

    private func observeFeatureSwitches() {
        track({ _ = $0.iCloudSyncEnabled }, reproject: { $0.cloudSyncCoordinator.applyEnabled() })
        track(
            {
                _ = $0.windowManagementEnabled
                _ = $0.windowManagementShowInLauncher
            },
            reproject: {
                $0.applyWindowCommandsPresence()
                $0.customWindowSizeCoordinator.applyCustomWindowSizesPresence()
            })
        track(
            {
                _ = $0.windowManagementEnabled
                _ = $0.windowLayoutsShowInLauncher
            }, reproject: { $0.windowLayoutCoordinator.applyWindowLayoutsPresence() })
        track(
            {
                _ = $0.windowManagementEnabled
                _ = $0.windowRoomsShowInLauncher
            }, reproject: { $0.roomCoordinator.applyEnabled() })
        track(
            {
                _ = $0.customCommandsEnabled
                _ = $0.customCommandsShowInLauncher
            }, reproject: { $0.customCommandCoordinator.applyCustomCommandsPresence() })
        track(
            {
                _ = $0.quicklinksEnabled
                _ = $0.quicklinksShowInLauncher
            }, reproject: { $0.quicklinkCoordinator.applyQuicklinksPresence() })
        track(
            { _ = $0.appleShortcutsEnabled },
            reproject: { $0.appleShortcutCoordinator.applyPresence() })
        track(
            { _ = $0.clipboardEnabled }, reproject: { $0.clipboardCoordinator.applyEnabled() })
        track(
            { _ = $0.clipboardTextSearchEnabled }, reproject: { $0.applyClipboardTextSearch() })
        track({ _ = $0.emojiEnabled }, reproject: { $0.emojiCoordinator.applyEnabled() })
        track({ _ = $0.fileSearchEnabled }, reproject: { $0.fileSearchCoordinator.applyEnabled() })
        track(
            { _ = $0.fileSearchShowInLauncher },
            reproject: { $0.fileSearchCoordinator.applyLauncherFiles() })
        // Two features, one switch: each coordinator gates only its own command and mode.
        track(
            { _ = $0.navigationEnabled },
            reproject: {
                $0.windowSwitchCoordinator.applyEnabled()
                $0.menuSearchCoordinator.applyEnabled()
            })
        track({ _ = $0.notesEnabled }, reproject: { $0.notesCoordinator.applyEnabled() })
        track(
            { _ = $0.notesShowsInMenuBar }, reproject: { $0.notesCoordinator.applyMenuBarItem() })
        track({ _ = $0.aiEnabled }, reproject: { $0.aiChatCoordinator.applyEnabled() })
        track({ _ = $0.aiEnabled }, reproject: { $0.planUsageCoordinator.applyEnabled() })
        track({ _ = $0.widgetLayout }) { core in
            if core.settings.extensionsEnabled || core.hasInitializedExtensionCoordinator {
                core.extensionCoordinator.applyWidgets()
            }
            core.widgets.layoutChanged()
            core.planUsageCoordinator.applyEnabled()
        }
        track(
            aiSettings, { _ = $0.usageMenuBarEnabled },
            reproject: { $0.planUsageCoordinator.applyEnabled() })
        track(
            { _ = $0.dictationIdleRelease },
            reproject: {
                $0.dictationModels.setIdleRelease($0.settings.dictationIdleRelease)
            })
        track(
            {
                _ = $0.aiEnabled
                _ = $0.mcpEnabled
            }, reproject: { $0.mcpCoordinator.applyEnabled() })
        track(
            { _ = $0.quickActionsEnabled },
            reproject: { $0.quickActionCoordinator.applyEnabled() })
        track({ _ = $0.calendarEnabled }, reproject: { $0.calendarCoordinator.applyEnabled() })
        track(
            {
                _ = $0.calendarShowInLauncher
                _ = $0.calendarLauncherLimit
            }, reproject: { $0.calendarCoordinator.publishEntries() })
        track({ _ = $0.calendarSpan }, reproject: { $0.calendarStore.reload() })
        track(
            {
                _ = $0.autoJoinMeetings
                _ = $0.menuBarEvents
                _ = $0.calendarMenuBarDisplay
                _ = $0.menuBarLinkedEventsOnly
                _ = $0.hideCurrentEvent
            }, reproject: { $0.calendarCoordinator.applyClock() })
        track(
            {
                _ = $0.fileSearchScopes
                _ = $0.fileSearchIncludesHiddenFiles
                _ = $0.fileSearchIgnorePatterns
                _ = $0.fileSearchRemovedDefaultPatterns
            }, reproject: { $0.fileSearchCoordinator.applyPolicy() })
        track(
            {
                _ = $0.fileContentSearchEnabled
                _ = $0.fileContentModelPath
                _ = $0.fileContentIndexOnBattery
            }, reproject: { $0.fileSearchCoordinator.applyContentSettings() })
        track({ _ = $0.snippetsEnabled }, reproject: { $0.snippetCoordinator.applySnippetsEnabled() })
        // Not a feature switch, but the same re-projection: a combo has the chord's ⇧ bit baked in.
        track({ _ = $0.hyperKeyIncludesShift }, reproject: { $0.applyHyperChord() })
        track(
            { _ = $0.snippetsShowInLauncher },
            reproject: { $0.snippetCoordinator.applySnippetsLauncherPresence() })
        track({ _ = $0.language }, reproject: { $0.offerLanguageRelaunch() })
        track({ _ = $0.interfaceSize }, reproject: { $0.windowController.applyInterfaceSize() })
        // Settings panes did these on change; settings.json can change them with no pane open.
        track(
            { _ = $0.clipboardRetention },
            reproject: { $0.clipboardCoordinator.applyRetention($0.settings.clipboardRetention) })
        track(aiSettings, { _ = $0.retention }, reproject: { $0.aiChatCoordinator.applyRetention() })
        track(aiSettings, { _ = $0.launchRevisions }, reproject: { $0.applyInstalledLaunches() })
        // Settings' process flips these, so the tools they start must follow here, not in a pane.
        track(
            {
                _ = $0.aiEnabled
                _ = $0.quickActionsEnabled
            }, reproject: { _ = $0.applyInstalledAILifecycle() })
        track(
            aiSettings, { _ = $0.enabledInstalledProviders },
            reproject: { _ = $0.applyInstalledAILifecycle() })
        track({ _ = $0.notesFolder }, reproject: { $0.applyNotesFolder() })
        track(
            {
                _ = $0.extensionsEnabled
                #if DEBUG
                    _ = $0.extensionDeveloperMode
                #endif
            },
            reproject: {
                if $0.settings.extensionsEnabled || $0.hasInitializedExtensionCoordinator {
                    $0.extensionCoordinator.applySettings()
                }
                if $0.settings.extensionsEnabled { $0.extensionClipboard.startCleanup() }
            })
        track(
            installedExtensions, { _ = $0.records },
            reproject: {
                if $0.settings.extensionsEnabled || $0.hasInitializedExtensionCoordinator {
                    $0.extensionCoordinator.applyBackground()
                }
            })
        trackChatRoute()
    }

    private func openExtensionSettings(_ extensionID: String) {
        paletteCoordinator.hidePalette(restoreFocus: false)
        settingsCoordinator.showSettings(tab: .extensions, handoff: .editExtension(id: extensionID))
    }

    /// `.system` resolves to `nil`, so AppKit follows macOS with nothing polling.
    private func applyAppearance() {
        NSApp.appearance = settings.appearance.nsAppearance
    }

    /// A built panel keeps the behaviour it was made with, so the live ones are re-pointed.
    private func applyMotion() {
        Motion.isEnabled = settings.animationsEnabled
        for case let panel as any AnimatedPanel in NSApp.windows {
            panel.followMotion()
        }
    }

    private func applyIconStyle() {
        IconCache.style.tilesFollowSystem = settings.iconStyle == .system
    }

    private var isLanguagePending: Bool { settings.language.rawValue != launchLocalization }

    private func offerLanguageRelaunch() {
        guard isLanguagePending else { return }
        Task {
            guard
                await confirm(
                    title: String(localized: "Relaunch iFinder?"),
                    message: String(localized: "The new language applies after iFinder relaunches."),
                    symbol: "globe", confirmTitle: String(localized: "Relaunch"), tone: .neutral,
                    confirmRole: .standard, dismissTitle: String(localized: "Later")),
                isLanguagePending
            else { return }
            relaunch()
        }
    }

    /// IconCache is told here, not from `applyAppearance()`, which never fires under `.system`.
    private func observeEffectiveAppearance() {
        // Synchronous on main, so no row can cache a tile under the outgoing appearance's key.
        appearanceObservation = NSApp.observe(\.effectiveAppearance, options: [.initial]) { app, _ in
            MainActor.assumeIsolated { IconCache.setDarkSurface(app.effectiveAppearance.isDark) }
        }
    }

    private func track(
        _ reads: @escaping @Sendable @MainActor (AppSettings) -> Void,
        reproject: @escaping @Sendable @MainActor (AppCore) -> Void
    ) {
        track(settings, reads, reproject: reproject)
    }

    /// Fires synchronously on main before the write lands, so the task re-arms and re-reads.
    private func track<Store: AnyObject & Sendable>(
        _ store: Store,
        _ reads: @escaping @Sendable @MainActor (Store) -> Void,
        reproject: @escaping @Sendable @MainActor (AppCore) -> Void
    ) {
        withObservationTracking {
            reads(store)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.track(store, reads, reproject: reproject)
                reproject(self)
            }
        }
    }

    /// Re-arms on whatever `allowsHotKeyAction` read: feature switches, visibility, dictation.
    private func trackHotKeyAllowance() {
        withObservationTracking {
            hotKeys.applyAllowance()
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackHotKeyAllowance() }
        }
    }

    /// A chat route that runs its own MCP client decides which servers iFinder runs itself.
    private func trackChatRoute() {
        let runsOwnTools = withObservationTracking {
            aiChatCoordinator.everyChatRunsItsOwnTools
        } onChange: { [weak self] in
            Task { @MainActor in self?.trackChatRoute() }
        }
        // Re-read on every streaming flush, so only a changed verdict reaches the servers.
        defer { chatsRunTheirOwnTools = runsOwnTools }
        guard let previous = chatsRunTheirOwnTools, previous != runsOwnTools else { return }
        mcpCoordinator.applyEnabled()
    }

    /// Without a Hyper key the chord means nothing, so a literal ⌃⌥⌘ combo is left as recorded.
    private func applyHyperChord() {
        guard settings.hyperKey != .none else { return }
        hotKeys.retargetHyperBindings(includesShift: settings.hyperKeyIncludesShift)
    }

    private func applySnippetsFolder() {
        let repository = Self.snippetsRepository(for: settings)
        Task { await snippetsStore.relocate(to: repository) }
    }

    private func applyNotesFolder() {
        let repository = Self.notesRepository(for: settings)
        Task { await notesStore.relocate(to: repository) }
    }

    static func snippetsRepository(for settings: AppSettings) -> SnippetRepository {
        SnippetRepository(
            snippetsDirectory: AppPaths.contentFolder(settings.snippetsFolder, named: "Snippets"))
    }

    private static func notesRepository(for settings: AppSettings) -> NotesRepository {
        NotesRepository(notesDirectory: AppPaths.contentFolder(settings.notesFolder, named: "Notes"))
    }

    private func applyWindowCommandsPresence() {
        let visible = settings.windowManagementEnabled && settings.windowManagementShowInLauncher
        appIndex.setWindowCommandsVisible(visible)
    }

    // MARK: - Settings file

    /// Mirrors settings into settings.json from now on; `importing` applies the file's own first.
    func startSettingsFile(importing: Bool) {
        guard settingsFile == nil else { return }
        let file = SettingsFileRepository(
            fileURL: AppPaths.settingsFile(), bindings: settingsBindings.bindings,
            commit: settingsBindings.commit)
        file.onIssues = { [weak self] issues in self?.reportSettingsFileIssues(issues) }
        settingsFile = file
        settings.settingsFileEnabled = true
        file.start(importing: importing)
    }

    /// Stops the mirror; the file stays on disk as last written.
    func stopSettingsFile() {
        settingsFile?.flush()
        settingsFile = nil
        settings.settingsFileEnabled = false
    }

    private func makeSettingsBindings() -> SettingsBindingSet {
        let shortcuts = HotKeySettingsFile(hotKeys: hotKeys)
        let launcher = LauncherSettingsFile(
            installedEntries: { [appIndex] in appIndex.apps }, aliases: aliases, visibility: visibility,
            shortcuts: shortcuts)
        let bindings = SettingsFileSchema.bindings(
            settings: settings, ai: aiSettings, quickActions: quickActionSettings,
            shortcuts: shortcuts, launcher: launcher,
            windowManagement: WindowManagementSettingsFile(
                sizes: customWindowSizes, layouts: windowLayouts, rooms: rooms, aliases: aliases,
                shortcuts: shortcuts),
            moodModes: moodModes)
        return SettingsBindingSet(bindings: bindings, commit: shortcuts.commit, launcher: launcher)
    }

    private func reportSettingsFileIssues(_ issues: [SettingsFileIssue]) {
        guard let summary = SettingsFileIssue.summary(issues) else { return }
        showMessage(summary, tone: .danger)
    }

    // MARK: - Dialogs, routed here so `dialogs` stays the single owner

    func showNotice(title: String, message: String, symbol: String, tone: DialogTone) async {
        await dialogs.notice(title: title, message: message, symbol: symbol, tone: tone)
    }

    /// `tone` styles the glyph, `confirmRole` the button; separate on purpose.
    func confirm(
        title: String, message: String?, symbol: String?, confirmTitle: String,
        tone: DialogTone = .danger, confirmRole: DialogAction.Role = .destructive,
        dismissTitle: String = String(localized: "Cancel")
    ) async -> Bool {
        await dialogs.confirm(
            title: title, message: message, symbol: symbol, tone: tone, confirmTitle: confirmTitle,
            confirmRole: confirmRole, dismissTitle: dismissTitle)
    }

    /// A question with more than two answers; the returned index is into `options`.
    func choose(
        title: String, message: String?, symbol: String?, options: [DialogAction],
        defaultIndex: Int, tone: DialogTone = .neutral
    ) async -> Int {
        await dialogs.choose(
            title: title, message: message, symbol: symbol, tone: tone, options: options,
            defaultIndex: defaultIndex)
    }

    /// A failure with one usable second option; `true` when the user takes it.
    func reportFailure(
        title: String, message: String, symbol: String, recovery: String?
    ) async
        -> Bool
    {
        await dialogs.reportFailure(
            title: title, message: message, symbol: symbol, recovery: recovery)
    }

    /// The transient success/info pill, so `messageHUD` stays single-owned alongside `dialogs`.
    func showMessage(_ message: String, tone: DialogTone = .success) {
        messageHUD.show(message: message, tone: tone)
    }

    /// The same pill with a spinner, for work the reader started and cannot otherwise see running.
    func showProgress(_ message: String, onCancel: (() -> Void)? = nil) {
        messageHUD.showProgress(message: message, onCancel: onCancel)
    }

    func hideProgress() {
        messageHUD.dismiss()
    }

    func pickVolume(current: Float32) async -> Float32? {
        await dialogs.pickVolume(current: current)
    }

    func fillSnippetArguments(
        snippetName: String, arguments: [SnippetTemplateEngine.MissingArgument]
    ) async -> [String: String]? {
        await dialogs.fillSnippetArguments(snippetName: snippetName, arguments: arguments)
    }

    func editClipboardText(_ text: String) async -> String? {
        await dialogs.editClipboardText(text)
    }
}
