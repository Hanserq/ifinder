import AppKit
import CoreImage
import CoreWLAN
import CryptoKit
import Darwin
import Foundation

/// Zero-idle native utility extensions inside the launcher:
/// - `remind` / `event` / `scratch` / `shelf` / `drives`: open native utility windows on demand
/// - `kill` / `kill <app>`: list & terminate/force-quit running processes sorted by RAM
/// - `brew <pkg|cmd>`: search & install/upgrade Homebrew packages in Terminal
/// - `ip` / `my ip` / `wifi`: copy local IPv4, Wi-Fi SSID/link rate, and cached public IP
/// - `pick color` / `color picker` / `color`: native `NSColorSampler` + HEX/RGB/HSL/OKLCH copy
/// - `json ` / `jfmt `, `b64 ` / `b64enc ` / `b64dec `, `urlenc ` / `urldec `, `uuid`: offline developer utilities
/// - `clean ` / `case ` / `epoch ` / `http ` / `regex ` / `diff ` (with `|`) / `jwt ` / `hash `: offline transforms
/// - `wa ` / `whatsapp `: offline draft-only WhatsApp deep-link (`whatsapp://send`)
@MainActor
@Observable
final class LauncherUtilitiesService {
    nonisolated static let killPrefix = "util:kill:"
    nonisolated static let brewPrefix = "util:brew:"
    nonisolated static let copyPrefix = "util:copy:"
    nonisolated static let toolPrefix = "util:tool:"
    nonisolated static let devCopyPrefix = "util:dev:"
    nonisolated static let devErrorPrefix = "util:dev-err:"
    nonisolated static let colorPickID = "util:color:pick"
    nonisolated static let whatsappDraftID = "util:whatsapp:draft"
    nonisolated static let loadingIPID = "util:info:loading-ip"
    nonisolated static let wifiStatusID = "util:info:wifi-status"
    nonisolated static let maxDevInputBytes = 256 * 1024
    nonisolated static let maxRegexPatternBytes = 256
    nonisolated static let maxRegexTextBytes = 8 * 1024
    nonisolated static let maxDiffLines = 200
    nonisolated static let maxWhatsAppMessageBytes = 2_000

    struct WhatsAppDraft: Equatable, Sendable {
        let phone: String?
        let message: String
        let url: URL
    }

    nonisolated static let jsonPrettyID = "util:dev:json:pretty"
    nonisolated static let jsonMinifyID = "util:dev:json:minify"
    nonisolated static let base64EncodeID = "util:dev:b64:encode"
    nonisolated static let base64DecodeID = "util:dev:b64:decode"
    nonisolated static let urlEncodeID = "util:dev:url:encode"
    nonisolated static let urlDecodeID = "util:dev:url:decode"
    nonisolated static let uuidLowerID = "util:dev:uuid:lower"
    nonisolated static let uuidUpperID = "util:dev:uuid:upper"
    nonisolated static let cleanURLID = "util:dev:clean"
    nonisolated static let casePrefix = "util:dev:case:"
    nonisolated static let epochISOID = "util:dev:epoch:iso"
    nonisolated static let epochLocalID = "util:dev:epoch:local"
    nonisolated static let epochSecondsID = "util:dev:epoch:seconds"
    nonisolated static let epochMillisID = "util:dev:epoch:millis"
    nonisolated static let httpPrefix = "util:dev:http:"
    nonisolated static let regexFirstID = "util:dev:regex:first"
    nonisolated static let regexAllID = "util:dev:regex:all"
    nonisolated static let diffResultID = "util:dev:diff"
    nonisolated static let jwtPayloadID = "util:dev:jwt:payload"
    nonisolated static let jwtHeaderID = "util:dev:jwt:header"
    nonisolated static let jwtExpID = "util:dev:jwt:exp"
    nonisolated static let hashSHA256ID = "util:dev:hash:sha256"
    nonisolated static let hashSHA512ID = "util:dev:hash:sha512"

    enum NativeToolAlias: String, Sendable {
        case remind, event, scratch, shelf, drives
    }

    enum CaseStyle: String, CaseIterable, Sendable {
        case upper, lower, title, camel, snake, kebab

