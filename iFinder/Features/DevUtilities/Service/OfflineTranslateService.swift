import Foundation
import NaturalLanguage
import Translation

/// Strictly on-device translation utility backed by Apple's `Translation` framework.
/// Never calls cloud APIs and never triggers silent language-pack downloads.
@MainActor
@Observable
final class OfflineTranslateService {
    nonisolated static let entryIDPrefix = "util:tr:"
    nonisolated static let resultEntryID = "util:tr:result"
    nonisolated static let statusEntryID = "util:tr:status"
    nonisolated static let maxInputBytes = 2_000

    struct TranslateRequest: Equatable, Sendable {
        let sourceCode: String?
        let targetCode: String
        let text: String

        var isExplicitPair: Bool { sourceCode != nil }
    }

    enum TranslateOutcome: Equatable, Sendable {
        case translated(text: String, sourceCode: String, targetCode: String)
        case missingPack(language: String, message: String)
        case unsupported(message: String)
        case failed(message: String)
    }

    nonisolated static let supportedLanguageCodes: Set<String> = [
        "en", "es", "fr", "de", "hi", "ja", "ko", "zh", "pt", "it",
        "ru", "ar", "nl", "pl", "tr", "vi", "th", "id", "uk", "sv"
    ]

    nonisolated static let languageAliases: [String: String] = [
        "english": "en",
        "spanish": "es",
        "french": "fr",
        "german": "de",
        "hindi": "hi",
        "japanese": "ja",
        "korean": "ko",
        "chinese": "zh",
        "portuguese": "pt",
        "italian": "it",
        "russian": "ru",
        "arabic": "ar",
        "dutch": "nl",
        "polish": "pl",
        "turkish": "tr",
        "vietnamese": "vi",
        "thai": "th",
        "indonesian": "id",
        "ukrainian": "uk",
        "swedish": "sv"
    ]

    private nonisolated static let fallbackLanguageNames: [String: String] = [
        "en": "English", "es": "Spanish", "fr": "French", "de": "German",
        "hi": "Hindi", "ja": "Japanese", "ko": "Korean", "zh": "Chinese",
        "pt": "Portuguese", "it": "Italian", "ru": "Russian", "ar": "Arabic",
        "nl": "Dutch", "pl": "Polish", "tr": "Turkish", "vi": "Vietnamese",
        "th": "Thai", "id": "Indonesian", "uk": "Ukrainian", "sv": "Swedish"
    ]

    private nonisolated static let placeholderURL = URL(string: "ifinder://offline-translate")!

    private(set) var lastRequest: TranslateRequest?
    private(set) var lastOutcome: TranslateOutcome?
    private(set) var isTranslating = false

    @ObservationIgnored private let debounce: Duration
    @ObservationIgnored private let translator: @Sendable (TranslateRequest) async -> TranslateOutcome
    @ObservationIgnored private(set) var translateTask: Task<Void, Never>?
    @ObservationIgnored private var pendingRequest: TranslateRequest?

    init(
        debounce: Duration = .milliseconds(250),
        translator: @escaping @Sendable (TranslateRequest) async -> TranslateOutcome =
            OfflineTranslateService.performTranslation
    ) {
        self.debounce = debounce
        self.translator = translator
    }

    // MARK: - Strict Parsing

    nonisolated static func matches(_ rawQuery: String) -> Bool {
        parse(rawQuery) != nil
    }

