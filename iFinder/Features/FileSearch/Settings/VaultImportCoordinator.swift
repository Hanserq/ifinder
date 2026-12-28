import FileIndexing
import Foundation

/// A confirmation refers to one scan and exactly the paths the owner selected.
struct VaultImportRequest: Codable, Sendable, Identifiable {
    let id: UUID
    let paths: [String]
    let target: PrivateVaultService.VaultKind
    let batchFolder: String?
    let scanID: UUID?

    init(
        paths: [String], target: PrivateVaultService.VaultKind, batchFolder: String? = nil,
        scanID: UUID? = nil
    ) {
        id = UUID()
        self.paths = paths
        self.target = target
        self.batchFolder = batchFolder
        self.scanID = scanID
    }

    var destination: String {
        let vault = target == .hidden ? "Hidden Vault" : "Private Vault"
        return [vault, batchFolder].compactMap { $0 }.joined(separator: "  ›  ")
    }

    var confirmationTitle: String {
        paths.count == 1 ? "Move this item into \(destination)?" : "Move \(paths.count.formatted()) items into \(destination)?"
    }

    var confirmationDetail: String {
        let source = paths.count == 1 ? "“\((paths[0] as NSString).lastPathComponent)”" : "Each item"
        return "\(source) will leave its original location after encryption and verification. You can restore each item from the vault. Stopping leaves completed moves in place."
    }
}

/// The main process owns the queue, so changing Settings panes cannot replay a confirmed move.
/// A failure stops the queue. Only items actually moved are removed from the review grid.
@MainActor
@Observable
final class VaultImportCoordinator {
    struct Progress: Codable, Equatable, Sendable {
        let id: UUID
        let target: PrivateVaultService.VaultKind
        let batchFolder: String?
        let total: Int
        var moved = 0
        var isRunning = true
        var isStopping = false
        var error: String?
        var failedFileName: String?
        var failedPath: String?

        var remaining: Int { max(0, total - moved) }
        var hasPartialCommitWarning: Bool {
            error?.hasPrefix("Saved an encrypted copy.") == true
        }

        var destination: String {
            let vault = target == .hidden ? "Hidden Vault" : "Private Vault"
            return [vault, batchFolder].compactMap { $0 }.joined(separator: "  ›  ")
        }
    }

    private(set) var progress: Progress?
    @ObservationIgnored private var task: Task<Void, Never>?

    func start(
        _ request: VaultImportRequest, vault: PrivateVaultService, scanner: NSFWContentScanner
    ) {
        guard task == nil, vault.status.isUnlocked, !request.paths.isEmpty else { return }
        progress = Progress(
            id: request.id, target: request.target, batchFolder: request.batchFolder, total: request.paths.count)
        guard vault.status.pendingRecoveryCode == nil, vault.status.migrationProgress == nil else {
            fail("Save the recovery code and finish any migration before moving items.")
            return
        }
        let folder: String?
        do {
            folder = try PrivateVaultService.normalizedBatchFolder(request.batchFolder)
        } catch {
            fail(error.localizedDescription)
            return
        }
        guard Set(request.paths).count == request.paths.count else {
            fail("Each item can be moved only once. Review the selection.")
            return
        }
        let reviewed = scanner.status
        if let scanID = request.scanID {
            guard !reviewed.isScanning, reviewed.scanID == scanID,
                Set(request.paths).isSubset(of: Set(reviewed.candidates.map(\.path)))
            else {
                fail("These scan results have changed. Review your selection again.")
                return
            }
        }
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                if progress?.id == request.id {
                    if progress?.isStopping == false,
                        (progress?.moved ?? 0) < request.paths.count,
                        progress?.error == nil
                    {
                        fail("Stopped before all items were moved. Remaining items stayed in place.")
                    }
                    progress?.isRunning = false
                    task = nil
                }
            }
            for path in request.paths {
                guard progress?.id == request.id else { return }
                guard !Task.isCancelled else { break }
                guard vault.status.isUnlocked else {
                    fail("Vault locked before remaining items were moved. Completed moves are saved.")
                    break
                }
                let url = URL(filePath: path)
                if let scanID = request.scanID {
                    guard scanner.status.scanID == scanID,
                        let candidate = scanner.status.candidates.first(where: { $0.path == path }),
                        candidate.isCurrent
                    else {
                        fail("A selected file changed since the scan. Scan the folder again.", failedPath: path)
                        break
                    }
                }
                let moved = await vault.addFileAsync(
                    from: url, moveOriginal: true, targetVault: request.target, batchFolder: folder)
                guard progress?.id == request.id else { return }
                guard moved else {
                    let rawError = vault.status.lastError?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let hasPartialCommit = rawError?.hasPrefix("Saved an encrypted copy.") == true
                    if hasPartialCommit, let rawError {
                        // Never suppress a committed-copy warning even if Stop fired simultaneously.
                        fail(rawError, failedPath: path)
                    } else if !vault.status.isUnlocked {
                        fail("Vault locked before remaining items were moved. Completed moves are saved.")
                    } else if Task.isCancelled || progress?.isStopping == true {
                        // Clean user cancellation: completed moves stay counted; unmoved items remain in review.
                    } else {
                        let reason = rawError.flatMap { $0.isEmpty ? nil : $0 }
                            ?? "Couldn’t move the selected item. It stayed in the review list."
                        fail(reason, failedPath: path)
                    }
                    break
                }
                progress?.moved += 1
                if request.scanID != nil { scanner.removeCandidates(paths: [path]) }
                await Task.yield()
            }
        }
    }

    private func fail(_ message: String, failedPath: String? = nil) {
        progress?.error = message
        progress?.failedPath = failedPath
        progress?.failedFileName = failedPath.map { ($0 as NSString).lastPathComponent }
        progress?.isRunning = false
    }

    func stop() {
        guard task != nil else { return }
        progress?.isStopping = true
        task?.cancel()
    }

    func reset() {
        task?.cancel()
        progress = nil
        task = nil
    }

    func dismiss() {
        if task == nil { progress = nil }
    }
}
