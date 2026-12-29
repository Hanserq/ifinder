import Foundation
import Testing

@testable import iFinder

extension SettingsSuite {
    @Suite("System Health")
    struct SystemHealthTests {
        private let bundleID = "local.hanser.ifinder.tests.sample"

        private func makeAppBundle(
            at url: URL,
            identifier: String,
            executable: String = "iFinder",
            version: String = "0.3.4",
            build: String = "7",
            packageType: String = "APPL",
            createExecutable: Bool = true,
            symlinkInfoPlistTo targetPlist: URL? = nil,
            symlinkExecutableTo targetExecutable: URL? = nil,
            targetInfoPlistBytes: Int? = nil
        ) throws {
            let fm = FileManager.default
            let macOSDir = url.appending(path: "Contents/MacOS", directoryHint: .isDirectory)
            try fm.createDirectory(at: macOSDir, withIntermediateDirectories: true)

            let infoURL = url.appending(path: "Contents/Info.plist")
            if let targetPlist {
                try fm.createSymbolicLink(at: infoURL, withDestinationURL: targetPlist)
            } else {
                let info: [String: Any] = [
                    "CFBundleIdentifier": identifier,
                    "CFBundlePackageType": packageType,
                    "CFBundleExecutable": executable,
                    "CFBundleShortVersionString": version,
                    "CFBundleVersion": build
                ]
                var data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
                if let targetInfoPlistBytes {
                    let prefix = Data("<!--".utf8)
                    let suffix = Data("-->".utf8)
                    let fillCount = max(0, targetInfoPlistBytes - data.count - prefix.count - suffix.count)
                    data.append(prefix)
                    data.append(Data(repeating: 0x20, count: fillCount))
                    data.append(suffix)
                    precondition(data.count == targetInfoPlistBytes)
                }
                try data.write(to: infoURL)
            }

            guard createExecutable, !executable.isEmpty else { return }
            let executableURL = macOSDir.appending(component: executable)
            if let targetExecutable {
                try fm.createSymbolicLink(at: executableURL, withDestinationURL: targetExecutable)
            } else if !executable.contains("/"), executable != ".", executable != ".." {
                try Data("#!/bin/sh\nexit 0\n".utf8).write(to: executableURL)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
            }
        }

        private func writeRollbackRecord(
            at appSupport: URL, path: String, version: String, build: String, identifier: String
        ) throws {
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            let record = SystemHealthProbe.RollbackRecord(
                path: path, version: version, build: build, identifier: identifier)
            let data = try PropertyListEncoder().encode(record)
            try data.write(to: appSupport.appending(path: "Rollback.plist"))
        }

        @Test func rollbackFollowsExactPrecedenceOrder() throws {
            let scratch = try ScratchDirectory("system-health-precedence")
            let root = scratch.url.resolvingSymlinksInPath()
            let buildDir = root.appending(path: "build", directoryHint: .isDirectory)
            let currentApp = buildDir.appending(path: "iFinder.app", directoryHint: .isDirectory)
            let appSupport = root.appending(path: "AppSupport", directoryHint: .isDirectory)

            let markerApp = root.appending(path: "MarkerBackup.app", directoryHint: .isDirectory)
            let lastBackupApp = root.appending(path: "LastBackup.app", directoryHint: .isDirectory)
            let buildPrevApp = buildDir.appending(path: "backup/iFinder-previous.app", directoryHint: .isDirectory)
            let supportPrevApp = appSupport.appending(path: "Backups/iFinder-previous.app", directoryHint: .isDirectory)

            try makeAppBundle(at: currentApp, identifier: bundleID, version: "0.3.5", build: "8")
            try makeAppBundle(at: markerApp, identifier: bundleID, version: "0.3.4", build: "7")
            try makeAppBundle(at: lastBackupApp, identifier: bundleID, version: "0.3.3", build: "6")
            try makeAppBundle(at: buildPrevApp, identifier: bundleID, version: "0.3.2", build: "5")
            try makeAppBundle(at: supportPrevApp, identifier: bundleID, version: "0.3.1", build: "4")
            try writeRollbackRecord(
                at: appSupport, path: markerApp.path, version: "0.3.4", build: "7", identifier: bundleID)

            // 1. Rollback.plist wins over all others.
            let fromMarker = try #require(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: lastBackupApp.path))
            #expect(fromMarker.url.path == markerApp.path)
            #expect(fromMarker.version == "0.3.4")
            #expect(fromMarker.build == "7")

            // 2. Version mismatch in Rollback.plist falls back to lastBackupPath.
            try writeRollbackRecord(
                at: appSupport, path: markerApp.path, version: "9.9.9", build: "99", identifier: bundleID)
            let fromLast = try #require(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: lastBackupApp.path))
            #expect(fromLast.url.path == lastBackupApp.path)
            #expect(fromLast.version == "0.3.3")

            // 3. Without lastBackupPath, `build/backup/iFinder-previous.app` beats AppSupport/Backups.
            let fromBuild = try #require(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp, appSupportURL: appSupport, identifier: bundleID))
            #expect(fromBuild.url.path == buildPrevApp.path)
            #expect(fromBuild.version == "0.3.2")

            // 4. Outside a `build/` parent, `build/backup` is skipped and AppSupport/Backups wins.
            let installedApp = root.appending(path: "Applications/iFinder.app", directoryHint: .isDirectory)
            try makeAppBundle(at: installedApp, identifier: bundleID, version: "0.3.5", build: "8")
            let fromSupport = try #require(
                SystemHealthProbe.rollback(
                    bundleURL: installedApp, appSupportURL: appSupport, identifier: bundleID))
            #expect(fromSupport.url.path == supportPrevApp.path)
            #expect(fromSupport.version == "0.3.1")
        }

