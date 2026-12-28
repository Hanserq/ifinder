import Darwin
import Foundation

public enum ContentSourceKind: String, Codable, Sendable, Equatable {
    case text
    case code
    case pdfPage = "pdf_page"
    case imageOCR = "image_ocr"
    case imageSemantic = "image_semantic"
    case videoOCR = "video_ocr"
    case videoLabel = "video_label"
    case videoSemantic = "video_semantic"
    case transcript

    public var displayLabel: String {
        switch self {
        case .text: "Text"
        case .code: "Code"
        case .pdfPage: "PDF"
        case .imageOCR: "Image text"
        case .imageSemantic: "Image match"
        case .videoOCR: "Scene text"
        case .videoLabel: "Scene label"
        case .videoSemantic: "Visual match"
        case .transcript: "Transcript"
        }
    }
}

public struct ContentMatchLocation: Codable, Sendable, Equatable {
    public let pageNumber: Int?
    public let lineNumber: Int?
    public let byteOffset: Int64?
    public let byteLength: Int64?
    public let startMS: Int64?
    public let endMS: Int64?
    public let sampleMS: Int64?

    public init(
        pageNumber: Int? = nil,
        lineNumber: Int? = nil,
        byteOffset: Int64? = nil,
        byteLength: Int64? = nil,
        startMS: Int64? = nil,
        endMS: Int64? = nil,
        sampleMS: Int64? = nil
    ) {
        self.pageNumber = pageNumber
        self.lineNumber = lineNumber
        self.byteOffset = byteOffset
        self.byteLength = byteLength
        self.startMS = startMS
        self.endMS = endMS
        self.sampleMS = sampleMS
    }

    public var preferredVideoMS: Int64? { sampleMS ?? startMS }
}

public struct ContentFileIdentity: Codable, Sendable, Equatable {
    public let device: Int32
    public let inode: UInt64
    public let byteSize: Int64
    public let mtimeSeconds: Int64
    public let mtimeNanos: Int64

    public init(
        device: Int32, inode: UInt64, byteSize: Int64, mtimeSeconds: Int64, mtimeNanos: Int64
    ) {
        self.device = device
        self.inode = inode
        self.byteSize = byteSize
        self.mtimeSeconds = mtimeSeconds
        self.mtimeNanos = mtimeNanos
    }

    /// Never hydrates dataless cloud files and rejects symlinks, non-regular files, and non-canonical paths.
    public static func read(at url: URL) -> Self? {
        guard url.isFileURL, url.host == nil || url.host?.isEmpty == true else { return nil }
        return withoutMaterializing {
            var info = stat()
            guard lstat(url.path, &info) == 0,
                info.st_mode & S_IFMT == S_IFREG,
                info.st_flags & UInt32(SF_DATALESS) == 0,
                (try? url.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath) == url.path
            else { return nil }
            return Self(
                device: info.st_dev,
                inode: info.st_ino,
                byteSize: info.st_size,
                mtimeSeconds: Int64(info.st_mtimespec.tv_sec),
                mtimeNanos: Int64(info.st_mtimespec.tv_nsec))
        }
    }

    public static func withoutMaterializing<T>(_ body: () -> T) -> T {
        let type = IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES
        let previous = getiopolicy_np(type, IOPOL_SCOPE_THREAD)
        setiopolicy_np(type, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        defer { if previous >= 0 { setiopolicy_np(type, IOPOL_SCOPE_THREAD, previous) } }
        return body()
    }
}

public enum ContentItemState: String, Codable, Sendable, Equatable {
    case pending
    case indexed
    case skipped
    case failed
}

public enum ContentSkipReason: String, Codable, Sendable, Equatable {
    case outOfScope = "out_of_scope"
    case excluded
    case hidden
    case symlink
    case dataless
    case nonRegular = "non_regular"
    case package
    case tooLarge = "too_large"
    case unsupportedType = "unsupported_type"
    case binary
    case empty
    case protectedMedia = "protected_media"
    case vault
    case indexStorage = "index_storage"
    case unreadable
}

public struct ContentChunk: Codable, Sendable, Equatable {
    public let sourceKind: ContentSourceKind
    public let text: String
    public let excerpt: String
    public let location: ContentMatchLocation

    public init(
        sourceKind: ContentSourceKind,
        text: String,
        excerpt: String? = nil,
        location: ContentMatchLocation = ContentMatchLocation()
    ) {
        self.sourceKind = sourceKind
        self.text = text
        self.excerpt = excerpt ?? Self.makeExcerpt(from: text)
        self.location = location
    }

