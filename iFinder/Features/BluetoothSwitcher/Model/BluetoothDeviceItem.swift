import Foundation

/// Pure model types and helpers for Bluetooth & audio output switching (zero I/O, zero polling).
nonisolated struct BluetoothDeviceItem: Identifiable, Equatable, Sendable {
    enum DeviceKind: String, CaseIterable, Sendable {
        case airPods
        case headphones
        case speaker
        case keyboard
        case mouse
        case trackpad
        case other

        var sfSymbol: String {
            switch self {
            case .airPods: "airpodspro"
            case .headphones: "headphones"
            case .speaker: "speaker.wave.2.fill"
            case .keyboard: "keyboard.fill"
            case .mouse: "computermouse.fill"
            case .trackpad: "rectangle.and.hand.point.up.left.fill"
            case .other: "dot.radiowaves.left.and.right"
            }
        }

        var isAudioCategory: Bool {
            switch self {
            case .airPods, .headphones, .speaker: true
            case .keyboard, .mouse, .trackpad, .other: false
            }
        }

        static func inferKind(
            name: String,
            classOfDevice: UInt32? = nil,
            isAudioOutput: Bool = false
        ) -> DeviceKind {
            let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

            if lower.contains("airpods") {
                return .airPods
            }
            if lower.contains("keyboard") {
                return .keyboard
            }
            if lower.contains("trackpad") {
                return .trackpad
            }
            if lower.contains("mouse") || lower.contains("mx master") || lower.contains("mx anywhere") {
                return .mouse
            }
            if containsAny(
                lower,
                terms: [
                    "speaker", "homepod", "soundbar", "soundlink", "display audio",
                    "macbook", "imac", "mac studio", "mac mini", "sonos",
                    "audioengine", "kef", "jbl charge", "jbl flip", "boombox"
                ])
            {
                return .speaker
            }
            if containsAny(
                lower,
                terms: [
                    "headphone", "headset", "earbud", "earpod", "beats",
                    "powerbeats", "wh-1000", "wf-1000", "wh-", "wf-",
                    "sony", "bose", "qc35", "qc45", "quietcomfort",
                    "sennheiser", "momentum", "jabra", "soundcore",
                    "galaxy buds", "pixel buds", "airmax"
                ])
            {
                return .headphones
            }

            if let classOfDevice {
                let major = (classOfDevice >> 8) & 0x1F
                switch major {
                case 0x04:  // Audio/Video
                    let minor = (classOfDevice >> 2) & 0x3F
                    switch minor {
                    case 0x05, 0x08, 0x09, 0x0A, 0x14:
                        return .speaker
                    default:
                        return .headphones
                    }
                case 0x05:  // Peripheral
                    let subClass = (classOfDevice >> 6) & 0x03
                    switch subClass {
                    case 0x01, 0x03:
                        return .keyboard
                    case 0x02:
                        return .mouse
                    default:
                        break
                    }
                default:
                    break
                }
            }

            return isAudioOutput ? .speaker : .other
        }

        private static func containsAny(_ text: String, terms: [String]) -> Bool {
            terms.contains { text.contains($0) }
        }
    }

    struct BatteryInfo: Equatable, Sendable {
        let main: Int?
        let left: Int?
        let right: Int?
        let casePercent: Int?

        init(
            main: Int? = nil,
            left: Int? = nil,
            right: Int? = nil,
            casePercent: Int? = nil
        ) {
            self.main = main.map(Self.clamp)
            self.left = left.map(Self.clamp)
            self.right = right.map(Self.clamp)
            self.casePercent = casePercent.map(Self.clamp)
        }

        var hasAnyValue: Bool {
            main != nil || left != nil || right != nil || casePercent != nil
        }

        var displayText: String? {
            var parts: [String] = []
            if left != nil || right != nil {
                if let left { parts.append("L \(Self.clamp(left))%") }
                if let right { parts.append("R \(Self.clamp(right))%") }
            } else if let main {
                parts.append("\(Self.clamp(main))%")
            }
            if let casePercent {
                parts.append("Case \(Self.clamp(casePercent))%")
            }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }

        private static func clamp(_ value: Int) -> Int {
            min(max(value, 0), 100)
        }
    }

    struct ParsedQuery: Equatable, Sendable {
        let airPodsOnly: Bool
        let filter: String
    }

    let id: String
    let name: String
    let address: String?
    let isConnected: Bool
    let isPaired: Bool
    let isAudioOutput: Bool
    let isDefaultOutput: Bool
    let coreAudioDeviceID: UInt32?
    let kind: DeviceKind
    let battery: BatteryInfo?

    var isEligibleForAudioCycle: Bool {
        isAudioOutput || kind.isAudioCategory
    }

    var statusText: String {
        if isDefaultOutput { return "Output" }
        return isConnected ? "Connected" : "Disconnected"
    }

    static func normalizeAddress(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: ":")
    }

    static func addressMatchesUID(_ normalizedAddress: String, uid: String) -> Bool {
        let compactAddress = normalizedAddress.filter(\.isHexDigit)
        guard compactAddress.count == 12 else { return false }
        let compactUID = uid.lowercased().filter(\.isHexDigit)
        return compactUID.contains(compactAddress)
    }

    /// Deterministic ordering: built-in/CoreAudio-only outputs first, then paired Bluetooth devices,
    /// each sorted stably by case-insensitive name then ID so state changes never shuffle the ring.
    static func orderedCycleCandidates(
        from devices: [BluetoothDeviceItem],
        audioOnly: Bool = true
    ) -> [BluetoothDeviceItem] {
        let filtered = audioOnly ? devices.filter(\.isEligibleForAudioCycle) : devices
        return filtered.sorted { lhs, rhs in
            let lhsBucket = lhs.address == nil ? 0 : 1
            let rhsBucket = rhs.address == nil ? 0 : 1
            if lhsBucket != rhsBucket { return lhsBucket < rhsBucket }
            let nameOrder = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return lhs.id < rhs.id
        }
    }

    static func nextCycleDevice(
        from devices: [BluetoothDeviceItem],
        currentID: String?,
        audioOnly: Bool = true
    ) -> BluetoothDeviceItem? {
        let ordered = orderedCycleCandidates(from: devices, audioOnly: audioOnly)
        guard !ordered.isEmpty else { return nil }
        guard ordered.count > 1 else { return ordered[0] }

        if let currentID {
            guard let index = ordered.firstIndex(where: { $0.id == currentID }) else {
                return ordered[0]
            }
            return ordered[(index + 1) % ordered.count]
        }
        if let defaultIndex = ordered.firstIndex(where: \.isDefaultOutput) {
            return ordered[(defaultIndex + 1) % ordered.count]
        }
        return ordered[0]
    }

    /// Matches only explicit `bt`, `bluetooth`, or `airpods` commands (exact or followed by whitespace).
    static func matches(_ rawQuery: String) -> Bool {
        parseQuery(rawQuery) != nil
    }

    static func parseQuery(_ rawQuery: String) -> ParsedQuery? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let triggers: [(prefix: String, airPodsOnly: Bool)] = [
            ("bluetooth", false),
            ("airpods", true),
            ("bt", false)
        ]
        for trigger in triggers {
            if let rest = remainingAfterWord(trimmed, word: trigger.prefix) {
                return ParsedQuery(
                    airPodsOnly: trigger.airPodsOnly,
                    filter: rest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
        return nil
    }

    /// Parses `system_profiler SPBluetoothDataType -json` or `ioreg -r -c AppleDeviceManagementHIDEventService`
    /// output defensively. Keys are normalized Bluetooth addresses when available, else lowercased device names.
    static func parseBatteryOutput(_ output: String) -> [String: BatteryInfo] {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [:] }

        if let jsonResult = parseSystemProfilerJSON(trimmed) {
            return jsonResult
        }
        return parseIORegBatteryText(trimmed)
    }

    private static func parseSystemProfilerJSON(_ text: String) -> [String: BatteryInfo]? {
        guard let data = text.data(using: .utf8),
            let root = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        else { return nil }
        guard let controllers = root["SPBluetoothDataType"] as? [[String: Any]] else {
            return [:]
        }

        var result: [String: BatteryInfo] = [:]
        let sections = ["device_connected", "device_not_connected", "device_paired"]
        for controller in controllers {
            for section in sections {
                guard let entries = controller[section] as? [[String: Any]] else { continue }
                for entry in entries {
                    for (deviceName, rawValue) in entry {
                        guard let props = rawValue as? [String: Any] else { continue }
                        let main = parsePercent(
                            props["device_batteryLevelMain"]
                                ?? props["device_batteryPercent"]
                                ?? props["device_batteryLevel"]
                                ?? props["BatteryPercent"])
                        let left = parsePercent(
                            props["device_batteryLevelLeft"] ?? props["BatteryPercentLeft"])
                        let right = parsePercent(
                            props["device_batteryLevelRight"] ?? props["BatteryPercentRight"])
                        let casePercent = parsePercent(
                            props["device_batteryLevelCase"] ?? props["BatteryPercentCase"])
                        let info = BatteryInfo(
                            main: main, left: left, right: right, casePercent: casePercent)
                        guard info.hasAnyValue else { continue }

                        let key = batteryKey(
                            rawAddress: props["device_address"] as? String,
                            fallbackName: deviceName)
                        if let key {
                            result[key] = info
                        }
                    }
                }
            }
        }
        return result
    }

    private static func parseIORegBatteryText(_ text: String) -> [String: BatteryInfo] {
        var result: [String: BatteryInfo] = [:]
        var address: String?
        var productName: String?
        var main: Int?
        var left: Int?
        var right: Int?
        var casePercent: Int?

        func flushBlock() {
            let info = BatteryInfo(main: main, left: left, right: right, casePercent: casePercent)
            if info.hasAnyValue, let key = batteryKey(rawAddress: address, fallbackName: productName) {
                result[key] = info
            }
            address = nil
            productName = nil
            main = nil
            left = nil
            right = nil
            casePercent = nil
        }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("+-o ") {
                flushBlock()
                continue
            }
            guard let (key, rawValue) = parseIORegAssignment(line) else { continue }
            switch key {
            case "DeviceAddress":
                address = unquote(rawValue)
            case "Product":
                productName = unquote(rawValue)
            case "BatteryPercent":
                main = parsePercent(unquote(rawValue))
            case "BatteryPercentLeft":
                left = parsePercent(unquote(rawValue))
            case "BatteryPercentRight":
                right = parsePercent(unquote(rawValue))
            case "BatteryPercentCase":
                casePercent = parsePercent(unquote(rawValue))
            default:
                break
            }
        }
        flushBlock()
        return result
    }

    private static func parseIORegAssignment(_ line: String) -> (String, String)? {
        guard let equalsIndex = line.firstIndex(of: "=") else { return nil }
        let rawKey = line[..<equalsIndex].trimmingCharacters(in: .whitespaces)
        let rawValue = line[line.index(after: equalsIndex)...].trimmingCharacters(in: .whitespaces)
        guard let key = unquote(rawKey), !key.isEmpty, !rawValue.isEmpty else { return nil }
        return (key, rawValue)
    }

    private static func unquote(_ text: String) -> String? {
        if text.hasPrefix("\""), text.hasSuffix("\""), text.count >= 2 {
            return String(text.dropFirst().dropLast())
        }
        return text
    }

    private static func batteryKey(rawAddress: String?, fallbackName: String?) -> String? {
        if let rawAddress {
            let normalized = normalizeAddress(rawAddress)
            if !normalized.isEmpty { return normalized }
        }
        if let fallbackName {
            let normalizedName = fallbackName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalizedName.isEmpty { return normalizedName }
        }
        return nil
    }

    private static func parsePercent(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let doubleValue = number.doubleValue
            guard doubleValue.isFinite else { return nil }
            return Int(exactly: doubleValue.rounded())
        }
        if let intValue = raw as? Int {
            return intValue
        }
        if let stringValue = raw as? String {
            var cleaned = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if cleaned.hasSuffix("%") {
                cleaned.removeLast()
                cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !cleaned.isEmpty else { return nil }
            if let intValue = Int(cleaned) {
                return intValue
            }
            if let doubleValue = Double(cleaned), doubleValue.isFinite {
                return Int(exactly: doubleValue.rounded())
            }
        }
        return nil
    }

    private static func remainingAfterWord(_ input: String, word: String) -> String? {
        let bytes = input.utf8
        var afterIndex = bytes.startIndex
        for letter in word.utf8 {
            guard afterIndex < bytes.endIndex, asciiLowercase(bytes[afterIndex]) == letter else { return nil }
            bytes.formIndex(after: &afterIndex)
        }
        if afterIndex == bytes.endIndex { return "" }
        let nextByte = bytes[afterIndex]
        guard nextByte == 0x20 || nextByte == 0x09 || nextByte == 0x0A || nextByte == 0x0D else {
            return nil
        }
        return String(input[afterIndex...])
    }

    private static func asciiLowercase(_ byte: UInt8) -> UInt8 {
        (0x41...0x5A).contains(byte) ? byte + 32 : byte
    }
}