        var label: String {
            switch self {
            case .upper: "UPPERCASE"
            case .lower: "lowercase"
            case .title: "Title Case"
            case .camel: "camelCase"
            case .snake: "snake_case"
            case .kebab: "kebab-case"
            }
        }
    }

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
        case cleanURL(String)
        case letterCase(CaseStyle?, String)
        case epoch(String)
        case httpStatus(String)
        case regex(pattern: String, text: String)
        case diff(left: String, right: String)
        case jwt(String)
        case hash(String)
    }

    private static let keyboardQueries: Set<String> = ["keyboard brightness", "keyboard backlight", "kb brightness"]
    private static let brewActions: [String: String] = [
        "update": "Update Homebrew formulae", "upgrade": "Upgrade all outdated packages",
        "outdated": "List outdated packages", "doctor": "Check Homebrew health", "list": "List installed packages"
    ]
    private nonisolated static let rfc3986Unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private nonisolated static let devPlaceholderURL = URL(string: "ifinder://dev-utility")!
    private static let qrContext = CIContext(options: [.cacheIntermediates: false])
    private nonisolated static let trackingParamNames: Set<String> = [
        "fbclid", "gclid", "gclsrc", "dclid", "msclkid", "igshid", "igsh", "ref_src", "ref_url",
        "yclid", "mkt_tok", "_hsenc", "_hsmi", "hsctatracking", "vero_id", "oly_enc_id",
        "oly_anon_id", "fb_action_ids", "fb_action_types", "fb_source", "s_kwcid", "twclid",
        "ttclid", "wickedid", "epik", "scid"
    ]
    private nonisolated static let httpStatusTable: [Int: (reason: String, detail: String)] = [
        100: ("Continue", "Client should continue sending the request body."),
        101: ("Switching Protocols", "Server is switching protocols as requested."),
        102: ("Processing", "Server has received and is processing the request."),
        103: ("Early Hints", "Preliminary response headers before the final status."),
        200: ("OK", "Request succeeded."),
        201: ("Created", "Request succeeded and created a new resource."),
        202: ("Accepted", "Request accepted for asynchronous processing."),
        203: ("Non-Authoritative Information", "Returned metadata differs from origin server."),
        204: ("No Content", "Request succeeded with no response body."),
        205: ("Reset Content", "Request succeeded; client should reset the view."),
        206: ("Partial Content", "Returned partial range of the requested resource."),
        207: ("Multi-Status", "Response conveys multiple status codes."),
        208: ("Already Reported", "DAV binding members already enumerated."),
        226: ("IM Used", "Server fulfilled a GET using instance manipulations."),
        300: ("Multiple Choices", "Multiple possible responses for the resource."),
        301: ("Moved Permanently", "Resource permanently moved to a new URL."),
        302: ("Found", "Resource temporarily located at another URL."),
        303: ("See Other", "Client should GET the resource at another URL."),
        304: ("Not Modified", "Cached version is still valid."),
        307: ("Temporary Redirect", "Temporarily redirected; keep request method."),
        308: ("Permanent Redirect", "Permanently redirected; keep request method."),
        400: ("Bad Request", "Server couldn't understand malformed request syntax."),
        401: ("Unauthorized", "Authentication is required and missing or invalid."),
        402: ("Payment Required", "Reserved for future payment-required flows."),
        403: ("Forbidden", "Server refuses to authorize the request."),
        404: ("Not Found", "Requested resource couldn't be found."),
        405: ("Method Not Allowed", "HTTP method is not supported for this resource."),
        406: ("Not Acceptable", "No representation matches Accept headers."),
        407: ("Proxy Authentication Required", "Authenticate with the proxy first."),
        408: ("Request Timeout", "Server timed out waiting for the request."),
        409: ("Conflict", "Request conflicts with current resource state."),
        410: ("Gone", "Resource is permanently deleted and unavailable."),
        411: ("Length Required", "Content-Length header is required."),
        412: ("Precondition Failed", "Conditional request header failed."),
        413: ("Content Too Large", "Request payload exceeds server limit."),
        414: ("URI Too Long", "Request URI exceeds server limit."),
        415: ("Unsupported Media Type", "Request media type is not supported."),
        416: ("Range Not Satisfiable", "Requested byte range cannot be served."),
        417: ("Expectation Failed", "Server couldn't meet Expect header requirements."),
        418: ("I'm a teapot", "Server refuses to brew coffee in a teapot."),
        421: ("Misdirected Request", "Request sent to a server unable to respond."),
        422: ("Unprocessable Content", "Syntax valid, but request has semantic errors."),
        423: ("Locked", "Resource being accessed is locked."),
        424: ("Failed Dependency", "Request failed because a previous request failed."),
        425: ("Too Early", "Server won't risk replaying an early request."),
        426: ("Upgrade Required", "Client must switch to a different protocol."),
        428: ("Precondition Required", "Origin server requires a conditional request."),
        429: ("Too Many Requests", "Client exceeded the rate limit."),
        431: ("Request Header Fields Too Large", "Header fields exceed server size limits."),
        451: ("Unavailable For Legal Reasons", "Access denied due to legal demand."),
        500: ("Internal Server Error", "Unexpected condition prevented fulfilling request."),
        501: ("Not Implemented", "Server doesn't support the requested functionality."),
        502: ("Bad Gateway", "Invalid response received from upstream server."),
        503: ("Service Unavailable", "Server temporarily overloaded or in maintenance."),
        504: ("Gateway Timeout", "Upstream server didn't respond in time."),
        505: ("HTTP Version Not Supported", "Server doesn't support this HTTP version."),
        506: ("Variant Also Negotiates", "Transparent content negotiation config error."),
        507: ("Insufficient Storage", "Server can't store representation needed."),
        508: ("Loop Detected", "Infinite loop detected while processing request."),
        510: ("Not Extended", "Further extensions required to fulfill request."),
        511: ("Network Authentication Required", "Client must authenticate to gain network access.")
    ]
    @ObservationIgnored private let uuidProvider: () -> UUID
    @ObservationIgnored private var activity: NSObjectProtocol?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    private(set) var awakeUntil: Date?

    private(set) var brewResults: [String] = []
    private(set) var publicIP: String?
    private(set) var lastPickedColor: ColorValue?
    private(set) var recentColors: [ColorValue] = []

    @ObservationIgnored private var activeBrewQuery: String?
    @ObservationIgnored private var brewTask: Task<Void, Never>?
    @ObservationIgnored private var ipTask: Task<Void, Never>?
    @ObservationIgnored private var publicIPFetchedAt: Date?
    @ObservationIgnored private var publicIPLastAttemptAt: Date?
    @ObservationIgnored private var publicIPFailureCount = 0
    @ObservationIgnored private var cachedDevQuery: String?
    @ObservationIgnored private var cachedDevEntries: [AppEntry] = []
    @ObservationIgnored private var devPayloads: [String: String] = [:]
    @ObservationIgnored private var uuidPreview: UUID?
    let portManager = PortManagerService()
    let mediaActions = LocalMediaActionsService()
    let offlineTranslate = OfflineTranslateService()
    @ObservationIgnored var timer: TimerService?
    @ObservationIgnored var bluetoothSwitcher: BluetoothAudioSwitcher?
    @ObservationIgnored var moodModes: MoodModeService?
    @ObservationIgnored var screenOCROverlay: ScreenOCROverlayController?
    @ObservationIgnored var isToolVisible: ((CommandID) -> Bool)?

    private func toolEnabled(_ id: CommandID) -> Bool {
        isToolVisible?(id) ?? true
    }

    init(uuidProvider: @escaping () -> UUID = UUID.init) {
        self.uuidProvider = uuidProvider
    }

    nonisolated static func isUtilityEntry(_ entry: AppEntry) -> Bool {
        entry.id.hasPrefix("util:")
    }

    static func matches(_ rawQuery: String) -> Bool {
        if parseNativeToolQuery(rawQuery) != nil || parseDevQuery(rawQuery) != nil
            || parseWhatsAppQuery(rawQuery) != nil
        {
            return true
        }
        if ScreenOCRService.matches(rawQuery)
            || BluetoothDeviceItem.matches(rawQuery)
            || ParsedTimerCommand.parse(rawQuery) != nil
            || MoodMode.matches(rawQuery)
            || PortManagerService.matches(rawQuery)
            || LocalMediaActionsService.matches(rawQuery)
            || OfflineTranslateService.matches(rawQuery)
        {
            return true
        }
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
        portManager.update(query: query, enabled: toolEnabled(.openPortManager))
        offlineTranslate.update(query: query, enabled: toolEnabled(.openOfflineTranslate))
        bluetoothSwitcher?.update(query: query, enabled: toolEnabled(.cycleBluetoothAudio))
        if PortManagerService.matches(query)
            || OfflineTranslateService.matches(query)
            || LocalMediaActionsService.matches(query)
            || ScreenOCRService.matches(query)
            || BluetoothDeviceItem.matches(query)
            || ParsedTimerCommand.parse(query) != nil
            || MoodMode.matches(query)
        {
            clearDevCache(keepUUID: false)
            ipTask?.cancel()
            ipTask = nil
            brewTask?.cancel()
            activeBrewQuery = nil
            if !brewResults.isEmpty { brewResults = [] }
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
            let now = Date()
            let shouldFetch: Bool
            if let lastAttempt = publicIPLastAttemptAt {
                if publicIPFailureCount > 0 {
                    let backoff = min(120.0, 15.0 * pow(2.0, Double(publicIPFailureCount - 1)))
                    shouldFetch = now.timeIntervalSince(lastAttempt) >= backoff
                } else {
                    shouldFetch = publicIPFetchedAt.map { now.timeIntervalSince($0) > 60 } ?? true
                }
            } else {
                shouldFetch = true
            }
            if shouldFetch && ipTask == nil {
                publicIPLastAttemptAt = now
                ipTask = Task { [weak self] in
                    let fetched = await Self.fetchPublicIP()
                    await MainActor.run {
                        guard !Task.isCancelled, let self else { return }
                        if let fetched {
                            self.publicIP = fetched
                            self.publicIPFetchedAt = Date()
                            self.publicIPFailureCount = 0
                        } else {
                            self.publicIPFailureCount = min(self.publicIPFailureCount + 1, 4)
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
        portManager.reset()
        offlineTranslate.reset()
        bluetoothSwitcher?.reset()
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
        if ScreenOCRService.matches(rawQuery) {
            return toolEnabled(.captureScreenText) ? ScreenOCRService.entries(for: rawQuery) : []
        }
        if BluetoothDeviceItem.matches(rawQuery), let bluetoothSwitcher {
            return toolEnabled(.cycleBluetoothAudio) ? bluetoothSwitcher.entries(for: rawQuery) : []
        }
        if ParsedTimerCommand.parse(rawQuery) != nil, let timer {
            return timer.entries(
                for: rawQuery, includeTimer: toolEnabled(.toggleTimer),
                includeStopwatch: toolEnabled(.startStopwatch))
        }
        if let moodQuery = MoodMode.parseQuery(rawQuery), let moodModes {
            let allowCycle = toolEnabled(.cycleMoodMode)
            let allowRestore = toolEnabled(.restoreMoodMode)
            switch moodQuery {
            case .restore:
                return allowRestore ? moodModes.entries(for: rawQuery) : []
            case .list, .mode:
                let rows = moodModes.entries(for: rawQuery)
                if allowCycle && allowRestore { return rows }
                if allowCycle { return rows.filter { $0.id != MoodModeService.restoreEntryID } }
                if allowRestore { return rows.filter { $0.id == MoodModeService.restoreEntryID } }
                return []
            }
        }
        if PortManagerService.matches(rawQuery) {
            return toolEnabled(.openPortManager) ? portManager.entries(for: rawQuery) : []
        }
        if LocalMediaActionsService.matches(rawQuery) {
            return toolEnabled(.openMediaActions) ? mediaActions.entries(for: rawQuery) : []
        }
        if OfflineTranslateService.matches(rawQuery) {
            return toolEnabled(.openOfflineTranslate) ? offlineTranslate.entries(for: rawQuery) : []
        }
        if let toolMatch = Self.parseNativeToolQuery(rawQuery) {
            return [Self.nativeToolEntry(for: toolMatch.tool, input: toolMatch.input)]
        }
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
        if let draft = Self.parseWhatsAppQuery(rawQuery) {
            let title = draft.phone.map { "Draft WhatsApp to +\($0)" } ?? "Draft WhatsApp Message"
            return [
                AppEntry(
                    id: Self.whatsappDraftID,
                    name: title,
                    url: draft.url,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Open draft in WhatsApp · \(Self.devPreview(draft.message))",
                    iconOverride: .tile(symbol: "message.fill", tint: .green))
            ]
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
        if entry.id == ScreenOCRService.entryID { return String(localized: "Capture Text") }
        if BluetoothAudioSwitcher.isBluetoothEntry(entry), let bluetoothSwitcher {
            return bluetoothSwitcher.actionTitle(for: entry)
        }
        if TimerService.isTimerEntry(entry), let timer {
            return timer.actionTitle(for: entry)
        }
        if MoodModeService.isMoodEntry(entry), let moodModes {
            return moodModes.actionTitle(for: entry)
        }
        if entry.id.hasPrefix(PortManagerService.entryIDPrefix) {
            return portManager.actionTitle(for: entry)
        }
        if entry.id.hasPrefix(LocalMediaActionsService.entryIDPrefix) {
            return mediaActions.actionTitle(for: entry)
        }
        if entry.id.hasPrefix(OfflineTranslateService.entryIDPrefix) {
            return offlineTranslate.actionTitle(for: entry)
        }
        if entry.id == "util:backlight" { return "Open Settings" }
        if entry.id == "util:qr" { return "Copy QR Code" }
        if entry.id.hasPrefix("util:awake:") { return awakeUntil == nil ? "Start" : "Stop" }
        if entry.id.hasPrefix(Self.toolPrefix) { return String(localized: "Open") }
        if entry.id == Self.loadingIPID { return String(localized: "Unavailable") }
        if entry.id == Self.wifiStatusID { return String(localized: "Status Only") }
        if entry.id.hasPrefix(Self.devErrorPrefix) { return "Invalid Input" }
        if entry.id == Self.uuidLowerID || entry.id == Self.uuidUpperID { return "Copy UUID" }
        if entry.id.hasPrefix(Self.devCopyPrefix) { return "Copy Result" }
        if entry.id == Self.whatsappDraftID { return String(localized: "Open Draft") }
        if entry.id.hasPrefix(Self.killPrefix) { return String(localized: "Quit Process") }
        if entry.id.hasPrefix(Self.brewPrefix) { return String(localized: "Run in Terminal") }
        if entry.id == Self.colorPickID { return String(localized: "Pick Color") }
        return String(localized: "Copy Value")
    }

    func setKeepAwake(minutes: Int) {
        stopKeepingAwake()
        guard minutes > 0 else { return }
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled], reason: "Timed keep awake")
        awakeUntil = Date().addingTimeInterval(Double(minutes * 60))
        expiryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(minutes * 60)) } catch { return }
            self?.stopKeepingAwake()
        }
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
        guard let image = qrContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: image, size: .zero)
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id == ScreenOCRService.entryID {
            let mode = ScreenOCRService.mode(for: core.palette.query)
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            screenOCROverlay?.beginCapture(initialMode: mode, previousApp: nil)
            return
        }
        if BluetoothAudioSwitcher.isBluetoothEntry(entry), let bluetoothSwitcher {
            bluetoothSwitcher.activate(entry, core: core)
            return
        }
        if TimerService.isTimerEntry(entry), let timer {
            timer.activate(entry, core: core)
            return
        }
        if MoodModeService.isMoodEntry(entry), let moodModes {
            moodModes.activate(entry, core: core)
            return
        }
        if entry.id.hasPrefix(PortManagerService.entryIDPrefix) {
            portManager.activate(entry, core: core)
            return
        }
        if entry.id.hasPrefix(LocalMediaActionsService.entryIDPrefix) {
            mediaActions.activate(entry, core: core)
            return
        }
        if entry.id.hasPrefix(OfflineTranslateService.entryIDPrefix) {
            offlineTranslate.activate(entry, core: core)
            return
        }
        if entry.id == "util:backlight" {
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            AppLauncher.openSettingsPane(bundleID: "com.apple.Keyboard-Settings.extension")
            return
        }
        if entry.id == "util:qr", let text = entry.subtitle, let image = Self.qrImage(text) {
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.writeObjects([image]) {
                core.showMessage(String(localized: "QR code copied"))
            } else {
                core.showMessage(String(localized: "Couldn't copy QR code"), tone: .danger)
            }
            return
        }
        if entry.id.hasPrefix(Self.toolPrefix),
            let tool = NativeToolAlias(rawValue: String(entry.id.dropFirst(Self.toolPrefix.count)))
        {
            let input = Self.parseNativeToolQuery(core.palette.query)?.input ?? ""
            switch tool {
            case .remind:
                NativeToolWindow.open(.remind, input: input, core: core)
            case .event:
                NativeToolWindow.open(.event, input: input, core: core)
            case .scratch:
                core.paletteCoordinator.hidePalette(restoreFocus: false)
                NativeShelf.shared.showScratchpad()
            case .shelf:
                core.paletteCoordinator.hidePalette(restoreFocus: false)
                NativeShelf.shared.show()
            case .drives:
                NativeToolWindow.open(.drives, input: "", core: core)
            }
            return
        }
        if entry.id == Self.loadingIPID || entry.id == Self.wifiStatusID {
            return
        }
        if entry.id.hasPrefix("util:awake:"), let minutes = Int(entry.id.dropFirst("util:awake:".count)),
            [0, 30, 60, 120].contains(minutes) {
            setKeepAwake(minutes: minutes)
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
            Self.runInTerminal(command, core: core)
            return
        }
        if entry.id == Self.colorPickID {
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            pickColor(core: core)
            return
        }
        if entry.id == Self.whatsappDraftID {
            openWhatsAppDraft(entry, core: core)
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
        if MoodModeService.isMoodEntry(entry), let moodModes {
            return moodModes.secondary(entry, core: core)
        }
        if entry.id.hasPrefix(PortManagerService.entryIDPrefix) {
            return portManager.secondary(entry, core: core)
        }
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
        if entry.id == Self.whatsappDraftID, Self.isSafeWhatsAppURL(entry.url) {
            Paster.copyPlainText(entry.url.absoluteString)
            core.showMessage(String(localized: "Copied draft link"))
            return true
        }
        return false
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        if BluetoothAudioSwitcher.isBluetoothEntry(entry), let bluetoothSwitcher {
            return bluetoothSwitcher.actions(for: entry, core: core)
        }
        if TimerService.isTimerEntry(entry), let timer {
            return timer.actions(for: entry, core: core)
        }
        if MoodModeService.isMoodEntry(entry), let moodModes {
            return moodModes.actions(for: entry, core: core)
        }
        if entry.id.hasPrefix(PortManagerService.entryIDPrefix) {
            return portManager.actions(for: entry, core: core)
        }
        if entry.id.hasPrefix(LocalMediaActionsService.entryIDPrefix) {
            return mediaActions.actions(for: entry, core: core)
        }
        if entry.id.hasPrefix(OfflineTranslateService.entryIDPrefix) {
            return offlineTranslate.actions(for: entry, core: core)
        }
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
                        Self.runInTerminal(command, core: core)
                    },
                    PopoverMenuItem(title: String(localized: "Copy Command"), systemImage: "doc.on.doc", shortcut: "⌘↵") {
                        Paster.copyPlainText(command)
                        core.showMessage(String(localized: "Copied command"))
                    }
                ])
        }
        if entry.id == Self.whatsappDraftID, Self.isSafeWhatsAppURL(entry.url) {
            let message = Self.whatsAppMessage(from: entry.url)
            var items = [
                PopoverMenuItem(
                    title: String(localized: "Open Draft in WhatsApp"),
                    systemImage: "arrow.up.forward.app", shortcut: "↵"
                ) {
                    self.openWhatsAppDraft(entry, core: core)
                },
                PopoverMenuItem(
                    title: String(localized: "Copy Draft Link"), systemImage: "link", shortcut: "⌘↵"
                ) {
                    Paster.copyPlainText(entry.url.absoluteString)
                    core.showMessage(String(localized: "Copied draft link"))
                }
            ]
            if let message {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Copy Message"), systemImage: "doc.on.doc"
                    ) {
                        Paster.copyPlainText(message)
                        core.showMessage(String(localized: "Copied message"))
                    })
            }
            return PopoverMenuContent(header: entry.name, items: items)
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

    // MARK: - WhatsApp Draft Deep-Link (Offline, Draft-Only)

    /// Parses explicit `wa <message>`, `wa +<7..15 digits> <message>`, or `whatsapp <message>`
    /// into a draft-only `whatsapp://send` URL without touching contacts or sending anything.
    nonisolated static func parseWhatsAppQuery(_ rawQuery: String) -> WhatsAppDraft? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let afterPrefix: String
        if let rest = dropASCIIPrefix(trimmed, prefix: "wa ") {
            afterPrefix = rest
        } else if let rest = dropASCIIPrefix(trimmed, prefix: "whatsapp ") {
            afterPrefix = rest
        } else {
            return nil
        }
        let payload = afterPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !payload.isEmpty else { return nil }

        let phone: String?
        let message: String
        if payload.hasPrefix("+") {
            guard let separator = payload.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" })
            else { return nil }
            let digits = String(payload[payload.index(after: payload.startIndex)..<separator])
            guard (7...15).contains(digits.utf8.count),
                digits.utf8.allSatisfy({ (0x30...0x39).contains($0) })
            else { return nil }
            let rest = payload[separator...].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rest.isEmpty else { return nil }
            phone = digits
            message = rest
        } else {
            phone = nil
            message = payload
        }
        guard message.utf8.count <= maxWhatsAppMessageBytes, isPrintableUTF8(message) else {
            return nil
        }
        guard case .success(let encodedText) = urlEncode(message) else { return nil }
        let urlString = phone.map { "whatsapp://send?phone=\($0)&text=\(encodedText)" }
            ?? "whatsapp://send?text=\(encodedText)"
        guard let url = URL(string: urlString), isSafeWhatsAppURL(url) else { return nil }
        return WhatsAppDraft(phone: phone, message: message, url: url)
    }

    nonisolated static func isSafeWhatsAppURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "whatsapp" && url.host()?.lowercased() == "send"
    }

    nonisolated static func whatsAppMessage(from url: URL) -> String? {
        guard isSafeWhatsAppURL(url),
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { return nil }
        return components.queryItems?.first(where: { $0.name == "text" })?.value
    }

    private func openWhatsAppDraft(_ entry: AppEntry, core: AppCore) {
        guard Self.isSafeWhatsAppURL(entry.url) else { return }
        core.paletteCoordinator.hidePalette(restoreFocus: false)
        if NSWorkspace.shared.open(entry.url) {
            core.showMessage(String(localized: "Opened draft in WhatsApp"))
        } else {
            core.showMessage(String(localized: "WhatsApp could not be opened."), tone: .danger)
        }
    }

    // MARK: - Native Utility Window Aliases

    nonisolated static func parseNativeToolQuery(
        _ rawQuery: String
    ) -> (tool: NativeToolAlias, input: String)? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        switch lower {
        case "remind": return (.remind, "")
        case "event": return (.event, "")
        case "scratch", "scratchpad": return (.scratch, "")
        case "shelf": return (.shelf, "")
        case "drives": return (.drives, "")
        default: break
        }
        if let rest = dropASCIIPrefix(trimmed, prefix: "remind ") {
            return (.remind, rest.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let rest = dropASCIIPrefix(trimmed, prefix: "event ") {
            return (.event, rest.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return nil
    }

    private nonisolated static func nativeToolEntry(
        for tool: NativeToolAlias, input: String
    ) -> AppEntry {
        let (name, defaultSubtitle, symbol, tint): (String, String, String, IconTint) =
            switch tool {
            case .remind: (String(localized: "Reminders"), String(localized: "Open Reminders window"), "checklist", .orange)
            case .event: (String(localized: "Quick Event"), String(localized: "Open Quick Event window"), "calendar.badge.plus", .red)
            case .scratch: (String(localized: "Scratchpad"), String(localized: "Open floating Scratchpad"), "note.text", .yellow)
            case .shelf: (String(localized: "File Shelf"), String(localized: "Open floating File Shelf"), "tray.full.fill", .blue)
            case .drives: (String(localized: "External Drives"), String(localized: "Inspect mounted drives & volumes"), "externaldrive.fill", .indigo)
            }
        let subtitle = input.isEmpty ? defaultSubtitle : input
        return AppEntry(
            id: "\(toolPrefix)\(tool.rawValue)",
            name: name,
            url: URL(string: "ifinder://tool/\(tool.rawValue)")!,
            bundleID: nil,
            kind: .command,
            subtitle: subtitle,
            iconOverride: .tile(symbol: symbol, tint: tint))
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
            ("urldec ", DevUtilityQuery.urlDecode),
            ("clean ", DevUtilityQuery.cleanURL),
            ("epoch ", DevUtilityQuery.epoch),
            ("http ", DevUtilityQuery.httpStatus),
            ("jwt ", DevUtilityQuery.jwt),
            ("hash ", DevUtilityQuery.hash)
        ]
        for (prefix, builder) in prefixes {
            if let payload = dropASCIIPrefix(trimmed, prefix: prefix)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !payload.isEmpty
            {
                return builder(payload)
            }
        }
        if let rawCase = dropASCIIPrefix(trimmed, prefix: "case ")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !rawCase.isEmpty
        {
            if let space = rawCase.firstIndex(where: { $0 == " " || $0 == "\t" }) {
                let firstWord = rawCase[..<space].lowercased()
                let remainder = rawCase[space...].trimmingCharacters(in: .whitespacesAndNewlines)
                if let style = CaseStyle(rawValue: firstWord), !remainder.isEmpty {
                    return .letterCase(style, remainder)
                }
            }
            return .letterCase(nil, rawCase)
        }
        if let rawRegex = dropASCIIPrefix(trimmed, prefix: "regex "),
            let pipe = rawRegex.firstIndex(of: "|")
        {
            let pattern = rawRegex[..<pipe].trimmingCharacters(in: .whitespaces)
            var textPart = rawRegex[rawRegex.index(after: pipe)...]
            if textPart.first == " " { textPart = textPart.dropFirst() }
            if !pattern.isEmpty {
                return .regex(pattern: String(pattern), text: String(textPart))
            }
        }
        // Require `|` so `diff <city>` stays with CalcTimeZone.
        if let rawDiff = dropASCIIPrefix(trimmed, prefix: "diff "),
            let pipe = rawDiff.firstIndex(of: "|")
        {
            let leftPart = rawDiff[..<pipe]
            let rightPart = rawDiff[rawDiff.index(after: pipe)...]
            let left = leftPart.hasSuffix(" ") ? String(leftPart.dropLast()) : String(leftPart)
            let right = rightPart.hasPrefix(" ") ? String(rightPart.dropFirst()) : String(rightPart)
            return .diff(left: left, right: right)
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
        case .cleanURL(let input):
            return buildCleanURLEntries(input)
        case .letterCase(let preferred, let text):
            return buildCaseEntries(preferred: preferred, text: text)
        case .epoch(let input):
            return buildEpochEntries(input)
        case .httpStatus(let input):
            return buildHTTPStatusEntries(input)
        case .regex(let pattern, let text):
            return buildRegexEntries(pattern: pattern, text: text)
        case .diff(let left, let right):
            return buildDiffEntries(left: left, right: right)
        case .jwt(let input):
            return buildJWTEntries(input)
        case .hash(let input):
            return buildHashEntries(input)
        }
    }

    // MARK: - Offline Text, URL, Epoch, HTTP, Regex, Diff, JWT & Hash Helpers

    private nonisolated static func buildCleanURLEntries(
        _ input: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard input.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)clean", name: "Input Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        guard var components = URLComponents(string: input),
            let scheme = components.scheme?.lowercased(),
            scheme == "http" || scheme == "https",
            let host = components.host, !host.isEmpty
        else {
            return ([devErrorEntry(id: "\(devErrorPrefix)clean", name: "Invalid URL", error: .invalidJSON("Enter an http:// or https:// URL."))], [:])
        }
        let originalItems = components.queryItems ?? []
        let kept = originalItems.filter { item in
            let name = item.name.lowercased()
            return !name.hasPrefix("utm_") && !name.hasPrefix("mc_") && !trackingParamNames.contains(name)
        }
        let removedCount = originalItems.count - kept.count
        components.queryItems = kept.isEmpty ? nil : kept
        let cleaned = components.url?.absoluteString ?? input
        let subtitle = removedCount == 0
            ? "No tracking parameters found · \(devPreview(cleaned))"
            : "Removed \(removedCount) tracking param\(removedCount == 1 ? "" : "s") · \(devPreview(cleaned))"
        return (
            [devEntry(id: cleanURLID, name: cleaned, subtitle: subtitle, symbol: "sparkles", tint: .mint)],
            [cleanURLID: cleaned]
        )
    }

    nonisolated static func convertCase(_ text: String, style: CaseStyle) -> String {
        switch style {
        case .upper: return text.uppercased()
        case .lower: return text.lowercased()
        case .title:
            let words = splitWords(text)
            return words.isEmpty ? text : words.map(\.localizedCapitalized).joined(separator: " ")
        case .camel:
            let words = splitWords(text)
            guard let first = words.first else { return text }
            return first.lowercased() + words.dropFirst().map(\.localizedCapitalized).joined()
        case .snake:
            let words = splitWords(text)
            return words.isEmpty ? text : words.map { $0.lowercased() }.joined(separator: "_")
        case .kebab:
            let words = splitWords(text)
            return words.isEmpty ? text : words.map { $0.lowercased() }.joined(separator: "-")
        }
    }

    private nonisolated static func splitWords(_ text: String) -> [String] {
        var words: [String] = []
        var current = ""
        let chars = Array(text)
        for index in chars.indices {
            let ch = chars[index]
            if !ch.isLetter && !ch.isNumber {
                if !current.isEmpty { words.append(current); current = "" }
                continue
            }
            if !current.isEmpty, ch.isUppercase {
                let prev = chars[index - 1]
                let nextIsLower = index + 1 < chars.count && chars[index + 1].isLowercase
                if prev.isLowercase || prev.isNumber || (prev.isUppercase && nextIsLower) {
                    words.append(current)
                    current = ""
                }
            }
            current.append(ch)
        }
        if !current.isEmpty { words.append(current) }
        return words
    }

    private nonisolated static func buildCaseEntries(
        preferred: CaseStyle?, text: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard text.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)case", name: "Input Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        let orderedStyles: [CaseStyle]
        if let preferred {
            orderedStyles = [preferred] + CaseStyle.allCases.filter { $0 != preferred }
        } else {
            orderedStyles = CaseStyle.allCases
        }
        var entries: [AppEntry] = []
        var payloads: [String: String] = [:]
        for style in orderedStyles {
            let value = convertCase(text, style: style)
            let id = "\(casePrefix)\(style.rawValue)"
            entries.append(
                devEntry(
                    id: id, name: devPreview(value),
                    subtitle: "\(style.label) · Return to copy",
                    symbol: "textformat", tint: .purple))
            payloads[id] = value
        }
        return (entries, payloads)
    }

    private nonisolated static func buildEpochEntries(
        _ input: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard input.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)epoch", name: "Input Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        let lower = input.lowercased()
        let date: Date
        if lower == "now" {
            date = Date()
        } else if let parsed = parseEpochNumber(input) {
            date = parsed
        } else if let parsed = parseEpochDateString(input) {
            date = parsed
        } else {
            return ([devErrorEntry(id: "\(devErrorPrefix)epoch", name: "Unrecognized Time", error: .invalidJSON("Use `epoch now`, a Unix number, or YYYY-MM-DD[ HH:mm:ss]."))], [:])
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let isoString = iso.string(from: date)
        let localString = date.formatted(date: .abbreviated, time: .standard)
        let seconds = String(Int64(date.timeIntervalSince1970.rounded(.towardZero)))
        let millis = String(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        let relative = date.formatted(.relative(presentation: .named))
        return (
            [
                devEntry(id: epochISOID, name: isoString, subtitle: "ISO 8601 UTC · \(relative)", symbol: "clock.fill", tint: .orange),
                devEntry(id: epochLocalID, name: localString, subtitle: "Local Time · \(relative)", symbol: "calendar.badge.clock", tint: .orange),
                devEntry(id: epochSecondsID, name: seconds, subtitle: "Unix seconds", symbol: "number", tint: .blue),
                devEntry(id: epochMillisID, name: millis, subtitle: "Unix milliseconds", symbol: "number.circle", tint: .blue)
            ],
            [
                epochISOID: isoString,
                epochLocalID: localString,
                epochSecondsID: seconds,
                epochMillisID: millis
            ]
        )
    }

    private nonisolated static func parseEpochNumber(_ input: String) -> Date? {
        let parts = input.split(whereSeparator: \.isWhitespace).map(String.init)
        guard (1...2).contains(parts.count), let value = Double(parts[0]), value.isFinite else {
            return nil
        }
        let unit = parts.count == 2 ? parts[1].lowercased() : nil
        let isMillis: Bool
        if let unit {
            if unit == "ms" || unit == "milliseconds" { isMillis = true }
            else if unit == "s" || unit == "seconds" { isMillis = false }
            else { return nil }
        } else {
            isMillis = abs(value) >= 100_000_000_000
        }
        let seconds = isMillis ? value / 1000 : value
        guard (-62_135_596_800..<253_402_300_800).contains(seconds) else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    private nonisolated static func parseEpochDateString(_ input: String) -> Date? {
        let isoFrac = ISO8601DateFormatter()
        isoFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = isoFrac.date(from: input) { return date }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: input) { return date }
        for format in ["yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: input) { return date }
        }
        return nil
    }

    private nonisolated static func buildHTTPStatusEntries(
        _ input: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let code = Int(trimmed), let info = httpStatusTable[code] {
            let classLabel = httpClassLabel(code)
            let id = "\(httpPrefix)\(code)"
            let value = "\(code) \(info.reason)"
            return (
                [devEntry(id: id, name: value, subtitle: "\(classLabel) · \(info.detail)", symbol: "network", tint: httpTint(code))],
                [id: value]
            )
        }
        let lower = trimmed.lowercased()
        let matches = httpStatusTable
            .filter { code, info in
                String(code).contains(lower) || info.reason.lowercased().contains(lower)
                    || info.detail.lowercased().contains(lower)
            }
            .sorted { $0.key < $1.key }
            .prefix(8)
        guard !matches.isEmpty else {
            return ([devErrorEntry(id: "\(devErrorPrefix)http", name: "Unknown HTTP Status", error: .invalidJSON("Enter a standard code (100–511) or keyword."))], [:])
        }
        var entries: [AppEntry] = []
        var payloads: [String: String] = [:]
        for (code, info) in matches {
            let id = "\(httpPrefix)\(code)"
            let value = "\(code) \(info.reason)"
            entries.append(
                devEntry(
                    id: id, name: value,
                    subtitle: "\(httpClassLabel(code)) · \(info.detail)",
                    symbol: "network", tint: httpTint(code)))
            payloads[id] = value
        }
        return (entries, payloads)
    }

    private nonisolated static func httpClassLabel(_ code: Int) -> String {
        switch code {
        case 100..<200: "1xx Informational"
        case 200..<300: "2xx Success"
        case 300..<400: "3xx Redirection"
        case 400..<500: "4xx Client Error"
        default: "5xx Server Error"
        }
    }

    private nonisolated static func httpTint(_ code: Int) -> IconTint {
        switch code {
        case 100..<200: .blue
        case 200..<300: .mint
        case 300..<400: .cyan
        case 400..<500: .orange
        default: .red
        }
    }

    nonisolated static func isPotentiallyCatastrophicRegex(_ pattern: String) -> Bool {
        guard pattern.utf8.count <= maxRegexPatternBytes else { return true }
        let chars = Array(pattern)
        var inCharClass = false
        var escaped = false
        var groupHasQuantifier: [Bool] = []
        var groupHasBackref: [Bool] = []
        var index = 0
        while index < chars.count {
            let ch = chars[index]
            if escaped {
                if !inCharClass, let ascii = ch.asciiValue, (0x31...0x39).contains(ascii) {
                    if !groupHasBackref.isEmpty { groupHasBackref[groupHasBackref.count - 1] = true }
                    if isRepeatingQuantifier(chars, startingAt: index + 1) { return true }
                }
                escaped = false
                index += 1
                continue
            }
            if ch == "\\" {
                escaped = true
                index += 1
                continue
            }
            if ch == "[" && !inCharClass {
                inCharClass = true
                index += 1
                continue
            }
            if ch == "]" && inCharClass {
                inCharClass = false
                index += 1
                continue
            }
            if inCharClass {
                index += 1
                continue
            }
            switch ch {
            case "(":
                groupHasQuantifier.append(false)
                groupHasBackref.append(false)
            case ")":
                let innerQuant = groupHasQuantifier.popLast() ?? false
                let innerBackref = groupHasBackref.popLast() ?? false
                let outerQuant = isRepeatingQuantifier(chars, startingAt: index + 1)
                if outerQuant && (innerQuant || innerBackref) { return true }
                if (innerQuant || outerQuant), !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
            case "+", "*":
                if !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
            case "{":
                if isRepeatingQuantifier(chars, startingAt: index), !groupHasQuantifier.isEmpty {
                    groupHasQuantifier[groupHasQuantifier.count - 1] = true
                }
            default:
                break
            }
            index += 1
        }
        return false
    }

    private nonisolated static func isRepeatingQuantifier(_ chars: [Character], startingAt index: Int) -> Bool {
        guard index < chars.count else { return false }
        let ch = chars[index]
        if ch == "+" || ch == "*" { return true }
        guard ch == "{" else { return false }
        var cursor = index + 1
        var minStr = ""
        while cursor < chars.count, chars[cursor].isASCII, chars[cursor].isNumber {
            minStr.append(chars[cursor])
            cursor += 1
        }
        guard !minStr.isEmpty, cursor < chars.count else { return false }
        if chars[cursor] == "}" { return (Int(minStr) ?? 0) > 1 }
        guard chars[cursor] == "," else { return false }
        cursor += 1
        var maxStr = ""
        while cursor < chars.count, chars[cursor].isASCII, chars[cursor].isNumber {
            maxStr.append(chars[cursor])
            cursor += 1
        }
        guard cursor < chars.count, chars[cursor] == "}" else { return false }
        if maxStr.isEmpty { return true }
        return (Int(maxStr) ?? 0) > 1
    }

    private nonisolated static func buildRegexEntries(
        pattern: String, text: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard pattern.utf8.count <= maxRegexPatternBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)regex", name: "Pattern Too Long", error: .invalidJSON("Regex pattern exceeds \(maxRegexPatternBytes) bytes."))], [:])
        }
        guard text.utf8.count <= maxRegexTextBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)regex", name: "Text Too Large", error: .invalidJSON("Regex test input exceeds \(maxRegexTextBytes / 1024) KiB safety cap."))], [:])
        }
        guard !isPotentiallyCatastrophicRegex(pattern) else {
            return ([devErrorEntry(id: "\(devErrorPrefix)regex", name: "Unsafe Pattern", error: .invalidJSON("Nested quantifiers or quantified backreferences are blocked."))], [:])
        }
        let regex: NSRegularExpression
        do {
            regex = try NSRegularExpression(pattern: pattern, options: [])
        } catch {
            return ([devErrorEntry(id: "\(devErrorPrefix)regex", name: "Invalid Regex", error: .invalidJSON(sanitizedJSONError(error)))], [:])
        }
        let nsText = text as NSString
        var matchedStrings: [String] = []
        var firstGroups: [String] = []
        var truncated = false
        regex.enumerateMatches(in: text, options: [], range: NSRange(location: 0, length: nsText.length)) { match, _, stop in
            guard let match else { return }
            if matchedStrings.count >= 20 {
                truncated = true
                stop.pointee = true
                return
            }
            matchedStrings.append(nsText.substring(with: match.range))
            if matchedStrings.count == 1 && match.numberOfRanges > 1 {
                for index in 1..<min(match.numberOfRanges, 6) {
                    let range = match.range(at: index)
                    firstGroups.append(range.location == NSNotFound ? "∅" : nsText.substring(with: range))
                }
            }
        }
        guard let first = matchedStrings.first else {
            return ([devErrorEntry(id: "\(devErrorPrefix)regex-none", name: "No Match", subtitle: "Pattern did not match test text.", error: .invalidJSON(""))], [:])
        }
        let countLabel = truncated ? "20+" : "\(matchedStrings.count)"
        let groupsNote = firstGroups.isEmpty ? "" : " · groups: \(firstGroups.joined(separator: ", "))"
        var entries = [
            devEntry(
                id: regexFirstID, name: devPreview(first),
                subtitle: "\(countLabel) match\(matchedStrings.count == 1 ? "" : "es")\(groupsNote)",
                symbol: "text.magnifyingglass", tint: .indigo)
        ]
        var payloads = [regexFirstID: first]
        if matchedStrings.count > 1 {
            let allText = matchedStrings.joined(separator: "\n")
            entries.append(
                devEntry(
                    id: regexAllID, name: "Copy All \(countLabel) Matches",
                    subtitle: devPreview(matchedStrings.joined(separator: " | ")),
                    symbol: "doc.on.doc", tint: .indigo))
            payloads[regexAllID] = allText
        }
        return (entries, payloads)
    }

    private nonisolated static func buildDiffEntries(
        left: String, right: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard left.utf8.count + right.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)diff", name: "Input Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        if left == right {
            return (
                [devEntry(id: diffResultID, name: "No Differences", subtitle: "Both texts are identical (\(left.count) chars).", symbol: "checkmark.circle.fill", tint: .mint)],
                [diffResultID: left]
            )
        }
        let isMultiline = left.contains("\n") || right.contains("\n") || left.contains("\r") || right.contains("\r")
        if isMultiline {
            let leftLines = left.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            let rightLines = right.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
            let output: String
            let subtitle: String
            if leftLines.count <= maxDiffLines && rightLines.count <= maxDiffLines {
                let diffLines = lcsDiff(leftLines, rightLines)
                output = diffLines.joined(separator: "\n")
                let removed = diffLines.count { $0.hasPrefix("- ") }
                let added = diffLines.count { $0.hasPrefix("+ ") }
                subtitle = "+\(added) / -\(removed) line(s) · Return to copy diff"
            } else {
                var firstIdx = min(leftLines.count, rightLines.count)
                for idx in 0..<firstIdx where leftLines[idx] != rightLines[idx] {
                    firstIdx = idx
                    break
                }
                output = "Diff starts at line \(firstIdx + 1) (\(leftLines.count) vs \(rightLines.count) lines)"
                subtitle = output
            }
            return (
                [devEntry(id: diffResultID, name: devPreview(output), subtitle: subtitle, symbol: "arrow.left.arrow.right", tint: .blue)],
                [diffResultID: output]
            )
        }
        let diffPos = firstDifferingIndex(left, right)
        let delta = right.count - left.count
        let deltaLabel = delta == 0 ? "same length" : (delta > 0 ? "+\(delta) chars" : "\(delta) chars")
        let output = "- \(left)\n+ \(right)"
        return (
            [devEntry(
                id: diffResultID,
                name: "- \(devPreview(left, limit: 40))  →  + \(devPreview(right, limit: 40))",
                subtitle: "Differs at char \(diffPos + 1) · \(deltaLabel) · Return to copy",
                symbol: "arrow.left.arrow.right", tint: .blue)],
            [diffResultID: output]
        )
    }

    private nonisolated static func firstDifferingIndex(_ lhs: String, _ rhs: String) -> Int {
        var idx = 0
        var lIter = lhs.makeIterator()
        var rIter = rhs.makeIterator()
        while let l = lIter.next(), let r = rIter.next(), l == r {
            idx += 1
        }
        return idx
    }

    private nonisolated static func lcsDiff(_ lhs: [String], _ rhs: [String]) -> [String] {
        let m = lhs.count
        let n = rhs.count
        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        if m > 0 && n > 0 {
            for i in stride(from: m - 1, through: 0, by: -1) {
                for j in stride(from: n - 1, through: 0, by: -1) {
                    if lhs[i] == rhs[j] {
                        dp[i][j] = dp[i + 1][j + 1] + 1
                    } else {
                        dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                    }
                }
            }
        }
        var out: [String] = []
        var i = 0
        var j = 0
        while i < m || j < n {
            if i < m && j < n && lhs[i] == rhs[j] {
                out.append("  \(lhs[i])")
                i += 1
                j += 1
            } else if i < m && (j == n || dp[i + 1][j] >= dp[i][j + 1]) {
                out.append("- \(lhs[i])")
                i += 1
            } else {
                out.append("+ \(rhs[j])")
                j += 1
            }
        }
        return out
    }

    nonisolated static func decodeBase64URL(_ segment: String) -> Result<String, DevUtilityError> {
        guard !segment.isEmpty, segment.utf8.count <= maxDevInputBytes else {
            return .failure(segment.isEmpty ? .invalidBase64 : .inputTooLarge(maxBytes: maxDevInputBytes))
        }
        if segment.utf8.contains(where: { $0 == 0x2B || $0 == 0x2F || $0 == 0x3D }) {
            return .failure(.invalidBase64)
        }
        let remainder = segment.utf8.count % 4
        guard remainder != 1 else { return .failure(.invalidBase64) }
        let padded = remainder == 0 ? segment : segment + String(repeating: "=", count: 4 - remainder)
        return decodeBase64(padded)
    }

    private nonisolated static func buildJWTEntries(
        _ input: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard input.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)jwt", name: "Token Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        let stripped = dropASCIIPrefix(input, prefix: "bearer ")?.trimmingCharacters(in: .whitespacesAndNewlines) ?? input
        let parts = stripped.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else {
            return ([devErrorEntry(id: "\(devErrorPrefix)jwt", name: "Invalid JWT", error: .invalidJSON("Expected header.payload.signature format."))], [:])
        }
        guard case .success(let headerRaw) = decodeBase64URL(parts[0]),
            case .success(let headerFormatted) = formatJSON(headerRaw),
            case .success(let payloadRaw) = decodeBase64URL(parts[1]),
            case .success(let payloadFormatted) = formatJSON(payloadRaw)
        else {
            return ([devErrorEntry(id: "\(devErrorPrefix)jwt", name: "Invalid JWT", error: .invalidJSON("Header or payload is not valid base64url JSON."))], [:])
        }
        let payloadDict = (try? JSONSerialization.jsonObject(with: Data(payloadRaw.utf8), options: [])) as? [String: Any]
        let headerDict = (try? JSONSerialization.jsonObject(with: Data(headerRaw.utf8), options: [])) as? [String: Any]
        let alg = (headerDict?["alg"] as? String) ?? "unknown"
        let unsignedNote = parts[2].isEmpty ? " · unsigned" : " · unverified"
        var entries: [AppEntry] = [
            devEntry(
                id: jwtPayloadID, name: "Copy JWT Payload",
                subtitle: "alg: \(alg)\(unsignedNote) · \(devPreview(payloadFormatted.minified))",
                symbol: "key.fill", tint: .indigo)
        ]
        var payloads: [String: String] = [jwtPayloadID: payloadFormatted.pretty]

        if let expValue = numericJSONTimestamp(payloadDict?["exp"]) {
            let expDate = Date(timeIntervalSince1970: expValue)
            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let isoText = iso.string(from: expDate)
            let expired = expDate < Date()
            let relative = expDate.formatted(.relative(presentation: .named))
            entries.append(
                devEntry(
                    id: jwtExpID,
                    name: expired ? "Expired \(relative)" : "Expires \(relative)",
                    subtitle: "exp: \(isoText) · \(Int64(expValue))",
                    symbol: expired ? "exclamationmark.triangle.fill" : "clock.badge.checkmark",
                    tint: expired ? .orange : .mint))
            payloads[jwtExpID] = isoText
        }

        entries.append(
            devEntry(
                id: jwtHeaderID, name: "Copy JWT Header",
                subtitle: devPreview(headerFormatted.minified),
                symbol: "doc.text", tint: .blue))
        payloads[jwtHeaderID] = headerFormatted.pretty
        return (entries, payloads)
    }

    private nonisolated static func numericJSONTimestamp(_ value: Any?) -> TimeInterval? {
        guard let number = value as? NSNumber,
            CFGetTypeID(number) != CFBooleanGetTypeID()
        else { return nil }
        let seconds = number.doubleValue
        guard seconds.isFinite, (-62_135_596_800..<253_402_300_800).contains(seconds) else {
            return nil
        }
        return seconds
    }

    nonisolated static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func sha512Hex(_ text: String) -> String {
        SHA512.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func buildHashEntries(
        _ input: String
    ) -> (entries: [AppEntry], payloads: [String: String]) {
        guard input.utf8.count <= maxDevInputBytes else {
            return ([devErrorEntry(id: "\(devErrorPrefix)hash", name: "Input Too Large", error: .inputTooLarge(maxBytes: maxDevInputBytes))], [:])
        }
        let s256 = sha256Hex(input)
        let s512 = sha512Hex(input)
        return (
            [
                devEntry(id: hashSHA256ID, name: s256, subtitle: "SHA-256 · 64 hex chars · Return to copy", symbol: "lock.fill", tint: .mint),
                devEntry(id: hashSHA512ID, name: devPreview(s512, limit: 72), subtitle: "SHA-512 · 128 hex chars · Return to copy", symbol: "lock.shield.fill", tint: .blue)
            ],
            [hashSHA256ID: s256, hashSHA512ID: s512]
        )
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

    private nonisolated static func devErrorEntry(id: String, name: String, subtitle: String, error: DevUtilityError) -> AppEntry {
        devEntry(id: id, name: name, subtitle: subtitle, symbol: "exclamationmark.triangle.fill", tint: .orange)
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
        case cleanURLID: "Copied clean URL"
        case epochISOID, epochLocalID, epochSecondsID, epochMillisID: "Copied time"
        case regexFirstID, regexAllID: "Copied match"
        case diffResultID: "Copied diff"
        case jwtPayloadID: "Copied JWT payload"
        case jwtHeaderID: "Copied JWT header"
        case jwtExpID: "Copied expiration date"
        case hashSHA256ID: "Copied SHA-256"
        case hashSHA512ID: "Copied SHA-512"
        default:
            if id.hasPrefix(casePrefix) { "Copied converted text" }
            else if id.hasPrefix(httpPrefix) { "Copied HTTP status" }
            else { "Copied result" }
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

    private static func runInTerminal(_ command: String, core: AppCore) {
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
        Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(filePath: "/usr/bin/osascript")
            proc.arguments = ["-e", script]
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus != 0 {
                    await MainActor.run {
                        core.showMessage(String(localized: "Couldn't run command in Terminal."), tone: .danger)
                    }
                }
            } catch {
                await MainActor.run {
                    core.showMessage(String(localized: "Couldn't open Terminal."), tone: .danger)
                }
            }
        }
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
            let pubText = publicIP ?? String(localized: "Public IP unavailable")
            rows.append(
                AppEntry(
                    id: publicIP.map { "\(Self.copyPrefix)\($0)" } ?? Self.loadingIPID,
                    name: pubText,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: publicIP != nil
                        ? String(localized: "Public IP Address · Return to copy")
                        : String(localized: "Public IP unavailable"),
                    iconOverride: .tile(symbol: "globe", tint: .cyan)))
        }
        if let wifi = CWWiFiClient.shared().interface() {
            let realSSID = wifi.ssid()
            let displayName = realSSID ?? (wifi.powerOn() ? String(localized: "Wi-Fi On") : String(localized: "Wi-Fi Off"))
            let rate = wifi.transmitRate() > 0 ? " · \(Int(wifi.transmitRate())) Mbps" : ""
            let rssi = wifi.rssiValue() != 0 ? " · \(wifi.rssiValue()) dBm" : ""
            rows.append(
                AppEntry(
                    id: realSSID.map { "\(Self.copyPrefix)\($0)" } ?? Self.wifiStatusID,
                    name: displayName,
                    url: placeholder,
                    bundleID: nil,
                    kind: .command,
                    subtitle: "Wi-Fi\(rate)\(rssi)",
                    iconOverride: .tile(symbol: "wifi", tint: .green)))
        }
        return rows
    }

    nonisolated static func localIPv4() -> String? {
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
                if let self {
                    self.recentColors.removeAll { $0 == value }
                    self.recentColors.insert(value, at: 0)
                    self.recentColors = Array(self.recentColors.prefix(8))
                }
                Paster.copyPlainText(hex)
                core.showMessage("Copied \(hex)")
            }
        }
    }
}
