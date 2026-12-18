// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "LocalUsagePlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-local-usage", targets: ["LocalUsagePlugin"]),
    ],
    dependencies: [
        .package(url: "https://github.com/meta/zstd.git", exact: "1.6.0"),
    ],
    targets: [
        .target(name: "AIBroDomain"),
        .target(
            name: "UsageEngine",
            dependencies: ["AIBroDomain", .product(name: "libzstd", package: "zstd")],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "LocalUsagePlugin",
            dependencies: ["AIBroDomain", "UsageEngine"]
        ),
        .testTarget(
            name: "UsageEngineTests",
            dependencies: ["AIBroDomain", "UsageEngine", .product(name:"libzstd",package:"zstd")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
