import Foundation

nonisolated enum HelperExecutable {
    static let clipboard = directory.appending(path: "ClipboardTextHelper")
    static let fileIndex = directory.appending(path: "FileIndexHelper")
    static let dictation: URL = {
        #if DEBUG
            let candidates = ["iFinder Dev Dictation", "iFinder Dictation"]
        #else
            let candidates = ["iFinder Dictation", "iFinder Dev Dictation"]
        #endif
        for name in candidates {
            let bundled = directory.appending(path: "\(name).app/Contents/MacOS/\(name)")
            if FileManager.default.isExecutableFile(atPath: bundled.path) {
                return bundled
            }
        }
        return directory.appending(path: "DictationHelper")
    }()

    private final class BundleToken {}

    // Detect bundled `.app/Contents/Helpers` at runtime: SwiftPM builds define `SWIFT_PACKAGE`
    // even when linked into the standalone macOS app bundle.
    private static let directory: URL = {
        let helpers = Bundle.main.bundleURL.appending(path: "Contents/Helpers")
        if Bundle.main.bundleURL.pathExtension == "app",
            FileManager.default.fileExists(atPath: helpers.path)
        {
            return helpers
        }
        let location = Bundle(for: BundleToken.self).bundleURL
        return location.pathExtension == "xctest" ? location.deletingLastPathComponent() : location
    }()
}
