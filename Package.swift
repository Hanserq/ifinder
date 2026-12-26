// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "iFinderWorkspace",
    defaultLocalization: "en",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FileIndexing", targets: ["FileIndexing"]),
        .library(name: "DictationCore", targets: ["DictationCore"]),
        .library(name: "ProcessIO", targets: ["ProcessIO"])
    ],
    dependencies: [
        .package(path: "Packages/CalculatorEngine"),
        .package(path: "Packages/SyntaxHighlighting"),
        .package(path: "Modules/SceneSearch"),
        .package(path: "Modules/GemmaEmbed")
    ],
    targets: [
        .target(name: "FileIndexing"),
        .target(name: "DictationCore"),
        .target(name: "ProcessIO"),
        .target(
            name: "iFinder",
            dependencies: [
                "CalculatorEngine", "SyntaxHighlighting", "FileIndexing", "DictationCore", "ProcessIO",
                "SceneSearch", "GemmaEmbed"
            ],
            path: "iFinder",
            exclude: [
                "Assets.xcassets", "ifinder.icon", "Info.plist", "iFinder.entitlements"
            ],
            resources: [
                .process("Resources/Localizable.xcstrings"), .process("Resources/InfoPlist.xcstrings"),
                .copy("Resources/EmojiKeywords"),
                .copy("Resources/NowPlaying.js")
            ]),
        .executableTarget(name: "ClipboardTextHelper", path: "Helpers/ClipboardTextHelper"),
        .executableTarget(
            name: "FileIndexHelper", dependencies: ["FileIndexing"], path: "Helpers/FileIndexHelper"),
        .executableTarget(
            name: "DictationHelper", dependencies: ["DictationCore", "ProcessIO"],
            path: "Helpers/DictationHelper", exclude: ["Info.plist"]),
        .testTarget(
            name: "iFinderTests",
            dependencies: [
                "iFinder", "CalculatorEngine", "FileIndexing", "DictationCore", "ProcessIO",
                "ClipboardTextHelper", "DictationHelper", "SceneSearch"
            ],
            resources: [.copy("Fixtures")]),
        // The UI automation target uses XCUIApplication and runs in the Xcode scheme only.
        .testTarget(
            name: "CalculatorEngineTests", dependencies: ["CalculatorEngine"],
            path: "Packages/CalculatorEngine/Tests/CalculatorEngineTests"),
        .testTarget(
            name: "SyntaxHighlightingTests", dependencies: ["SyntaxHighlighting"],
            path: "Packages/SyntaxHighlighting/Tests/SyntaxHighlightingTests")
    ]
)
