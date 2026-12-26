import Foundation

enum NSFWModelID: String, Codable, CaseIterable, Identifiable, Sendable {
    case nudenet320n = "nudenet-320n"
    case nudenet640m = "nudenet-640m"
    case falconsaiNSFW = "falconsai-nsfw"
    case marqoNSFW384 = "marqo-nsfw-384"

    var id: String { rawValue }

    enum Kind: String, Codable, Sendable {
        case bodyPartDetector
        case wholeImageClassifier
    }

    struct FileSpec: Equatable, Sendable {
        let filename: String
        let url: URL
        let expectedBytes: Int64
    }

    var displayName: String {
        switch self {
        case .nudenet320n: "NudeNet 320n (ONNX)"
        case .nudenet640m: "NudeNet 640m (ONNX)"
        case .falconsaiNSFW: "Falconsai NSFW ViT (ONNX INT8)"
        case .marqoNSFW384: "Marqo NSFW 384 (Safetensors)"
        }
    }

    var summary: String {
        switch self {
        case .nudenet320n: "Fast exposed body-part detector · ~12 MB"
        case .nudenet640m: "Higher-accuracy exposed body-part detector · ~104 MB"
        case .falconsaiNSFW: "Whole-image explicit vs normal classifier · ~83 MB"
        case .marqoNSFW384: "Compact modern classifier (real/art/AI) · ~22 MB"
        }
    }

    var kind: Kind {
        switch self {
        case .nudenet320n, .nudenet640m: .bodyPartDetector
        case .falconsaiNSFW, .marqoNSFW384: .wholeImageClassifier
        }
    }

    var files: [FileSpec] {
        switch self {
        case .nudenet320n:
            return [
                FileSpec(
                    filename: "320n.onnx",
                    url: URL(string: "https://huggingface.co/zhangsongbo365/nudenet_onnx/resolve/main/320n.onnx")!,
                    expectedBytes: 12_100_000)
            ]
        case .nudenet640m:
            return [
                FileSpec(
                    filename: "640m.onnx",
                    url: URL(string: "https://huggingface.co/zhangsongbo365/nudenet_onnx/resolve/main/640m.onnx")!,
                    expectedBytes: 104_000_000)
            ]
        case .falconsaiNSFW:
            return [
                FileSpec(
                    filename: "model_quantized.onnx",
                    url: URL(
                        string: "https://huggingface.co/onnx-community/nsfw_image_detection-ONNX/resolve/main/onnx/model_quantized.onnx"
                    )!,
                    expectedBytes: 83_300_000)
            ]
        case .marqoNSFW384:
            return [
                FileSpec(
                    filename: "model.safetensors",
                    url: URL(
                        string: "https://huggingface.co/Marqo/nsfw-image-detection-384/resolve/main/model.safetensors"
                    )!,
                    expectedBytes: 22_400_000)
            ]
        }
    }

    var totalBytes: Int64 {
        files.reduce(0) { $0 + $1.expectedBytes }
    }
}

/// Manages optional local downloads of open-weight NSFW classifiers (`NudeNet 320n`, `NudeNet 640m`,
/// `Falconsai`, `Marqo 384`). Never downloads automatically; runs only when the user clicks Download.
@MainActor
@Observable
final class NSFWModelManager {
    struct Status: Codable, Equatable, Sendable {
        var installed: Set<NSFWModelID> = []
        var coreMLReady: Set<NSFWModelID> = []
        var onnxReady: Set<NSFWModelID> = []
        var downloading: NSFWModelID?
        var receivedBytes: Int64 = 0
        var totalBytes: Int64 = 0
        var currentFileName: String?
        var lastError: String?
        var modelsDirectoryPath = ""

        var progressFraction: Double {
            guard totalBytes > 0 else { return 0 }
            return min(1, max(0, Double(receivedBytes) / Double(totalBytes)))
        }
    }

    private(set) var status = Status()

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

    func folder(for model: NSFWModelID) -> URL {
        modelsDirectory.appending(path: model.rawValue, directoryHint: .isDirectory)
    }

    func coreMLModelURL(for model: NSFWModelID) -> URL? {
        let dir = folder(for: model)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        return entries.first { ["mlmodelc", "mlpackage"].contains($0.pathExtension.lowercased()) }
    }

