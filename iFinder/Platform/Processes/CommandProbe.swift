import Darwin
import Foundation

/// A short-lived run of a command, bounded by a watchdog, an output cap and cancellation.
enum CommandProbe {
    static let maximumOutputBytes = 2 * 1_048_576
    private static let readChunkBytes = 64 * 1_024
    static let terminationGracePeriod: Duration = .milliseconds(250)

    struct Result: Sendable {
        let status: Int32
        let output: String
        let wasTruncated: Bool

        init(status: Int32, output: String, wasTruncated: Bool = false) {
            self.status = status
            self.output = output
            self.wasTruncated = wasTruncated
        }
    }

    private struct SpawnedProcess {
        let pid: pid_t
        let stdinFD: Int32?
        let stdoutFD: Int32
    }

    private final class ProcessHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var pgid: pid_t?
        private var cancelled = false
        private var exited = false
        private var killTask: Task<Void, Never>?

        func set(_ pid: pid_t) {
            lock.lock()
            pgid = pid
            if cancelled && !exited && pid > 0 {
                kill(-pid, SIGTERM)
                scheduleForceKillLocked()
            }
            lock.unlock()
        }

        /// Call after the leader has exited (`waitid(..., WNOWAIT)`) and before `waitpid` so no
        /// `kill(-pgid, ...)` can run after `waitpid` frees the PID/PGID for reuse.
        func prepareToReap() {
            lock.lock()
            let group = pgid
            let shouldForceKill = cancelled && !exited
            exited = true
            pgid = nil
            let task = killTask
            killTask = nil
            if shouldForceKill, let group, group > 0 {
                kill(-group, SIGKILL)
            }
            lock.unlock()
            task?.cancel()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            if !exited, let group = pgid, group > 0 {
                kill(-group, SIGTERM)
                scheduleForceKillLocked()
            }
            lock.unlock()
        }

        func terminateWithKillFallback(grace: Duration = CommandProbe.terminationGracePeriod) async {
            guard terminateIfRunning() else { return }
            do {
                try await Task.sleep(for: grace)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            forceKillIfRunning()
        }

        private func terminateIfRunning() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            cancelled = true
            guard !exited, let group = pgid, group > 0 else { return false }
            kill(-group, SIGTERM)
            return true
        }

        private func scheduleForceKillLocked() {
            guard !exited, killTask == nil else { return }
            killTask = Task.detached { [weak self] in
                do {
                    try await Task.sleep(for: CommandProbe.terminationGracePeriod)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.forceKillIfRunning()
            }
        }

        private func forceKillIfRunning() {
            lock.lock()
            defer { lock.unlock() }
            guard !exited, let group = pgid, group > 0 else { return }
            kill(-group, SIGKILL)
        }
    }

    /// `input` is written whole and the pipe closed, for a CLI that answers one request and exits.
    nonisolated static func run(
        executable: URL, arguments: [String], workspace: URL? = nil,
        environment: [String: String]? = nil, input: Data? = nil,
        timeout: Duration = .seconds(10),
        truncateExcessOutput: Bool = false
    ) async -> Result {
        guard !Task.isCancelled else { return Result(status: -1, output: "") }
        let handle = ProcessHandle()
        return await withTaskCancellationHandler(
            operation: {
                // Keep pipe reads and exit waits off the main actor.
                await Task.detached {
                    guard !Task.isCancelled else { return Result(status: -1, output: "") }
                    if let workspace {
                        try? FileManager.default.createDirectory(
                            at: workspace, withIntermediateDirectories: true)
                    }
                    guard !Task.isCancelled,
                        let spawned = Self.spawn(
                            executable: executable,
                            arguments: arguments,
                            workspace: workspace,
                            environment: environment,
                            withStdin: input != nil)
                    else {
                        return Result(status: -1, output: "")
                    }
                    let output = FileHandle(fileDescriptor: spawned.stdoutFD, closeOnDealloc: true)
                    handle.set(spawned.pid)
                    let watchdog = Task {
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        await handle.terminateWithKillFallback()
                    }
                    // Drain stdout while sending stdin. A full pipe in either direction must
                    // neither block the watchdog nor starve the cooperative executor.
                    if let stdinFD = spawned.stdinFD, let input {
                        DispatchQueue.global(qos: .utility).async {
                            Self.write(input, to: stdinFD)
                            Darwin.close(stdinFD)
                        }
                    }
                    var data = Data()
                    var wasTruncated = false
                    while data.count < Self.maximumOutputBytes {
                        let count = min(Self.readChunkBytes, Self.maximumOutputBytes - data.count)
                        guard let chunk = try? output.read(upToCount: count),
                            !chunk.isEmpty
                        else { break }
                        data.append(chunk)
                    }
                    if data.count == Self.maximumOutputBytes {
                        if truncateExcessOutput {
                            // Drain and discard excess bytes so verbose commands finish instead of being killed.
                            while let chunk = try? output.read(upToCount: Self.readChunkBytes),
                                !chunk.isEmpty
                            {
                                wasTruncated = true
                            }
                        } else {
                            handle.cancel()
                        }
                    }
                    let status = Self.waitForExit(spawned.pid, handle: handle)
                    watchdog.cancel()
                    let decoded = wasTruncated
                        ? String(decoding: data, as: UTF8.self)
                        : (String(bytes: data, encoding: .utf8) ?? "")
                    return Result(
                        status: status,
                        output: decoded,
                        wasTruncated: wasTruncated)
                }.value
            },
            onCancel: {
                handle.cancel()
            })
    }

