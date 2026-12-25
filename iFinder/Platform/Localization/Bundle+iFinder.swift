import Foundation

extension Bundle {
    #if SWIFT_PACKAGE
        static let ifinder: Bundle = .module
    #else
        static let ifinder: Bundle = #bundle
    #endif
}
