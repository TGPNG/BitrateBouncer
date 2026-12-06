// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "BitrateBouncer",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "BitrateBouncerCore", targets: ["BitrateBouncerCore"]),
        .executable(name: "bitrate-bouncer", targets: ["BitrateBouncerCLI"]),
        .executable(name: "BitrateBouncerApp", targets: ["BitrateBouncerApp"])
    ],
    targets: [
        .target(
            name: "BitrateBouncerCore",
            path: "Sources/BitrateBouncerCore",
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal")
            ]
        ),
        .executableTarget(
            name: "BitrateBouncerCLI",
            dependencies: ["BitrateBouncerCore"],
            path: "Sources/BitrateBouncerCLI"
        ),
        .executableTarget(
            name: "BitrateBouncerApp",
            dependencies: ["BitrateBouncerCore"],
            path: "Sources/BitrateBouncerApp",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI")
            ]
        ),
        .testTarget(
            name: "BitrateBouncerTests",
            dependencies: ["BitrateBouncerCore"],
            path: "Tests/BitrateBouncerTests"
        )
    ]
)
