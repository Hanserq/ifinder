import Foundation

/// Native zero-idle live web search & autocomplete service:
/// `g ` (Google), `yt ` (YouTube), `gh ` (GitHub), `wiki ` (Wikipedia),
/// `r ` (Reddit), `amz ` / `amazon ` (Amazon).
@MainActor
@Observable
final class WebSuggestService {
    nonisolated static let entryIDPrefix = "web-search:"

    enum Engine: String, Sendable {
        case google
        case youtube
        case github
        case wikipedia
        case reddit
        case amazon

        var displayName: String {
            switch self {
            case .google: "Google"
            case .youtube: "YouTube"
            case .github: "GitHub"
            case .wikipedia: "Wikipedia"
            case .reddit: "Reddit"
            case .amazon: "Amazon"
            }
        }

        var homeURL: URL {
            switch self {
            case .google: URL(string: "https://www.google.com")!
            case .youtube: URL(string: "https://www.youtube.com")!
            case .github: URL(string: "https://github.com")!
            case .wikipedia: URL(string: "https://en.wikipedia.org")!
            case .reddit: URL(string: "https://www.reddit.com")!
            case .amazon: URL(string: "https://www.amazon.com")!
            }
        }

        var icon: EntryIcon {
            switch self {
            case .google: .tile(symbol: "magnifyingglass", tint: .blue)
            case .youtube: .tile(symbol: "play.rectangle.fill", tint: .red)
            case .github: .tile(symbol: "chevron.left.forwardslash.chevron.right", tint: .graphite)
            case .wikipedia: .tile(symbol: "book.pages.fill", tint: .gray)
            case .reddit: .tile(symbol: "bubble.left.and.text.bubble.right.fill", tint: .orange)
            case .amazon: .tile(symbol: "cart.fill", tint: .yellow)
            }
        }

        var supportsLiveSuggest: Bool {
            switch self {
            case .google, .youtube, .wikipedia: true
            case .github, .reddit, .amazon: false
            }
        }

        func searchURL(for term: String) -> URL? {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            var components = URLComponents()
            components.scheme = "https"
            switch self {
            case .google:
                components.host = "www.google.com"
                components.path = "/search"
                components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
            case .youtube:
                components.host = "www.youtube.com"
                components.path = "/results"
                components.queryItems = [URLQueryItem(name: "search_query", value: trimmed)]
            case .github:
                components.host = "github.com"
                components.path = "/search"
                components.queryItems = [
                    URLQueryItem(name: "q", value: trimmed),
                    URLQueryItem(name: "type", value: "repositories")
                ]
            case .wikipedia:
                components.host = "en.wikipedia.org"
                components.path = "/w/index.php"
                components.queryItems = [URLQueryItem(name: "search", value: trimmed)]
            case .reddit:
                components.host = "www.reddit.com"
                components.path = "/search/"
                components.queryItems = [URLQueryItem(name: "q", value: trimmed)]
            case .amazon:
                components.host = "www.amazon.com"
                components.path = "/s"
                components.queryItems = [URLQueryItem(name: "k", value: trimmed)]
            }
            return components.url
        }

        fileprivate func suggestURL(for term: String) -> URL? {
            var components = URLComponents()
            components.scheme = "https"
            switch self {
            case .google:
                components.host = "suggestqueries.google.com"
                components.path = "/complete/search"
                components.queryItems = [
                    URLQueryItem(name: "client", value: "firefox"),
                    URLQueryItem(name: "q", value: term)
                ]
            case .youtube:
                components.host = "suggestqueries.google.com"
                components.path = "/complete/search"
                components.queryItems = [
                    URLQueryItem(name: "client", value: "firefox"),
                    URLQueryItem(name: "ds", value: "yt"),
                    URLQueryItem(name: "q", value: term)
                ]
            case .wikipedia:
                components.host = "en.wikipedia.org"
                components.path = "/w/api.php"
                components.queryItems = [
                    URLQueryItem(name: "action", value: "opensearch"),
                    URLQueryItem(name: "format", value: "json"),
                    URLQueryItem(name: "limit", value: "8"),
                    URLQueryItem(name: "search", value: term)
                ]
            default:
                return nil
            }
            return components.url
        }
    }

