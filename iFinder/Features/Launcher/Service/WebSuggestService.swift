import Foundation

/// Search terms and API headers must never follow redirects to another destination.
private final class SearchRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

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

    static let videoKeys = KeychainSecretStore.extensionSecrets.scoped(to: "youtube-search")
    static let videoAccount = "youtube-api"
    static let videoToggle = "builtins.youtube.videos"

    static func allowed(_ engine: Engine, defaults: UserDefaults = .standard) -> Bool {
        engine.supportsLiveSuggest && defaults.bool(forKey: "builtins.web." + engine.rawValue)
    }

    nonisolated static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration, delegate: SearchRedirectPolicy(), delegateQueue: nil)
    }()

    struct Video: Sendable, Decodable {
        struct Identifier: Sendable, Decodable { let videoId: String }
        struct Details: Sendable, Decodable { let title: String; let channelTitle: String }
        let id: Identifier
        let snippet: Details
    }

    nonisolated static func decodeVideos(_ data: Data) -> [Video] {
        struct Response: Decodable { let items: [Video] }
        guard let response = try? JSONDecoder().decode(Response.self, from: data) else { return [] }
        var seen: Set<String> = []
        return Array(response.items.filter {
            let id = $0.id.videoId
            return id.utf8.count == 11 && id.allSatisfy {
                $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_")
            } && seen.insert(id).inserted
        }.prefix(5))
    }

    typealias Transport = @MainActor (URLRequest) async throws -> (Data, Int)
    private let defaults: UserDefaults
    private let transport: Transport
    private let readVideoKey: @MainActor () throws -> String?
    private let debounce: Duration?
    private(set) var issue: String?
    private var videoMode = false

    init(
        defaults: UserDefaults = .standard, debounce: Duration? = nil,
        readVideoKey: @escaping @MainActor () throws -> String? = {
            try WebSuggestService.videoKeys.secret(for: WebSuggestService.videoAccount)
        },
        transport: @escaping Transport = { request in
            let (data, response) = try await WebSuggestService.session.data(for: request)
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    ) {
        self.defaults = defaults
        self.debounce = debounce
        self.readVideoKey = readVideoKey
        self.transport = transport
    }

    private func enabled(_ engine: Engine) -> Bool { Self.allowed(engine, defaults: defaults) }
    private func usesVideos(_ engine: Engine) -> Bool {
        engine == .youtube && defaults.bool(forKey: Self.videoToggle)
    }

    private(set) var videos: [Video] = []
    private(set) var suggestions: [String] = []
    private var activeParsed: ParsedQuery?
    @ObservationIgnored private(set) var fetchTask: Task<Void, Never>?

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
        guard enabled, let parsed = Self.parse(query), self.enabled(parsed.engine) else {
            reset()
            return
        }
        let term = parsed.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { reset(); return }
        let normalized = ParsedQuery(engine: parsed.engine, term: term)
        let useVideos = usesVideos(parsed.engine)
        guard normalized != activeParsed || useVideos != videoMode else { return }
        reset()
        videoMode = useVideos
        activeParsed = normalized
        let delay = debounce ?? .milliseconds(useVideos ? 600 : 180)
        fetchTask = Task { [weak self] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard let self, self.isCurrent(normalized, videos: useVideos) else { return }
            do {
                let request: URLRequest
                if useVideos {
                    guard let key = try? self.readVideoKey(), !key.isEmpty else {
                        self.issue = "Set a YouTube API key in Extensions"
                        return
                    }
                    guard let videoRequest = Self.videoRequest(term: term, key: key) else { return }
                    request = videoRequest
                } else {
                    guard let url = normalized.engine.suggestURL(for: term) else { return }
                    request = URLRequest(url: url, timeoutInterval: 4)
                }
                let (data, status) = try await self.transport(request)
                guard self.isCurrent(normalized, videos: useVideos) else { return }
                guard status == 200 else {
                    if status == 429 || (useVideos && status == 403 && data.range(of: Data("quotaExceeded".utf8)) != nil) {
                        self.issue = "Search quota reached"
                    } else if useVideos && [400, 401, 403].contains(status) {
                        self.issue = "Check YouTube API access"
                    } else {
                        self.issue = "Live search unavailable"
                    }
                    return
                }
                guard data.count <= 1_048_576 else {
                    self.issue = "Live search unavailable"
                    return
                }
                if useVideos {
                    self.videos = Self.decodeVideos(data)
                } else {
                    self.suggestions = Self.decodeSuggestions(data, excluding: term)
                }
            } catch {
                guard self.isCurrent(normalized, videos: useVideos) else { return }
                self.issue = "Live search unavailable"
            }
        }
    }

    private func isCurrent(_ query: ParsedQuery, videos: Bool) -> Bool {
        !Task.isCancelled && activeParsed == query && enabled(query.engine) && usesVideos(query.engine) == videos
    }

    func reset() {
        fetchTask?.cancel()
        fetchTask = nil
        activeParsed = nil
        issue = nil
        if !videos.isEmpty { videos = [] }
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
                    subtitle: enabled(parsed.engine)
                        ? "Type to see live suggestions"
                        : "Open \(parsed.engine.displayName) search",
                    iconOverride: parsed.engine.icon)
            ]
        }

        let current = enabled(parsed.engine) && activeParsed == ParsedQuery(engine: parsed.engine, term: term)
            && videoMode == usesVideos(parsed.engine)
        let detail = current ? issue : nil
        var rows: [AppEntry] = []
        if let directURL = parsed.engine.searchURL(for: term) {
            rows.append(
                AppEntry(
                    id: "\(Self.entryIDPrefix)\(parsed.engine.rawValue):\(term)",
                    name: term,
                    url: directURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: detail.map { "\($0) · Return for browser search" } ?? "Search \(parsed.engine.displayName)",
                    iconOverride: parsed.engine.icon))
        }
        guard current else { return rows }
        if videoMode {
            for video in videos {
                let id = video.id.videoId
                guard let url = URL(string: "https://www.youtube.com/watch?v=\(id)") else { continue }
                rows.append(AppEntry(
                    id: "\(Self.entryIDPrefix)youtube:video:\(id)", name: video.snippet.title,
                    url: url, bundleID: nil, kind: .command,
                    subtitle: video.snippet.channelTitle, iconOverride: parsed.engine.icon))
            }
            return rows
        }
        for item in suggestions {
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

    private nonisolated static func videoRequest(term: String, key: String) -> URLRequest? {
        var components = URLComponents(string: "https://www.googleapis.com/youtube/v3/search")
        components?.queryItems = [
            .init(name: "part", value: "snippet"), .init(name: "type", value: "video"),
            .init(name: "maxResults", value: "5"), .init(name: "q", value: term)
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        return request
    }

    private nonisolated static func decodeSuggestions(_ data: Data, excluding query: String) -> [String] {
        guard let array = try? JSONSerialization.jsonObject(with: data) as? [Any],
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
