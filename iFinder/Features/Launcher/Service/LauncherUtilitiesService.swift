import AppKit
import CoreWLAN
import CoreImage
import Darwin
import Foundation

/// Zero-idle native utility extensions inside the launcher:
/// - `kill` / `kill <app>`: list & terminate/force-quit running processes sorted by RAM
/// - `brew <pkg|cmd>`: search & install/upgrade Homebrew packages in Terminal
/// - `ip` / `my ip` / `wifi`: copy local IPv4, Wi-Fi SSID/link rate, and cached public IP
/// - `pick color` / `color picker` / `color`: native `NSColorSampler` + HEX/RGB/HSL/OKLCH copy
/// - `json ` / `jfmt `, `b64 ` / `b64enc ` / `b64dec `, `urlenc ` / `urldec `, `uuid`: offline developer utilities
@MainActor
@Observable
final class LauncherUtilitiesService {
    nonisolated static let killPrefix = "util:kill:"
    nonisolated static let brewPrefix = "util:brew:"
    nonisolated static let copyPrefix = "util:copy:"
    nonisolated static let devCopyPrefix = "util:dev:"
    nonisolated static let devErrorPrefix = "util:dev-err:"
    nonisolated static let colorPickID = "util:color:pick"
    nonisolated static let maxDevInputBytes = 256 * 1024

    nonisolated static let jsonPrettyID = "util:dev:json:pretty"
    nonisolated static let jsonMinifyID = "util:dev:json:minify"
    nonisolated static let base64EncodeID = "util:dev:b64:encode"
    nonisolated static let base64DecodeID = "util:dev:b64:decode"
    nonisolated static let urlEncodeID = "util:dev:url:encode"
    nonisolated static let urlDecodeID = "util:dev:url:decode"
    nonisolated static let uuidLowerID = "util:dev:uuid:lower"
    nonisolated static let uuidUpperID = "util:dev:uuid:upper"

    enum DevUtilityError: Error, Equatable, Sendable {
        case inputTooLarge(maxBytes: Int)
        case invalidJSON(String)
        case invalidBase64
        case invalidUTF8
        case invalidPercentEncoding
        case encodingFailed

        var message: String {
            switch self {
            case .inputTooLarge(let maxBytes):
                "Input exceeds \(maxBytes / 1024) KiB limit."
            case .invalidJSON(let reason):
                reason.isEmpty ? "Malformed JSON syntax." : reason
            case .invalidBase64:
                "Input is not valid Base64."
            case .invalidUTF8:
                "Decoded bytes are not valid UTF-8 text."
            case .invalidPercentEncoding:
                "Input contains invalid percent-encoding."
            case .encodingFailed:
                "Couldn’t encode input as UTF-8."
            }
        }
    }

    struct JSONFormatResult: Equatable, Sendable {
        let pretty: String
        let minified: String
        let rootType: String
    }

    enum DevUtilityQuery: Equatable, Sendable {
        case json(String)
        case base64Auto(String)
        case base64Encode(String)
        case base64Decode(String)
        case urlEncode(String)
        case urlDecode(String)
        case uuid
    }

    private static let keyboardQueries: Set<String> = ["keyboard brightness", "keyboard backlight", "kb brightness"]
    private static let brewActions: [String: String] = [
        "update": "Update Homebrew formulae", "upgrade": "Upgrade all outdated packages",
        "outdated": "List outdated packages", "doctor": "Check Homebrew health", "list": "List installed packages"
    ]
    private nonisolated static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private nonisolated static let devPlaceholderURL = URL(string: "ifinder://dev-utility")!
    @ObservationIgnored private let uuidProvider: () -> UUID
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    private(set) var awakeUntil: Date?

    private(set) var brewResults: [String] = []
    private(set) var publicIP: String?
    private(set) var lastPickedColor: ColorValue?

    @ObservationIgnored private var activeBrewQuery: String?
    @ObservationIgnored private var brewTask: Task<Void, Never>?
    @ObservationIgnored private var ipTask: Task<Void, Never>?
    @ObservationIgnored private var publicIPFetchedAt: Date?
    @ObservationIgnored private var cachedDevQuery: String?
    @ObservationIgnored private var cachedDevEntries: [AppEntry] = []
    @ObservationIgnored private var devPayloads: [String: String] = [:]
    @ObservationIgnored private var uuidPreview: UUID?

