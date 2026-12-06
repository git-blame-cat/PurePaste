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
        .package(url: "https://github.com/facebook/zstd.git", exact: "1.5.7"),
        .package(url: "https://github.com/apple/swift-asn1.git", .upToNextMajor(from: "1.3.0")),
        .package(url: "https://github.com/apple/swift-certificates.git", .upToNextMajor(from: "1.21.0")),
        .package(url: "https://github.com/apple/swift-nio.git", .upToNextMajor(from: "2.86.0")),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", .upToNextMajor(from: "2.29.0"))
    ],
    targets: [
        .executableTarget(
            name: "PurePaste",
            dependencies: [
                .product(name: "libzstd", package: "zstd"),
                .product(name: "SwiftASN1", package: "swift-asn1"),
                .product(name: "X509", package: "swift-certificates"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOTLS", package: "swift-nio"),
                .product(name: "NIOSSL", package: "swift-nio-ssl")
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
