import Foundation

public struct FileSearchResult: Identifiable, Equatable, Sendable {
    public struct Moment: Equatable, Sendable {
        public let startMS: Int64
        public let excerpt: String
        public let source: String?
        public let pageNumber: Int?
        public let lineNumber: Int?

        public init(
            startMS: Int64,
            excerpt: String,
            source: String? = nil,
            pageNumber: Int? = nil,
            lineNumber: Int? = nil
        ) {
            self.startMS = max(0, startMS)
            self.excerpt = excerpt
            self.source = source
            self.pageNumber = pageNumber
            self.lineNumber = lineNumber
        }

        public var isVideoMoment: Bool {
            pageNumber == nil && lineNumber == nil
                && source != ContentSourceKind.imageOCR.displayLabel
                && source != ContentSourceKind.imageSemantic.displayLabel
                && source != ContentSourceKind.text.displayLabel
                && source != ContentSourceKind.code.displayLabel
        }

        public var timestamp: String {
            let seconds = startMS / 1_000
            let clock = String(format: "%02lld:%02lld", (seconds / 60) % 60, seconds % 60)
            return seconds < 3_600 ? clock : "\(seconds / 3_600):" + clock
        }

        public var badgeText: String {
            if let pageNumber { return "p. \(pageNumber)" }
            if let lineNumber { return "L\(lineNumber)" }
            if source == ContentSourceKind.imageOCR.displayLabel { return "OCR" }
            if source == ContentSourceKind.imageSemantic.displayLabel { return "Visual" }
            return timestamp
        }

        public var iconName: String {
            if pageNumber != nil { return "doc.text" }
            if lineNumber != nil { return "text.alignleft" }
            if source == ContentSourceKind.imageOCR.displayLabel { return "text.viewfinder" }
            if source == ContentSourceKind.imageSemantic.displayLabel { return "photo" }
            return "play.fill"
        }

        public var actionLabel: String {
            if pageNumber != nil { return "Open Page" }
            if isVideoMoment { return "Play Scene" }
            return "Open File"
        }
    }

    /// Query-specific. Favorites still refer to the underlying file alone.
    public var moment: Moment?
    public var additionalMoments: [Moment] = []

    public func selecting(_ target: Moment) -> Self {
        var copy = self
        copy.moment = target
        copy.additionalMoments = ([moment].compactMap { $0 } + additionalMoments)
            .filter { $0 != target }
            .sorted { lhs, rhs in
                if lhs.startMS != rhs.startMS { return lhs.startMS < rhs.startMS }
                let lhsPage = lhs.pageNumber ?? -1
                let rhsPage = rhs.pageNumber ?? -1
                if lhsPage != rhsPage { return lhsPage < rhsPage }
                let lhsLine = lhs.lineNumber ?? -1
                let rhsLine = rhs.lineNumber ?? -1
                if lhsLine != rhsLine { return lhsLine < rhsLine }
                return lhs.excerpt < rhs.excerpt
            }
        return copy
    }
    public let id: String
    public let url: URL
    public let name: String
    public let parentPath: String
    /// The enclosing folder's own name, which is what tells two same-named folders apart.
    public let parentName: String
    public let isDirectory: Bool

    public var favoriteKey: String {
        URL(filePath: id, directoryHint: isDirectory ? .isDirectory : .notDirectory).absoluteString
    }

    public init?(favoriteKey: String, homeDirectory: URL) {
        guard favoriteKey.hasPrefix("file:///"), let url = URL(string: favoriteKey),
            url.query == nil, url.fragment == nil
        else { return nil }
        self.init(url: url, isDirectory: url.hasDirectoryPath, homeDirectory: homeDirectory)
    }

    /// `url` is taken as given: index paths are already real, and standardizing one costs a stat.
    public init(url: URL, isDirectory: Bool, homeDirectory: URL) {
        let parent = url.deletingLastPathComponent()
        self.id = url.path
        self.url = url
        self.name = url.lastPathComponent
        self.parentPath = Self.abbreviate(
            parent.path, homePath: homeDirectory.path)
        self.parentName = parent.path == "/" ? "" : parent.lastPathComponent
        self.isDirectory = isDirectory
    }

    private static func abbreviate(_ path: String, homePath: String) -> String {
        if path == homePath { return "~" }
        guard path.hasPrefix(homePath + "/") else { return path }
        return "~" + path.dropFirst(homePath.count)
    }
}
