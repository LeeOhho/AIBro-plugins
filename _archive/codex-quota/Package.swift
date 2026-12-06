// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "CodexQuotaPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-codex-quota", targets: ["CodexQuotaPlugin"]),
    ],
    targets: [
        .executableTarget(
            name: "CodexQuotaPlugin",
            linkerSettings: [.linkedFramework("Security")]
        ),
    ],
    swiftLanguageModes: [.v6]
)
