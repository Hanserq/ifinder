import AppKit
import Darwin
import Foundation

/// Pure parsed representation of a listening TCP socket returned by `/usr/sbin/lsof`.
struct PortEntry: Identifiable, Equatable, Sendable {
    let port: Int
    let pid: Int32
    let processName: String
    let address: String
    var isSafeToKill: Bool
    var startedAtMicroseconds: UInt64?

    /// Only a fresh listing of the same listener and process instance can confirm the selection.
    func stillListening(in fresh: [PortEntry], instanceStart: UInt64) -> Bool {
        isSafeToKill && startedAtMicroseconds == instanceStart && fresh.contains(self)
    }

    var id: String { "\(pid):\(port):\(address)" }
}

/// Zero-idle port manager launcher utility:
/// - `port` / `ports`: list listening TCP ports sorted ascending
/// - `port <digits>`: filter listening ports (exact match preferred, prefix fallback)
/// - `kill port <digits>`: filter exact listening port for termination
@MainActor
@Observable
final class PortManagerService {
    nonisolated static let entryIDPrefix = "util:port:"
    nonisolated static let cacheTTL: TimeInterval = 2.0

    nonisolated static let criticalProcessNames: Set<String> = [
        "kernel_task",
        "launchd",
        "windowserver",
        "loginwindow",
        "mdnsresponder",
        "configd",
        "usereventagent"
    ]

    struct PortQuery: Equatable, Sendable {
        let portFilter: Int?
        let isKillIntent: Bool
    }

    private nonisolated static let placeholderURL = URL(string: "ifinder://port-manager")!
    private nonisolated static let lsofPath = "/usr/sbin/lsof"
    private nonisolated static let lsofArguments = ["-nP", "-iTCP", "-sTCP:LISTEN", "-F", "pcPn"]
    private nonisolated static let lsofTimeout: Duration = .seconds(5)

    private(set) var ports: [PortEntry] = []
    private(set) var isRefreshing = false

    @ObservationIgnored private let loader: @Sendable () async -> [PortEntry]
    @ObservationIgnored private let clock: @Sendable () -> Date
    @ObservationIgnored private var lastFetchedAt: Date?
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var entryLookup: [String: PortEntry] = [:]

    init(
        loader: @escaping @Sendable () async -> [PortEntry] = PortManagerService.fetchListeningPorts,
        clock: @escaping @Sendable () -> Date = Date.init
    ) {
        self.loader = loader
        self.clock = clock
    }

    // MARK: - Query Matching & Filtering

    nonisolated static func matches(_ rawQuery: String) -> Bool {
        parseQuery(rawQuery) != nil
    }

    nonisolated static func parseQuery(_ rawQuery: String) -> PortQuery? {
        let lower = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower == "port" || lower == "ports" {
            return PortQuery(portFilter: nil, isKillIntent: false)
        }
        if lower == "kill port" {
            return PortQuery(portFilter: nil, isKillIntent: true)
        }
        if lower.hasPrefix("kill port ") {
            let arg = lower.dropFirst("kill port ".count).trimmingCharacters(in: .whitespaces)
            guard let port = validPortDigits(arg) else { return nil }
            return PortQuery(portFilter: port, isKillIntent: true)
        }
        if lower.hasPrefix("port ") {
            let arg = lower.dropFirst("port ".count).trimmingCharacters(in: .whitespaces)
            guard let port = validPortDigits(arg) else { return nil }
            return PortQuery(portFilter: port, isKillIntent: false)
        }
        return nil
    }

    nonisolated static func filter(_ entries: [PortEntry], query: PortQuery) -> [PortEntry] {
        guard let target = query.portFilter else { return entries }
        let exact = entries.filter { $0.port == target }
        if query.isKillIntent || !exact.isEmpty {
            return exact
        }
        let prefix = String(target)
        return entries.filter { String($0.port).hasPrefix(prefix) }
    }

