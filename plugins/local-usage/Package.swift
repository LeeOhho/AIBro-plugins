// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "LocalUsagePlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-local-usage", targets: ["LocalUsagePlugin"]),
    ],
    targets: [
        .target(name: "AIBroDomain"),
        .target(
            name: "UsageEngine",
            dependencies: ["AIBroDomain"],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "LocalUsagePlugin",
            dependencies: ["AIBroDomain", "UsageEngine"]
        ),
        .testTarget(
            name: "UsageEngineTests",
            dependencies: ["AIBroDomain", "UsageEngine"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
