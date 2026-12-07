// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "PurePaste",
    platforms: [
        .macOS("26.0")
    ],
    products: [
        .executable(name: "PurePaste", targets: ["PurePaste"])
    ],
    dependencies: [
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7")
    ],
    targets: [
        .executableTarget(
            name: "PurePaste",
            dependencies: [
                .product(name: "libzstd", package: "zstd")
            ],
            path: "Sources/PurePaste",
            resources: [
                .process("Storage/schema.sql")
            ],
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
