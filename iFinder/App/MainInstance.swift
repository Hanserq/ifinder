import AppKit
import Carbon.HIToolbox
import Darwin

/// A stable inode per storage root. Never unlink it on exit (another launch may be waiting).
final class MainInstance {
    enum Claim {
        case primary(MainInstance)
        case existing(pid_t)
    }

    private let fd: Int32
    private init(fd: Int32) { self.fd = fd }
    deinit { Darwin.close(fd) }

    static func claim(in directory: URL) throws -> Claim {
        let url = directory.appendingPathComponent(".main-instance")
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let instance = MainInstance(fd: fd)
        // Kernel ownership survives neither a crash nor exec. Allow a simultaneous winner
        // time to publish its PID. A stale PID alone can never prevent a fresh launch.
        for _ in 0..<50 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                try writePID(getpid(), to: fd)
                return .primary(instance)
            }
            if errno == EINTR { continue }
            guard errno == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if let pid = readPID(from: fd),
                pid > 1, Darwin.kill(pid, 0) == 0,
                matchesCurrentApplication(pid: pid)
            {
                return .existing(pid)
            }
            usleep(10_000)
        }
        throw POSIXError(.EBUSY)
    }

    private static func writePID(_ pid: pid_t, to fd: Int32) throws {
        var value = pid
        let total = MemoryLayout<pid_t>.size
        var written = 0
        try withUnsafeBytes(of: &value) { buffer in
            guard let base = buffer.baseAddress else { throw POSIXError(.EIO) }
            while written < total {
                let count = pwrite(fd, base.advanced(by: written), total - written, off_t(written))
                if count < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                guard count > 0 else { throw POSIXError(.EIO) }
                written += count
            }
        }
    }

    private static func readPID(from fd: Int32) -> pid_t? {
        var value: pid_t = 0
        let total = MemoryLayout<pid_t>.size
        var readBytes = 0
        let ok = withUnsafeMutableBytes(of: &value) { buffer -> Bool in
            guard let base = buffer.baseAddress else { return false }
            while readBytes < total {
                let count = pread(fd, base.advanced(by: readBytes), total - readBytes, off_t(readBytes))
                if count < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                guard count > 0 else { return false }
                readBytes += count
            }
            return true
        }
        return ok ? value : nil
    }

    private static func matchesCurrentApplication(pid: pid_t) -> Bool {
        if let expected = Bundle.main.bundleIdentifier,
            let actual = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier
        {
            return actual == expected
        }
        guard let currentPath = executablePath(for: getpid()),
            let candidatePath = executablePath(for: pid)
        else { return false }
        return candidatePath == currentPath
    }

    private static func executablePath(for pid: pid_t) -> String? {
        let length = 4 * Int(MAXPATHLEN)
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: length) { buffer -> String? in
            guard let base = buffer.baseAddress,
                Darwin.proc_pidpath(pid, base, UInt32(length)) > 0
            else { return nil }
            return String(validatingCString: base)
        }
    }
}

/// Receive LaunchServices' initial event without constructing any stores or menus.
/// Direct PID addressing avoids another LaunchServices lookup selecting this same process.
@MainActor
final class LaunchRelay: NSObject, NSApplicationDelegate {
    private let pid: pid_t
    private var urls: [URL] = []

    init(pid: pid_t) { self.pid = pid }

    func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.delegate = self
        withExtendedLifetime(self) { app.run() }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        self.urls += urls
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        let login = event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
            == keyAELaunchedAsLogInItem
        Task { @MainActor in
            defer { NSApp.terminate(nil) }
            guard !login || !urls.isEmpty else { return }
            for _ in 0..<200 {
                if Darwin.kill(pid, 0) != 0 && errno != EPERM {
                    return
                }
                if let app = NSRunningApplication(processIdentifier: pid),
                    app.bundleIdentifier == Bundle.main.bundleIdentifier, app.isFinishedLaunching
                {
                    if urls.isEmpty {
                        if !forward(nil) { app.activate() }
                    } else {
                        for url in urls { _ = forward(url) }
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func forward(_ url: URL?) -> Bool {
        let event = NSAppleEventDescriptor(
            eventClass: url == nil ? kCoreEventClass : AEEventClass(kInternetEventClass),
            eventID: url == nil ? kAEReopenApplication : AEEventID(kAEGetURL),
            targetDescriptor: .init(processIdentifier: pid),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        if let url { event.setParam(.init(string: url.absoluteString), forKeyword: keyDirectObject) }
        return (try? event.sendEvent(options: [.noReply, .neverInteract], timeout: 1)) != nil
    }
}