    /// Holds stdin open until a line answers, since the CLI exits once its input closes.
    nonisolated static func request(
        executable: URL, arguments: [String], workspace: URL,
        environment: [String: String]? = nil, input: Data,
        until answered: @escaping @Sendable (String) -> Bool, timeout: Duration = .seconds(30)
    ) async -> String {
        guard !Task.isCancelled else { return "" }
        let handle = ProcessHandle()
        return await withTaskCancellationHandler(
            operation: {
                await Task.detached {
                    guard !Task.isCancelled else { return "" }
                    try? FileManager.default.createDirectory(
                        at: workspace, withIntermediateDirectories: true)
                    guard !Task.isCancelled,
                        let spawned = Self.spawn(
                            executable: executable,
                            arguments: arguments,
                            workspace: workspace,
                            environment: environment,
                            withStdin: true)
                    else { return "" }
                    let output = FileHandle(fileDescriptor: spawned.stdoutFD, closeOnDealloc: true)
                    handle.set(spawned.pid)
                    let watchdog = Task {
                        do {
                            try await Task.sleep(for: timeout)
                        } catch {
                            return
                        }
                        await handle.terminateWithKillFallback()
                    }
                    let writer = DispatchGroup()
                    if let stdinFD = spawned.stdinFD {
                        DispatchQueue.global(qos: .utility).async(group: writer) {
                            Self.write(input, to: stdinFD)
                        }
                    }
                    var data = Data()
                    // `read(upToCount:)` would wait for a full chunk or EOF, so for the watchdog.
                    while data.count < Self.maximumOutputBytes {
                        let chunk = output.availableData
                        guard !chunk.isEmpty else { break }
                        data.append(chunk)
                        if answered(String(bytes: data, encoding: .utf8) ?? "") { break }
                    }
                    handle.cancel()
                    if let stdinFD = spawned.stdinFD {
                        writer.notify(queue: .global(qos: .utility)) {
                            Darwin.close(stdinFD)
                        }
                    }
                    _ = Self.waitForExit(spawned.pid, handle: handle)
                    watchdog.cancel()
                    return String(bytes: data, encoding: .utf8) ?? ""
                }.value
            },
            onCancel: {
                handle.cancel()
            })
    }