    init(uuidProvider: @escaping () -> UUID = UUID.init) {
        self.uuidProvider = uuidProvider
    }

    nonisolated static func isUtilityEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix("util:")
    }

    static func matches(_ rawQuery: String) -> Bool {
        if parseDevQuery(rawQuery) != nil { return true }
        let lower = rawQuery.trimmingCharacters(in: .whitespaces).lowercased()
        if keyboardQueries.contains(lower) || lower.hasPrefix("qr ") || lower == "keep awake" { return true }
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
        let devTrimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if let devQuery = Self.parseDevQuery(devTrimmed) {
            if case .uuid = devQuery {
                clearDevCache(keepUUID: true)
                if uuidPreview == nil { uuidPreview = uuidProvider() }
            } else {
                uuidPreview = nil
                if cachedDevQuery != devTrimmed {
                    let built = Self.buildDevEntries(for: devQuery)
                    cachedDevQuery = devTrimmed
                    cachedDevEntries = built.entries
                    devPayloads = built.payloads
                }
            }
            ipTask?.cancel()
            ipTask = nil
            brewTask?.cancel()
            activeBrewQuery = nil
            if !brewResults.isEmpty { brewResults = [] }
            return
        }
        clearDevCache(keepUUID: false)
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()

        if !["ip", "my ip"].contains(lower) || !UserDefaults.standard.bool(forKey: "builtins.network.ip") {
            ipTask?.cancel()
            ipTask = nil
        }
        if lower.hasPrefix("brew ") && UserDefaults.standard.bool(forKey: "builtins.brew.search") {
            let term = String(trimmed.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard term.count >= 2, Self.validPackage(term), Self.brewActions[term.lowercased()] == nil else {
                brewTask?.cancel()
                activeBrewQuery = nil
                brewResults = []
                return
            }
            guard term != activeBrewQuery else { return }
            brewResults = []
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

        if ["ip", "my ip"].contains(lower), UserDefaults.standard.bool(forKey: "builtins.network.ip") {
            let stale = publicIPFetchedAt.map { Date().timeIntervalSince($0) > 60 } ?? true
            if stale && ipTask == nil {
                ipTask = Task { [weak self] in
                    let fetched = await Self.fetchPublicIP()
                    await MainActor.run {
                        guard !Task.isCancelled, let self else { return }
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
        ipTask?.cancel()
        ipTask = nil
        brewTask?.cancel()
        brewTask = nil
        activeBrewQuery = nil
        clearDevCache(keepUUID: false)
        if !brewResults.isEmpty { brewResults = [] }
    }

    private func clearDevCache(keepUUID: Bool) {
        cachedDevQuery = nil
        cachedDevEntries = []
        devPayloads = [:]
        if !keepUUID { uuidPreview = nil }
    }

    func entries(for rawQuery: String) -> [AppEntry] {
        let devTrimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if let devQuery = Self.parseDevQuery(devTrimmed) {
            if case .uuid = devQuery {
                return Self.uuidEntries(preview: uuidPreview)
            }
            if cachedDevQuery == devTrimmed {
                return cachedDevEntries
            }
            return Self.buildDevEntries(for: devQuery).entries
        }
        let trimmed = rawQuery.trimmingCharacters(in: .whitespaces)
        let lower = trimmed.lowercased()

        if Self.keyboardQueries.contains(lower) {
            return [AppEntry(id: "util:backlight", name: "Keyboard Brightness",
                url: URL(string: "ifinder://keyboard")!, bundleID: nil, kind: .command,
                subtitle: "Open Keyboard settings", iconOverride: .tile(symbol: "keyboard", tint: .blue))]
        }
        if lower.hasPrefix("qr ") {
            let text = String(trimmed.dropFirst(3))
            guard !text.isEmpty, text.utf8.count <= 2_000 else { return [] }
            return [AppEntry(id: "util:qr", name: "Copy QR Code",
                url: URL(string: "ifinder://qr")!, bundleID: nil, kind: .command,
                subtitle: text, iconOverride: .tile(symbol: "qrcode", tint: .graphite))]
        }
        if lower == "keep awake" {
            return (awakeUntil == nil ? [30, 60, 120] : [0]).map { minutes in
                AppEntry(id: "util:awake:\(minutes)", name: minutes == 0 ? "Stop Keeping Awake" : "Keep Awake · \(minutes) min",
                    url: URL(string: "ifinder://awake")!, bundleID: nil, kind: .command,
                    subtitle: awakeUntil.map { "Until " + $0.formatted(date: .omitted, time: .shortened) }
                        ?? "Prevent idle system sleep · screen lock stays on",
                    iconOverride: .tile(symbol: "cup.and.saucer.fill", tint: .orange))
            }
        }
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
            return networkEntries(showPublic: ["ip", "my ip"].contains(lower))
        }
        if lower == "color" || lower == "pick color" || lower == "color picker"
            || lower == "eyedropper"
        {
            return colorEntries()
        }
        return []
    }

    func actionTitle(for entry: AppEntry) -> String {
        if entry.id == "util:backlight" { return "Open Settings" }
        if entry.id == "util:qr" { return "Copy QR Code" }
        if entry.id.hasPrefix("util:awake:") { return awakeUntil == nil ? "Start" : "Stop" }
        if entry.id.hasPrefix(Self.devErrorPrefix) { return "Invalid Input" }
        if entry.id == Self.uuidLowerID || entry.id == Self.uuidUpperID { return "Copy UUID" }
        if entry.id.hasPrefix(Self.devCopyPrefix) { return "Copy Result" }
        if entry.id.hasPrefix(Self.killPrefix) { return String(localized: "Quit Process") }
        if entry.id.hasPrefix(Self.brewPrefix) { return String(localized: "Run in Terminal") }
        if entry.id == Self.colorPickID { return String(localized: "Pick Color") }
        return String(localized: "Copy Value")
    }

    private func stopKeepingAwake() {
        expiryTask?.cancel()
        expiryTask = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
        awakeUntil = nil
    }

    static func qrImage(_ text: String) -> NSImage? {
        guard !text.isEmpty, text.utf8.count <= 2_000,
            let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let code = filter.outputImage else { return nil }
        let bounds = code.extent.insetBy(dx: -4, dy: -4)
        let padded = code.composited(over: CIImage(color: .white).cropped(to: bounds))
        let scaled = padded.transformed(by: CGAffineTransform(scaleX: 6, y: 6))
        guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id == "util:backlight" {
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            AppLauncher.openSettingsPane(bundleID: "com.apple.Keyboard-Settings.extension")
            return
        }
        if entry.id == "util:qr", let text = entry.subtitle, let image = Self.qrImage(text) {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.writeObjects([image]) { core.showMessage("QR code copied") }
            return
        }
        if entry.id.hasPrefix("util:awake:"), let minutes = Int(entry.id.dropFirst("util:awake:".count)),
            [0, 30, 60, 120].contains(minutes) {
            stopKeepingAwake()
            if minutes > 0 {
                activity = ProcessInfo.processInfo.beginActivity(
                    options: [.idleSystemSleepDisabled], reason: "Timed keep awake")
                awakeUntil = Date().addingTimeInterval(Double(minutes * 60))
                expiryTask = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
                    self?.stopKeepingAwake()
                }
            }
            core.showMessage(minutes > 0 ? "Keeping awake for \(minutes) minutes" : "Keep awake stopped")
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return
        }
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
        if entry.id.hasPrefix(Self.devErrorPrefix) {
            return
        }
        if entry.id == Self.uuidLowerID || entry.id == Self.uuidUpperID {
            copyUUID(uppercase: entry.id == Self.uuidUpperID, core: core, hidePalette: true)
            return
        }
        if entry.id.hasPrefix(Self.devCopyPrefix) {
            guard let value = devPayloads[entry.id] else { return }
            Paster.copyPlainText(value)
            core.showMessage(Self.devCopyMessage(for: entry.id))
            core.paletteCoordinator.hidePalette(restoreFocus: true)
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
        if entry.id.hasPrefix(Self.devErrorPrefix) {
            return nil
        }
        if entry.id == Self.uuidLowerID || entry.id == Self.uuidUpperID {
            let isUpper = entry.id == Self.uuidUpperID
            return PopoverMenuContent(
                header: entry.name,
                items: [
                    PopoverMenuItem(title: "Copy UUID", systemImage: "doc.on.doc", shortcut: "↵") {
                        self.copyUUID(uppercase: isUpper, core: core, hidePalette: false)
                    }
                ])
        }
        if entry.id.hasPrefix(Self.devCopyPrefix), let value = devPayloads[entry.id] {
            return PopoverMenuContent(
                header: entry.name,
                items: [
                    PopoverMenuItem(title: "Copy Result", systemImage: "doc.on.doc", shortcut: "↵") {
                        Paster.copyPlainText(value)
                        core.showMessage(Self.devCopyMessage(for: entry.id))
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

    // MARK: - Offline Developer Utilities

    private func copyUUID(uppercase: Bool, core: AppCore, hidePalette: Bool) {
        let value = Self.formatUUID(uuidPreview ?? uuidProvider(), uppercase: uppercase)
        uuidPreview = nil
        Paster.copyPlainText(value)
        core.showMessage("Copied UUID")
        if hidePalette {
            core.paletteCoordinator.hidePalette(restoreFocus: true)
        }
    }

    /// Parses explicit developer utility triggers without hijacking ordinary words or short prefixes.
    nonisolated static func parseDevQuery(_ rawQuery: String) -> DevUtilityQuery? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.utf8.count == 4, trimmed.utf8.elementsEqual("uuid".utf8, by: asciiEqualFold) {
            return .uuid
        }
        let prefixes: [(String, (String) -> DevUtilityQuery)] = [
            ("jfmt ", DevUtilityQuery.json),
            ("json ", DevUtilityQuery.json),
            ("b64enc ", DevUtilityQuery.base64Encode),
            ("b64dec ", DevUtilityQuery.base64Decode),
            ("b64 ", DevUtilityQuery.base64Auto),
            ("urlenc ", DevUtilityQuery.urlEncode),
            ("urldec ", DevUtilityQuery.urlDecode)
        ]
        for (prefix, builder) in prefixes {
            if let payload = dropASCIIPrefix(trimmed, prefix: prefix)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !payload.isEmpty
            {
                return builder(payload)
            }
        }
        return nil
    }

    nonisolated static func formatJSON(_ input: String) -> Result<JSONFormatResult, DevUtilityError> {
        let data = Data(input.utf8)
        guard data.count <= maxDevInputBytes else {
            return .failure(.inputTooLarge(maxBytes: maxDevInputBytes))
        }
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.invalidJSON("Malformed JSON syntax."))
        }
        guard !hasTrailingJSONComma(data) else {
            return .failure(.invalidJSON("Trailing commas are not valid JSON."))
        }
        do {
            // `options: []` rejects fragments so `JSONSerialization.data` cannot raise an ObjC exception.
            let object = try JSONSerialization.jsonObject(with: data, options: [])
            guard JSONSerialization.isValidJSONObject(object) else {
                return .failure(.invalidJSON("Top-level value must be a JSON object or array."))
            }
            let prettyData = try JSONSerialization.data(
                withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            let minifiedData = try JSONSerialization.data(
                withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])
            guard let pretty = String(data: prettyData, encoding: .utf8),
                let minified = String(data: minifiedData, encoding: .utf8)
            else {
                return .failure(.encodingFailed)
            }
            let rootType = object is [Any] ? "Array" : "Object"
            return .success(JSONFormatResult(pretty: pretty, minified: minified, rootType: rootType))
        } catch {
            return .failure(.invalidJSON(sanitizedJSONError(error)))
        }
    }

    nonisolated static func encodeBase64(_ input: String) -> Result<String, DevUtilityError> {
        let data = Data(input.utf8)
        guard data.count <= maxDevInputBytes else {
            return .failure(.inputTooLarge(maxBytes: maxDevInputBytes))
        }
        return .success(data.base64EncodedString())
    }

    nonisolated static func decodeBase64(_ input: String) -> Result<String, DevUtilityError> {
        guard input.utf8.count <= maxDevInputBytes else {
            return .failure(.inputTooLarge(maxBytes: maxDevInputBytes))
        }
        var normalized: [UInt8] = []
        normalized.reserveCapacity(input.utf8.count)
        var hasStandard = false
        var hasURLSafe = false
        var sawPadding = false
        var paddingCount = 0
        for byte in input.utf8 {
            if byte == 0x0A || byte == 0x0D { continue }
            if byte == 0x3D {  // '=' may only appear as 1–2 trailing padding characters.
                sawPadding = true
                paddingCount += 1
                if paddingCount > 2 { return .failure(.invalidBase64) }
                normalized.append(byte)
                continue
            }
            if sawPadding { return .failure(.invalidBase64) }
            switch byte {
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39:  // A-Z, a-z, 0-9
                normalized.append(byte)
            case 0x2B, 0x2F:  // +, /
                hasStandard = true
                normalized.append(byte)
            case 0x2D:  // -
                hasURLSafe = true
                normalized.append(0x2B)
            case 0x5F:  // _
                hasURLSafe = true
                normalized.append(0x2F)
            default:
                return .failure(.invalidBase64)
            }
        }
        let normalizedData = Data(normalized)
        guard !normalizedData.isEmpty, !(hasStandard && hasURLSafe), normalizedData.count % 4 == 0,
            let decoded = Data(base64Encoded: normalizedData),
            decoded.base64EncodedData() == normalizedData
        else {
            return .failure(.invalidBase64)
        }
        guard let text = String(data: decoded, encoding: .utf8) else {
            return .failure(.invalidUTF8)
        }
        return .success(text)
    }

    nonisolated static func urlEncode(_ input: String) -> Result<String, DevUtilityError> {
        guard input.utf8.count <= maxDevInputBytes else {
            return .failure(.inputTooLarge(maxBytes: maxDevInputBytes))
        }
        guard let encoded = input.addingPercentEncoding(withAllowedCharacters: rfc3986Unreserved) else {
            return .failure(.encodingFailed)
        }
        return .success(encoded)
    }

    nonisolated static func urlDecode(_ input: String) -> Result<String, DevUtilityError> {
        guard input.utf8.count <= maxDevInputBytes else {
            return .failure(.inputTooLarge(maxBytes: maxDevInputBytes))
        }
        let bytes = Array(input.utf8)
        var index = 0
        while index < bytes.count {
            if bytes[index] == 0x25 {  // '%'
                guard index + 2 < bytes.count,
                    isASCIIHex(bytes[index + 1]),
                    isASCIIHex(bytes[index + 2])
                else {
                    return .failure(.invalidPercentEncoding)
                }
                index += 3
            } else {
                index += 1
            }
        }
        guard let decoded = input.removingPercentEncoding else {
            return .failure(.invalidPercentEncoding)
        }
        return .success(decoded)
    }

    nonisolated static func formatUUID(_ uuid: UUID, uppercase: Bool = false) -> String {
        uppercase ? uuid.uuidString : uuid.uuidString.lowercased()
    }

    /// Slices before collapsing whitespace so 256 KiB inputs are never scanned for row previews.
    nonisolated static func devPreview(_ text: String, limit: Int = 120) -> String {
        let cutoff = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex)
        let slice = cutoff.map { text[..<$0] } ?? text[...]
        var collapsed = String()
        collapsed.reserveCapacity(min(slice.utf8.count, limit))
        var lastWasSpace = false
        for character in slice {
            if character == "\r" || character == "\n" || character == "\t" || character == " " {
                if !lastWasSpace {
                    collapsed.append(" ")
                    lastWasSpace = true
                }
            } else {
                collapsed.append(character)
                lastWasSpace = false
            }
        }
        let trimmed = collapsed.trimmingCharacters(in: .whitespaces)
        return cutoff == nil ? trimmed : trimmed + "…"
    }

    private nonisolated static func buildDevEntries(
        for query: DevUtilityQuery
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        switch query {
        case .uuid:
            return (uuidEntries(preview: nil), [:])
        case .json(let input):
            switch formatJSON(input) {
            case .success(let result):
                return (
                    [
                        devEntry(
                            id: jsonPrettyID, name: "Pretty-print JSON",
                            subtitle: "\(result.rootType) · \(result.pretty.utf8.count) bytes · \(devPreview(result.pretty))",
                            symbol: "curlybraces", tint: .indigo),
                        devEntry(
                            id: jsonMinifyID, name: "Minify JSON",
                            subtitle: "\(result.minified.utf8.count) bytes · \(devPreview(result.minified))",
                            symbol: "arrow.down.right.and.arrow.up.left", tint: .indigo)
                    ],
                    [jsonPrettyID: result.pretty, jsonMinifyID: result.minified]
                )
            case .failure(let error):
                let title = error == .inputTooLarge(maxBytes: maxDevInputBytes) ? "Input Too Large" : "Invalid JSON"
                return ([devErrorEntry(id: "\(devErrorPrefix)json", name: title, error: error)], [:])
            }
        case .base64Encode(let input):
            switch encodeBase64(input) {
            case .success(let encoded):
                return (
                    [
                        devEntry(
                            id: base64EncodeID, name: "Base64 Encode",
                            subtitle: "\(encoded.utf8.count) chars · \(devPreview(encoded))",
                            symbol: "chevron.left.forwardslash.chevron.right", tint: .cyan)
                    ],
                    [base64EncodeID: encoded]
                )
            case .failure(let error):
                return ([devErrorEntry(id: "\(devErrorPrefix)b64", name: "Input Too Large", error: error)], [:])
            }
        case .base64Decode(let input):
            switch decodeBase64(input) {
            case .success(let decoded):
                return (
                    [
                        devEntry(
                            id: base64DecodeID, name: "Base64 Decode",
                            subtitle: "\(decoded.utf8.count) bytes · \(devPreview(decoded))",
                            symbol: "doc.text", tint: .cyan)
                    ],
                    [base64DecodeID: decoded]
                )
            case .failure(let error):
                let title = error == .inputTooLarge(maxBytes: maxDevInputBytes) ? "Input Too Large" : "Invalid Base64"
                return ([devErrorEntry(id: "\(devErrorPrefix)b64", name: title, error: error)], [:])
            }
        case .base64Auto(let input):
            guard case .success(let encoded) = encodeBase64(input) else {
                let err = DevUtilityError.inputTooLarge(maxBytes: maxDevInputBytes)
                return ([devErrorEntry(id: "\(devErrorPrefix)b64", name: "Input Too Large", error: err)], [:])
            }
            let encodeRow = devEntry(
                id: base64EncodeID, name: "Base64 Encode",
                subtitle: "\(encoded.utf8.count) chars · \(devPreview(encoded))",
                symbol: "chevron.left.forwardslash.chevron.right", tint: .cyan)
            if case .success(let decoded) = decodeBase64(input), isPrintableUTF8(decoded) {
                let decodeRow = devEntry(
                    id: base64DecodeID, name: "Base64 Decode",
                    subtitle: "\(decoded.utf8.count) bytes · \(devPreview(decoded))",
                    symbol: "doc.text", tint: .cyan)
                let looksEncoded = input.utf8.count >= 8
                    || input.utf8.contains { $0 == 0x3D || $0 == 0x2B || $0 == 0x2F || $0 == 0x2D || $0 == 0x5F }
                let entries = looksEncoded ? [decodeRow, encodeRow] : [encodeRow, decodeRow]
                return (entries, [base64EncodeID: encoded, base64DecodeID: decoded])
            }
            return ([encodeRow], [base64EncodeID: encoded])
        case .urlEncode(let input):
            switch urlEncode(input) {
            case .success(let encoded):
                return (
                    [
                        devEntry(
                            id: urlEncodeID, name: "URL Encode",
                            subtitle: "\(encoded.utf8.count) chars · \(devPreview(encoded))",
                            symbol: "link", tint: .blue)
                    ],
                    [urlEncodeID: encoded]
                )
            case .failure(let error):
                let title = error == .inputTooLarge(maxBytes: maxDevInputBytes) ? "Input Too Large" : "URL Encode Failed"
                return ([devErrorEntry(id: "\(devErrorPrefix)url", name: title, error: error)], [:])
            }
        case .urlDecode(let input):
            switch urlDecode(input) {
            case .success(let decoded):
                return (
                    [
                        devEntry(
                            id: urlDecodeID, name: "URL Decode",
                            subtitle: "\(decoded.utf8.count) bytes · \(devPreview(decoded))",
                            symbol: "arrow.uturn.backward.circle", tint: .blue)
                    ],
                    [urlDecodeID: decoded]
                )
            case .failure(let error):
                let title = error == .inputTooLarge(maxBytes: maxDevInputBytes) ? "Input Too Large" : "Invalid URL Encoding"
                return ([devErrorEntry(id: "\(devErrorPrefix)url", name: title, error: error)], [:])
            }
        }
    }

    private nonisolated static func uuidEntries(preview: UUID?) -> [AppEntry] {
        [
            devEntry(
                id: uuidLowerID, name: "Copy UUID v4",
                subtitle: preview.map { formatUUID($0, uppercase: false) }
                    ?? "Generate & copy lowercase RFC 4122 UUID",
                symbol: "number", tint: .purple),
            devEntry(
                id: uuidUpperID, name: "Copy UUID v4 (Uppercase)",
                subtitle: preview.map { formatUUID($0, uppercase: true) }
                    ?? "Generate & copy uppercase RFC 4122 UUID",
                symbol: "number", tint: .purple)
        ]
    }

    private nonisolated static func devEntry(
        id: String, name: String, subtitle: String, symbol: String, tint: IconTint
    ) -> AppEntry {
        AppEntry(
            id: id, name: name, url: devPlaceholderURL, bundleID: nil, kind: .command,
            subtitle: subtitle, iconOverride: .tile(symbol: symbol, tint: tint))
    }

    private nonisolated static func devErrorEntry(id: String, name: String, error: DevUtilityError) -> AppEntry {
        devEntry(id: id, name: name, subtitle: error.message, symbol: "exclamationmark.triangle.fill", tint: .orange)
    }

    private nonisolated static func devCopyMessage(for id: String) -> String {
        switch id {
        case jsonPrettyID: "Copied pretty JSON"
        case jsonMinifyID: "Copied minified JSON"
        case base64EncodeID: "Copied Base64"
        case base64DecodeID: "Copied decoded text"
        case urlEncodeID: "Copied URL-encoded text"
        case urlDecodeID: "Copied decoded URL text"
        case uuidLowerID, uuidUpperID: "Copied UUID"
        default: "Copied result"
        }
    }

    private nonisolated static func sanitizedJSONError(_ error: Error) -> String {
        let nsError = error as NSError
        let raw = (nsError.userInfo[NSDebugDescriptionErrorKey] as? String)
            ?? nsError.localizedDescription
        let cleaned = devPreview(raw, limit: 120)
        return cleaned.isEmpty ? "Malformed JSON syntax." : cleaned
    }

    private nonisolated static func asciiEqualFold(_ lhs: UInt8, _ rhs: UInt8) -> Bool {
        let lowerL = (lhs >= 0x41 && lhs <= 0x5A) ? lhs + 32 : lhs
        let lowerR = (rhs >= 0x41 && rhs <= 0x5A) ? rhs + 32 : rhs
        return lowerL == lowerR
    }

    private nonisolated static func dropASCIIPrefix(_ text: String, prefix: String) -> String? {
        let prefixBytes = prefix.utf8
        guard text.utf8.count >= prefixBytes.count else { return nil }
        let head = text.utf8.prefix(prefixBytes.count)
        guard head.elementsEqual(prefixBytes, by: asciiEqualFold) else { return nil }
        guard let end = text.utf8.index(
            text.utf8.startIndex, offsetBy: prefixBytes.count, limitedBy: text.utf8.endIndex
        ) else { return nil }
        return String(text[end...])
    }

    private nonisolated static func hasTrailingJSONComma(_ data: Data) -> Bool {
        var inString = false
        var escaped = false
        var sawComma = false
        for byte in data {
            if inString {
                if escaped {
                    escaped = false
                } else if byte == 0x5C {  // '\'
                    escaped = true
                } else if byte == 0x22 {  // '"'
                    inString = false
                }
                continue
            }
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D:  // JSON whitespace
                continue
            case 0x22:  // '"'
                inString = true
                sawComma = false
            case 0x2C:  // ','
                sawComma = true
            case 0x7D, 0x5D:  // '}', ']'
                if sawComma { return true }
                sawComma = false
            default:
                sawComma = false
            }
        }
        return false
    }

    private nonisolated static func isASCIIHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    private nonisolated static func isPrintableUTF8(_ text: String) -> Bool {
        text.utf8.allSatisfy { byte in
            (byte >= 0x20 && byte != 0x7F) || byte == 0x09 || byte == 0x0A || byte == 0x0D
        }
    }

    // MARK: - Kill Process

    private func processEntries(filter: String) -> [AppEntry] {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> (NSRunningApplication, Int64)? in
            guard app.processIdentifier != myPID,
                let name = app.localizedName, !name.isEmpty,
                app.activationPolicy == .regular, app.bundleIdentifier != "com.apple.finder"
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
            pid != ProcessInfo.processInfo.processIdentifier,
            let app = NSRunningApplication(processIdentifier: pid), app.activationPolicy == .regular,
            app.bundleIdentifier != "com.apple.finder", app.bundleURL == entry.url,
            app.localizedName == entry.name
        else { return }
        let alert = NSAlert()
        alert.messageText = force ? "Force quit \(entry.name)?" : "Quit \(entry.name)?"
        alert.informativeText = "Unsaved changes may be lost."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: force ? "Force Quit" : "Quit")
        guard alert.runModal() == .alertSecondButtonReturn, !app.isTerminated else { return }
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
        if query.isEmpty || Self.brewActions[query.lowercased()] != nil {
            let actions = ["update", "upgrade", "outdated", "doctor", "list"].compactMap { name -> (String, String)? in
                guard query.isEmpty || name == query.lowercased(), let label = Self.brewActions[name] else { return nil }
                return ("brew " + name, label)
            }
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
        guard Self.validPackage(query) else { return [] }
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
        for pkg in brewResults where query == activeBrewQuery && pkg != query && Self.validPackage(pkg) {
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

    nonisolated static func validPackage(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        return value.utf8.count <= 200 && (parts.count == 1 || parts.count == 3) && parts.allSatisfy { part in
            guard let first = part.first, first.isLetter || first.isNumber else { return false }
            return part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "+._@-".contains($0)) }
        }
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

    private static func runInTerminal(_ command: String) {
        guard Self.brewActions.keys.contains(where: { "brew " + $0 == command })
            || (command.hasPrefix("brew install ") && validPackage(String(command.dropFirst("brew install ".count))))
        else { return }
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

    private func networkEntries(showPublic: Bool) -> [AppEntry] {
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
        if showPublic, UserDefaults.standard.bool(forKey: "builtins.network.ip") {
            let pubText = publicIP ?? "Public IP unavailable"
            rows.append(
                AppEntry(
                    id: publicIP.map { "\(Self.copyPrefix)\($0)" } ?? "util:info:loading-ip",
                    name: pubText,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Public IP Address · Return to copy",
                    iconOverride: .tile(symbol: "globe", tint: .cyan)))
        }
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

    nonisolated static func validatePublicIP(_ data: Data) -> String? {
        guard data.count <= 64 else { return nil }
        let ip = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return nil }
        var v4 = in_addr()
        var v6 = in6_addr()
        let isValid = ip.withCString { pointer in
            inet_pton(AF_INET, pointer, &v4) == 1 || inet_pton(AF_INET6, pointer, &v6) == 1
        }
        return isValid ? ip : nil
    }

    private nonisolated static func fetchPublicIP() async -> String? {
        guard let url = URL(string: "https://api.ipify.org?format=text") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 4
        guard let (data, response) = try? await WebSuggestService.session.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return validatePublicIP(data)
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
