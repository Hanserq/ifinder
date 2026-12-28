import CryptoKit
import Darwin
import Foundation

enum EmbeddingModelID: String, Codable, CaseIterable, Identifiable, Sendable {
    case embeddingGemma2 = "embeddinggemma-2-q8_0"
    case embeddingGemma1 = "embeddinggemma-300m-q8_0"

    var id: String { rawValue }

    /// Strict in-memory POSIX identity + metadata stamp captured from the verified descriptor.
    /// Includes `ctime` so same-size tampering (even with a forged `mtime`) invalidates cache hits.
    struct FileStamp: Equatable, Sendable {
        let device: Int32
        let inode: UInt64
        let size: Int64
        let mtimeSeconds: Int64
        let mtimeNanos: Int64
        let ctimeSeconds: Int64
        let ctimeNanos: Int64

        init(stat info: stat) {
            self.device = info.st_dev
            self.inode = info.st_ino
            self.size = info.st_size
            self.mtimeSeconds = Int64(info.st_mtimespec.tv_sec)
            self.mtimeNanos = Int64(info.st_mtimespec.tv_nsec)
            self.ctimeSeconds = Int64(info.st_ctimespec.tv_sec)
            self.ctimeNanos = Int64(info.st_ctimespec.tv_nsec)
        }

        static func read(at url: URL) -> FileStamp? {
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
            return FileStamp(stat: info)
        }
    }

    enum VerificationFailure: Error, Equatable, Sendable {
        case missingFile(String)
        case sizeMismatch(fileName: String, actual: Int64, expected: Int64)
        case checksumMismatch(String)
        case unreadable(String)
    }

    struct VerificationResult: Equatable, Sendable {
        let stamp: FileStamp
        let didHash: Bool
    }

    struct FileSpec: Equatable, Sendable {
        let filename: String
        let url: URL
        let expectedBytes: Int64
        let expectedSHA256: String

        private static let hashBufferBytes = 256 * 1_024
        private static let hexDigits = Array("0123456789abcdef".utf8)

        /// Run off the UI thread. Verify downloaded bytes before replacing a working local copy.
        @concurrent func matches(_ url: URL) async throws -> Bool {
            do {
                _ = try await verify(url, cachedStamp: nil)
                return true
            } catch is VerificationFailure {
                return false
            }
        }

