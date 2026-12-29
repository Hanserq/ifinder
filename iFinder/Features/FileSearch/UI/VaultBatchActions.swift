import AppKit

extension FileBatchSelection where ID == String {
    func performVaultAction(
        _ action: FileBatchAction, visible: [String], revision: UInt64,
        isCurrent: @escaping @MainActor () -> Bool,
        execute: @escaping @MainActor (VaultBatchRequest) async -> VaultBatchReport,
        release: @escaping @MainActor (UUID) -> Void
    ) {
        let ids = visible.filter(checked.contains)
        guard !ids.isEmpty, ids.count == checked.count, !busy, let anchor = NSApp.keyWindow?.contentView else { return }
        run { [self] in
            let operation: VaultBatchRequest.Action
            switch action {
            case .move:
                guard let folder = Self.chooseDestination(String(localized: "Restore Here")),
                    !Task.isCancelled, isCurrent()
                else { return }
                operation = .move(folder)
            case .restore: operation = .restore
            case .share: operation = .share
            }
            let alert = NSAlert()
            if operation == .share {
                alert.messageText = String(localized: "Share \(ids.count) private items?")
                alert.informativeText = String(
                    localized: "The sharing service will receive decrypted copies. Temporary files are removed after sharing or locking. The originals stay encrypted.")
                alert.addButton(withTitle: String(localized: "Share…"))
            } else {
                alert.messageText = String(localized: "Restore \(ids.count) private items?")
                if case .move(let folder) = operation {
                    alert.informativeText = String(localized: "Restored items will leave the vault and be visible in \(folder.path).")
                } else {
                    alert.informativeText = String(localized: "Restored items will leave the vault and be visible in their original folders.")
                }
                alert.addButton(withTitle: String(localized: "Restore"))
            }
            alert.addButton(withTitle: String(localized: "Cancel")).keyEquivalent = "\u{1b}"
            guard !Task.isCancelled, isCurrent(), alert.runModal() == .alertFirstButtonReturn,
                !Task.isCancelled, isCurrent() else { return }
            let request = VaultBatchRequest(revision: revision, ids: ids, action: operation)
            defer { if operation == .share { release(request.id) } }
            let report = await execute(request)
            guard !Task.isCancelled else { return }
            if operation == .share {
                guard isCurrent(), report.shareURLs.count == ids.count else {
                    finish([], total: ids.count)
                    return
                }
                guard let success = await share.present(report.shareURLs, from: anchor),
                    !Task.isCancelled, isCurrent()
                else { return }
                finish(success ? ids : [], total: ids.count)
            } else {
                finish(report.completed, total: ids.count)
            }
        }
    }
}
