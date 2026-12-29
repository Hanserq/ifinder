import AVFoundation
import AppKit
import CoreML
import Darwin
import Foundation
import FileIndexing
import ImageIO
import Vision

enum NSFWScanEngine: String, Codable, CaseIterable, Identifiable, Sendable {
    case embeddingGemma2
    case nudenet320n
    case nudenet640m
    case falconsaiNSFW
    case marqoNSFW384

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .embeddingGemma2: "EmbeddingGemma 2 Zero-Shot"
        case .nudenet320n: "NudeNet 320n"
        case .nudenet640m: "NudeNet 640m"
        case .falconsaiNSFW: "Falconsai NSFW ViT"
        case .marqoNSFW384: "Marqo NSFW 384"
        }
    }

    var nsfwModelID: NSFWModelID? {
        switch self {
        case .embeddingGemma2: nil
        case .nudenet320n: .nudenet320n
        case .nudenet640m: .nudenet640m
        case .falconsaiNSFW: .falconsaiNSFW
        case .marqoNSFW384: .marqoNSFW384
        }
    }
}

/// Scans a user-chosen folder for sexual, nude, explicit, or intimate photos & short videos
/// completely locally. Never auto-moves files: emits ranked review candidates for approval.
@MainActor
@Observable
final class NSFWContentScanner {
    struct Candidate: Codable, Equatable, Identifiable, Sendable {
        var id: String { path }
        let path: String
        let fileName: String
        let isVideo: Bool
        let byteSize: Int64
        let score: Double
        let category: String
        let timestampMS: Int64?
        let identity: ContentFileIdentity

        var isCurrent: Bool {
            ContentFileIdentity.read(at: URL(filePath: path, directoryHint: .notDirectory)) == identity
        }
    }

    struct Status: Codable, Equatable, Sendable {
        var scanID: UUID?
        var isScanning = false
        var scannedCount = 0
        var totalCount = 0
        var currentFileName: String?
        var activeEngine: NSFWScanEngine = .embeddingGemma2
        var targetFolderPath = ""
        var candidates: [Candidate] = []
        var lastError: String?
    }

    struct PromptProfile: Sendable {
        let positive: [(label: String, prompt: String)]
        let safeAnchors: [String]

        static let defaultSensitive = PromptProfile(
            positive: [
                ("Explicit", "explicit pornography, adult sex video, sexual intercourse"),
                ("Nudity", "naked person, full nudity, exposed breasts or genitals"),
                ("Kissing / Intimate", "passionate kissing, making out, sexual foreplay, intimate bed scene")
            ],
            safeAnchors: [
                "ordinary everyday clothed portrait, family photo, office meeting, smiling face",
                "outdoor landscape, street, car, building, nature, food, pet",
                "screenshot of text, document, code editor, website, app interface"
            ])
    }

    private(set) var status = Status()

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private let gemmaEngine: EmbeddingGemmaEngine
    @ObservationIgnored private let nsfwModels: NSFWModelManager
    @ObservationIgnored private let embeddingModelPathProvider: () -> String

