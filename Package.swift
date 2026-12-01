// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "LiveSpeechKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v26),
    ],
    products: [
        .library(
            name: "LiveSpeechKit",
            targets: ["LiveSpeechKit"]
        ),
    ],
    targets: [
        .target(
            name: "LiveSpeechKit",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "LiveSpeechKitTests",
            dependencies: ["LiveSpeechKit"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
