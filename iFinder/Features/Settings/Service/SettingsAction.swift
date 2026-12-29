import DictationCore
import Foundation

/// Work a pane asks of the main app, because the engine or surface it needs runs only there.
enum SettingsAction: Codable, Sendable {
    case previewTool(NativeToolExample)
    case resetLauncherRanking
    case inspectHyperKey(diagnostics: Bool)
    case restartHyperKey
    case relaunchForHyperKey
    case setICloudSyncEnabled(Bool)
    case setICloudSyncIncluded(SyncCategory, Bool)
    case refreshICloudSync
    case renameThisMac(String)
    case removeSyncDevice(String)
    case deleteICloudData
    case editCustomCommand(UUID?)
    case deleteCustomCommand(UUID)
    case editQuicklink(UUID?)
    case deleteQuicklink(UUID)
    case editSnippet(StoredSnippet.ID?)
    case createRoom
    case editRoomWindows(UUID)
    case deleteRoom(UUID)
    case enterRoom(UUID)
    case runWindowLayout(UUID)
    case deleteWindowLayout(UUID)
    case deleteCustomWindowSize(UUID)
    case deleteCustomQuickAction(UUID)
    case setShortcut(HotKeyAction, HotKeyBinding?)
    case clearClipboardHistory
    case rebuildFileIndex
    case refreshFileAccess
    case scanContentIndex
    case setContentIndexPaused(Bool)
    case clearContentIndex
    case downloadEmbeddingModel(EmbeddingModelID)
    case cancelEmbeddingModelDownload
    case removeEmbeddingModel(EmbeddingModelID)
    case refreshEmbeddingModels
    case unlockVault
    case unlockVaultWithRecovery(String)
    case dismissVaultRecoveryCode
    case lockVault
    case revealHiddenVault
    case enterHiddenVault
    case exitHiddenVault
    case moveVaultItemToKind(String, PrivateVaultService.VaultKind)
    case importVaultItems(VaultImportRequest)
    case cancelVaultImport
    case dismissVaultImport
    case openVaultItem(String, entryID: String?)
    case toggleVaultQuickLook(String, entryID: String?)
    case closeVaultQuickLook
    case revealVaultItem(String)
    case restoreVaultItem(String)
    case deleteVaultItem(String)
    case downloadNSFWModel(NSFWModelID)
    case cancelNSFWModelDownload
    case removeNSFWModel(NSFWModelID)
    case refreshNSFWModels
    case startVaultScan(folderPath: String, engine: NSFWScanEngine, sensitivity: Double)
    case cancelVaultScan
    case clearVaultScanResults
    case reloadCalendar
    case downloadDictationModel(DictationModel)
    case removeDictationModel(DictationModel)
    case cancelDictationDownload
    case refreshDictationModels
    case refreshInstalledAI(InstalledAIKind)
    case installedAILaunchChanged(InstalledAIKind)
    case discardUnsavedMCPServer(UUID)
    case setSettingsFile(SettingsFileChange)
    case discardBackup(UUID)
    case showOnboarding

    var presentsWindow: Bool {
        switch self {
        case .showOnboarding, .previewTool: true
        default: false
        }
    }
}

/// What the Backup pane decided about the settings file, after asking in its own window.
enum SettingsFileChange: Codable, Sendable {
    case stop
    case start(importing: Bool)
}
