import Foundation

/// A batch is a virtual folder. Each member keeps its own restore path, even when names collide.
struct VaultListing: Codable, Sendable {
    typealias Item = PrivateVaultService.Item

    struct Batch: Identifiable, Codable, Sendable {
        let name: String
        let count: Int
        let byteSize: Int64
        var id: String { "batch:\(name)" }
        var detail: String {
            let size = byteSize.formatted(.byteCount(style: .file))
            return "\(count.formatted()) \(count == 1 ? "item" : "items") · \(size)"
        }
    }

    let batches: [Batch]
    let items: [Item]

    init(batches: [Batch] = [], items: [Item] = []) {
        self.batches = batches
        self.items = items
    }

    init(status: PrivateVaultService.Status, batchFolder: String?, query: String) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let target: PrivateVaultService.VaultKind = status.viewingHiddenVault ? .hidden : .standard
        let visible = status.items.filter { status.isUnlocked && $0.vaultKind == target }
        if batchFolder == nil {
            let grouped = Dictionary(grouping: visible.compactMap { item in
                item.batchFolder.map { ($0, item.byteSize) }
            }, by: { $0.0 })
            batches = grouped.compactMap { name, members in
                guard needle.isEmpty || name.localizedStandardContains(needle) else { return nil }
                return Batch(name: name, count: members.count, byteSize: members.reduce(0) { $0 + $1.1 })
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        } else {
            batches = []
        }
        items = visible.filter { item in
            if let batchFolder, item.batchFolder != batchFolder { return false }
            if needle.isEmpty { return item.batchFolder == batchFolder }
            return item.originalName.localizedStandardContains(needle)
                || item.entries.contains { $0.relativePath.localizedStandardContains(needle) }
        }
    }

    struct Child: Identifiable, Codable, Sendable {
        enum Kind: Codable, Sendable {
            case subfolder(String)
            case file(PrivateVaultService.DirectoryEntry)
        }

        let id: String
        let name: String
        let byteSize: Int64
        let kind: Kind

        var isFolder: Bool {
            if case .subfolder = kind { return true }
            return false
        }
    }

    /// Merge explicit empty directories and paths inferred from older manifests.
    static func children(of folder: Item, at subpath: String, query: String) -> [Child] {
        let prefix = subpath.isEmpty ? "" : subpath + "/"
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var dirs = Set<String>()
        var children: [Child] = []
        func append(_ path: String, entry: PrivateVaultService.DirectoryEntry? = nil) {
            guard path.hasPrefix(prefix) else { return }
            let remainder = path.dropFirst(prefix.count)
            guard let first = remainder.split(separator: "/").first else { return }
            let name = String(first)
            guard needle.isEmpty || name.localizedStandardContains(needle) else { return }
            if let entry, !remainder.contains("/") {
                children.append(Child(id: entry.id, name: name, byteSize: entry.byteSize, kind: .file(entry)))
            } else if dirs.insert(name).inserted {
                let full = prefix + name
                children.append(Child(id: "dir:\(full)", name: name, byteSize: 0, kind: .subfolder(full)))
            }
        }
        for path in folder.directoryPaths { append(path) }
        for entry in folder.entries { append(entry.relativePath, entry: entry) }
        return children.sorted { lhs, rhs in
            if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}