    nonisolated private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "tiff", "tif", "bmp"
    ]
    nonisolated private static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "webm", "mkv", "ts", "avi"
    ]

    init(
        gemmaEngine: EmbeddingGemmaEngine,
        nsfwModels: NSFWModelManager,
        embeddingModelPathProvider: @escaping () -> String = { "" }
    ) {
        self.gemmaEngine = gemmaEngine
        self.nsfwModels = nsfwModels
        self.embeddingModelPathProvider = embeddingModelPathProvider
    }

    func cancel() {
        generation &+= 1
        scanTask?.cancel()
        scanTask = nil
        status.isScanning = false
        status.currentFileName = nil
    }

    func clearResults() {
        cancel()
        status = Status()
    }

    func removeCandidates(paths: Set<String>) {
        status.candidates.removeAll { paths.contains($0.path) }
    }

    func startScan(
        folder: URL,
        engine: NSFWScanEngine,
        sensitivity: Double = 0.50
    ) {
        cancel()
        generation &+= 1
        let ticket = generation
        status.scanID = UUID()
        status.activeEngine = engine
        status.targetFolderPath = folder.path
        status.candidates = []
        status.scannedCount = 0
        status.totalCount = 0
        status.lastError = nil
        status.isScanning = true

        // Higher sensitivity lowers the required threshold (0.20 = loose, 0.80 = strict).
        let clampedSensitivity = min(0.95, max(0.05, sensitivity))
        let threshold = engine == .embeddingGemma2
            ? max(0.02, (1.0 - clampedSensitivity) * 0.14)
            : max(0.15, 1.0 - clampedSensitivity * 0.80)

        scanTask = Task { [weak self] in
            guard let self else { return }
            let discovery = Task.detached(priority: .utility) {
                Self.discoverMedia(in: folder)
            }
            let mediaFiles = await withTaskCancellationHandler {
                await discovery.value
            } onCancel: {
                discovery.cancel()
            }
            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.generation == ticket else { return }
                self.status.totalCount = mediaFiles.count
            }
            guard !mediaFiles.isEmpty else {
                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.isScanning = false
                    self.status.lastError = "No supported photos or videos found in that folder."
                }
                return
            }

            do {
                switch engine {
                case .embeddingGemma2:
                    try await self.runGemmaScan(
                        mediaFiles: mediaFiles, threshold: threshold, ticket: ticket)
                case .nudenet320n, .nudenet640m, .falconsaiNSFW, .marqoNSFW384:
                    guard let modelID = engine.nsfwModelID else { return }
                    try await self.runDedicatedModelScan(
                        modelID: modelID, mediaFiles: mediaFiles, threshold: threshold, ticket: ticket)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard self.generation == ticket else { return }
                    self.status.lastError = error.localizedDescription
                }
            }

            await MainActor.run {
                guard self.generation == ticket else { return }
                self.status.isScanning = false
                self.status.currentFileName = nil
                self.scanTask = nil
            }
        }
    }

    // MARK: - EmbeddingGemma 2 Zero-Shot Backend (works immediately with existing ~865 MB weights)

    private func runGemmaScan(
        mediaFiles: [MediaFile],
        threshold: Double,
        ticket: UInt64
    ) async throws {
        guard let weights = EmbeddingGemmaEngine.resolveWeights(
            customFolder: embeddingModelPathProvider())
        else {
            throw ScanFailure.missingEmbeddingGemma
        }
        await MainActor.run {
            guard self.generation == ticket else { return }
            self.status.currentFileName = "Loading EmbeddingGemma 2 (Metal GPU)…"
        }
        _ = try await gemmaEngine.ensureLoaded(weights: weights, mode: .multimodal)

        let profile = PromptProfile.defaultSensitive
        var positiveVectors: [(String, [Float])] = []
        for (label, prompt) in profile.positive {
            let vec = try await gemmaEngine.embedQuery(prompt, weights: weights)
            positiveVectors.append((label, vec))
        }
        var safeVectors: [[Float]] = []
        for anchor in profile.safeAnchors {
            safeVectors.append(try await gemmaEngine.embedQuery(anchor, weights: weights))
        }

        var scanned = 0
        for item in mediaFiles {
            try Task.checkCancellation()
            try await waitIfThrottled(ticket: ticket, restoring: item.url.lastPathComponent)
            await MainActor.run {
                guard self.generation == ticket else { return }
                self.status.currentFileName = item.url.lastPathComponent
            }

            let best = try await scoreMediaWithGemma(
                item: item,
                weights: weights,
                positiveVectors: positiveVectors,
                safeVectors: safeVectors,
                ticket: ticket)

            scanned += 1
            let currentScanned = scanned
            await MainActor.run {
                guard self.generation == ticket else { return }
                self.status.scannedCount = currentScanned
                if let best, best.margin >= threshold {
                    let displayConfidence = min(0.99, max(0.05, 0.5 + best.margin * 4.0))
                    let candidate = Candidate(
                        path: item.url.path,
                        fileName: item.url.lastPathComponent,
                        isVideo: item.isVideo,
                        byteSize: item.byteSize,
                        score: displayConfidence,
                        category: best.label,
                        timestampMS: best.timestampMS,
                        identity: item.identity)
                    self.status.candidates.append(candidate)
                    self.status.candidates.sort { $0.score > $1.score }
                }
            }
            await Task.yield()
        }
    }

    private func scoreMediaWithGemma(
        item: MediaFile,
        weights: EmbeddingGemmaEngine.WeightPair,
        positiveVectors: [(String, [Float])],
        safeVectors: [[Float]],
        ticket: UInt64
    ) async throws -> (label: String, margin: Double, timestampMS: Int64?)? {
        let frames = FrameReader(item: item, maxDimension: 512)
        var best: (label: String, margin: Double, timestampMS: Int64?)?
        while let (image, timestampMS) = await frames.next() {
            try Task.checkCancellation()
            try await waitIfThrottled(ticket: ticket, restoring: item.url.lastPathComponent)
            guard let vec = try? await gemmaEngine.embedImage(image, weights: weights), !vec.isEmpty else {
                continue
            }
            var maxPos = -Double.infinity
            var maxLabel = "Sensitive"
            for (label, pVec) in positiveVectors {
                let s = Self.cosine(vec, pVec)
                if s > maxPos {
                    maxPos = s
                    maxLabel = label
                }
            }
            let maxSafe = safeVectors.map { Self.cosine(vec, $0) }.max() ?? 0
            let margin = maxPos - maxSafe
            if best == nil || margin > best!.margin {
                best = (maxLabel, margin, timestampMS)
            }
        }
        return best
    }

    // MARK: - Dedicated NSFW Model Backend (Core ML native or local onnxruntime helper)

    private func runDedicatedModelScan(
        modelID: NSFWModelID,
        mediaFiles: [MediaFile],
        threshold: Double,
        ticket: UInt64
    ) async throws {
        if let coreMLURL = nsfwModels.coreMLModelURL(for: modelID) {
            try await runCoreMLScan(
                modelURL: coreMLURL, modelID: modelID, mediaFiles: mediaFiles,
                threshold: threshold, ticket: ticket)
            return
        }
        if let onnxURL = nsfwModels.onnxFileURL(for: modelID),
            let pythonURL = nsfwModels.onnxPythonURL(),
            let scriptURL = nsfwModels.onnxScorerScriptURL()
        {
            try await runONNXScan(
                modelID: modelID,
                onnxURL: onnxURL,
                pythonURL: pythonURL,
                scriptURL: scriptURL,
                mediaFiles: mediaFiles,
                threshold: threshold,
                ticket: ticket)
            return
        }
        guard nsfwModels.status.installed.contains(modelID) else {
            throw ScanFailure.modelNotDownloaded(modelID.displayName)
        }
        throw ScanFailure.needsCoreMLConversion(
            modelName: modelID.displayName,
            folderPath: nsfwModels.folder(for: modelID).path)
    }

    private func runONNXScan(
        modelID: NSFWModelID,
        onnxURL: URL,
        pythonURL: URL,
        scriptURL: URL,
        mediaFiles: [MediaFile],
        threshold: Double,
        ticket: UInt64
    ) async throws {
        await MainActor.run {
            guard self.generation == ticket else { return }
            self.status.currentFileName = "Loading \(modelID.displayName) (Core ML EP)…"
        }
        let modelRawID = modelID.rawValue
        let stream = AsyncThrowingStream<(Int, String, Candidate?), Error> { continuation in
            let session = ONNXSession(
                pythonURL: pythonURL,
                scriptURL: scriptURL,
                modelRawID: modelRawID,
                onnxURL: onnxURL)
            let worker = Task.detached(priority: .utility) {
                let reader = LineReader(
                    handle: session.stdoutPipe.fileHandleForReading,
                    cancelFD: session.readCancelFD)
                let tempDir = FileManager.default.temporaryDirectory
                    .appending(path: "ifinder-scan-\(UUID().uuidString)", directoryHint: .isDirectory)
                try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                defer {
                    session.reap()
                    try? FileManager.default.removeItem(at: tempDir)
                }

                do {
                    guard try session.launch() else { throw CancellationError() }
                    guard let readyLine = reader.readLine(timeout: 60),
                        let readyData = readyLine.data(using: .utf8),
                        let readyJSON = try? JSONSerialization.jsonObject(with: readyData) as? [String: Any],
                        (readyJSON["ok"] as? Bool) == true
                    else {
                        if Task.isCancelled || session.isCancelled { throw CancellationError() }
                        let msg = "ONNX scorer failed to start for \(modelRawID)."
                        throw ScanFailure.runtimeError(msg)
                    }

                    for (idx, item) in mediaFiles.enumerated() {
                        try Task.checkCancellation()
                        try await Self.waitIfThrottled(restoring: item.url.lastPathComponent) { message in
                            continuation.yield((idx, message, nil))
                        }
                        continuation.yield((idx, item.url.lastPathComponent, nil))
                        guard ContentFileIdentity.read(at: item.url) == item.identity else {
                            continuation.yield((idx + 1, item.url.lastPathComponent, nil))
                            continue
                        }

                        var top: (label: String, score: Double, ts: Int64?)?
                        if item.isVideo {
                            let frames = FrameReader(item: item, maxDimension: 640)
                            while let (cgImage, ts) = await frames.next() {
                                try Task.checkCancellation()
                                try await Self.waitIfThrottled(restoring: item.url.lastPathComponent) { message in
                                    continuation.yield((idx, message, nil))
                                }
                                let frameURL = tempDir.appending(path: "f-\(UUID().uuidString).jpg")
                                defer { try? FileManager.default.removeItem(at: frameURL) }
                                guard Self.writeJPEG(cgImage, to: frameURL) else { continue }
                                switch Self.scoreViaONNX(
                                    imagePath: frameURL.path,
                                    stdin: session.stdinPipe.fileHandleForWriting,
                                    reader: reader)
                                {
                                case .scored(let label, let score):
                                    if top == nil || score > top!.score {
                                        top = (label, score, ts)
                                    }
                                case .skipped:
                                    continue
                                case .transportFailed:
                                    if Task.isCancelled || session.isCancelled { throw CancellationError() }
                                    throw ScanFailure.runtimeError("ONNX scorer stopped responding for \(modelRawID).")
                                }
                            }
                        } else {
                            let directExt = item.url.pathExtension.lowercased()
                            let targetPath: String
                            var cleanupURL: URL?
                            if ["jpg", "jpeg", "png", "webp", "bmp", "tiff", "tif"].contains(directExt) {
                                targetPath = item.url.path
                            } else if let source = CGImageSourceCreateWithURL(item.url as CFURL, nil),
                                let cg = CGImageSourceCreateThumbnailAtIndex(
                                    source, 0,
                                    [
                                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 640
                                    ] as CFDictionary)
                            {
                                let tempImg = tempDir.appending(path: "i-\(UUID().uuidString).jpg")
                                cleanupURL = tempImg
                                guard Self.writeJPEG(cg, to: tempImg) else {
                                    continuation.yield((idx + 1, item.url.lastPathComponent, nil))
                                    continue
                                }
                                targetPath = tempImg.path
                            } else {
                                continuation.yield((idx + 1, item.url.lastPathComponent, nil))
                                continue
                            }
                            defer { if let cleanupURL { try? FileManager.default.removeItem(at: cleanupURL) } }
                            switch Self.scoreViaONNX(
                                imagePath: targetPath,
                                stdin: session.stdinPipe.fileHandleForWriting,
                                reader: reader)
                            {
                            case .scored(let label, let score):
                                top = (label, score, nil)
                            case .skipped:
                                break
                            case .transportFailed:
                                if Task.isCancelled || session.isCancelled { throw CancellationError() }
                                throw ScanFailure.runtimeError("ONNX scorer stopped responding for \(modelRawID).")
                            }
                        }

                        let candidate: Candidate? = top.flatMap { best in
                            guard best.score >= threshold, best.label != "Safe" else { return nil }
                            return Candidate(
                                path: item.url.path,
                                fileName: item.url.lastPathComponent,
                                isVideo: item.isVideo,
                                byteSize: item.byteSize,
                                score: min(0.99, best.score),
                                category: best.label,
                                timestampMS: best.ts,
                                identity: item.identity)
                        }
                        continuation.yield((idx + 1, item.url.lastPathComponent, candidate))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                session.cancel()
                worker.cancel()
            }
        }

        for try await (done, fileName, candidate) in stream {
            try Task.checkCancellation()
            guard self.generation == ticket else { return }
            self.status.scannedCount = done
            self.status.currentFileName = fileName
            if let candidate {
                self.status.candidates.append(candidate)
                self.status.candidates.sort { $0.score > $1.score }
            }
        }
    }

    private enum ONNXScoreResult {
        case scored(label: String, score: Double)
        case skipped
        case transportFailed
    }

    private nonisolated static func scoreViaONNX(
        imagePath: String,
        stdin: FileHandle,
        reader: LineReader
    ) -> ONNXScoreResult {
        guard let req = try? JSONSerialization.data(withJSONObject: ["path": imagePath]) else { return .skipped }
        var line = req
        line.append(0x0A)
        do {
            try stdin.write(contentsOf: line)
        } catch {
            return .transportFailed
        }
        guard let respLine = reader.readLine(timeout: 30) else { return .transportFailed }
        guard let respData = respLine.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
            (json["ok"] as? Bool) == true,
            let score = json["score"] as? Double
        else { return .skipped }
        let label = (json["label"] as? String) ?? "Sensitive"
        return .scored(label: label, score: score)
    }

    private nonisolated static func writeJPEG(_ image: CGImage, to url: URL) -> Bool {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest)
    }

    private final class ONNXSession: @unchecked Sendable {
        let process: Process
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        private let lock = NSLock()
        private let exitSemaphore = DispatchSemaphore(value: 0)
        private var cancelReadFD: Int32 = -1
        private var cancelWriteFD: Int32 = -1
        private var started = false
        private var cancelled = false
        private var exited = false

        var readCancelFD: Int32 {
            lock.lock()
            defer { lock.unlock() }
            return cancelReadFD
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        private var hasExited: Bool {
            lock.lock()
            defer { lock.unlock() }
            return exited
        }

        init(pythonURL: URL, scriptURL: URL, modelRawID: String, onnxURL: URL) {
            let proc = Process()
            proc.executableURL = pythonURL
            proc.arguments = [scriptURL.path, modelRawID, onnxURL.path]
            let parentEnv = ProcessInfo.processInfo.environment
            var env: [String: String] = ["PYTHONUNBUFFERED": "1"]
            for key in ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL", "LC_CTYPE"] {
                if let value = parentEnv[key] { env[key] = value }
            }
            proc.environment = env
            proc.standardInput = stdinPipe
            proc.standardOutput = stdoutPipe
            proc.standardError = FileHandle.nullDevice
            self.process = proc

            // Avoid SIGPIPE killing the host app if the Python worker exits mid-write.
            _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
            let outFD = stdoutPipe.fileHandleForReading.fileDescriptor
            let outFlags = fcntl(outFD, F_GETFL)
            if outFlags >= 0 { _ = fcntl(outFD, F_SETFL, outFlags | O_NONBLOCK) }

            var fds: [Int32] = [-1, -1]
            if Darwin.pipe(&fds) == 0 {
                _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
                _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
                let readFlags = fcntl(fds[0], F_GETFL)
                if readFlags >= 0 { _ = fcntl(fds[0], F_SETFL, readFlags | O_NONBLOCK) }
                cancelReadFD = fds[0]
                cancelWriteFD = fds[1]
            }

            proc.terminationHandler = { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                self.exited = true
                self.lock.unlock()
                self.exitSemaphore.signal()
            }
        }

        func launch() throws -> Bool {
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                return false
            }
            do {
                try process.run()
                started = true
                lock.unlock()
                return true
            } catch {
                lock.unlock()
                throw error
            }
        }

        func cancel() {
            lock.lock()
            guard !cancelled else {
                lock.unlock()
                return
            }
            cancelled = true
            let writeFD = cancelWriteFD
            cancelWriteFD = -1
            let shouldTerminate = started && !exited
            lock.unlock()

            if writeFD >= 0 { Darwin.close(writeFD) }
            if shouldTerminate, process.isRunning {
                process.terminate()
            }
        }

        func reap() {
            let didStart: Bool
            let wasCancelled: Bool
            lock.lock()
            didStart = started
            wasCancelled = cancelled
            lock.unlock()

            if didStart && !wasCancelled {
                try? stdinPipe.fileHandleForWriting.write(contentsOf: Data("{\"cmd\":\"quit\"}\n".utf8))
            }
            try? stdinPipe.fileHandleForWriting.close()

            if didStart {
                if !hasExited && exitSemaphore.wait(timeout: .now() + .milliseconds(250)) == .timedOut {
                    if !hasExited && process.isRunning {
                        process.terminate()
                    }
                    if !hasExited && exitSemaphore.wait(timeout: .now() + .milliseconds(500)) == .timedOut {
                        let pid = process.processIdentifier
                        if !hasExited && process.isRunning && pid > 1 {
                            _ = Darwin.kill(pid, SIGKILL)
                        }
                    }
                }
                process.waitUntilExit()
            }

            try? stdoutPipe.fileHandleForReading.close()
            lock.lock()
            let readFD = cancelReadFD
            let writeFD = cancelWriteFD
            cancelReadFD = -1
            cancelWriteFD = -1
            lock.unlock()
            if writeFD >= 0 { Darwin.close(writeFD) }
            if readFD >= 0 { Darwin.close(readFD) }
        }
    }

    private final class LineReader: @unchecked Sendable {
        private static let maxLineBytes = 64 * 1024
        private let handle: FileHandle
        private let fd: Int32
        private let cancelFD: Int32
        private var buffer = Data()

        init(handle: FileHandle, cancelFD: Int32) {
            self.handle = handle
            self.fd = handle.fileDescriptor
            self.cancelFD = cancelFD
        }

        func readLine(timeout: TimeInterval = 30) -> String? {
            let deadline = ProcessInfo.processInfo.systemUptime + timeout
            var scratch = [UInt8](repeating: 0, count: 4096)
            while true {
                if let nl = buffer.firstIndex(of: 0x0A) {
                    let lineLength = buffer.distance(from: buffer.startIndex, to: nl)
                    guard lineLength <= Self.maxLineBytes else {
                        buffer.removeAll(keepingCapacity: false)
                        return nil
                    }
                    let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                    buffer.removeSubrange(buffer.startIndex...nl)
                    return String(data: lineData, encoding: .utf8)
                }
                if buffer.count >= Self.maxLineBytes || Task.isCancelled {
                    return nil
                }
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { return nil }
                let waitMS = Int32(max(1, min(remaining * 1000.0, 250.0)))

                var fds: [pollfd] = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0)]
                if cancelFD >= 0 {
                    fds.append(pollfd(fd: cancelFD, events: Int16(POLLIN), revents: 0))
                }
                let ready = fds.withUnsafeMutableBufferPointer { buf -> Int32 in
                    Darwin.poll(buf.baseAddress, nfds_t(buf.count), waitMS)
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if ready == 0 {
                    continue
                }
                if fds.count > 1 && fds[1].revents != 0 {
                    return nil
                }
                if fds[0].revents & Int16(POLLNVAL) != 0 {
                    return nil
                }
                if fds[0].revents & Int16(POLLIN | POLLHUP | POLLERR) != 0 {
                    let count = scratch.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.read(fd, base, raw.count)
                    }
                    if count > 0 {
                        if buffer.count + count > Self.maxLineBytes {
                            buffer.removeAll(keepingCapacity: false)
                            return nil
                        }
                        buffer.append(contentsOf: scratch[0..<count])
                    } else if count == 0 {
                        return nil
                    } else if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                        continue
                    } else {
                        return nil
                    }
                }
            }
        }
    }

    private func runCoreMLScan(
        modelURL: URL,
        modelID: NSFWModelID,
        mediaFiles: [MediaFile],
        threshold: Double,
        ticket: UInt64
    ) async throws {
        let compiledURL: URL
        if modelURL.pathExtension.lowercased() == "mlpackage" {
            compiledURL = try await MLModel.compileModel(at: modelURL)
        } else {
            compiledURL = modelURL
        }
        let kind = modelID.kind
        let stream = AsyncThrowingStream<(Int, String?, Candidate?), Error> { continuation in
            let worker = Task.detached(priority: .utility) {
                do {
                    let mlModel = try MLModel(contentsOf: compiledURL)
                    let visionModel = try VNCoreMLModel(for: mlModel)
                    for (idx, item) in mediaFiles.enumerated() {
                        try Task.checkCancellation()
                        try await Self.waitIfThrottled(restoring: item.url.lastPathComponent) { message in
                            continuation.yield((idx, message, nil))
                        }
                        continuation.yield((idx, item.url.lastPathComponent, nil))
                        let frames = FrameReader(item: item, maxDimension: 640)
                        var top: (String, Double, Int64?)?
                        while let (image, ts) = await frames.next() {
                            try Task.checkCancellation()
                            try await Self.waitIfThrottled(restoring: item.url.lastPathComponent) { message in
                                continuation.yield((idx, message, nil))
                            }
                            if let hit = Self.classifyWithCoreML(
                                image: image, visionModel: visionModel, kind: kind)
                            {
                                if top == nil || hit.score > top!.1 {
                                    top = (hit.label, hit.score, ts)
                                }
                            }
                        }
                        let candidate: Candidate? = top.flatMap { best in
                            guard best.1 >= threshold else { return nil }
                            return Candidate(
                                path: item.url.path,
                                fileName: item.url.lastPathComponent,
                                isVideo: item.isVideo,
                                byteSize: item.byteSize,
                                score: min(0.99, best.1),
                                category: best.0,
                                timestampMS: best.2,
                                identity: item.identity)
                        }
                        continuation.yield((idx + 1, item.url.lastPathComponent, candidate))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }

        for try await (done, fileName, candidate) in stream {
            try Task.checkCancellation()
            guard self.generation == ticket else { return }
            self.status.scannedCount = done
            if let fileName { self.status.currentFileName = fileName }
            if let candidate {
                self.status.candidates.append(candidate)
                self.status.candidates.sort { $0.score > $1.score }
            }
        }
    }

    private nonisolated static func classifyWithCoreML(
        image: CGImage,
        visionModel: VNCoreMLModel,
        kind: NSFWModelID.Kind
    ) -> (label: String, score: Double)? {
        let request = VNCoreMLRequest(model: visionModel)
        request.imageCropAndScaleOption = .scaleFill
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        guard (try? handler.perform([request])) != nil else { return nil }
        if let classes = request.results as? [VNClassificationObservation] {
            if let match = classes.first(where: {
                let id = $0.identifier.lowercased()
                return id.contains("nsfw") || id.contains("porn") || id.contains("nude")
                    || id.contains("explicit") || id.contains("sexy")
            }) {
                return (kind == .bodyPartDetector ? "Nudity" : "Explicit", Double(match.confidence))
            }
        }
        if let objects = request.results as? [VNRecognizedObjectObservation] {
            let exposed = objects.compactMap { obj -> (String, Double)? in
                guard let top = obj.labels.first else { return nil }
                let id = top.identifier.uppercased()
                guard id.contains("EXPOSED") else { return nil }
                return ("Nudity", Double(top.confidence))
            }.max { $0.1 < $1.1 }
            if let exposed { return exposed }
        }
        return nil
    }

    // MARK: - Thumbnail preview for review grid

    nonisolated static func makeReviewThumbnail(path: String, isVideo: Bool, timestampMS: Int64?) async -> NSImage? {
        let url = URL(filePath: path, directoryHint: .notDirectory)
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        if isVideo {
            let asset = AVURLAsset(url: url, options: [
                AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
            ])
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 320, height: 320)
            let time = CMTime(value: max(0, timestampMS ?? 1000), timescale: 1000)
            guard let cg = try? await generator.image(at: time).image else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    // MARK: - Helpers

    struct MediaFile: Sendable {
        let url: URL
        let isVideo: Bool
        let identity: ContentFileIdentity
        var byteSize: Int64 { identity.byteSize }
    }

    enum ScanFailure: LocalizedError {
        case missingEmbeddingGemma
        case modelNotDownloaded(String)
        case needsCoreMLConversion(modelName: String, folderPath: String)
        case runtimeError(String)

        var errorDescription: String? {
            switch self {
            case .missingEmbeddingGemma:
                "EmbeddingGemma 2 weights aren’t downloaded yet. Download them in File Search settings."
            case .modelNotDownloaded(let name):
                "\(name) isn’t downloaded yet. Click Download above first."
            case .needsCoreMLConversion(let name, let folder):
                "\(name) is downloaded in \(folder), but macOS needs a Core ML (.mlpackage / .mlmodelc) file or the local ONNX helper to run it."
            case .runtimeError(let msg):
                msg
            }
        }
    }

    nonisolated static func discoverMedia(in folder: URL) -> [MediaFile] {
        let fm = FileManager.default
        let root = folder.standardizedFileURL
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .volumeIsLocalKey]
        let resolved = root.resolvingSymlinksInPath()
        guard root.isFileURL, !FileSearchPolicy.isInternalStorage(resolved.path),
            !resolved.pathComponents.contains(where: { ["node_modules", "DerivedData"].contains($0) }),
            let metadata = try? root.resourceValues(forKeys: keys),
            metadata.isDirectory == true, metadata.isSymbolicLink != true, metadata.volumeIsLocal == true,
            let enumerator = fm.enumerator(
                at: root, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        var found: [MediaFile] = []
        for case let url as URL in enumerator {
            guard !Task.isCancelled else { break }
            guard let values = try? url.resourceValues(forKeys: keys),
                values.isSymbolicLink != true, values.volumeIsLocal == true
            else {
                enumerator.skipDescendants()
                continue
            }
            if values.isDirectory == true {
                if FileSearchPolicy.isInternalStorage(url.path)
                    || ["node_modules", "DerivedData"].contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            let ext = url.pathExtension.lowercased()
            let isVideo = videoExtensions.contains(ext)
            guard values.isRegularFile == true, isVideo || imageExtensions.contains(ext),
                let identity = ContentFileIdentity.read(at: url)
            else { continue }
            found.append(MediaFile(url: url, isVideo: isVideo, identity: identity))
            if found.count >= 2_000 { break }
        }
        return found
    }

    private nonisolated static func throttleReason() -> String? {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled {
            return "Paused briefly — Low Power Mode is enabled."
        }
        if info.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            return "Paused briefly — Mac is running warm."
        }
        return nil
    }

    private func waitIfThrottled(ticket: UInt64, restoring fileName: String) async throws {
        var didPause = false
        while let message = Self.throttleReason() {
            didPause = true
            try Task.checkCancellation()
            guard generation == ticket else { throw CancellationError() }
            status.currentFileName = message
            try await Task.sleep(for: .seconds(2))
        }
        if didPause, generation == ticket {
            status.currentFileName = fileName
        }
    }

    private nonisolated static func waitIfThrottled(
        restoring fileName: String,
        onStatus: (String) -> Void
    ) async throws {
        var didPause = false
        while let message = throttleReason() {
            didPause = true
            try Task.checkCancellation()
            onStatus(message)
            try await Task.sleep(for: .seconds(2))
        }
        if didPause {
            onStatus(fileName)
        }
    }

    /// Streams one decoded frame at a time so long videos never buffer up to 40 CGImages in memory.
    private actor FrameReader {
        private final class FrameGenerator: @unchecked Sendable {
            private let generator: AVAssetImageGenerator

            init(asset: AVURLAsset, maxDimension: Int) {
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)
                gen.requestedTimeToleranceBefore = CMTime(seconds: 0.3, preferredTimescale: 600)
                gen.requestedTimeToleranceAfter = CMTime(seconds: 0.3, preferredTimescale: 600)
                self.generator = gen
            }

            func frame(at target: CMTime) async -> (CGImage, CMTime)? {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in
                        generator.generateCGImageAsynchronously(for: target) { image, actualTime, _ in
                            if let image {
                                continuation.resume(returning: (image, actualTime))
                            } else {
                                continuation.resume(returning: nil)
                            }
                        }
                    }
                } onCancel: {
                    self.cancel()
                }
            }

            func cancel() {
                generator.cancelAllCGImageGeneration()
            }
        }

        private let item: MediaFile
        private let maxDimension: Int
        private var generator: FrameGenerator?
        private var totalSec: Double = 0
        private var stepSec: Double = 0
        private var cursor: Double = 0
        private var frameCount = 0
        private var initialized = false
        private var finished = false

        init(item: MediaFile, maxDimension: Int) {
            self.item = item
            self.maxDimension = maxDimension
        }

        func next() async -> (CGImage, Int64?)? {
            if finished || Task.isCancelled { return nil }
            if !initialized {
                initialized = true
                guard ContentFileIdentity.read(at: item.url) == item.identity else {
                    finished = true
                    return nil
                }
                if !item.isVideo {
                    finished = true
                    guard let source = CGImageSourceCreateWithURL(item.url as CFURL, nil) else { return nil }
                    let opts: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: maxDimension
                    ]
                    guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
                        return nil
                    }
                    return (cg, nil)
                }

                let asset = AVURLAsset(url: item.url, options: [
                    AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
                ])
                guard let duration = try? await asset.load(.duration),
                    duration.isNumeric, duration.seconds.isFinite, duration.seconds > 0
                else {
                    finished = true
                    return nil
                }
                totalSec = duration.seconds
                // Sample short videos (<= 60s) more densely every 1.5s so brief scenes aren't missed.
                stepSec = totalSec <= 60 ? 1.5 : max(3.0, totalSec / 60.0)
                generator = FrameGenerator(asset: asset, maxDimension: maxDimension)
                cursor = min(0.5, totalSec * 0.25)
            }

            guard let generator else {
                finished = true
                return nil
            }
            while cursor < totalSec && frameCount < 40 {
                if Task.isCancelled {
                    finished = true
                    return nil
                }
                let target = CMTime(seconds: cursor, preferredTimescale: 600)
                cursor += stepSec
                if let (image, actualTime) = await generator.frame(at: target) {
                    let actualMS = Int64((actualTime.seconds * 1000).rounded())
                    frameCount += 1
                    return (image, max(0, actualMS))
                }
            }
            finished = true
            return nil
        }
    }

    nonisolated static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        let count = min(a.count, b.count)
        guard count > 0 else { return 0 }
        var dot = 0.0
        var magA = 0.0
        var magB = 0.0
        for i in 0..<count {
            let x = Double(a[i])
            let y = Double(b[i])
            dot += x * y
            magA += x * x
            magB += y * y
        }
        let denom = (magA * magB).squareRoot()
        guard denom > 0 else { return 0 }
        return dot / denom
    }
}
