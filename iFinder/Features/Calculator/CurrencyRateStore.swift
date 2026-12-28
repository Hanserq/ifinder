import CalculatorEngine
import Foundation

@MainActor
@Observable
final class CurrencyRateStore {
    enum Status: Equatable {
        case checkingCache
        case loading
        case updated(Date)
        case saved(Date)
        case unavailable

        var isPending: Bool { self == .checkingCache || self == .loading }
    }

    private struct Entry: Codable, Sendable {
        var snapshot: CurrencyFeed.Snapshot?
        var retryAt: Date?
        // Older builds recorded a failure whenever the optional override file was absent.
        var triedDailyProvider: Bool?

        private static let lifetime: TimeInterval = 24 * 3600
        private static let offlineDelay: TimeInterval = 60
        private static let retryDelay: TimeInterval = 30 * 60

        func isFresh(at now: Date) -> Bool {
            guard let snapshot else { return false }
            return (0..<Self.lifetime).contains(now.timeIntervalSince(snapshot.fetchedAt))
        }

        func isCoolingDown(at now: Date) -> Bool {
            guard triedDailyProvider == true, let retryAt else { return false }
            let remaining = retryAt.timeIntervalSince(now)
            return remaining > 0 && remaining <= Self.retryDelay
        }

        mutating func recordFailure(_ error: any Error, at now: Date) {
            triedDailyProvider = true
            let offline = (error as? URLError)?.code == .notConnectedToInternet
            retryAt = now.addingTimeInterval(offline ? Self.offlineDelay : Self.retryDelay)
        }
    }

    private typealias Cache = [CurrencyFeed: Entry]

    private let fileURL: URL
    private let now: @MainActor () -> Date
    private let wait: @MainActor (Duration) async throws -> Void
    private let fetch: @MainActor (CurrencyFeed) async throws -> Data
    private var cache: Cache?
    private var requests: [CurrencyFeed: Task<Void, Never>] = [:]
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var writing: Task<Void, Never>?

