import AppKit
import CoreImage
import Foundation
import Testing

@testable import iFinder

@MainActor
struct BuiltInLauncherTests {
    @Test func webModesRequireExplicitOptIn() throws {
        let domain = "ifinder.tests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        #expect(!WebSuggestService.allowed(.google, defaults: defaults))
        #expect(!WebSuggestService.allowed(.youtube, defaults: defaults))
        #expect(!WebSuggestService.allowed(.wikipedia, defaults: defaults))
        defaults.set(true, forKey: "builtins.web.google")
        #expect(WebSuggestService.allowed(.google, defaults: defaults))
        #expect(!WebSuggestService.allowed(.youtube, defaults: defaults))
        #expect(WebSuggestService.parse("PVH 27 December") == nil)
        #expect(WebSuggestService.parse("document about AI") == nil)
        #expect(WebSuggestService.parse("YT café")?.engine == .youtube)
        let search = WebSuggestService()
        let direct = try #require(search.entries(for: "g A & B").first)
        let components = try #require(URLComponents(url: direct.url, resolvingAgainstBaseURL: false))
        #expect(components.queryItems?.first { $0.name == "q" }?.value == "A & B")
        #expect(WebSuggestService.session.configuration.urlCache == nil)
        #expect(!WebSuggestService.session.configuration.httpShouldSetCookies)
    }

    @Test func youtubeResultsAreUniqueAndRestrictedToVideoIDs() {
        let valid = #"{"id":{"videoId":"abcde_123-4"},"snippet":{"title":"Clip","channelTitle":"Studio"}}"#
        let invalid = valid.replacingOccurrences(of: "abcde_123-4", with: "../redirect")
        let json = "{\"items\":[\(valid),\(invalid),\(valid)]}"
        #expect(WebSuggestService.decodeVideos(Data(json.utf8)).map(\.id.videoId) == ["abcde_123-4"])
        #expect(WebSuggestService.decodeVideos(Data("bad response".utf8)).isEmpty)
    }

    @Test func packageNamesAndFixedActions() {
        let tools = LauncherUtilitiesService()
        for term in ["--help", "/tmp/file", "a;echo", "$(date)", "foo bar", "foo\nbar", "../outside", "a|b"] {
            #expect(!LauncherUtilitiesService.validPackage(term))
            #expect(tools.entries(for: "brew " + term).isEmpty)
        }
        for term in ["python@3.12", "owner/tap/name", "libc++"] {
            #expect(LauncherUtilitiesService.validPackage(term))
        }
        #expect(tools.entries(for: "brew update").first?.name == "brew update")
        #expect(tools.entries(for: "keyboard brightness").first?.id == "util:backlight")
        #expect(tools.entries(for: "keep awake").count == 3)
    }

    @Test func qrContentRoundTripsLocally() throws {
        let text = "iFinder · 27 December"
        #expect(LauncherUtilitiesService.qrImage("") == nil)
        #expect(LauncherUtilitiesService.qrImage(String(repeating: "a", count: 2_001)) == nil)
        let image = try #require(LauncherUtilitiesService.qrImage(text))
        let data = try #require(image.tiffRepresentation)
        let ci = try #require(CIImage(data: data))
        let detector = try #require(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: nil))
        let feature = try #require(detector.features(in: ci).first as? CIQRCodeFeature)
        #expect(feature.messageString == text)
    }

