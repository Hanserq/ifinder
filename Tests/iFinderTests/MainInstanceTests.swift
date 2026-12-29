import Darwin
import Foundation
import Testing
@testable import iFinder

@Suite("Main instance ownership")
struct MainInstanceTests {
    @Test func lockIsExclusiveAndReleasedWhenOwnerExits() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            guard case .primary(let lease) = try MainInstance.claim(in: directory) else {
                Issue.record("First launch refused")
                return
            }
            try withExtendedLifetime(lease) {
                guard case .existing(let pid) = try MainInstance.claim(in: directory) else {
                    Issue.record("Second launch admitted")
                    return
                }
                #expect(pid == getpid())
            }
        }
        guard case .primary = try MainInstance.claim(in: directory) else {
            Issue.record("Stale PID blocked relaunch")
            return
        }
    }

    @Test func staleDeadPIDDoesNotBlockClaim() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let lockURL = directory.appendingPathComponent(".main-instance")
        var deadPID: pid_t = Int32.max - 1
        let data = withUnsafeBytes(of: &deadPID) { Data($0) }
        try data.write(to: lockURL)

        guard case .primary(let lease) = try MainInstance.claim(in: directory) else {
            Issue.record("Dead PID blocked claim")
            return
        }
        withExtendedLifetime(lease) {
            let written = try? Data(contentsOf: lockURL)
            let recorded = written.flatMap { bytes -> pid_t? in
                guard bytes.count == MemoryLayout<pid_t>.size else { return nil }
                return bytes.withUnsafeBytes { $0.load(as: pid_t.self) }
            }
            #expect(recorded == getpid())
        }
    }

    @Test func reusedNonMatchingPIDDoesNotHijackClaim() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let helper = Process()
        helper.executableURL = URL(filePath: "/bin/sleep")
        helper.arguments = ["30"]
        try helper.run()
        defer {
            helper.terminate()
            helper.waitUntilExit()
        }

        let lockURL = directory.appendingPathComponent(".main-instance")
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)

        for var candidatePID in [pid_t(1), helper.processIdentifier] {
            let written = pwrite(fd, &candidatePID, MemoryLayout<pid_t>.size, 0)
            try #require(written == MemoryLayout<pid_t>.size)
            do {
                let claim = try MainInstance.claim(in: directory)
                Issue.record("Expected EBUSY for non-matching PID \(candidatePID), got \(claim)")
            } catch let error as POSIXError {
                #expect(error.code == .EBUSY)
            }
        }
    }
}