    init(
        fileURL: URL = AppPaths.caches().appendingPathComponent("currency-rates.json"),
        now: @escaping @MainActor () -> Date = Date.init,
        wait: @escaping @MainActor (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        fetch: @escaping @MainActor (CurrencyFeed) async throws -> Data = CurrencyRateStore.body
    ) {
        self.fileURL = fileURL
        self.now = now
        self.wait = wait
        self.fetch = fetch
    }

    isolated deinit {
        reading?.cancel()
        for request in requests.values { request.cancel() }
    }

    var rates: CurrencyRates {
        let date = now()
        return CurrencyRates(fiat: available(.fiat, at: date), crypto: available(.crypto, at: date))
    }

    private func isPending(_ feed: CurrencyFeed, at date: Date) -> Bool {
        guard let entry = cache?[feed] else { return true }
        if entry.isFresh(at: date) { return false }
        return requests[feed] != nil || !entry.isCoolingDown(at: date)
    }

    private func available(_ feed: CurrencyFeed, at date: Date) -> CurrencyFeed.Snapshot? {
        isPending(feed, at: date) ? nil : cache?[feed]?.snapshot
    }

    func status(for feeds: Set<CurrencyFeed>) -> Status {
        guard cache != nil else { return .checkingCache }
        let date = now()
        if feeds.contains(where: { isPending($0, at: date) }) { return .loading }
        var oldest: Date?
        var stale = false
        for feed in feeds {
            guard let entry = cache?[feed], let fetchedAt = entry.snapshot?.fetchedAt else {
                return .unavailable
            }
            oldest = min(oldest ?? fetchedAt, fetchedAt)
            if !entry.isFresh(at: date) { stale = true }
        }
        guard let oldest else { return .unavailable }
        return stale ? .saved(oldest) : .updated(oldest)
    }

    func isRefreshing(_ feeds: Set<CurrencyFeed>) -> Bool {
        feeds.contains { requests[$0] != nil }
    }

    func prepareCache() {
        guard cache == nil, reading == nil else { return }
        reading = Task { [weak self, fileURL] in
            let entries = await Self.read(fileURL)
            guard let self, !Task.isCancelled else { return }
            self.cache = entries
            self.reading = nil
        }
    }

    func refresh(_ feeds: Set<CurrencyFeed>, force: Bool = false) async {
        guard !feeds.isEmpty, !Task.isCancelled else { return }
        prepareCache()
        await reading?.value
        if !force {
            guard !Task.isCancelled, status(for: feeds) == .loading else { return }
            do { try await wait(.milliseconds(200)) } catch { return }
        }
        guard !Task.isCancelled else { return }
        let date = now()
        let work = feeds.compactMap { request($0, at: date, force: force) }
        for request in work { await request.value }
    }

    private func request(_ feed: CurrencyFeed, at date: Date, force: Bool) -> Task<Void, Never>? {
        if let request = requests[feed] { return request }
        guard force || isPending(feed, at: date) else { return nil }

        let request = Task { [weak self, fetch, now] in
            defer { self?.requests[feed] = nil }
            do {
                let data = try await fetch(feed)
                try Task.checkCancellation()
                let snapshot = try await Self.decode(data, feed: feed, date: now())
                try Task.checkCancellation()
                self?.cache?[feed] = Entry(snapshot: snapshot)
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                self?.cache?[feed, default: Entry()].recordFailure(error, at: now())
            }
            await self?.saveCache()
        }
        requests[feed] = request
        return request
    }

    private func saveCache() async {
        guard let cache else { return }
        // Both feeds can finish together. Keep their writes in the order they were published.
        let task = Task { [writing, fileURL] in
            await writing?.value
            await Self.write(cache, to: fileURL)
        }
        writing = task
        await task.value
    }

    @concurrent private static func read(_ fileURL: URL) async -> Cache {
        guard let data = try? Data(contentsOf: fileURL) else { return [:] }
        let decoder = JSONDecoder()
        guard let combined = try? decoder.decode(CurrencyFeed.Snapshot.self, from: data) else {
            return (try? decoder.decode(Cache.self, from: data)) ?? [:]
        }
        var cache: Cache = [.fiat: Entry(snapshot: combined)]
        if combined.pricesCoins { cache[.crypto] = Entry(snapshot: combined) }
        return cache
    }

    @concurrent private static func write(_ cache: Cache, to fileURL: URL) async {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    @concurrent private static func decode(
        _ data: Data, feed: CurrencyFeed, date: Date
    ) async throws -> CurrencyFeed.Snapshot {
        try feed.snapshot(from: data, now: date)
    }

    @concurrent private static func body(_ feed: CurrencyFeed) async throws -> Data {
        try await load(feed, directory: AppPaths.applicationSupport().appending(path: "Rates")) {
            try await DailyRates.shared.table()
        }
    }

    @concurrent static func load(
        _ feed: CurrencyFeed, directory: URL, download: @Sendable () async throws -> DailyRates.Table
    ) async throws -> Data {
        let file = directory.appending(path: feed.rawValue + ".json")
        do {
            return try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            // An existing owner override, including an invalid one, must never trigger a network request.
            return try await download().payload(for: feed)
        }
    }
}

/// Both currency feeds use one fixed USD table. No search text, amount or region leaves the Mac.
actor DailyRates {
    static let shared = DailyRates()
    private var pending: Task<Table, Error>?

    struct Table: Decodable, Sendable {
        let date: String
        let usd: [String: Double]

        static func decode(_ data: Data, now: Date) throws -> Self {
            let table = try JSONDecoder().decode(Self.self, from: data)
            let format = Date.ISO8601FormatStyle().year().month().day()
            let day = try format.parse(table.date)
            guard format.format(day) == table.date, (-86400...259200).contains(now.timeIntervalSince(day)),
                table.usd["usd"] == 1, (table.usd["eur"] ?? 0) > 0, (table.usd["btc"] ?? 0) > 0
            else { throw URLError(.cannotParseResponse) }
            return table
        }

        // Keep the existing local-file formats and the engine's validation for both feeds.
        func payload(for feed: CurrencyFeed) throws -> Data {
            let coins = Set(CurrencyFeed.cryptoCodes)
            var quotes: [String: Double] = [:]
            for (key, rate) in usd where rate.isFinite && rate > 0 {
                guard key.utf8.allSatisfy({ (97...122).contains($0) }) else { continue }
                let code = key.uppercased()
                switch feed {
                case .fiat:
                    if code.count == 3 && code != "USD" && !coins.contains(code) { quotes["USD" + code] = rate }
                case .crypto:
                    // The local coin file expresses USD per coin, the public table coins per USD.
                    if coins.contains(code), (1 / rate).isFinite { quotes[code] = 1 / rate }
                }
            }
            switch feed {
            case .fiat:
                return try JSONSerialization.data(withJSONObject: ["success": true, "source": "USD", "quotes": quotes])
            case .crypto:
                return try JSONSerialization.data(withJSONObject: ["success": true, "target": "USD", "rates": quotes])
            }
        }
    }

    func table() async throws -> Table {
        if let pending { return try await pending.value }
        let task = Task { try await Self.download() }
        pending = task
        defer { pending = nil }
        return try await task.value
    }

    private static func download() async throws -> Table {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let sources = [
            "https://cdn.jsdelivr.net/npm/@fawazahmed0/currency-api@latest/v1/currencies/usd.min.json",
            "https://latest.currency-api.pages.dev/v1/currencies/usd.min.json"
        ]
        var failure: Error = URLError(.badServerResponse)
        for source in sources {
            do {
                try Task.checkCancellation()
                guard let url = URL(string: source) else { throw URLError(.badURL) }
                let (bytes, response) = try await session.bytes(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                var data = Data()
                for try await byte in bytes {
                    guard data.count < 128 * 1024 else { throw URLError(.dataLengthExceedsMaximum) }
                    data.append(byte)
                }
                return try Table.decode(data, now: Date())
            } catch {
                if (error as? URLError)?.code == .notConnectedToInternet { throw error }
                failure = error
            }
        }
        throw failure
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