    /// Parses `tr <target> <text>` or `tr <src>-<target> <text>` without matching ordinary words like `try`/`true`/`track`.
    nonisolated static func parse(_ rawQuery: String) -> TranslateRequest? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let afterPrefix = dropASCIIPrefix(trimmed, prefix: "tr ") else { return nil }
        let rest = afterPrefix.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = rest.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "\n" || $0 == "\r" }) else {
            return nil
        }
        let langToken = String(rest[..<separator])
        let text = rest[separator...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= maxInputBytes else { return nil }

        if langToken.contains("-") {
            let parts = langToken.split(separator: "-", omittingEmptySubsequences: false)
            guard parts.count == 2,
                let source = resolveLanguageCode(String(parts[0])),
                let target = resolveLanguageCode(String(parts[1]))
            else { return nil }
            return TranslateRequest(sourceCode: source, targetCode: target, text: text)
        }

        guard let target = resolveLanguageCode(langToken) else { return nil }
        return TranslateRequest(sourceCode: nil, targetCode: target, text: text)
    }

    nonisolated static func resolveLanguageCode(_ token: String) -> String? {
        let lower = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if supportedLanguageCodes.contains(lower) { return lower }
        return languageAliases[lower]
    }

    nonisolated static func languageDisplayName(for code: String) -> String {
        let normalized = code.lowercased()
        if let localized = Locale.current.localizedString(forIdentifier: normalized), !localized.isEmpty {
            return localized
        }
        return fallbackLanguageNames[normalized] ?? code
    }

    nonisolated static func missingPackMessage(for languageName: String) -> String {
        "Download \(languageName) pack in System Settings › General › Language & Region › Translation Languages"
    }

    nonisolated static let unsupportedMessage = "Language pair isn’t supported on device"

    // MARK: - Debounced State Updates

    func update(query: String, enabled: Bool) {
        guard enabled, let request = Self.parse(query) else {
            reset()
            return
        }
        guard pendingRequest != request else { return }
        translateTask?.cancel()
        if lastRequest == request {
            // Returning to the displayed translation must invalidate a newer pending query.
            pendingRequest = nil
            translateTask = nil
            isTranslating = false
            return
        }
        pendingRequest = request
        isTranslating = true
        let delay = debounce
        let runTranslator = translator
        translateTask = Task { [weak self] in
            if delay > .zero {
                do {
                    try await Task.sleep(for: delay)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            let outcome = await runTranslator(request)
            guard !Task.isCancelled, let self, self.pendingRequest == request else { return }
            self.lastRequest = request
            self.lastOutcome = outcome
            self.isTranslating = false
            self.pendingRequest = nil
            self.translateTask = nil
        }
    }

    func reset() {
        translateTask?.cancel()
        translateTask = nil
        pendingRequest = nil
        lastRequest = nil
        lastOutcome = nil
        isTranslating = false
    }

    // MARK: - Launcher Rows & Actions

    func entries(for rawQuery: String) -> [AppEntry] {
        guard let request = Self.parse(rawQuery) else { return [] }
        let targetName = Self.languageDisplayName(for: request.targetCode)

        if lastRequest == request, let outcome = lastOutcome {
            switch outcome {
            case .translated(let text, let sourceCode, let targetCode):
                let srcName = Self.languageDisplayName(for: sourceCode)
                let dstName = Self.languageDisplayName(for: targetCode)
                return [
                    AppEntry(
                        id: Self.resultEntryID,
                        name: text,
                        url: Self.placeholderURL,
                        bundleID: nil,
                        kind: .command,
                        subtitle: "\(srcName) → \(dstName) · On-device · ↵ to copy",
                        iconOverride: .tile(symbol: "translate", tint: .blue))
                ]
            case .missingPack(_, let message):
                return [
                    AppEntry(
                        id: Self.statusEntryID,
                        name: "Language pack not downloaded",
                        url: Self.placeholderURL,
                        bundleID: nil,
                        kind: .command,
                        subtitle: message,
                        iconOverride: .tile(symbol: "arrow.down.circle", tint: .orange))
                ]
            case .unsupported(let message):
                return [
                    AppEntry(
                        id: Self.statusEntryID,
                        name: "Translation unavailable",
                        url: Self.placeholderURL,
                        bundleID: nil,
                        kind: .command,
                        subtitle: message,
                        iconOverride: .tile(symbol: "exclamationmark.triangle", tint: .orange))
                ]
            case .failed(let message):
                return [
                    AppEntry(
                        id: Self.statusEntryID,
                        name: "Translation failed",
                        url: Self.placeholderURL,
                        bundleID: nil,
                        kind: .command,
                        subtitle: message,
                        iconOverride: .tile(symbol: "exclamationmark.triangle", tint: .red))
                ]
            }
        }

        let srcLabel = request.sourceCode.map(Self.languageDisplayName(for:)) ?? "Auto"
        return [
            AppEntry(
                id: Self.statusEntryID,
                name: "Translating to \(targetName)…",
                url: Self.placeholderURL,
                bundleID: nil,
                kind: .command,
                subtitle: "\(srcLabel) → \(targetName) · On-device · \(request.text)",
                iconOverride: .tile(symbol: "translate", tint: .blue))
        ]
    }

    func actionTitle(for entry: AppEntry) -> String {
        if entry.id == Self.resultEntryID {
            return String(localized: "Copy Translation")
        }
        if !isTranslating, case .missingPack = lastOutcome {
            return String(localized: "Open Settings")
        }
        return String(localized: "On-device")
    }

    func activate(_ entry: AppEntry, core: AppCore) {
        if entry.id == Self.resultEntryID, !isTranslating, case .translated(let text, _, _) = lastOutcome {
            Paster.copyPlainText(text)
            core.showMessage("Copied translation")
            core.paletteCoordinator.hidePalette(restoreFocus: true)
            return
        }
        if entry.id == Self.statusEntryID, !isTranslating, case .missingPack = lastOutcome {
            core.paletteCoordinator.hidePalette(restoreFocus: false)
            AppLauncher.openSettingsPane(bundleID: "com.apple.Localization-Settings.extension")
        }
    }

    func actions(for entry: AppEntry, core: AppCore) -> PopoverMenuContent? {
        if entry.id == Self.resultEntryID, !isTranslating, case .translated(let text, _, _) = lastOutcome {
            var items = [
                PopoverMenuItem(
                    title: String(localized: "Copy Translation"),
                    systemImage: "doc.on.doc",
                    shortcut: "↵"
                ) {
                    Paster.copyPlainText(text)
                    core.showMessage("Copied translation")
                }
            ]
            if let original = lastRequest?.text {
                items.append(
                    PopoverMenuItem(
                        title: String(localized: "Copy Original Text"),
                        systemImage: "text.quote"
                    ) {
                        Paster.copyPlainText(original)
                        core.showMessage("Copied original text")
                    })
            }
            return PopoverMenuContent(header: "On-device Translation", items: items)
        }
        if entry.id == Self.statusEntryID, !isTranslating, case .missingPack = lastOutcome {
            return PopoverMenuContent(
                header: "Translation Languages",
                items: [
                    PopoverMenuItem(
                        title: String(localized: "Open Language & Region Settings"),
                        systemImage: "gearshape",
                        shortcut: "↵"
                    ) {
                        core.paletteCoordinator.hidePalette(restoreFocus: false)
                        AppLauncher.openSettingsPane(bundleID: "com.apple.Localization-Settings.extension")
                    }
                ])
        }
        return nil
    }

    // MARK: - On-Device Translation Engine

    nonisolated static func performTranslation(_ request: TranslateRequest) async -> TranslateOutcome {
        guard !Task.isCancelled else { return .failed(message: "Cancelled") }
        let sourceCode = request.sourceCode ?? detectSourceLanguageCode(for: request.text)
        let targetCode = request.targetCode
        if sourceCode == targetCode {
            return .translated(text: request.text, sourceCode: sourceCode, targetCode: targetCode)
        }

        if #available(macOS 26.0, *) {
            let source = Locale.Language(identifier: sourceCode)
            let target = Locale.Language(identifier: targetCode)
            let availability = LanguageAvailability()
            let initialStatus = await availability.status(from: source, to: target)
            guard !Task.isCancelled else { return .failed(message: "Cancelled") }
            switch initialStatus {
            case .installed:
                return await runInstalledSession(
                    text: request.text,
                    source: source,
                    target: target,
                    sourceCode: sourceCode,
                    targetCode: targetCode)
            case .supported:
                let supported = await availability.supportedLanguages
                guard !Task.isCancelled else { return .failed(message: "Cancelled") }
                let sources = languageVariants(of: source, among: supported)
                let targets = languageVariants(of: target, among: supported)
                var cache: [String: LanguageAvailability.Status] = [:]
                if let pair = await firstInstalledPair(sources, targets, availability, cache: &cache) {
                    return await runInstalledSession(
                        text: request.text,
                        source: pair.source,
                        target: pair.target,
                        sourceCode: sourceCode,
                        targetCode: targetCode)
                }
                guard !Task.isCancelled else { return .failed(message: "Cancelled") }
                let partners = uniquePartnerRepresentatives(
                    from: supported,
                    excluding: [source.languageCode, target.languageCode])
                let targetIsInstalled =
                    await firstInstalledPair(partners, Array(targets.prefix(1)), availability, cache: &cache) != nil
                guard !Task.isCancelled else { return .failed(message: "Cancelled") }
                let missingCode = targetIsInstalled ? sourceCode : targetCode
                let languageName = languageDisplayName(for: missingCode)
                return .missingPack(
                    language: languageName,
                    message: missingPackMessage(for: languageName))
            case .unsupported:
                return .unsupported(message: unsupportedMessage)
            @unknown default:
                return .unsupported(message: unsupportedMessage)
            }
        } else {
            return .unsupported(message: "On-device translation requires macOS 26 or later.")
        }
    }

    @available(macOS 26.0, *)
    private nonisolated static func runInstalledSession(
        text: String,
        source: Locale.Language,
        target: Locale.Language,
        sourceCode: String,
        targetCode: String
    ) async -> TranslateOutcome {
        do {
            try Task.checkCancellation()
            let session = TranslationSession(installedSource: source, target: target)
            let response = try await session.translate(text)
            return .translated(
                text: response.targetText,
                sourceCode: sourceCode,
                targetCode: targetCode)
        } catch {
            if Task.isCancelled { return .failed(message: "Cancelled") }
            return .failed(message: "Couldn’t translate text on device.")
        }
    }

    @available(macOS 26.0, *)
    private nonisolated static func firstInstalledPair(
        _ sources: [Locale.Language],
        _ targets: [Locale.Language],
        _ availability: LanguageAvailability,
        cache: inout [String: LanguageAvailability.Status]
    ) async -> (source: Locale.Language, target: Locale.Language)? {
        for source in sources {
            for target in targets {
                guard !Task.isCancelled else { return nil }
                let key = "\(source.maximalIdentifier)->\(target.maximalIdentifier)"
                let status: LanguageAvailability.Status
                if let cached = cache[key] {
                    status = cached
                } else {
                    status = await availability.status(from: source, to: target)
                    guard !Task.isCancelled else { return nil }
                    cache[key] = status
                }
                if status == .installed {
                    return (source, target)
                }
            }
        }
        return nil
    }

    private nonisolated static func uniquePartnerRepresentatives(
        from supported: [Locale.Language],
        excluding excludedCodes: [Locale.LanguageCode?]
    ) -> [Locale.Language] {
        let preferredCodes = SystemLanguages.preferred.compactMap {
            Locale.Language(identifier: $0).languageCode
        }
        let excluded = Set(excludedCodes.compactMap { $0 })
        var seen = Set<String>()
        var preferred: [Locale.Language] = []
        var others: [Locale.Language] = []
        for language in supported {
            guard let code = language.languageCode, !excluded.contains(code) else { continue }
            let bucketKey = "\(code.identifier)-\(language.script?.identifier ?? "")"
            guard seen.insert(bucketKey).inserted else { continue }
            if preferredCodes.contains(code) {
                preferred.append(language)
            } else {
                others.append(language)
            }
        }
        return preferred + others
    }

    private nonisolated static func languageVariants(
        of language: Locale.Language,
        among supported: [Locale.Language]
    ) -> [Locale.Language] {
        [language]
            + supported.filter {
                $0.languageCode == language.languageCode
                    && $0.script == language.script
                    && !$0.isEquivalent(to: language)
            }
    }

    private nonisolated static func detectSourceLanguageCode(for text: String) -> String {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        let preferred = SystemLanguages.preferred.map { Locale.Language(identifier: $0) }
        let weighted = recognizer.languageHypotheses(withMaximum: .max)
            .filter { $0.key != .undetermined }
            .compactMap { language, probability -> (code: String, weight: Double)? in
                let code = Locale.Language(identifier: language.rawValue).languageCode?.identifier
                    .lowercased() ?? language.rawValue.lowercased()
                let isPreferred = preferred.contains { $0.languageCode?.identifier.lowercased() == code }
                return (code, probability * (isPreferred ? 2.0 : 1.0))
            }
        if let best = weighted.max(by: { $0.weight < $1.weight }) {
            return best.code
        }
        return Locale.current.language.languageCode?.identifier.lowercased() ?? "en"
    }

    private nonisolated static func dropASCIIPrefix(_ text: String, prefix: String) -> String? {
        let prefixBytes = prefix.utf8
        guard text.utf8.count >= prefixBytes.count else { return nil }
        let head = text.utf8.prefix(prefixBytes.count)
        let matches = head.elementsEqual(prefixBytes) { lhs, rhs in
            let lowerL = (lhs >= 0x41 && lhs <= 0x5A) ? lhs + 32 : lhs
            let lowerR = (rhs >= 0x41 && rhs <= 0x5A) ? rhs + 32 : rhs
            return lowerL == lowerR
        }
        guard matches,
            let end = text.utf8.index(
                text.utf8.startIndex, offsetBy: prefixBytes.count, limitedBy: text.utf8.endIndex)
        else { return nil }
        return String(text[end...])
    }
}
