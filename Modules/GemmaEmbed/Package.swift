// swift-tools-version: 6.0
// Copyright 2026 Peter Marelas
// SPDX-License-Identifier: Apache-2.0
import PackageDescription

let package = Package(
    name: "GemmaEmbed",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "GemmaEmbed", targets: ["GemmaEmbed"])
    ],
    targets: [
        .target(
            name: "GemmaEmbed",
            path: "Sources/GemmaEmbed",
            exclude: ["Model/Architecture.md"],
            resources: [.copy("Shaders")]
        )
    ]
)
