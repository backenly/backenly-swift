// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "Backenly",
    platforms: [
        .iOS(.v15),
        .macOS(.v12),
        .tvOS(.v15),
        .watchOS(.v8),
        .visionOS(.v1),
    ],
    products: [
        .library(
            name: "Backenly",
            targets: ["Backenly"]
        ),
    ],
    targets: [
        .target(
            name: "Backenly"
        ),
        .testTarget(
            name: "BackenlyTests",
            dependencies: ["Backenly"]
        ),
    ]
)
