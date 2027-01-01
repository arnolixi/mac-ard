// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "MacARD",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ARDCore", targets: ["ARDCore"]),
        .executable(name: "MacARD", targets: ["MacARD"])
    ],
    targets: [
        .target(
            name: "ARDCore",
            path: "Sources/ARDCore"
        ),
        .executableTarget(
            name: "MacARD",
            dependencies: ["ARDCore"],
            path: "Sources/MacARD",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("Network"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("IOKit"),
                .linkedFramework("Carbon")
            ]
        ),
        .testTarget(
            name: "ARDCoreTests",
            dependencies: ["ARDCore"],
            path: "Tests/ARDCoreTests"
        ),
        .testTarget(
            name: "MacARDTests",
            dependencies: ["MacARD", "ARDCore"],
            path: "Tests/MacARDTests"
        )
    ]
)