    private nonisolated static func validPortDigits(_ raw: String) -> Int? {
        guard !raw.isEmpty, raw.utf8.count <= 5,
            raw.utf8.allSatisfy({ (0x30...0x39).contains($0) }),
            let value = Int(raw),
            (1...65_535).contains(value)
        else { return nil }
        return value
    }

    // MARK: - Lsof Parsing & Safety

    nonisolated static func isCriticalProcess(_ name: String) -> Bool {
        criticalProcessNames.contains(name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    nonisolated static func isSafeToKill(
        pid: Int32,
        processName: String,
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> Bool {
        pid > 1 && pid != selfPID && !isCriticalProcess(processName)
    }

    /// Parses `/usr/sbin/lsof -nP -iTCP -sTCP:LISTEN -F pcPn` field output into deduplicated, sorted entries.
    nonisolated static func parseLsofFieldOutput(
        _ output: String,
        selfPID: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> [PortEntry] {
        struct DedupKey: Hashable {
            let port: Int
            let pid: Int32
            let address: String
        }

        var currentPID: Int32?
        var currentCommand = ""
        var currentProto: String?
        var seen = Set<DedupKey>()
        var results: [PortEntry] = []

        for rawLine in output.split(whereSeparator: \.isNewline) {
            let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine
            guard let field = line.first else { continue }
            let value = String(line.dropFirst())
            switch field {
            case "p":
                currentPID = Int32(value)
                currentCommand = ""
                currentProto = nil
            case "c":
                currentCommand = unescapeLsofCommand(value)
            case "f":
                currentProto = nil
            case "P":
                currentProto = value
            case "n":
                guard let pid = currentPID, !currentCommand.isEmpty else { continue }
                if let proto = currentProto, proto.caseInsensitiveCompare("TCP") != .orderedSame {
                    continue
                }
                guard let parsed = parseEndpoint(value) else { continue }
                let key = DedupKey(port: parsed.port, pid: pid, address: parsed.address)
                guard seen.insert(key).inserted else { continue }
                let safe = isSafeToKill(pid: pid, processName: currentCommand, selfPID: selfPID)
                results.append(
                    PortEntry(
                        port: parsed.port,
                        pid: pid,
                        processName: currentCommand,
                        address: parsed.address,
                        isSafeToKill: safe))
            default:
                continue
            }
        }

        return results.sorted { lhs, rhs in
            if lhs.port != rhs.port { return lhs.port < rhs.port }
            let nameOrder = lhs.processName.localizedCaseInsensitiveCompare(rhs.processName)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            if lhs.pid != rhs.pid { return lhs.pid < rhs.pid }
            return lhs.address < rhs.address
        }
    }

    private nonisolated static func parseEndpoint(_ raw: String) -> (address: String, port: Int)? {
        let localPart = raw.split(separator: "->", maxSplits: 1, omittingEmptySubsequences: false).first
            .map(String.init) ?? raw
        let trimmed = localPart.trimmingCharacters(in: .whitespaces)
        guard let colonIndex = trimmed.lastIndex(of: ":") else { return nil }
        let host = trimmed[..<colonIndex]
        let portText = trimmed[trimmed.index(after: colonIndex)...]
        guard !host.isEmpty,
            let port = validPortDigits(String(portText))
        else { return nil }
        return (address: trimmed, port: port)
    }

    private nonisolated static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: byte - 0x30
        case 0x41...0x46: byte - 0x41 + 10
        case 0x61...0x66: byte - 0x61 + 10
        default: nil
        }
    }

    private nonisolated static func unescapeLsofCommand(_ raw: String) -> String {
        guard raw.utf8.contains(UInt8(ascii: "\\")) else { return raw }
        let input = Array(raw.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(input.count)
        var i = 0
        while i < input.count {
            if input[i] == UInt8(ascii: "\\"),
                i + 3 < input.count,
                input[i + 1] == UInt8(ascii: "x"),
                let hi = hexValue(input[i + 2]),
                let lo = hexValue(input[i + 3])
            {
                let byte = (hi << 4) | lo
                if byte >= 0x20 && byte != 0x7f {
                    output.append(byte)
                    i += 4
                    continue
                }
            }
            output.append(input[i])
            i += 1
        }
        return String(decoding: output, as: UTF8.self)
    }

    // MARK: - Process Discovery

    func listListeningPorts() async -> [PortEntry] {
        let fetched = await loader()
        updateCache(fetched)
        return fetched
    }

    private nonisolated static func fetchListeningPorts() async -> [PortEntry] {
        guard !Task.isCancelled, FileManager.default.isExecutableFile(atPath: lsofPath) else {
            return []
        }
        let result = await CommandProbe.run(
            executable: URL(filePath: lsofPath),
            arguments: lsofArguments,
            timeout: lsofTimeout)
        guard !Task.isCancelled, result.status == 0 else { return [] }
        return parseLsofFieldOutput(result.output).map { entry in
            var checked = entry
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            if entry.isSafeToKill, getuid() != 0, getuid() == geteuid(),
                proc_pidinfo(entry.pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
                ExtensionProcessSystem.allowsControl(info, user: getuid())
            {
                checked.startedAtMicroseconds = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
            }
            checked.isSafeToKill = checked.startedAtMicroseconds != nil
            return checked
        }
    }

    // MARK: - Launcher Lifecycle & Rows

    func update(query: String, enabled: Bool) {
        guard enabled, Self.matches(query) else {
            cancelRefresh()
            return
        }
        let now = clock()
        let isFresh = lastFetchedAt.map { now.timeIntervalSince($0) < Self.cacheTTL } ?? false
        guard !isFresh, refreshTask == nil else { return }
        isRefreshing = true
        refreshTask = Task { [weak self] in
            guard let self else { return }
            let fetched = await self.loader()
            guard !Task.isCancelled else { return }
            self.updateCache(fetched)
            self.isRefreshing = false
            self.refreshTask = nil
        }
    }

    func reset() {
        cancelRefresh()
        ports = []
        entryLookup = [:]
        lastFetchedAt = nil
    }

    private func cancelRefresh() {
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
    }

    private func updateCache(_ entries: [PortEntry]) {
        ports = entries
        lastFetchedAt = clock()
        var lookup: [String: PortEntry] = [:]
        lookup.reserveCapacity(entries.count)
        for entry in entries {
            lookup[Self.entryIDPrefix + entry.id] = entry
        }
        entryLookup = lookup
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let query = Self.parseQuery(rawQuery) else { return [] }
        let matching = Self.filter(ports, query: query)
        if matching.isEmpty {
            let title: String
            let subtitle: String
            if isRefreshing {
                title = "Scanning listening ports…"
                subtitle = "Checking active TCP listeners via lsof"
            } else if let port = query.portFilter {
                title = "No process listening on port \(port)"
                subtitle = "Press Escape or try another port"
            } else {
                title = "No listening TCP ports found"
                subtitle = "No active listeners matched"
            }
            return [
                AppEntry(
                    id: "\(Self.entryIDPrefix)status",
                    name: title,
                    url: Self.placeholderURL,
                    bundleID: nil,
                    kind: .command,
                    subtitle: subtitle,
                    iconOverride: .tile(symbol: "network", tint: .gray))
            ]
        }

        return matching.prefix(30).map { entry in
            let statusSuffix = entry.isSafeToKill ? "" : " · Protected"
            return AppEntry(
                id: Self.entryIDPrefix + entry.id,
                name: ":\(entry.port) · \(entry.processName)",
                url: Self.placeholderURL,
                bundleID: nil,
                kind: .command,
                subtitle: "PID \(entry.pid) · \(entry.address)\(statusSuffix)",
                iconOverride: .tile(symbol: "network", tint: entry.isSafeToKill ? .orange : .gray))
        }
    }

    func actionTitle(for entry: AppEntry) -> String {
        guard let portEntry = entryLookup[entry.id] else {
            return entry.id == "\(Self.entryIDPrefix)status" ? "Refresh" : "Quit Process"
        }
        return portEntry.isSafeToKill ? String(localized: "Quit Process") : String(localized: "Protected")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id == "\(Self.entryIDPrefix)status" {
            lastFetchedAt = nil
            update(query: "port", enabled: true)
            return
        }
        guard let portEntry = entryLookup[entry.id] else { return }
        terminate(portEntry, force: false, core: core)
    }

    func secondary(_ entry: AppEntry, core: AppCore) -> Bool {
        guard let portEntry = entryLookup[entry.id] else { return false }
        terminate(portEntry, force: true, core: core)
        return true
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        guard let portEntry = entryLookup[entry.id] else { return nil }
        return PopoverMenuContent(
            header: ":\(portEntry.port) · \(portEntry.processName)",
            items: [
                PopoverMenuItem(
                    title: String(localized: "Quit Process"),
                    systemImage: "xmark.circle",
                    isEnabled: portEntry.isSafeToKill,
                    shortcut: "↵"
                ) {
                    self.terminate(portEntry, force: false, core: core)
                },
                PopoverMenuItem(
                    title: String(localized: "Force Quit"),
                    systemImage: "exclamationmark.octagon",
                    isEnabled: portEntry.isSafeToKill,
                    shortcut: "⌘↵",
                    isDestructive: true
                ) {
                    self.terminate(portEntry, force: true, core: core)
                },
                PopoverMenuItem(
                    title: String(localized: "Copy PID"),
                    systemImage: "doc.on.doc",
                    startsSection: true
                ) {
                    Paster.copyPlainText(String(portEntry.pid))
                    core.showMessage("Copied PID \(portEntry.pid)")
                },
                PopoverMenuItem(
                    title: String(localized: "Copy Address"),
                    systemImage: "network"
                ) {
                    Paster.copyPlainText(portEntry.address)
                    core.showMessage("Copied \(portEntry.address)")
                }
            ])
    }

    private func terminate(_ portEntry: PortEntry, force: Bool, core: AppCore) {
        let selfPID = ProcessInfo.processInfo.processIdentifier
        guard portEntry.isSafeToKill,
            Self.isSafeToKill(pid: portEntry.pid, processName: portEntry.processName, selfPID: selfPID)
        else {
            core.showMessage("Protected system process can’t be terminated", tone: .danger)
            return
        }

        let alert = NSAlert()
        alert.messageText = force
            ? "Force quit \(portEntry.processName) on port \(portEntry.port)?"
            : "Quit \(portEntry.processName) on port \(portEntry.port)?"
        alert.informativeText = "PID \(portEntry.pid) (\(portEntry.address)). Unsaved changes may be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: force ? "Force Quit" : "Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return }

        Task { [weak self, weak core] in
            guard let self, let core else { return }
            // Never deliver a signal by PID alone. The token pins the instance even if it
            // exits and the PID is reused between the fresh socket check and delivery.
            guard case .found(let target) = await ExtensionProcessSystem.capture(portEntry.pid),
                portEntry.stillListening(
                    in: await loader(), instanceStart: target.instance.startedAtMicroseconds)
            else {
                core.showMessage("Listener changed or protected. Refresh and try again.", tone: .danger)
                lastFetchedAt = nil
                return
            }
            guard ExtensionProcessSystem.signal(target, force: force) == .requested else {
                core.showMessage("Couldn’t quit process. Refresh and try again.", tone: .danger)
                lastFetchedAt = nil
                return
            }
            lastFetchedAt = nil
            ports.removeAll { $0.pid == portEntry.pid }
            entryLookup = entryLookup.filter { $0.value.pid != portEntry.pid }
            core.showMessage(
                force
                    ? "Force quit \(portEntry.processName) (port \(portEntry.port))"
                    : "Sent quit signal to \(portEntry.processName) (port \(portEntry.port))")
        }
    }
}
