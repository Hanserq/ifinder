import Foundation

enum EmbeddingModelID: String, Codable, CaseIterable, Identifiable, Sendable {
    case embeddingGemma2 = "embeddinggemma-2-q8_0"
    case embeddingGemma1 = "embeddinggemma-300m-q8_0"

    var id: String { rawValue }

    struct FileSpec: Equatable, Sendable {
        let filename: String
        let url: URL
        let expectedBytes: Int64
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
                        string: "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/main/embeddinggemma-2-Q8_0.gguf"
                    )!,
                    expectedBytes: 309_855_456),
                FileSpec(
                    filename: "mmproj-embeddinggemma-2-Q8_0.gguf",
                    url: URL(
                        string: "https://huggingface.co/ggml-org/embeddinggemma-2-GGUF/resolve/main/mmproj-embeddinggemma-2-Q8_0.gguf"
                    )!,
                    expectedBytes: 554_821_056)
            ]
        case .embeddingGemma1:
            return [
                FileSpec(
                    filename: "embeddinggemma-300M-Q8_0.gguf",
                    url: URL(
                        string: "https://huggingface.co/ggml-org/embeddinggemma-300M-GGUF/resolve/main/embeddinggemma-300M-Q8_0.gguf"
                    )!,
                    expectedBytes: 333_590_944)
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
                return size > 0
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
                    if let existing = try? FileManager.default.attributesOfItem(atPath: finalURL.path)[.size]
                        as? Int64, existing == spec.expectedBytes
                    {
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
                    try Task.checkCancellation()
                    let partURL = targetDir.appending(path: spec.filename + ".part")
                    let fm = FileManager.default
                    if fm.fileExists(atPath: partURL.path) { try? fm.removeItem(at: partURL) }
                    try fm.moveItem(at: tempURL, to: partURL)
                    if fm.fileExists(atPath: finalURL.path) { try? fm.removeItem(at: finalURL) }
                    try fm.moveItem(at: partURL, to: finalURL)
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
            finish(.failure(URLError(.badServerResponse)))
            return
        }
        // Copy before delegate returns because URLSession deletes `location` immediately afterward.
        let staged = FileManager.default.temporaryDirectory
            .appending(path: "ifinder-model-\(UUID().uuidString).download")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            preservedTempURL = staged
            finish(.success(staged))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { session.finishTasksAndInvalidate() }
        guard let error else { return }
        if let preservedTempURL { try? FileManager.default.removeItem(at: preservedTempURL) }
        finish(.failure(error))
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        let callback = completion
        completion = nil
        lock.unlock()
        callback?(result)
    }
}
