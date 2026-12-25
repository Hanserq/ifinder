import Foundation

/// This channel's own link scheme: `ifinder`, or `ifinder-dev` for Debug. Set in the Xcode project.
enum AppURLScheme {
    static let current: String = {
        guard let scheme = Bundle.main.object(forInfoDictionaryKey: "iFinderURLScheme") as? String
        else { preconditionFailure("Info.plist must name iFinderURLScheme") }
        return scheme
    }()
}
