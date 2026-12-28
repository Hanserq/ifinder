import Foundation
import Testing

@testable import iFinder

extension PlatformSuite {
    @Suite("Executable locator", .timeLimit(.minutes(1)))
    struct ExecutableLocatorTests {
        @Test func resolvesExistingExecutableAbsolutePath() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let executable = try makeFile(named: "tool", in: scratch.url, permissions: 0o755)
            let located = await ExecutableLocator.locate(executable.path, environment: [:])
            #expect(located == executable)
        }

        @Test func rejectsNonExecutableAbsolutePath() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let file = try makeFile(named: "plain", in: scratch.url, permissions: 0o644)
            let located = await ExecutableLocator.locate(file.path, environment: [:])
            #expect(located == nil)
        }

        @Test func rejectsMissingAbsolutePath() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let missing = scratch.url.appending(path: "missing")
            let located = await ExecutableLocator.locate(missing.path, environment: [:])
            #expect(located == nil)
        }

        @Test func rejectsDirectoryAtAbsolutePath() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let directory = scratch.url.appending(path: "folder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let located = await ExecutableLocator.locate(directory.path, environment: [:])
            #expect(located == nil)
        }

        @Test func rejectsTrailingSlashAndNulInAbsolutePath() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let executable = try makeFile(named: "tool", in: scratch.url, permissions: 0o755)
            #expect(await ExecutableLocator.locate(executable.path + "/", environment: [:]) == nil)
            #expect(await ExecutableLocator.locate(executable.path + "\0extra", environment: [:]) == nil)
            #expect(await ExecutableLocator.locate("/", environment: [:]) == nil)
        }

        @Test func resolvesExecutableSymlinkAndRejectsDirectoryOrBrokenSymlinks() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let executable = try makeFile(named: "target", in: scratch.url, permissions: 0o755)
            let directory = scratch.url.appending(path: "folder", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            let exeLink = scratch.url.appending(path: "exe-link")
            let dirLink = scratch.url.appending(path: "dir-link")
            let brokenLink = scratch.url.appending(path: "broken-link")
            try FileManager.default.createSymbolicLink(at: exeLink, withDestinationURL: executable)
            try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: directory)
            try FileManager.default.createSymbolicLink(
                at: brokenLink,
                withDestinationURL: scratch.url.appending(path: "gone"))

            #expect(await ExecutableLocator.locate(exeLink.path, environment: [:]) == exeLink)
            #expect(await ExecutableLocator.locate(dirLink.path, environment: [:]) == nil)
            #expect(await ExecutableLocator.locate(brokenLink.path, environment: [:]) == nil)
        }

        @Test func rejectsEmptyAndRelativeCommands() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            _ = try makeFile(named: "tool", in: scratch.url, permissions: 0o755)
            #expect(await ExecutableLocator.locate("", environment: ["PATH": scratch.url.path]) == nil)
            #expect(await ExecutableLocator.locate("./tool", environment: ["PATH": scratch.url.path]) == nil)
            #expect(await ExecutableLocator.locate("sub/tool", environment: ["PATH": scratch.url.path]) == nil)
        }

        @Test func locatesBareCommandOnSearchPathSkippingDirectory() async throws {
            let scratch = try ScratchDirectory("executable-locator")
            let name = "ifinder-locator-test-\(UUID().uuidString)"
            let first = scratch.url.appending(path: "first", directoryHint: .isDirectory)
            let second = scratch.url.appending(path: "second", directoryHint: .isDirectory)
            let decoy = first.appending(path: name, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: decoy, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
            let executable = try makeFile(named: name, in: second, permissions: 0o755)

            let located = await ExecutableLocator.locate(
                name, environment: ["PATH": "\(first.path):\(second.path)"])
            #expect(located == executable)
        }

        private func makeFile(
            named name: String, in directory: URL, permissions: Int
        ) throws -> URL {
            let url = directory.appending(path: name)
            try Data("#!/bin/sh\n".utf8).write(to: url)
            try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
            return url
        }
    }
}