    /// Spawns in its own process group atomically so timeout/cancel can kill grandchildren too.
    nonisolated private static func spawn(
        executable: URL,
        arguments: [String],
        workspace: URL?,
        environment: [String: String]?,
        withStdin: Bool
    ) -> SpawnedProcess? {
        var stdinFDs: [Int32] = [-1, -1]
        var stdoutFDs: [Int32] = [-1, -1]
        func closePair(_ fds: inout [Int32]) {
            for i in 0..<2 where fds[i] >= 0 {
                Darwin.close(fds[i])
                fds[i] = -1
            }
        }
        if withStdin {
            guard pipe(&stdinFDs) == 0 else { return nil }
            _ = fcntl(stdinFDs[0], F_SETFD, FD_CLOEXEC)
            _ = fcntl(stdinFDs[1], F_SETFD, FD_CLOEXEC)
        }
        guard pipe(&stdoutFDs) == 0 else {
            closePair(&stdinFDs)
            return nil
        }
        _ = fcntl(stdoutFDs[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(stdoutFDs[1], F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }
        defer { posix_spawnattr_destroy(&attr) }

        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        guard posix_spawnattr_setflags(&attr, flags) == 0,
            posix_spawnattr_setpgroup(&attr, 0) == 0
        else {
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }

        let stdinActionStatus: Int32
        if withStdin {
            stdinActionStatus = stdinFDs[0] == STDIN_FILENO
                ? posix_spawn_file_actions_addinherit_np(&fileActions, STDIN_FILENO)
                : posix_spawn_file_actions_adddup2(&fileActions, stdinFDs[0], STDIN_FILENO)
        } else {
            stdinActionStatus = posix_spawn_file_actions_addopen(
                &fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        let stdoutActionStatus = stdoutFDs[1] == STDOUT_FILENO
            ? posix_spawn_file_actions_addinherit_np(&fileActions, STDOUT_FILENO)
            : posix_spawn_file_actions_adddup2(&fileActions, stdoutFDs[1], STDOUT_FILENO)
        let stderrActionStatus = posix_spawn_file_actions_addopen(
            &fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        guard stdinActionStatus == 0, stdoutActionStatus == 0, stderrActionStatus == 0 else {
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }

        if let workspace {
            let chdirStatus = workspace.path.withCString {
                posix_spawn_file_actions_addchdir(&fileActions, $0)
            }
            guard chdirStatus == 0 else {
                closePair(&stdinFDs)
                closePair(&stdoutFDs)
                return nil
            }
        }

        var cArgs: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) }
        guard cArgs.allSatisfy({ $0 != nil }) else {
            for case let ptr? in cArgs { free(ptr) }
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }
        cArgs.append(nil)
        defer { for case let ptr? in cArgs { free(ptr) } }

        let resolvedEnv = environment ?? ExecutableLocator.environment(running: executable)
        var cEnv: [UnsafeMutablePointer<CChar>?] = resolvedEnv.map { strdup("\($0.key)=\($0.value)") }
        guard cEnv.allSatisfy({ $0 != nil }) else {
            for case let ptr? in cEnv { free(ptr) }
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }
        cEnv.append(nil)
        defer { for case let ptr? in cEnv { free(ptr) } }

        var pid: pid_t = 0
        let status = executable.path.withCString { path in
            posix_spawn(&pid, path, &fileActions, &attr, &cArgs, &cEnv)
        }
        guard status == 0, pid > 0 else {
            closePair(&stdinFDs)
            closePair(&stdoutFDs)
            return nil
        }

        if withStdin {
            Darwin.close(stdinFDs[0])
            stdinFDs[0] = -1
        }
        Darwin.close(stdoutFDs[1])
        stdoutFDs[1] = -1
        return SpawnedProcess(
            pid: pid,
            stdinFD: withStdin ? stdinFDs[1] : nil,
            stdoutFD: stdoutFDs[0])
    }

    nonisolated private static func waitForExit(_ pid: pid_t, handle: ProcessHandle) -> Int32 {
        guard pid > 0 else {
            handle.prepareToReap()
            return -1
        }
        var info = siginfo_t()
        while true {
            let waited = waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT)
            if waited == 0 { break }
            if errno == EINTR { continue }
            break
        }
        handle.prepareToReap()
        var rawStatus: Int32 = 0
        while true {
            let reaped = waitpid(pid, &rawStatus, 0)
            if reaped == pid { break }
            if reaped < 0 && errno == EINTR { continue }
            return -1
        }
        let signal = rawStatus & 0x7f
        if signal == 0 {
            return (rawStatus >> 8) & 0xff
        }
        return signal
    }

    /// A child that exits before reading must fail the write, not SIGPIPE iFinder.
    nonisolated private static func write(_ data: Data, to fd: Int32) {
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n > 0 {
                    written += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    break
                }
            }
        }
    }
}
