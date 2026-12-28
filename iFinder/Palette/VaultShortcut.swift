import Foundation

struct VaultShortcut: Equatable, Sendable {
    let hidden: Bool
    let filter: String

    static func parse(_ query: String) -> Self? {
        guard let separator = query.firstIndex(of: " ") else { return nil }
        let prefix = query[..<separator].lowercased()
        guard prefix == "pv" || prefix == "pvh" else { return nil }
        return Self(hidden: prefix == "pvh", filter: String(query[query.index(after: separator)...]))
    }
}
