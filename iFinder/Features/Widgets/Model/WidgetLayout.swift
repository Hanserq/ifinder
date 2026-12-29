import Foundation

enum LauncherWidget: RawRepresentable, Identifiable, Hashable, Sendable, Codable {
    case weather, flightTracker, agenda, worldClocks, notes, aiUsage, chatSessions, nowPlaying, network,
        memory, cpu
    case native(NativeWidget)
    case extensionCommand(ExtensionCommandID)

    static let builtIns: [Self] = [
        .weather, .flightTracker, .agenda, .worldClocks, .notes, .aiUsage, .chatSessions,
        .nowPlaying, .network, .memory, .cpu
    ] + NativeWidget.allCases.map(Self.native)

    var id: Self { self }

    init?(rawValue: String) {
        if let builtIn = Self.builtIns.first(where: { $0.rawValue == rawValue }) {
            self = builtIn
        } else if let id = ExtensionCommandID(entryID: rawValue),
            [id.extensionID, id.command].allSatisfy({ $0.wholeMatch(of: /[a-z0-9]+(-[a-z0-9]+)*/) != nil })
        {
            self = .extensionCommand(id)
        } else {
            return nil
        }
    }

    var rawValue: String {
        switch self {
        case .weather: "weather"
        case .flightTracker: "flightTracker"
        case .agenda: "agenda"
        case .worldClocks: "worldClocks"
        case .notes: "notes"
        case .aiUsage: "aiUsage"
        case .chatSessions: "chatSessions"
        case .nowPlaying: "nowPlaying"
        case .network: "network"
        case .memory: "memory"
        case .cpu: "cpu"
        case .native(let card): "native." + card.rawValue
        case .extensionCommand(let id): id.entryID
        }
    }

    var isGraph: Bool {
        switch self {
        case .network, .memory, .cpu: true
        default: false
        }
    }

    var title: String {
        switch self {
        case .weather: String(localized: "Weather")
        case .flightTracker: String(localized: "Flight Tracker")
        case .agenda: String(localized: "Agenda")
        case .worldClocks: String(localized: "World Clocks")
        case .notes: String(localized: "Notes")
        case .aiUsage: String(localized: "AI Usage")
        case .chatSessions: String(localized: "AI Chat Sessions")
        case .nowPlaying: String(localized: "Now Playing")
        case .network: String(localized: "Network")
        case .memory: String(localized: "Memory Usage")
        case .cpu: String(localized: "CPU Usage")
        case .native(let card): card.title
        case .extensionCommand(let id): id.path
        }
    }
}

struct WidgetLayout: Codable, Equatable, Sendable {
    struct Slot: Codable, Equatable, Sendable, Identifiable {
        let kind: LauncherWidget
        var span: Int
        var id: LauncherWidget { kind }
    }

    static let limit = 4
    static let zoneLimit = 12
    private(set) var slots: [Slot] = []
    // Optional fields keep previous Codable layouts readable and the single-page JSON unchanged.
    private(set) var otherPages: [[Slot]]?
    private var selectedPage: Int?
    static let pageLimit = 8
    var pageCount: Int { 1 + (otherPages?.count ?? 0) }
    var pageIndex: Int { selectedPage ?? 0 }
    var pages: [[Slot]] {
        var result = otherPages ?? []
        result.insert(slots, at: min(max(pageIndex, 0), result.count))
        return result
    }

    mutating func selectPage(_ index: Int) {
        guard index >= 0, index < pageCount, index != pageIndex else { return }
        var all = pages
        slots = all.remove(at: index)
        otherPages = all
        selectedPage = index == 0 ? nil : index
    }

    mutating func addPage(startingWith kind: LauncherWidget) {
        guard !slots.isEmpty, pageCount < Self.pageLimit else { return }
        let previous = pages
        otherPages = previous
        selectedPage = previous.count
        slots = [Slot(kind: kind, span: 12)]
        hidden = false
    }

    mutating func removePage() {
        guard pageCount > 1 else { return }
        var all = pages
        all.remove(at: pageIndex)
        let index = min(pageIndex, all.count - 1)
        slots = all.remove(at: index)
        otherPages = all.isEmpty ? nil : all
        selectedPage = index == 0 ? nil : index
    }

    var hidden = false
    var hideTitles = false
    var zones = ["Europe/London", "Asia/Tokyo", "America/New_York"]

    var visible: [Slot] { hidden ? [] : slots }

    func availableWidgets(_ available: (ExtensionCommandID) -> Bool) -> Self {
        func keep(_ slot: Slot) -> Bool {
            if case .extensionCommand(let id) = slot.kind { return available(id) }
            return true
        }
        var layout = self
        var remaining = pages.map { page -> [Slot] in
            var kept = page.filter(keep)
            if kept.count != page.count {
                for i in kept.indices { kept[i].span = 12 / kept.count }
            }
            return kept
        }.filter { !$0.isEmpty }
        guard !remaining.isEmpty else {
            layout.slots = []
            layout.otherPages = nil
            layout.selectedPage = nil
            layout.hidden = false
            return layout
        }
        let index = min(max(pageIndex, 0), remaining.count - 1)
        layout.slots = remaining.remove(at: index)
        layout.otherPages = remaining.isEmpty ? nil : remaining
        layout.selectedPage = index == 0 ? nil : index
        return layout
    }