    func onnxFileURL(for model: NSFWModelID) -> URL? {
        let dir = folder(for: model)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return nil
        }
        return entries.first { $0.pathExtension.lowercased() == "onnx" }
    }

    func onnxPythonURL() -> URL? {
        let candidate = modelsDirectory
            .appending(path: ".nsfw-venv", directoryHint: .isDirectory)
            .appending(path: "bin/python", directoryHint: .notDirectory)
        return FileManager.default.isExecutableFile(atPath: candidate.path) ? candidate : nil
    }

    func onnxScorerScriptURL() -> URL? {
        if let bundled = Bundle.main.url(forResource: "score_nsfw_onnx", withExtension: "py") {
            return bundled
        }
        let local = modelsDirectory.appending(path: "score_nsfw_onnx.py", directoryHint: .notDirectory)
        if FileManager.default.isReadableFile(atPath: local.path) { return local }
        return nil
    }

    func refresh() {
        var found: Set<NSFWModelID> = []
        var compiled: Set<NSFWModelID> = []
        var onnxRunnable: Set<NSFWModelID> = []
        let fm = FileManager.default
        let hasONNXRuntime = onnxPythonURL() != nil && onnxScorerScriptURL() != nil
        for model in NSFWModelID.allCases {
            let dir = folder(for: model)
            let hasCoreML = coreMLModelURL(for: model) != nil
            if hasCoreML {
                compiled.insert(model)
                found.insert(model)
                continue
            }
            let hasONNX = onnxFileURL(for: model) != nil
            let complete = model.files.allSatisfy { spec in
                let path = dir.appending(path: spec.filename).path
                guard let attrs = try? fm.attributesOfItem(atPath: path),
                    let size = attrs[.size] as? Int64
                else { return false }
                return size > 0
            }
            if complete || hasONNX {
                found.insert(model)
            }
            if hasONNX && hasONNXRuntime {
                onnxRunnable.insert(model)
            }
        }
        status.installed = found
        status.coreMLReady = compiled
        status.onnxReady = onnxRunnable
    }

    func download(_ model: NSFWModelID) {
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
                    let baseBytes = completedBytes
                    let tempURL = try await self.downloadFile(from: spec.url) { [weak self] written in
                        Task { @MainActor [weak self] in
                            guard let self, self.generation == ticket else { return }
                            self.status.receivedBytes = baseBytes + written
                        }
                    }
                    try Task.checkCancellation()
                    let partURL = targetDir.appending(path: spec.filename + ".part")
                    let fm = FileManager.default
                    if fm.fileExists(atPath: partURL.path) { try? fm.removeItem(at: partURL) }
                    try fm.moveItem(at: tempURL, to: partURL)
                    if fm.fileExists(atPath: finalURL.path) { try? fm.removeItem(at: finalURL) }
                    try fm.moveItem(at: partURL, to: finalURL)
                    let finalSize = ((try? fm.attributesOfItem(atPath: finalURL.path)[.size]) as? Int64)
                        ?? spec.expectedBytes
                    completedBytes += finalSize
                }
                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.downloading = nil
                    self.status.currentFileName = nil
                    self.status.receivedBytes = max(completedBytes, model.totalBytes)
                    self.status.totalBytes = max(completedBytes, model.totalBytes)
                    self.status.lastError = nil
                    self.downloadTask = nil
                    self.refresh()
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

    func remove(_ model: NSFWModelID) {
        if status.downloading == model { cancelDownload() }
        try? FileManager.default.removeItem(at: folder(for: model))
        status.lastError = nil
        refresh()
    }

    private func downloadFile(
        from url: URL,
        onProgress: @escaping @Sendable (Int64) -> Void
    ) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            let delegate = ProgressDelegate(onProgress: onProgress, continuation: continuation)
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            self.activeDelegate = delegate
            self.activeSession = session
            let task = session.downloadTask(with: url)
            task.resume()
        }
    }
}

private final class ProgressDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<URL, Error>?
    private let lock = NSLock()

    init(
        onProgress: @escaping @Sendable (Int64) -> Void,
        continuation: CheckedContinuation<URL, Error>
    ) {
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        onProgress(totalBytesWritten)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let fm = FileManager.default
        let stableTemp = fm.temporaryDirectory.appending(path: "ifinder-nsfw-\(UUID().uuidString)")
        do {
            if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw URLError(.badServerResponse)
            }
            try fm.moveItem(at: location, to: stableTemp)
            finish(with: .success(stableTemp))
        } catch {
            finish(with: .failure(error))
        }
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        finish(with: .failure(error))
        session.finishTasksAndInvalidate()
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(with: result)
    }
}
