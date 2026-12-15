// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "CastTap",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(
            name: "CastTapCore",
            targets: ["CastTapCore"]
        ),
        .executable(
            name: "CastTap",
            targets: ["CastTapApp"]
        )
    ],
    targets: [
        .target(
            name: "COpusShim",
            path: "Sources/COpusShim",
            publicHeadersPath: "include"
        ),
        .target(
            name: "CastTapCore",
            dependencies: ["COpusShim"],
            path: "Sources/CastTapCore",
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Network"),
                .linkedFramework("Foundation"),
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "CastTapApp",
            dependencies: ["CastTapCore"],
            path: "Sources/CastTapApp",
            exclude: ["Resources"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "CastTapCoreTests",
            dependencies: ["CastTapCore"],
            path: "Tests/CastTapCoreTests"
        )
    ]
)