    @Test func disabledAndLocalQueriesNeverRequestSuggestions() async throws {
        let domain = "ifinder.offline." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        var calls = 0
        let service = WebSuggestService(defaults: defaults, debounce: .zero, transport: { _ in
            calls += 1
            return (Data(#"["term", ["term", "First", "first", "Second"]]"#.utf8), 200)
        })
        for text in ["g term", "yt term", "wiki term", "PVH hidden"] {
            service.update(query: text, enabled: true)
            await service.fetchTask?.value
        }
        defaults.set(true, forKey: "builtins.web.google")
        for text in ["g ", "picture of an apple", "PV secret", "f files", "yt term"] {
            service.update(query: text, enabled: true)
            await service.fetchTask?.value
        }
        service.update(query: "g composing", enabled: false)
        await service.fetchTask?.value
        #expect(calls == 0)
        service.update(query: "g term", enabled: true)
        await service.fetchTask?.value
        #expect(calls == 1)
        #expect(service.suggestions == ["First", "Second"])
        #expect(service.entries(for: "g other").count == 1)
        defaults.set(false, forKey: "builtins.web.google")
        #expect(service.entries(for: "g term").count == 1)
    }

    @Test func lateResponsesAndRevocationCannotPublishResults() async throws {
        let domain = "ifinder.delays." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "builtins.web.google")
        let pair = AsyncStream<Void>.makeStream()
        var pending: CheckedContinuation<Void, Never>?
        let service = WebSuggestService(defaults: defaults, debounce: .zero, transport: { request in
            if request.url?.query?.contains("old") == true {
                await withCheckedContinuation { continuation in
                    pending = continuation
                    pair.continuation.yield(())
                }
                return (Data(#"["old", ["stale"]]"#.utf8), 200)
            }
            if request.url?.query?.contains("revoke") == true {
                defaults.set(false, forKey: "builtins.web.google")
            }
            return (Data(#"["current", ["fresh"]]"#.utf8), 200)
        })
        service.update(query: "g old", enabled: true)
        let previous = service.fetchTask
        var events = pair.stream.makeAsyncIterator()
        _ = await events.next()
        service.update(query: "g current", enabled: true)
        await service.fetchTask?.value
        pending?.resume()
        await previous?.value
        #expect(service.suggestions == ["fresh"])
        service.update(query: "g revoke", enabled: true)
        await service.fetchTask?.value
        #expect(service.suggestions.isEmpty)
    }

    @Test func videoProviderFailuresLeaveBrowserActionAvailable() async throws {
        let domain = "ifinder.videos." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(true, forKey: "builtins.web.youtube")
        defaults.set(true, forKey: WebSuggestService.videoToggle)
        let service = WebSuggestService(defaults: defaults, debounce: .zero, readVideoKey: { "fixture-only" }) { request in
            #expect(request.url?.host == "www.googleapis.com")
            #expect(request.url?.absoluteString.contains("fixture-only") == false)
            #expect(request.value(forHTTPHeaderField: "X-Goog-Api-Key") == "fixture-only")
            let term = request.url?.query ?? ""
            if term.contains("quota") { return (Data("quotaExceeded".utf8), 403) }
            if term.contains("reject") { return (Data(), 401) }
            if term.contains("offline") { throw URLError(.notConnectedToInternet) }
            if term.contains("redirect") { return (Data(), 307) }
            let json = #"{"items":[{"id":{"videoId":"abcde_123-4"},"snippet":{"title":"Clip","channelTitle":"Studio"}}]}"#
            return (Data(json.utf8), 200)
        }
        for term in ["quota", "reject", "offline", "redirect"] {
            let query = "yt " + term
            service.update(query: query, enabled: true)
            await service.fetchTask?.value
            #expect(service.issue != nil)
            let results = service.entries(for: query)
            #expect(results.count == 1)
            #expect(results.first?.url.host == "www.youtube.com")
            #expect(results.first?.subtitle?.contains("browser") == true)
        }
        service.update(query: "yt working", enabled: true)
        await service.fetchTask?.value
        #expect(service.issue == nil)
        #expect(service.entries(for: "yt working").last?.url.absoluteString == "https://www.youtube.com/watch?v=abcde_123-4")
    }

    @Test func launcherGlassStyleUnifiesContrastAndAccessibility() {
        let darkCompact = LauncherGlassStyle(
            isDark: true, compact: true, highContrast: false, reduceTransparency: false,
            depth: LauncherGlassStyle.defaultDepth)
        let darkExpanded = LauncherGlassStyle(
            isDark: true, compact: false, highContrast: false, reduceTransparency: false,
            depth: LauncherGlassStyle.defaultDepth)
        #expect(!darkCompact.usesClearGlass)
        #expect(!darkExpanded.usesClearGlass)
        for depth in [0.0, 0.45, 0.615, 1.0] {
            let panel = LauncherGlassStyle(
                isDark: true, compact: false, highContrast: false, reduceTransparency: false, depth: depth)
            #expect(!panel.usesClearGlass)
        }
        #expect(darkExpanded.tintOpacity > darkCompact.tintOpacity)
        #expect(abs(darkExpanded.tintOpacity - darkCompact.tintOpacity) <= 0.10)

        let darkHeavy = LauncherGlassStyle(
            isDark: true, compact: false, highContrast: false, reduceTransparency: false, depth: 0.9)
        #expect(!darkHeavy.usesClearGlass)

        let lightExpanded = LauncherGlassStyle(
            isDark: false, compact: false, highContrast: false, reduceTransparency: false,
            depth: LauncherGlassStyle.defaultDepth)
        #expect(!lightExpanded.usesClearGlass)

        let highContrast = LauncherGlassStyle(
            isDark: true, compact: true, highContrast: true, reduceTransparency: false, depth: 0)
        #expect(!highContrast.usesClearGlass)
        #expect(highContrast.tintOpacity >= 0.86)

        let reduced = LauncherGlassStyle(
            isDark: true, compact: true, highContrast: false, reduceTransparency: true, depth: 0)
        #expect(!reduced.usesClearGlass)
        #expect(reduced.tintOpacity == 1)

        let clampedLow = LauncherGlassStyle(
            isDark: true, compact: false, highContrast: false, reduceTransparency: false, depth: -3)
        let clampedHigh = LauncherGlassStyle(
            isDark: true, compact: false, highContrast: false, reduceTransparency: false, depth: 5)
        #expect(clampedLow.clampedDepth == 0)
        #expect(clampedHigh.clampedDepth == 1)
    }

    @Test func menuBarPresentationReportsAggregateStatesWithoutPaths() {
        var status = ContentIndexService.Status()
        status.currentItemName = "SecretPassport.pdf"
        #expect(MenuBarPresentation.indexingItem(for: status) == nil)

        status.isEnabled = true
        let upToDate = MenuBarPresentation.indexingItem(for: status)
        #expect(upToDate?.action == .statusOnly)
        #expect(upToDate?.title.contains("SecretPassport") == false)

        status.isRunning = true
        let unknown = MenuBarPresentation.indexingItem(for: status)
        #expect(unknown?.action == .pause)
        #expect(unknown?.title == "Pause Indexing…")

        status.doneCount = 42
        status.totalCount = 100
        let running = MenuBarPresentation.indexingItem(for: status)
        #expect(running?.action == .pause)
        #expect(running?.title == "Pause Indexing · 42%")
        #expect(running?.title.contains("SecretPassport") == false)

        status.isPaused = true
        let paused = MenuBarPresentation.indexingItem(for: status)
        #expect(paused?.action == .resume)
        #expect(paused?.title == "Resume Indexing · 42%")

        status.waitingForACPower = true
        #expect(MenuBarPresentation.indexingItem(for: status)?.action == .statusOnly)

        status.waitingForLowPower = true
        let lowPower = MenuBarPresentation.indexingItem(for: status)
        #expect(lowPower?.action == .statusOnly)
        #expect(lowPower?.title.contains("Low Power") == true)

        status = ContentIndexService.Status(isEnabled: true, lastError: "disk full at /Users/private")
        let errored = MenuBarPresentation.indexingItem(for: status)
        #expect(errored?.action == .statusOnly)
        #expect(errored?.title.contains("/Users/private") == false)
    }

    @Test func publicIPValidationRejectsCaptivePortalsAndOversizedData() {
        #expect(LauncherUtilitiesService.validatePublicIP(Data("203.0.113.7\n".utf8)) == "203.0.113.7")
        #expect(LauncherUtilitiesService.validatePublicIP(Data("2001:db8::1".utf8)) == "2001:db8::1")
        #expect(LauncherUtilitiesService.validatePublicIP(Data("".utf8)) == nil)
        #expect(LauncherUtilitiesService.validatePublicIP(Data("<html>login</html>".utf8)) == nil)
        #expect(LauncherUtilitiesService.validatePublicIP(Data("999.999.999.999".utf8)) == nil)
        #expect(LauncherUtilitiesService.validatePublicIP(Data(repeating: 0x31, count: 65)) == nil)
    }

    @Test func devUtilitiesDoNotHijackOrdinaryQueries() {
        let tools = LauncherUtilitiesService()
        for query in [
            "notes", "safari", "2+2", "json", "json   ", "jsonfile", "jfmt", "jfmt   ",
            "b64", "b64   ", "b64encode", "b64enc", "b64dec", "urlenc", "urldec",
            "urlencoding", "uuidgen", "uuid docs", "ts 1700000000", "timestamp",
            "unix 1700000000", "İ"
        ] {
            #expect(LauncherUtilitiesService.parseDevQuery(query) == nil)
            #expect(!LauncherUtilitiesService.matches(query))
            #expect(tools.entries(for: query).isEmpty)
        }
        #expect(LauncherUtilitiesService.parseDevQuery("JSON {\"a\":1}") == .json("{\"a\":1}"))
        #expect(LauncherUtilitiesService.parseDevQuery("JFMT [1,2]") == .json("[1,2]"))
        #expect(LauncherUtilitiesService.parseDevQuery("UUID") == .uuid)
        #expect(LauncherUtilitiesService.parseDevQuery("  uuid  ") == .uuid)
        #expect(LauncherUtilitiesService.parseDevQuery("b64 hello world") == .base64Auto("hello world"))
        #expect(LauncherUtilitiesService.parseDevQuery("b64enc hi") == .base64Encode("hi"))
        #expect(LauncherUtilitiesService.parseDevQuery("b64dec aGk=") == .base64Decode("aGk="))
        #expect(LauncherUtilitiesService.parseDevQuery("urlenc a & b") == .urlEncode("a & b"))
        #expect(LauncherUtilitiesService.parseDevQuery("urldec a%20b") == .urlDecode("a%20b"))
    }

    @Test func devJSONFormatsValidatesAndRejectsMalformedOrOversized() throws {
        let formatted = try LauncherUtilitiesService.formatJSON(
            #"{"url":"https://example.com/a","b":2,"a":[true,null,1]}"#
        ).get()
        #expect(formatted.rootType == "Object")
        #expect(formatted.minified == #"{"a":[true,null,1],"b":2,"url":"https://example.com/a"}"#)
        #expect(formatted.pretty.contains("\n"))
        #expect(formatted.pretty.contains("https://example.com/a"))
        #expect(try LauncherUtilitiesService.formatJSON("[3, 2, 1]").get().rootType == "Array")
        #expect(try LauncherUtilitiesService.formatJSON(#"{"text":"a,]b,}"}"#).get().rootType == "Object")

        let tools = LauncherUtilitiesService()
        let rows = tools.entries(for: #"json {"b":2,"a":1}"#)
        #expect(rows.map(\.id) == [LauncherUtilitiesService.jsonPrettyID, LauncherUtilitiesService.jsonMinifyID])
        #expect(tools.actionTitle(for: rows[0]) == "Copy Result")

        let jfmtRows = tools.entries(for: #"jfmt {"a":1}"#)
        #expect(jfmtRows.count == 2)

        for bad in ["{bad}", "[1,2,]", #"{"a":1,}"#, #"{"a":1} trailing"#, "123", "\"hello\"", "   "] {
            if case .success = LauncherUtilitiesService.formatJSON(bad) {
                Issue.record("Expected failure for invalid JSON input: \(bad)")
            }
        }
        let secret = "super-secret-token-value"
        let errRows = tools.entries(for: "jfmt {\"broken\": \(secret)")
        #expect(errRows.count == 1)
        #expect(errRows[0].id.hasPrefix(LauncherUtilitiesService.devErrorPrefix))
        #expect(errRows[0].subtitle?.contains(secret) == false)
        #expect(tools.actionTitle(for: errRows[0]) == "Invalid Input")

        let oversized = "{\"k\":\"" + String(repeating: "x", count: LauncherUtilitiesService.maxDevInputBytes) + "\"}"
        #expect(
            LauncherUtilitiesService.formatJSON(oversized)
                == .failure(.inputTooLarge(maxBytes: LauncherUtilitiesService.maxDevInputBytes)))
        let overRows = tools.entries(for: "json " + oversized)
        #expect(overRows.count == 1)
        #expect(overRows[0].name == "Input Too Large")
        #expect(overRows[0].id.hasPrefix(LauncherUtilitiesService.devErrorPrefix))
    }

    @Test func devBase64RoundTripsAndValidatesStrictly() throws {
        let sample = "iFinder · café 🚀\nline 2"
        let encoded = try LauncherUtilitiesService.encodeBase64(sample).get()
        #expect(try LauncherUtilitiesService.decodeBase64(encoded).get() == sample)
        // Wrapped multiline Base64 and pure URL-safe Base64 decode cleanly.
        let wrapped = String(encoded.prefix(8)) + "\r\n" + String(encoded.dropFirst(8))
        #expect(try LauncherUtilitiesService.decodeBase64(wrapped).get() == sample)
        let urlSafe = encoded.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        #expect(try LauncherUtilitiesService.decodeBase64(urlSafe).get() == sample)

        // Malformed, mixed-alphabet, whitespace-inside, unpadded, non-UTF8, and oversized inputs fail.
        for bad in ["not-base64!!!", "a b", "AA=A", "====", "A===", "AB==", "a", "abcde", "+-_-", ""] {
            #expect(LauncherUtilitiesService.decodeBase64(bad) == .failure(.invalidBase64))
        }
        // Valid Base64 whose decoded bytes are not UTF-8 (0xFF, 0xFE, 0xFD).
        #expect(LauncherUtilitiesService.decodeBase64("//79") == .failure(.invalidUTF8))

        let oversized = String(repeating: "A", count: LauncherUtilitiesService.maxDevInputBytes + 4)
        #expect(
            LauncherUtilitiesService.encodeBase64(oversized)
                == .failure(.inputTooLarge(maxBytes: LauncherUtilitiesService.maxDevInputBytes)))
        #expect(
            LauncherUtilitiesService.decodeBase64(oversized)
                == .failure(.inputTooLarge(maxBytes: LauncherUtilitiesService.maxDevInputBytes)))

        let tools = LauncherUtilitiesService()
        let autoPlain = tools.entries(for: "b64 hello")
        #expect(autoPlain.map(\.id) == [LauncherUtilitiesService.base64EncodeID])
        let autoDecoded = tools.entries(for: "b64 aGVsbG8=")
        #expect(autoDecoded.map(\.id) == [
            LauncherUtilitiesService.base64DecodeID, LauncherUtilitiesService.base64EncodeID
        ])
        let encOnly = tools.entries(for: "b64enc aGVsbG8=")
        #expect(encOnly.map(\.id) == [LauncherUtilitiesService.base64EncodeID])
        let decErr = tools.entries(for: "b64dec !!!")
        #expect(decErr.count == 1)
        #expect(decErr[0].id.hasPrefix(LauncherUtilitiesService.devErrorPrefix))
        #expect(decErr[0].name == "Invalid Base64")
        let nonPrintable = tools.entries(for: "b64 test")
        #expect(nonPrintable.map(\.id) == [LauncherUtilitiesService.base64EncodeID])
    }

    @Test func devURLPercentCodingRoundTripsAndRejectsMalformed() throws {
        let sample = "https://example.com/a b?x=1&y=2+3#frag · café"
        let encoded = try LauncherUtilitiesService.urlEncode(sample).get()
        #expect(!encoded.contains(" "))
        #expect(!encoded.contains("&"))
        #expect(!encoded.contains("+"))
        #expect(try LauncherUtilitiesService.urlDecode(encoded).get() == sample)
        // Literal '+' is preserved under RFC 3986 percent-decoding.
        #expect(try LauncherUtilitiesService.urlDecode("a+b%20c").get() == "a+b c")

        for bad in ["%", "%2", "%GG", "100%", "%E0%A4", "%FF"] {
            #expect(LauncherUtilitiesService.urlDecode(bad) == .failure(.invalidPercentEncoding))
        }
        let oversized = String(repeating: "a", count: LauncherUtilitiesService.maxDevInputBytes + 1)
        #expect(
            LauncherUtilitiesService.urlEncode(oversized)
                == .failure(.inputTooLarge(maxBytes: LauncherUtilitiesService.maxDevInputBytes)))
        #expect(
            LauncherUtilitiesService.urlDecode(oversized)
                == .failure(.inputTooLarge(maxBytes: LauncherUtilitiesService.maxDevInputBytes)))

        let tools = LauncherUtilitiesService()
        let encRows = tools.entries(for: "urlenc a & b")
        #expect(encRows.map(\.id) == [LauncherUtilitiesService.urlEncodeID])
        #expect(encRows[0].subtitle?.contains("a%20%26%20b") == true)
        let decRows = tools.entries(for: "urldec a%20%26%20b")
        #expect(decRows.map(\.id) == [LauncherUtilitiesService.urlDecodeID])
        #expect(decRows[0].subtitle?.contains("a & b") == true)
        let badRows = tools.entries(for: "urldec %ZZ")
        #expect(badRows.count == 1)
        #expect(badRows[0].id.hasPrefix(LauncherUtilitiesService.devErrorPrefix))
        #expect(badRows[0].name == "Invalid URL Encoding")
    }