        /// Streaming SHA-256 verification using a single reused 256 KiB buffer and `fstat`
        /// on the opened descriptor (zero TOCTOU between size check and read).
        /// Skips re-hashing ONLY when a warm in-memory `cachedStamp` matches every field.
        @concurrent func verify(
            _ url: URL,
            cachedStamp: FileStamp? = nil
        ) async throws -> VerificationResult {
            try Task.checkCancellation()
            let fd = open(url.path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else {
                let code = errno
                if code == ENOENT || code == ENOTDIR {
                    throw VerificationFailure.missingFile(filename)
                }
                throw VerificationFailure.unreadable(filename)
            }
            defer { close(fd) }

            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
                throw VerificationFailure.unreadable(filename)
            }
            let stamp = FileStamp(stat: info)
            guard stamp.size == expectedBytes else {
                throw VerificationFailure.sizeMismatch(
                    fileName: filename, actual: stamp.size, expected: expectedBytes)
            }
            if let cachedStamp, cachedStamp == stamp {
                return VerificationResult(stamp: stamp, didHash: false)
            }

            let buffer = UnsafeMutableRawPointer.allocate(
                byteCount: Self.hashBufferBytes, alignment: MemoryLayout<UInt64>.alignment)
            defer { buffer.deallocate() }
            var hash = SHA256()
            var totalRead: Int64 = 0
            while true {
                try Task.checkCancellation()
                let count = Darwin.read(fd, buffer, Self.hashBufferBytes)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw VerificationFailure.unreadable(filename)
                }
                if count == 0 { break }
                totalRead &+= Int64(count)
                hash.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: count))
            }
            guard totalRead == expectedBytes else {
                throw VerificationFailure.sizeMismatch(
                    fileName: filename, actual: totalRead, expected: expectedBytes)
            }
            let digest = hash.finalize()
            guard Self.hexString(digest) == expectedSHA256 else {
                throw VerificationFailure.checksumMismatch(filename)
            }
            return VerificationResult(stamp: stamp, didHash: true)
        }

        private static func hexString(_ digest: SHA256Digest) -> String {
            var bytes = [UInt8]()
            bytes.reserveCapacity(64)
            for byte in digest {
                bytes.append(hexDigits[Int(byte >> 4)])
                bytes.append(hexDigits[Int(byte & 0x0F)])
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    var displayName: String {
        switch self {
        case .embeddingGemma2: "EmbeddingGemma 2 (Q8_0)"
        case .embeddingGemma1: "EmbeddingGemma 1 (300M Q8_0)"
        }
    }

    var summary: String {
        switch self {
        case .embeddingGemma2: "Multimodal (text, image, video, audio) · ~865 MB"
        case .embeddingGemma1: "Compact text & code embeddings · ~334 MB"
        }
    }

    var files: [FileSpec] {
        switch self {
        case .embeddingGemma2:
            return [
                FileSpec(
                    filename: "embeddinggemma-2-Q8_0.gguf",
                    url: URL(
                        string: "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/6ea3e3a309d12a4779cfda98b8c19800d2d5da71/embeddinggemma-2-Q8_0.gguf"
                    )!,
                    expectedBytes: 309_855_456,
                    expectedSHA256: "2188ac1deca4b77dffefd603c2776a9d76d9d74ec01841392982ebb840b09135"),
                FileSpec(
                    filename: "mmproj-embeddinggemma-2-Q8_0.gguf",
                    url: URL(
                        string: "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/6ea3e3a309d12a4779cfda98b8c19800d2d5da71/mmproj-embeddinggemma-2-Q8_0.gguf"
                    )!,
                    expectedBytes: 554_821_056,
                    expectedSHA256: "0531309472a6bc6f4b146c3736eee7795ec9db1903c25490d3c937490cef6dd8")
            ]
        case .embeddingGemma1:
            return [
                FileSpec(
                    filename: "embeddinggemma-300M-Q8_0.gguf",
                    url: URL(
                        string: "https://huggingface.co/ggml-org/embeddinggemma-300M-GGUF/resolve/0f741b5a6585bd53aeb15cd1372c56f2a0f65e12/embeddinggemma-300M-Q8_0.gguf"
                    )!,
                    expectedBytes: 333_590_944,
                    expectedSHA256: "b5ce9d77a3fc4b3b39ccb5643c36777911cc4eb46a66962eadfa3f5f60490d63")
            ]
        }
    }

    var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.expectedBytes }
    }
}

