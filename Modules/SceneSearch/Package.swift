// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "SceneSearch",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(
            name: "SceneSearch",
            targets: ["SceneSearch"]
        )
    ],
    targets: [
        .target(
            name: "SceneSearch"
        ),
        .testTarget(
            name: "SceneSearchTests",
            dependencies: ["SceneSearch"]
        )
    ]
)