        @Test func rollbackRejectsSymlinksAndCurrentBundle() throws {
            let scratch = try ScratchDirectory("system-health-symlinks")
            let root = scratch.url.resolvingSymlinksInPath()
            let currentApp = root.appending(path: "iFinder.app", directoryHint: .isDirectory)
            let appSupport = root.appending(path: "AppSupport", directoryHint: .isDirectory)
            let realBackup = root.appending(path: "Real.app", directoryHint: .isDirectory)
            let linkedBackup = root.appending(path: "Linked.app", directoryHint: .isDirectory)
            let linkedCurrent = root.appending(path: "CurrentAlias.app", directoryHint: .isDirectory)
            let externalPlist = root.appending(path: "Info.plist")
            let externalExec = root.appending(path: "exec")

            try makeAppBundle(at: currentApp, identifier: bundleID, version: "0.3.5", build: "8")
            try makeAppBundle(at: realBackup, identifier: bundleID, version: "0.3.4", build: "7")
            try FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: linkedBackup, withDestinationURL: realBackup)
            try FileManager.default.createSymbolicLink(at: linkedCurrent, withDestinationURL: currentApp)

            // Symlinked `.app` bundle rejected.
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: linkedBackup.path) == nil)

            // Current bundle itself (and symlink alias to it) rejected.
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: currentApp.path) == nil)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: linkedCurrent.path) == nil)

            // Symlinked Info.plist rejected.
            let realPlistData = try Data(contentsOf: realBackup.appending(path: "Contents/Info.plist"))
            try realPlistData.write(to: externalPlist)
            let badPlistApp = root.appending(path: "BadPlist.app", directoryHint: .isDirectory)
            try makeAppBundle(at: badPlistApp, identifier: bundleID, symlinkInfoPlistTo: externalPlist)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: badPlistApp.path) == nil)

            // Symlinked executable rejected.
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: externalExec)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: externalExec.path)
            let badExecApp = root.appending(path: "BadExec.app", directoryHint: .isDirectory)
            try makeAppBundle(at: badExecApp, identifier: bundleID, symlinkExecutableTo: externalExec)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: badExecApp.path) == nil)

            // Symlinked Rollback.plist rejected.
            let externalMarker = root.appending(path: "ExternalRollback.plist")
            let record = SystemHealthProbe.RollbackRecord(
                path: realBackup.path, version: "0.3.4", build: "7", identifier: bundleID)
            try PropertyListEncoder().encode(record).write(to: externalMarker)
            try FileManager.default.createSymbolicLink(
                at: appSupport.appending(path: "Rollback.plist"), withDestinationURL: externalMarker)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp, appSupportURL: appSupport, identifier: bundleID) == nil)
        }

        @Test(arguments: ["", ".", "..", "../evil", "sub/bin"])
        func rollbackRejectsExecutableTraversalNames(_ executableName: String) throws {
            let scratch = try ScratchDirectory("system-health-exec-traversal")
            let root = scratch.url.resolvingSymlinksInPath()
            let currentApp = root.appending(path: "iFinder.app", directoryHint: .isDirectory)
            let appSupport = root.appending(path: "AppSupport", directoryHint: .isDirectory)
            let badApp = root.appending(path: "Traversal.app", directoryHint: .isDirectory)
            try makeAppBundle(at: currentApp, identifier: bundleID, version: "0.3.5", build: "8")
            try makeAppBundle(
                at: badApp, identifier: bundleID, executable: executableName, createExecutable: false)
            // Place a real executable at `Contents/evil` so only the traversal guard blocks it.
            let evil = badApp.appending(path: "Contents/evil")
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: evil)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: evil.path)

            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: badApp.path) == nil)
        }

        @Test func rollbackEnforcesOneMiBSmallFileCap() throws {
            let scratch = try ScratchDirectory("system-health-smallfile-cap")
            let root = scratch.url.resolvingSymlinksInPath()
            let currentApp = root.appending(path: "iFinder.app", directoryHint: .isDirectory)
            let appSupport = root.appending(path: "AppSupport", directoryHint: .isDirectory)
            let limit = 1_048_576

            try makeAppBundle(at: currentApp, identifier: bundleID, version: "0.3.5", build: "8")

            // Exactly 1 MiB passes.
            let exactApp = root.appending(path: "ExactAtLimit.app", directoryHint: .isDirectory)
            try makeAppBundle(
                at: exactApp,
                identifier: bundleID,
                version: "0.3.4",
                build: "7",
                targetInfoPlistBytes: limit)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: exactApp.path) != nil)

            // 1 MiB + 1 byte is rejected.
            let oversizedApp = root.appending(path: "Oversized.app", directoryHint: .isDirectory)
            try makeAppBundle(
                at: oversizedApp,
                identifier: bundleID,
                version: "0.3.4",
                build: "7",
                targetInfoPlistBytes: limit + 1)
            #expect(
                SystemHealthProbe.rollback(
                    bundleURL: currentApp,
                    appSupportURL: appSupport,
                    identifier: bundleID,
                    lastBackupPath: oversizedApp.path) == nil)
        }
    }
}