/// Manages optional local downloads of open-weight EmbeddingGemma 1 & 2 GGUF checkpoints.
/// Never downloads automatically; runs only when the user clicks Download.
@MainActor
@Observable
final class EmbeddingModelManager {
    enum ModelError: LocalizedError, Equatable {
        case checksumMismatch(String)
        case httpStatus(statusCode: Int, fileName: String)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch(let fileName):
                "Downloaded file \"\(fileName)\" failed SHA-256 integrity verification and was discarded."
            case .httpStatus(let code, let fileName):
                "Server returned HTTP \(code) while downloading \"\(fileName)\"."
            }
        }
    }

    struct Status: Codable, Equatable, Sendable {
        var installed: Set<EmbeddingModelID> = []
        var downloading: EmbeddingModelID?
        var receivedBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var currentFileName: String?
        var llamaServerPath: String?
        var lastError: String?
        var modelsDirectoryPath: String = ""

        var progressFraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
        }
    }

    private(set) var status = Status()
    @ObservationIgnored var onModelsChanged: (() -> Void)?

    @ObservationIgnored private let modelsDirectory: URL
    @ObservationIgnored private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var activeDelegate: ProgressDelegate?
    @ObservationIgnored private var activeSession: URLSession?
    @ObservationIgnored private var generation = 0

    init(
        modelsDirectory: URL = AppPaths.applicationSupport()
            .appending(path: "Models", directoryHint: .isDirectory)
    ) {
        self.modelsDirectory = modelsDirectory
        status.modelsDirectoryPath = modelsDirectory.path
        refresh()
    }

    func folder(for model: EmbeddingModelID) -> URL {
        modelsDirectory.appending(path: model.rawValue, directoryHint: .isDirectory)
    }

    func refresh() {
        var found: Set<EmbeddingModelID> = []
        let fm = FileManager.default
        for model in EmbeddingModelID.allCases {
            let dir = folder(for: model)
            let complete = model.files.allSatisfy { spec in
                let path = dir.appending(path: spec.filename).path
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                    let size = attrs[.size] as? Int64
                else { return false }
                return size == spec.expectedBytes
            }
            if complete { found.insert(model) }
        }
        status.installed = found
        status.llamaServerPath = Self.locateLlamaServer()
    }

    func download(_ model: EmbeddingModelID) {
        guard status.downloading == nil else { return }
        generation &+= 1
        let ticket = generation
        status.downloading = model
        status.receivedBytes = 0
        status.totalBytes = model.totalBytes
        status.currentFileName = model.files.first?.filename
        status.lastError = nil

        downloadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let targetDir = self.folder(for: model)
                try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
                var completedBytes: Int64 = 0
                for spec in model.files {
                    try Task.checkCancellation()
                    await MainActor.run {
                        guard self.generation == ticket else { return }
                        self.status.currentFileName = spec.filename
                    }
                    let finalURL = targetDir.appending(path: spec.filename)
                    if try await spec.matches(finalURL) {
                        completedBytes += spec.expectedBytes
                        let snapshot = completedBytes
                        await MainActor.run {
                            guard self.generation == ticket else { return }
                            self.status.receivedBytes = snapshot
                        }
                        continue
                    }

                    let baseBytes = completedBytes
                    let tempURL = try await self.downloadFile(
                        from: spec.url,
                        expectedBytes: spec.expectedBytes
                    ) { [weak self] fileWritten in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == ticket else { return }
                            self.status.receivedBytes = baseBytes + fileWritten
                        }
                    }
                    let fm = FileManager.default
                    defer { try? fm.removeItem(at: tempURL) }
                    guard try await spec.matches(tempURL) else {
                        throw ModelError.checksumMismatch(spec.filename)
                    }
                    try Task.checkCancellation()
                    guard self.generation == ticket else { throw CancellationError() }
                    if fm.fileExists(atPath: finalURL.path) {
                        _ = try fm.replaceItemAt(finalURL, withItemAt: tempURL)
                    } else {
                        try fm.moveItem(at: tempURL, to: finalURL)
                    }
                    completedBytes += spec.expectedBytes
                }

                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.downloading = nil
                    self.status.currentFileName = nil
                    self.status.receivedBytes = model.totalBytes
                    self.status.lastError = nil
                    self.downloadTask = nil
                    self.refresh()
                    self.onModelsChanged?()
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.downloading = nil
                    self.status.currentFileName = nil
                    self.status.receivedBytes = 0
                    self.status.totalBytes = 0
                    self.downloadTask = nil
                }
            } catch {
                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.downloading = nil
                    self.status.currentFileName = nil
                    self.status.receivedBytes = 0
                    self.status.totalBytes = 0
                    self.status.lastError = "Download failed: \(error.localizedDescription)"
                    self.downloadTask = nil
                    self.refresh()
                }
            }
        }
    }

    func cancelDownload() {
        generation &+= 1
        downloadTask?.cancel()
        downloadTask = nil
        activeSession?.invalidateAndCancel()
        activeSession = nil
        activeDelegate = nil
        status.downloading = nil
        status.currentFileName = nil
        status.receivedBytes = 0
        status.totalBytes = 0
    }

    func remove(_ model: EmbeddingModelID) {
        if status.downloading == model { cancelDownload() }
        try? FileManager.default.removeItem(at: folder(for: model))
        status.lastError = nil
        refresh()
        onModelsChanged?()
    }

    /// Queries a locally running `llama-server --embeddings` endpoint (loopback only).
    nonisolated static func embedViaLoopbackServer(
        text: String,
        port: Int = 8080
    ) async -> [Float]? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/embeddings") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONSerialization.data(withJSONObject: ["input": text]) else { return nil }
        request.httpBody = body
        guard let (data, response) = try? await URLSession.shared.data(for: request),
            (response as? HTTPURLResponse)?.statusCode == 200,
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let items = json["data"] as? [[String: Any]],
            let vector = items.first?["embedding"] as? [Double],
            !vector.isEmpty
        else { return nil }
        return vector.map(Float.init)
    }

    private func downloadFile(
        from url: URL,
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = ProgressDelegate(
                    expectedBytes: expectedBytes,
                    onProgress: onProgress,
                    completion: { result in
                        continuation.resume(with: result)
                    })
                let config = URLSessionConfiguration.default
                config.timeoutIntervalForRequest = 60
                config.timeoutIntervalForResource = 3_600
                let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
                self.activeDelegate = delegate
                self.activeSession = session
                var request = URLRequest(url: url)
                request.setValue("iFinder/0.2", forHTTPHeaderField: "User-Agent")
                session.downloadTask(with: request).resume()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.activeSession?.invalidateAndCancel()
            }
        }
    }

    private nonisolated static func locateLlamaServer() -> String? {
        let candidates = [
            "/opt/homebrew/bin/llama-server",
            "/usr/local/bin/llama-server",
            "/usr/bin/llama-server"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
}

private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Int64) -> Void
    private var completion: ((Result<URL, Error>) -> Void)?
    private var lastReport = Date.distantPast
    private let lock = NSLock()
    private var preservedTempURL: URL?

    init(
        expectedBytes: Int64,
        onProgress: @escaping @Sendable (Int64) -> Void,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        self.completion = completion
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        lock.lock()
        let shouldReport = now.timeIntervalSince(lastReport) >= 0.2
            || totalBytesWritten >= max(totalBytesExpectedToWrite, expectedBytes)
        if shouldReport { lastReport = now }
        lock.unlock()
        if shouldReport { onProgress(totalBytesWritten) }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let fileName = downloadTask.originalRequest?.url?.lastPathComponent ?? "model file"
            _ = finish(.failure(EmbeddingModelManager.ModelError.httpStatus(
                statusCode: http.statusCode, fileName: fileName)))
            return
        }
        // Move before delegate returns because URLSession deletes `location` immediately afterward.
        let staged = FileManager.default.temporaryDirectory
            .appending(path: "ifinder-model-\(UUID().uuidString).download")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            lock.lock()
            preservedTempURL = staged
            lock.unlock()
            if !finish(.success(staged)) {
                try? FileManager.default.removeItem(at: staged)
            }
        } catch {
            _ = finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        guard let error else { return }
        if finish(.failure(error)) {
            lock.lock()
            let staged = preservedTempURL
            preservedTempURL = nil
            lock.unlock()
            if let staged { try? FileManager.default.removeItem(at: staged) }
        }
    }

    @discardableResult
    private func finish(_ result: Result<URL, Error>) -> Bool {
        lock.lock()
        let callback = completion
        completion = nil
        if case .success = result { preservedTempURL = nil }
        lock.unlock()
        callback?(result)
        return callback != nil
    }
}