    public static func makeExcerpt(from text: String, maxLength: Int = 160) -> String {
        guard maxLength > 0 else { return "" }
        let targetPrefix = max(1, maxLength - 1)
        var result = ""
        result.reserveCapacity(min(text.utf8.count, maxLength + 4))
        var emitted = 0
        var prefixEndIndex = result.endIndex
        var pendingSpace = false
        var sawContent = false

        for ch in text {
            if ch.isWhitespace {
                if sawContent { pendingSpace = true }
                continue
            }
            if pendingSpace {
                if emitted >= maxLength {
                    return String(result[..<prefixEndIndex]) + "…"
                }
                result.append(" ")
                emitted += 1
                if emitted == targetPrefix { prefixEndIndex = result.endIndex }
                pendingSpace = false
            }
            if emitted >= maxLength {
                return String(result[..<prefixEndIndex]) + "…"
            }
            result.append(ch)
            emitted += 1
            if emitted == targetPrefix { prefixEndIndex = result.endIndex }
            sawContent = true
        }
        return result
    }
}

public struct ContentEmbeddingRecord: Codable, Sendable, Equatable {
    public let sourceKind: ContentSourceKind
    public let modelRevision: String
    public let preprocessingVersion: Int
    public let vector: [Float]
    public let location: ContentMatchLocation
    public let excerpt: String?

    public init(
        sourceKind: ContentSourceKind,
        modelRevision: String,
        preprocessingVersion: Int,
        vector: [Float],
        location: ContentMatchLocation = ContentMatchLocation(),
        excerpt: String? = nil
    ) {
        self.sourceKind = sourceKind
        self.modelRevision = modelRevision
        self.preprocessingVersion = preprocessingVersion
        self.vector = vector
        self.location = location
        self.excerpt = excerpt
    }
}

/// Local-only hook. The app owns inference and the file index owns validation and persistence.
public struct ContentEmbeddingProvider: Sendable {
    public let modelRevision: String
    public let preprocessingVersion: Int
    let generate: @Sendable (URL, [ContentChunk]) async throws -> [ContentEmbeddingRecord]

    public init(
        modelRevision: String,
        preprocessingVersion: Int,
        generate: @escaping @Sendable (URL, [ContentChunk]) async throws -> [ContentEmbeddingRecord]
    ) {
        self.modelRevision = modelRevision
        self.preprocessingVersion = preprocessingVersion
        self.generate = generate
    }
}

public struct ContentSearchHit: Codable, Sendable, Equatable {
    public let filePath: String
    public let fileName: String
    public let sourceKind: ContentSourceKind
    public let excerpt: String
    public let score: Double
    public let location: ContentMatchLocation
    public let identity: ContentFileIdentity

    public init(
        filePath: String,
        fileName: String,
        sourceKind: ContentSourceKind,
        excerpt: String,
        score: Double,
        location: ContentMatchLocation,
        identity: ContentFileIdentity
    ) {
        self.filePath = filePath
        self.fileName = fileName
        self.sourceKind = sourceKind
        self.excerpt = excerpt
        self.score = score
        self.location = location
        self.identity = identity
    }
}

public struct ContentIndexStats: Codable, Sendable, Equatable {
    public let indexedCount: Int
    public let pendingCount: Int
    public let skippedCount: Int
    public let failedCount: Int
    public let chunkCount: Int
    public let vectorCount: Int
    public let databaseBytes: Int64
    public let folderBytes: [String: Int64]
    public let skipReasons: [ContentSkipReason: Int]

    public init(
        indexedCount: Int = 0,
        pendingCount: Int = 0,
        skippedCount: Int = 0,
        failedCount: Int = 0,
        chunkCount: Int = 0,
        vectorCount: Int = 0,
        databaseBytes: Int64 = 0,
        folderBytes: [String: Int64] = [:],
        skipReasons: [ContentSkipReason: Int] = [:]
    ) {
        self.indexedCount = indexedCount
        self.pendingCount = pendingCount
        self.skippedCount = skippedCount
        self.failedCount = failedCount
        self.chunkCount = chunkCount
        self.vectorCount = vectorCount
        self.databaseBytes = databaseBytes
        self.folderBytes = folderBytes
        self.skipReasons = skipReasons
    }
}

public enum ContentIndexError: Error, Sendable, Equatable {
    case openFailed(String)
    case sqlFailed(String)
    case invalidVector
}
