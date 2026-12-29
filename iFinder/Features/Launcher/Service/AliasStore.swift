import Foundation

/// The user's per-entry aliases, keyed like favorites and ranking by `preferenceKey`.
@MainActor
@Observable
final class AliasStore {
    private static let defaultsKey = "launcherAliases"
    private let defaults: UserDefaults

    private(set) var aliases: [String: String]
    /// AppIndex includes this in its result key, invalidating a ranking when an alias changes.
    private(set) var revision = 0
    @ObservationIgnored private var owners: [String: [String]] = [:]
    @ObservationIgnored private var ownersRevision: Int?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        aliases = Self.stored(in: defaults)
    }

    /// Adopts what another process stored, without writing it back.
    func reload() {
        let stored = Self.stored(in: defaults)
        guard stored != aliases else { return }
        aliases = stored
        revision &+= 1
    }

    private static func stored(in defaults: UserDefaults) -> [String: String] {
        defaults.dictionary(forKey: defaultsKey) as? [String: String] ?? [:]
    }

    func alias(for entryKey: String) -> String? { aliases[entryKey] }

    private static func lookupKey(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .caseInsensitive, locale: nil)
    }

    /// A table may display hundreds of fields. Build the reverse index once per edit,
    /// retaining every owner so a shared alias can still name the other item.
    func conflictingOwner(for alias: String, excluding entryKey: String? = nil) -> String? {
        let normalized = Self.lookupKey(alias)
        guard !normalized.isEmpty else { return nil }
        if ownersRevision != revision {
            owners.removeAll(keepingCapacity: true)
            for (key, value) in aliases {
                owners[Self.lookupKey(value), default: []].append(key)
            }
            ownersRevision = revision
        }
        return owners[normalized]?.lazy.filter { $0 != entryKey }.min()
    }

    /// A cell may change rows or receive a backup import during an edit.
    struct Edit: Equatable {
        let key: String
        let original: String?
    }

    func commit(_ text: String, editing edit: Edit) {
        guard alias(for: edit.key) == edit.original else { return }
        setAlias(text, for: edit.key)
    }

    /// Stored as typed — trimming here would eat the space mid-word — but blank still means none.
    func setAlias(_ alias: String, for entryKey: String) {
        let value = alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : alias
        guard aliases[entryKey] != value else { return }
        aliases[entryKey] = value
        revision &+= 1
        defaults.set(aliases, forKey: Self.defaultsKey)
    }

    func removeKeys(_ keys: Set<String>) {
        let remaining = aliases.filter { !keys.contains($0.key) }
        guard remaining.count != aliases.count else { return }
        aliases = remaining
        revision &+= 1
        defaults.set(aliases, forKey: Self.defaultsKey)
    }

    func replace(_ new: [String: String]) {
        // An import obeys the same rule as typing: blank means none, or it lands unclearable.
        aliases = new.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        revision &+= 1
        defaults.set(aliases, forKey: Self.defaultsKey)
    }
}