    @Test func devUUIDAndPreviewSafety() throws {
        let fixed = try #require(UUID(uuidString: "12345678-1234-4ABC-8DEF-0123456789AB"))
        let tools = LauncherUtilitiesService(uuidProvider: { fixed })
        let initial = tools.entries(for: "uuid")
        #expect(initial.map(\.id) == [LauncherUtilitiesService.uuidLowerID, LauncherUtilitiesService.uuidUpperID])
        #expect(tools.actionTitle(for: initial[0]) == "Copy UUID")

        tools.update(query: "uuid", enabled: true)
        let populated = tools.entries(for: "uuid")
        #expect(populated[0].subtitle == "12345678-1234-4abc-8def-0123456789ab")
        #expect(populated[1].subtitle == "12345678-1234-4ABC-8DEF-0123456789AB")

        // Preview truncates long strings cleanly and collapses multiline whitespace.
        let preview = LauncherUtilitiesService.devPreview("line1\n\t  line2 " + String(repeating: "z", count: 300))
        #expect(preview.hasPrefix("line1 line2 "))
        #expect(preview.hasSuffix("…"))
        #expect(preview.count <= 122)

        // Reset clears cached preview cleanly.
        tools.reset()
        #expect(tools.entries(for: "uuid")[0].subtitle?.contains("12345678") == false)
    }