    struct ParsedQuery: Equatable, Sendable {
        let engine: Engine
        let term: String
    }

    private(set) var suggestions: [String] = []
    private var activeParsed: ParsedQuery?
    @ObservationIgnored private var fetchTask: Task<Void, Never>?

    private static let prefixes: [(prefix: String, engine: Engine)] = [
        ("amazon ", .amazon),
        ("wiki ", .wikipedia),
        ("amz ", .amazon),
        ("yt ", .youtube),
        ("gh ", .github),
        ("g ", .google),
        ("r ", .reddit)
    ]

    static func parse(_ rawQuery: String) -> ParsedQuery? {
        let lower = rawQuery.lowercased()
        for entry in prefixes where lower.hasPrefix(entry.prefix) {
            let term = String(rawQuery.dropFirst(entry.prefix.count))
            return ParsedQuery(engine: entry.engine, term: term)
        }
        return nil
    }

    func update(query: String, enabled: Bool) {
        guard enabled, let parsed = Self.parse(query), parsed.engine.supportsLiveSuggest else {
            reset()
            return
        }
        let term = parsed.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            fetchTask?.cancel()
            fetchTask = nil
            activeParsed = parsed
            suggestions = []
            return
        }
        let normalized = ParsedQuery(engine: parsed.engine, term: term)
        guard normalized != activeParsed else { return }
        activeParsed = normalized
        fetchTask?.cancel()
        fetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled, let url = normalized.engine.suggestURL(for: term) else { return }
            let fetched = await Self.fetchSuggestions(from: url, excluding: term)
            guard !Task.isCancelled, let self, self.activeParsed == normalized else { return }
            self.suggestions = fetched
        }
    }

    func reset() {
        fetchTask?.cancel()
        fetchTask = nil
        activeParsed = nil
        if !suggestions.isEmpty { suggestions = [] }
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let parsed = Self.parse(rawQuery) else { return [] }
        let term = parsed.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else {
            return [
                AppEntry(
                    id: "\(Self.entryIDPrefix)\(parsed.engine.rawValue):home",
                    name: String(localized: "Search \(parsed.engine.displayName)…"),
                    url: parsed.engine.homeURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: parsed.engine.supportsLiveSuggest
                        ? "Type to see live suggestions"
                        : "Open \(parsed.engine.displayName) search",
                    iconOverride: parsed.engine.icon)
            ]
        }

        var rows: [AppEntry] = []
        if let directURL = parsed.engine.searchURL(for: term) {
            rows.append(
                AppEntry(
                    id: "\(Self.entryIDPrefix)\(parsed.engine.rawValue):\(term)",
                    name: term,
                    url: directURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Search \(parsed.engine.displayName)",
                    iconOverride: parsed.engine.icon))
        }
        let matchingSuggestions = activeParsed?.engine == parsed.engine ? suggestions : []
        for item in matchingSuggestions {
            guard let itemURL = parsed.engine.searchURL(for: item) else { continue }
            rows.append(
                AppEntry(
                    id: "\(Self.entryIDPrefix)\(parsed.engine.rawValue):\(item)",
                    name: item,
                    url: itemURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "\(parsed.engine.displayName) suggestion",
                    iconOverride: parsed.engine.icon))
        }
        return rows
    }

    private nonisolated static func fetchSuggestions(
        from url: URL, excluding query: String
    ) async -> [String] {
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        request.setValue("iFinder/0.2", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
            array.count >= 2,
            let rawItems = array[1] as? [String]
        else { return [] }
        let folded = query.lowercased()
        var seen = Set<String>([folded])
        var result: [String] = []
        for item in rawItems {
            let clean = item.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, seen.insert(clean.lowercased()).inserted else { continue }
            result.append(clean)
            if result.count >= 8 { break }
        }
        return result
    }
}
