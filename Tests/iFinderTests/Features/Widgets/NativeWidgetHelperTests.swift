import Foundation
import Testing

@testable import iFinder

extension WidgetsSuite {
    @Suite("Native Widget Helpers & Offline Utilities")
    struct NativeWidgetHelperTests {
        private func utcCalendar() -> Calendar {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(secondsFromGMT: 0)!
            return calendar
        }

        private func date(
            year: Int, month: Int, day: Int, hour: Int = 12, minute: Int = 0, second: Int = 0,
            in calendar: Calendar
        ) throws -> Date {
            try #require(
                calendar.date(
                    from: DateComponents(
                        year: year, month: month, day: day, hour: hour, minute: minute, second: second)))
        }

        @Test func nativeWidgetCatalogMetadataIsUniqueAndCodable() throws {
            let all = NativeWidget.allCases
            #expect(!all.isEmpty)
            #expect(Set(all.map(\.rawValue)).count == all.count)
            #expect(all.contains(.focus))
            #expect(all.contains(.daylight))
            #expect(all.contains(.year))
            #expect(all.contains(.word))
            #expect(all.contains(.shelf))
            for widget in all {
                #expect(!widget.title.isEmpty)
                #expect(!widget.symbol.isEmpty)
                #expect(!widget.detail.isEmpty)
                #expect(!widget.sample.isEmpty)
                let encoded = try JSONEncoder().encode(widget)
                #expect(try JSONDecoder().decode(NativeWidget.self, from: encoded) == widget)
            }
        }

        @Test func daylightHandlesNormalDaysPolarExtremesAndInvalidInputs() throws {
            let utc = utcCalendar()
            let summer = try date(year: 2025, month: 6, day: 21, in: utc)
            let winter = try date(year: 2025, month: 12, day: 21, in: utc)

            let london = WeatherPlace(city: "London", latitude: 51.507, longitude: -0.128, zone: "Europe/London")
            let pair = try #require(NativeWidget.daylight(london, date: summer))
            #expect(pair.0 < pair.1)
            let hours = pair.1.timeIntervalSince(pair.0) / 3600
            #expect(hours > 15 && hours < 18)

            // Polar day & polar night above the Arctic Circle must return nil rather than fake times.
            let tromso = WeatherPlace(city: "Tromsø", latitude: 69.649, longitude: 18.955, zone: "Europe/Oslo")
            #expect(NativeWidget.daylight(tromso, date: summer) == nil)
            #expect(NativeWidget.daylight(tromso, date: winter) == nil)

            // Invalid coordinates, blank city, or unknown time zone must return nil.
            let invalidPlaces = [
                WeatherPlace(city: "North", latitude: 91, longitude: 0, zone: "UTC"),
                WeatherPlace(city: "South", latitude: -91, longitude: 0, zone: "UTC"),
                WeatherPlace(city: "East", latitude: 0, longitude: 181, zone: "UTC"),
                WeatherPlace(city: "West", latitude: 0, longitude: -181, zone: "UTC"),
                WeatherPlace(city: "   ", latitude: 40, longitude: -74, zone: "America/New_York"),
                WeatherPlace(city: "Mars", latitude: 0, longitude: 0, zone: "Mars/Olympus_Mons")
            ]
            for place in invalidPlaces {
                #expect(NativeWidget.daylight(place, date: summer) == nil)
            }
        }

        @Test func yearFractionAccountsForLeapAndNonLeapYears() throws {
            let utc = utcCalendar()
            let leapStart = try date(year: 2024, month: 1, day: 1, hour: 0, in: utc)
            let leapMid = try date(year: 2024, month: 7, day: 2, hour: 0, in: utc)
            let leapEnd = try date(year: 2024, month: 12, day: 31, hour: 23, minute: 59, second: 59, in: utc)
            #expect(NativeWidget.yearFraction(leapStart, in: utc) == 0)
            #expect(abs(NativeWidget.yearFraction(leapMid, in: utc) - 0.5) < 1e-9)
            let nearEnd = NativeWidget.yearFraction(leapEnd, in: utc)
            #expect(nearEnd > 0.99 && nearEnd < 1)

            // Non-leap 2025 midpoint is July 2 at 12:00 UTC (182.5 / 365).
            let commonMid = try date(year: 2025, month: 7, day: 2, hour: 12, in: utc)
            #expect(abs(NativeWidget.yearFraction(commonMid, in: utc) - 0.5) < 1e-9)
        }

        @Test func dayKeyMatchesCurrentCalendarYYYYMMDD() throws {
            let local = Calendar.current
            let sample = try date(year: 2026, month: 3, day: 7, hour: 12, in: local)
            #expect(NativeWidget.dayKey(sample) == "20260307")
        }

        @Test func dailyWordsAreAllUniqueAcross31Days() throws {
            let local = Calendar.current
            var words: [String] = []
            for day in 1...31 {
                let d = try date(year: 2025, month: 1, day: day, hour: 12, in: local)
                let word = NativeWidget.word(on: d)
                #expect(!word.isEmpty)
                words.append(word)
            }
            #expect(Set(words).count == 31)
        }

