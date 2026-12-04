// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PurePaste",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "PurePaste", targets: ["PurePaste"])
    ],
    targets: [
        .executableTarget(
            name: "PurePaste",
            path: "Sources/PurePaste",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CryptoKit"),
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("Carbon"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("CoreImage")
            ]
        )
    ]
)
