import AppKit
import CoreWLAN
import Darwin
import Foundation

/// Zero-idle native utility extensions inside the launcher:
/// - `kill` / `kill <app>`: list & terminate/force-quit running processes sorted by RAM
/// - `brew <pkg|cmd>`: search & install/upgrade Homebrew packages in Terminal
/// - `ip` / `my ip` / `wifi`: copy local IPv4, Wi-Fi SSID/link rate, and cached public IP
/// - `pick color` / `color picker` / `color`: native `NSColorSampler` + HEX/RGB/HSL/OKLCH copy
@MainActor
@Observable
final class LauncherUtilitiesService {
    nonisolated static let killPrefix = "util:kill:"
    nonisolated static let brewPrefix = "util:brew:"
    nonisolated static let copyPrefix = "util:copy:"
    nonisolated static let colorPickID = "util:color:pick"

    private(set) var brewResults: [String] = []
    private(set) var publicIP: String?
    private(set) var lastPickedColor: ColorValue?

    @ObservationIgnored private var activeBrewQuery: String?
    @ObservationIgnored private var brewTask: Task<Void, Never>?
    @ObservationIgnored private var ipTask: Task<Void, Never>?
    @ObservationIgnored private var publicIPFetchedAt: Date?

    nonisolated static func isUtilityEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix("util:")
    }

    static func matches(_ rawQuery: String) -> Bool {
        let lower = rawQuery.trimmingCharacters(in: .whitespaces).lowercased()
        if lower == "kill" || lower.hasPrefix("kill ") { return true }
        if lower == "brew" || lower.hasPrefix("brew ") { return true }
        if lower == "ip" || lower == "my ip" || lower == "wifi" || lower.hasPrefix("ip ") { return true }
        if lower == "color" || lower == "pick color" || lower == "color picker"
            || lower == "eyedropper"
        {
            return true
        }
        return false
    }

    func update(query: String, enabled: Bool) {
        guard enabled else {
            reset()
            return
        }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()

        if lower.hasPrefix("brew ") {
            let term = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            let reserved: Set<String> = ["update", "upgrade", "outdated", "doctor", "list"]
            guard term.count >= 2, !reserved.contains(term.lowercased()) else {
                brewTask?.cancel()
                activeBrewQuery = nil
                brewResults = []
                return
            }
            guard term != activeBrewQuery else { return }
            activeBrewQuery = term
            brewTask?.cancel()
            brewTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                let items = await Self.searchBrew(term)
                guard !Task.isCancelled, let self, self.activeBrewQuery == term else { return }
                self.brewResults = items
            }
        } else {
            brewTask?.cancel()
            activeBrewQuery = nil
            if !brewResults.isEmpty { brewResults = [] }
        }

        if lower == "ip" || lower == "my ip" || lower.hasPrefix("ip ") {
            let stale = publicIPFetchedAt.map { Date().timeIntervalSince($0) > 60 } ?? true
            if stale && ipTask == nil {
                ipTask = Task { [weak self] in
                    let fetched = await Self.fetchPublicIP()
                    await MainActor.run {
                        guard let self else { return }
                        if let fetched {
                            self.publicIP = fetched
                            self.publicIPFetchedAt = Date()
                        }
                        self.ipTask = nil
                    }
                }
            }
        }
    }

    func reset() {
        brewTask?.cancel()
        brewTask = nil
        activeBrewQuery = nil
        if !brewResults.isEmpty { brewResults = [] }
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()

        if lower == "kill" || lower.hasPrefix("kill ") {
            let filter = lower.hasPrefix("kill ")
                ? String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces).lowercased()
                : ""
            return processEntries(filter: filter)
        }
        if lower == "brew" || lower.hasPrefix("brew ") {
            let arg = lower.hasPrefix("brew ")
                ? String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
                : ""
            return brewEntries(query: arg)
        }
        if lower == "ip" || lower == "my ip" || lower == "wifi" || lower.hasPrefix("ip ") {
            return networkEntries()
        }
        if lower == "color" || lower == "pick color" || lower == "color picker"
            || lower == "eyedropper"
        {
            return colorEntries()
        }
        return []
    }

    func actionTitle(for entry: AppEntry) -> String {
        if entry.id.hasPrefix(Self.killPrefix) { return String(localized: "Quit Process") }
        if entry.id.hasPrefix(Self.brewPrefix) { return String(localized: "Run in Terminal") }
        if entry.id == Self.colorPickID { return String(localized: "Pick Color") }
        return String(localized: "Copy Value")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id.hasPrefix(Self.killPrefix) {
            terminate(entry, force: false, core: core)
            return
        }
        if entry.id.hasPrefix(Self.brewPrefix) {
            let command = String(entry.id.dropFirst(Self.brewPrefix.count))
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            Self.runInTerminal(command)
            return
        }
        if entry.id == Self.colorPickID {
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            pickColor(core: core)
            return
        }
        if entry.id.hasPrefix(Self.copyPrefix) {
            let value = String(entry.id.dropFirst(Self.copyPrefix.count))
            Paster.copyPlainText(value)
            core.showMessage(String(localized: "Copied \(value)"))
            core.paletteCoordinator.hidePalette(restoreFocus: true)
        }
    }

    func secondary(_ entry: AppEntry, core: AppCore) -> Bool {
        if entry.id.hasPrefix(Self.killPrefix) {
            terminate(entry, force: true, core: core)
            return true
        }
        if entry.id.hasPrefix(Self.brewPrefix) {
            let command = String(entry.id.dropFirst(Self.brewPrefix.count))
            Paster.copyPlainText(command)
            core.showMessage(String(localized: "Copied command"))
            return true
        }
        return false
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        if entry.id.hasPrefix(Self.killPrefix) {
            return PopoverMenuContent(
                header: entry.name,
                items: [
                    PopoverMenuItem(title: String(localized: "Quit Process"), systemImage: "xmark.circle", shortcut: "↵") {
                        self.terminate(entry, force: false, core: core)
                    },
                    PopoverMenuItem(
                        title: String(localized: "Force Quit"), systemImage: "exclamationmark.octagon",
                        shortcut: "⌘↵", isDestructive: true
                    ) {
                        self.terminate(entry, force: true, core: core)
                    }
                ])
        }
        if entry.id.hasPrefix(Self.brewPrefix) {
            let command = String(entry.id.dropFirst(Self.brewPrefix.count))
            return PopoverMenuContent(
                header: command,
                items: [
                    PopoverMenuItem(title: String(localized: "Run in Terminal"), systemImage: "terminal", shortcut: "↵") {
                        core.paletteCoordinator.hidePalette(restoreFocus: false)
                        Self.runInTerminal(command)
                    },
                    PopoverMenuItem(title: String(localized: "Copy Command"), systemImage: "doc.on.doc", shortcut: "⌘↵") {
                        Paster.copyPlainText(command)
                        core.showMessage(String(localized: "Copied command"))
                    }
                ])
        }
        if entry.id.hasPrefix(Self.copyPrefix) {
            let value = String(entry.id.dropFirst(Self.copyPrefix.count))
            return PopoverMenuContent(
                header: entry.name,
                items: [
                    PopoverMenuItem(title: String(localized: "Copy Value"), systemImage: "doc.on.doc", shortcut: "↵") {
                        Paster.copyPlainText(value)
                        core.showMessage(String(localized: "Copied \(value)"))
                    }
                ])
        }
        return nil
    }

    // MARK: - Kill Process

    private func processEntries(filter: String) -> [AppEntry] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (NSRunningApplication, Int64)? in
            guard app.processIdentifier != myPID,
                let name = app.localizedName, !name.isEmpty,
                app.activationPolicy != .prohibited || !filter.isEmpty
            else { return nil }
            if !filter.isEmpty && !name.lowercased().contains(filter)
                && !(app.bundleIdentifier?.lowercased().contains(filter) ?? false)
            {
                return nil
            }
            return (app, Self.residentBytes(pid: app.processIdentifier))
        }
        return apps
            .sorted { $0.1 == $1.1 ? ($0.0.localizedName ?? "") < ($1.0.localizedName ?? "") : $0.1 > $1.1 }
            .prefix(20)
            .map { app, bytes in
                let name = app.localizedName ?? "PID \(app.processIdentifier)"
                let mb = bytes > 0 ? "\(Int((Double(bytes) / 1_048_576).rounded())) MB" : "Active"
                let url = app.bundleURL ?? URL(filePath: "/bin/ls")
                return AppEntry(
                    id: "\(Self.killPrefix)\(app.processIdentifier)",
                    name: name,
                    url: url,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "\(mb) · PID \(app.processIdentifier)",
                    iconOverride: .tile(symbol: "xmark.circle.fill", tint: .red))
            }
    }

    private func terminate(_ entry: AppEntry, force: Bool, core: AppCore) {
        guard let pid = Int32(entry.id.dropFirst(Self.killPrefix.count)),
            let app = NSRunningApplication(processIdentifier: pid)
        else { return }
        let ok = force ? app.forceTerminate() : app.terminate()
        if ok {
            core.showMessage(force ? "Force quit \(entry.name)" : "Quit \(entry.name)")
        } else {
            core.showMessage("Couldn’t quit \(entry.name)", tone: .danger)
        }
    }

    private nonisolated static func residentBytes(pid: pid_t) -> Int64 {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        return result == size ? Int64(info.pti_resident_size) : 0
    }

    // MARK: - Homebrew

    private func brewEntries(query: String) -> [AppEntry] {
        let placeholder = URL(string: "ifinder://brew")!
        if query.isEmpty {
            let actions = [
                ("brew update", "Update Homebrew formulae"),
                ("brew upgrade", "Upgrade all outdated packages"),
                ("brew outdated", "List outdated packages"),
                ("brew doctor", "Check Homebrew health")
            ]
            return actions.map { cmd, subtitle in
                AppEntry(
                    id: "\(Self.brewPrefix)\(cmd)",
                    name: cmd,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: subtitle,
                    iconOverride: .tile(symbol: "mug.fill", tint: .orange))
            }
        }
        var rows: [AppEntry] = [
            AppEntry(
                id: "\(Self.brewPrefix)brew install \(query)",
                name: "brew install \(query)",
                url: placeholder,
                bundleID: nil,
                kind: .command,
                subtitle: "Install in Terminal",
                iconOverride: .tile(symbol: "arrow.down.circle.fill", tint: .orange))
        ]
        for pkg in brewResults {
            rows.append(
                AppEntry(
                    id: "\(Self.brewPrefix)brew install \(pkg)",
                    name: pkg,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "brew install \(pkg)",
                    iconOverride: .tile(symbol: "shippingbox.fill", tint: .orange)))
        }
        return rows
    }

    private nonisolated static func searchBrew(_ query: String) async -> [String] {
        let brewPath = ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let brewPath else { return [] }
        return await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(filePath: brewPath)
            process.arguments = ["search", query]
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return []
            }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return [] }
            let output = String(decoding: data, as: UTF8.self)
            var items: [String] = []
            for raw in output.split(whereSeparator: \.isNewline) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("==>") { continue }
                for token in line.split(whereSeparator: \.isWhitespace) {
                    let pkg = String(token)
                    if !pkg.isEmpty && !items.contains(pkg) {
                        items.append(pkg)
                        if items.count >= 8 { return items }
                    }
                }
            }
            return items
        }.value
    }

    private nonisolated static func runInTerminal(_ command: String) {
        let escaped = command
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = """
            tell application "Terminal"
                activate
                do script "\(escaped)"
            end tell
            """
        let proc = Process()
        proc.executableURL = URL(filePath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        try? proc.run()
    }

    // MARK: - Network / IP Info

    private func networkEntries() -> [AppEntry] {
        let placeholder = URL(string: "ifinder://network")!
        var rows: [AppEntry] = []
        if let local = Self.localIPv4() {
            rows.append(
                AppEntry(
                    id: "\(Self.copyPrefix)\(local)",
                    name: local,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Local IP Address · Return to copy",
                    iconOverride: .tile(symbol: "network", tint: .blue)))
        }
        let pubText = publicIP ?? "Loading…"
        rows.append(
            AppEntry(
                id: publicIP.map { "\(Self.copyPrefix)\($0)" } ?? "util:info:loading-ip",
                name: pubText,
                url: placeholder,
                bundleID: nil,
                kind: .command,
                subtitle: "Public IP Address · Return to copy",
                iconOverride: .tile(symbol: "globe", tint: .cyan)))
        if let wifi = CWWiFiClient.shared().interface() {
            let ssid = wifi.ssid() ?? (wifi.powerOn() ? "Connected" : "Wi-Fi Off")
            let rate = wifi.transmitRate() > 0 ? " · \(Int(wifi.transmitRate())) Mbps" : ""
            let rssi = wifi.rssiValue() != 0 ? " · \(wifi.rssiValue()) dBm" : ""
            rows.append(
                AppEntry(
                    id: "\(Self.copyPrefix)\(ssid)",
                    name: ssid,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Wi-Fi\(rate)\(rssi)",
                    iconOverride: .tile(symbol: "wifi", tint: .green)))
        }
        return rows
    }

    private nonisolated static func localIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0,
                let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET)
            else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(
                addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                nil, 0, NI_NUMERICHOST) == 0
            {
                let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                return String(decoding: bytes, as: UTF8.self)
            }
        }
        return nil
    }

    private nonisolated static func fetchPublicIP() async -> String? {
        guard let url = URL(string: "https://api.ipify.org?format=text") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        let ip = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return ip.isEmpty ? nil : ip
    }

    // MARK: - Color Picker

    private func colorEntries() -> [AppEntry] {
        let placeholder = URL(string: "ifinder://color-picker")!
        var rows: [AppEntry] = [
            AppEntry(
                id: Self.colorPickID,
                name: String(localized: "Pick Screen Color"),
                url: placeholder,
                bundleID: nil,
                kind: .command,
                subtitle: "Eyedropper · copies HEX immediately",
                iconOverride: .tile(symbol: "eyedropper.halffull", tint: .purple))
        ]
        if let color = lastPickedColor {
            for format in ColorFormat.offered(for: color) {
                let value = format.string(for: color)
                rows.append(
                    AppEntry(
                        id: "\(Self.copyPrefix)\(value)",
                        name: value,
                        url: placeholder,
                        bundleID: nil,
                        kind: .command,
                        subtitle: "Last picked color · Return to copy",
                        iconOverride: .tile(symbol: "paintpalette.fill", tint: .pink)))
            }
        }
        return rows
    }

    private func pickColor(core: AppCore) {
        NSColorSampler().show { [weak self] selected in
            guard let selected, let srgb = selected.usingColorSpace(.sRGB) else { return }
            let value = ColorValue(
                red: Double(srgb.redComponent),
                green: Double(srgb.greenComponent),
                blue: Double(srgb.blueComponent),
                alpha: Double(srgb.alphaComponent))
            let hex = ColorFormat.primary(for: value).string(for: value)
            Task { @MainActor in
                self?.lastPickedColor = value
                Paster.copyPlainText(hex)
                core.showMessage("Copied \(hex)")
            }
        }
    }
}