        // MARK: - LauncherUtilitiesService offline parsing smoke tests

        @Test func offlineDevUtilityQueriesParseAndRejectOrdinaryWords() {
            #expect(LauncherUtilitiesService.parseDevQuery("json {\"a\":1}") == .json("{\"a\":1}"))
            #expect(LauncherUtilitiesService.parseDevQuery("jfmt [1,2]") == .json("[1,2]"))
            #expect(LauncherUtilitiesService.parseDevQuery("b64 hello") == .base64Auto("hello"))
            #expect(LauncherUtilitiesService.parseDevQuery("b64enc hi") == .base64Encode("hi"))
            #expect(LauncherUtilitiesService.parseDevQuery("b64dec aGk=") == .base64Decode("aGk="))
            #expect(LauncherUtilitiesService.parseDevQuery("urlenc a b") == .urlEncode("a b"))
            #expect(LauncherUtilitiesService.parseDevQuery("urldec a%20b") == .urlDecode("a%20b"))
            #expect(LauncherUtilitiesService.parseDevQuery("UUID") == .uuid)

            for word in ["", "   ", "jsonify", "b64encode", "uuids", "urlencoder", "json"] {
                #expect(LauncherUtilitiesService.parseDevQuery(word) == nil)
            }
        }

        @Test func offlineJSONBase64URLWhatsAppAndValidationHelpers() throws {
            // JSON formatting
            let formatted = try LauncherUtilitiesService.formatJSON("{\"b\":2,\"a\":1}").get()
            #expect(formatted.minified == "{\"a\":1,\"b\":2}")
            #expect(formatted.rootType == "Object")
            #expect(formatted.pretty.contains("\n"))
            if case .failure(.invalidJSON) = LauncherUtilitiesService.formatJSON("[1,2,]") {
            } else {
                Issue.record("Expected trailing comma rejection")
            }
            if case .failure(.invalidJSON) = LauncherUtilitiesService.formatJSON("42") {
            } else {
                Issue.record("Expected top-level fragment rejection")
            }

            // Base64 round-trip & invalid cases
            let encoded = try LauncherUtilitiesService.encodeBase64("hello?world/test").get()
            #expect(try LauncherUtilitiesService.decodeBase64(encoded).get() == "hello?world/test")
            #expect(try LauncherUtilitiesService.decodeBase64("aGk-").get() != "")
            #expect(LauncherUtilitiesService.decodeBase64("ab-_+=") == .failure(.invalidBase64))
            #expect(LauncherUtilitiesService.decodeBase64("////") == .failure(.invalidUTF8))

            // URL encoding/decoding
            #expect(try LauncherUtilitiesService.urlEncode("a b~c/d").get() == "a%20b~c%2Fd")
            #expect(try LauncherUtilitiesService.urlDecode("a%20b%2Fd").get() == "a b/d")
            #expect(LauncherUtilitiesService.urlDecode("100%") == .failure(.invalidPercentEncoding))
            #expect(LauncherUtilitiesService.urlDecode("%ZZ") == .failure(.invalidPercentEncoding))

            // WhatsApp draft parsing
            let draft = try #require(LauncherUtilitiesService.parseWhatsAppQuery("wa +14155550123 Hello there"))
            #expect(draft.phone == "14155550123")
            #expect(draft.message == "Hello there")
            #expect(LauncherUtilitiesService.isSafeWhatsAppURL(draft.url))
            #expect(LauncherUtilitiesService.whatsAppMessage(from: draft.url) == "Hello there")
            #expect(LauncherUtilitiesService.parseWhatsAppQuery("wa +123 too short") == nil)
            #expect(LauncherUtilitiesService.parseWhatsAppQuery("wa ") == nil)

            // Package and public IP validators
            #expect(LauncherUtilitiesService.validPackage("ripgrep"))
            #expect(LauncherUtilitiesService.validPackage("user/tap/tool"))
            #expect(!LauncherUtilitiesService.validPackage("--help"))
            #expect(!LauncherUtilitiesService.validPackage("a/b"))
            #expect(LauncherUtilitiesService.validatePublicIP(Data("203.0.113.42\n".utf8)) == "203.0.113.42")
            #expect(LauncherUtilitiesService.validatePublicIP(Data("2001:db8::1".utf8)) == "2001:db8::1")
            #expect(LauncherUtilitiesService.validatePublicIP(Data("<html>error</html>".utf8)) == nil)
            #expect(LauncherUtilitiesService.validatePublicIP(Data(repeating: 0x31, count: 65)) == nil)

            // UUID formatting
            let uuid = try #require(UUID(uuidString: "12345678-90AB-CDEF-1234-567890ABCDEF"))
            #expect(LauncherUtilitiesService.formatUUID(uuid, uppercase: false) == "12345678-90ab-cdef-1234-567890abcdef")
            #expect(LauncherUtilitiesService.formatUUID(uuid, uppercase: true) == "12345678-90AB-CDEF-1234-567890ABCDEF")
        }
    }
}