    @Test func whatsAppDraftParsesEncodesAndRejectsUnsafeOrOrdinaryQueries() throws {
        let tools = LauncherUtilitiesService()

        // Valid message-only drafts (`wa ` and `whatsapp `).
        let simple = try #require(LauncherUtilitiesService.parseWhatsAppQuery("wa hello"))
        #expect(simple.phone == nil)
        #expect(simple.message == "hello")
        #expect(simple.url.absoluteString == "whatsapp://send?text=hello")

        let named = try #require(LauncherUtilitiesService.parseWhatsAppQuery("whatsapp hi there"))
        #expect(named.phone == nil)
        #expect(named.url.absoluteString == "whatsapp://send?text=hi%20there")

        let cased = try #require(LauncherUtilitiesService.parseWhatsAppQuery("WA Hello"))
        #expect(cased.url.absoluteString == "whatsapp://send?text=Hello")

        // Valid phone + message draft.
        let withPhone = try #require(
            LauncherUtilitiesService.parseWhatsAppQuery("wa +15551234567 hello world"))
        #expect(withPhone.phone == "15551234567")
        #expect(withPhone.message == "hello world")
        #expect(withPhone.url.absoluteString == "whatsapp://send?phone=15551234567&text=hello%20world")

        // RFC 3986 special characters are percent-encoded without breaking query boundaries.
        let special = try #require(
            LauncherUtilitiesService.parseWhatsAppQuery("wa a&b=c?d#e+f"))
        #expect(special.url.absoluteString == "whatsapp://send?text=a%26b%3Dc%3Fd%23e%2Bf")
        #expect(LauncherUtilitiesService.whatsAppMessage(from: special.url) == "a&b=c?d#e+f")
        let specialComponents = try #require(URLComponents(url: special.url, resolvingAgainstBaseURL: false))
        #expect(specialComponents.queryItems?.count == 1)
        #expect(specialComponents.queryItems?.first?.name == "text")

        // Entry metadata is explicitly draft-only and never claims to send.
        let rows = tools.entries(for: "wa +15551234567 hello world")
        #expect(rows.count == 1)
        #expect(rows[0].id == LauncherUtilitiesService.whatsappDraftID)
        #expect(rows[0].url == withPhone.url)
        #expect(rows[0].name == "Draft WhatsApp to +15551234567")
        #expect(rows[0].subtitle?.contains("Open draft in WhatsApp") == true)
        #expect(tools.actionTitle(for: rows[0]) == "Open Draft")
        #expect(LauncherUtilitiesService.matches("wa hello"))
        #expect(LauncherUtilitiesService.matches("whatsapp hi there"))

        // Exact 2000-byte boundary succeeds; 2001 bytes (ASCII or multi-byte UTF-8) fails.
        let exactLimit = String(repeating: "a", count: LauncherUtilitiesService.maxWhatsAppMessageBytes)
        #expect(LauncherUtilitiesService.parseWhatsAppQuery("wa " + exactLimit) != nil)
        let overASCII = String(repeating: "a", count: LauncherUtilitiesService.maxWhatsAppMessageBytes + 1)
        let overUTF8 = String(repeating: "é", count: 1_001)
        #expect(LauncherUtilitiesService.parseWhatsAppQuery("wa " + overASCII) == nil)
        #expect(LauncherUtilitiesService.parseWhatsAppQuery("wa " + overUTF8) == nil)

        // Ordinary words, bare prefixes, malformed phones, missing message, and control bytes are rejected.
        for rejected in [
            "wallet", "wallpaper", "watch", "water", "whatsapp", "whatsapp   ",
            "wa", "wa   ", "wa\thello",
            "wa +123456 hi", "wa +1234567890123456 hi", "wa +1555abc hi",
            "wa +1555-123-4567 hi", "wa +15551234567", "wa +15551234567   ",
            "wa +123&phone=999 hi", "wa hi\u{0000}there"
        ] {
            #expect(LauncherUtilitiesService.parseWhatsAppQuery(rejected) == nil)
            #expect(!LauncherUtilitiesService.matches(rejected))
            #expect(tools.entries(for: rejected).isEmpty)
        }

        // Unsafe URL schemes are rejected by the guard.
        #expect(!LauncherUtilitiesService.isSafeWhatsAppURL(try #require(URL(string: "https://example.com"))))
        #expect(!LauncherUtilitiesService.isSafeWhatsAppURL(try #require(URL(string: "javascript:alert(1)"))))
        #expect(!LauncherUtilitiesService.isSafeWhatsAppURL(try #require(URL(string: "whatsapp://open?text=hi"))))

        // Calling update runs strictly offline (no network tasks started).
        tools.update(query: "wa hello", enabled: true)
        #expect(tools.publicIP == nil)
        #expect(tools.brewResults.isEmpty)
    }
}