    static func valid(_ layout: Self) -> Bool {
        guard layout.pageCount <= pageLimit, (0..<layout.pageCount).contains(layout.pageIndex),
            layout.otherPages?.isEmpty != true else { return false }
        return layout.pages.allSatisfy { slots in
            (layout.pageCount == 1 || !slots.isEmpty) && slots.count <= limit && Set(slots.map(\.kind)).count == slots.count
            && slots.allSatisfy { [3, 4, 6, 8, 9, 12].contains($0.span) }
            && (slots.isEmpty || slots.reduce(0) { $0 + $1.span } == 12)
        } && (1...zoneLimit).contains(layout.zones.count)
            && Set(layout.zones).count == layout.zones.count
            && layout.zones.allSatisfy { TimeZone(identifier: $0) != nil }
    }

    func index(of kind: LauncherWidget) -> Int? {
        slots.firstIndex { $0.kind == kind }
    }

    mutating func add(_ kind: LauncherWidget, replacing previous: LauncherWidget? = nil) {
        guard index(of: kind) == nil else { return }
        if let previous {
            guard let i = index(of: previous) else { return }
            slots[i] = Slot(kind: kind, span: slots[i].span)
        } else {
            guard slots.count < Self.limit else { return }
            slots.append(Slot(kind: kind, span: 12))
            equalize()
        }
        hidden = false
    }

    mutating func remove(_ kind: LauncherWidget) {
        guard let i = index(of: kind) else { return }
        slots.remove(at: i)
        equalize()
        if slots.isEmpty { removePage() }
        if slots.isEmpty { hidden = false }
    }

    private mutating func equalize() {
        for i in slots.indices { slots[i].span = 12 / slots.count }
    }

    mutating func move(_ kind: LauncherWidget, to destination: Int) {
        guard let i = index(of: kind), slots.indices.contains(destination) else { return }
        let slot = slots.remove(at: i)
        slots.insert(slot, at: destination)
    }

    var sizes: [Int] {
        switch slots.count {
        case 2: [3, 4, 6, 8, 9]
        case 3: [3, 4, 6]
        default: []
        }
    }

    func size(for kind: LauncherWidget, step: Int) -> Int? {
        guard let slot = index(of: kind), let current = sizes.firstIndex(of: slots[slot].span),
            sizes.indices.contains(current + step)
        else { return nil }
        return sizes[current + step]
    }

    mutating func resize(_ kind: LauncherWidget, to span: Int) {
        guard let i = index(of: kind), sizes.contains(span), slots[i].span != span else { return }
        if slots.count == 2 {
            slots[i].span = span
            slots[1 - i].span = 12 - span
        } else if span == 4 {
            equalize()
        } else {
            let wide = span == 6 ? i : (i + 1) % 3
            for j in slots.indices { slots[j].span = j == wide ? 6 : 3 }
        }
    }

    func adjacent(to kind: LauncherWidget, by delta: Int) -> LauncherWidget? {
        guard let i = index(of: kind) else { return slots.first?.kind }
        return slots[min(max(i + delta, 0), slots.count - 1)].kind
    }
}

extension WidgetLayout: SettingsFileValue {
    init?(settingsJSON json: SettingsFileJSON) {
        guard let items = json["cards"]?.items, items.count <= Self.limit,
            let hidden = json["hidden"]?.bool, let hideTitles = json["hideTitles"]?.bool,
            let zones = json["zones"].flatMap([String].init(settingsJSON:))
        else { return nil }
        self.init()
        func decode(_ list: [SettingsFileJSON]) -> [Slot]? {
            guard list.count <= Self.limit else { return nil }
            var result: [Slot] = []
            for item in list {
                guard let key = item["id"]?.string, let kind = LauncherWidget(rawValue: key),
                    let width = item["span"]?.int else { return nil }
                result.append(Slot(kind: kind, span: width))
            }
            return result
        }
        guard let first = decode(items) else { return nil }
        slots = first
        if let member = json["otherPages"] {
            guard let pages = member.items, pages.count < Self.pageLimit,
                let index = json["selectedPage"]?.int else { return nil }
            var others: [[Slot]] = []
            for page in pages {
                guard let cards = page.items, let group = decode(cards) else { return nil }
                others.append(group)
            }
            otherPages = others
            selectedPage = index == 0 ? nil : index
        }
        self.hidden = hidden
        self.hideTitles = hideTitles
        self.zones = zones
        guard Self.valid(self) else { return nil }
    }

    var settingsJSON: SettingsFileJSON {
        func encode(_ slots: [Slot]) -> SettingsFileJSON {
            .array(slots.map { .object(["id": .string($0.kind.rawValue), "span": $0.span.settingsJSON]) })
        }
        var entries: [SettingsFileJSON.Member] = [
            .init(key: "cards", value: encode(slots)),
            .init(key: "hidden", value: hidden.settingsJSON),
            .init(key: "hideTitles", value: hideTitles.settingsJSON),
            .init(key: "zones", value: zones.settingsJSON)
        ]
        if let otherPages {
            entries.append(.init(key: "otherPages", value: .array(otherPages.map(encode))))
            entries.append(.init(key: "selectedPage", value: pageIndex.settingsJSON))
        }
        return .object(entries)
    }
}
