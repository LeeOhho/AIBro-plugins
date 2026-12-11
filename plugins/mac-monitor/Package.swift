// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "MacMonitorPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-mac-monitor", targets: ["MacMonitorPlugin"]),
    ],
    targets: [
        .target(
            name: "MacMonitorCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("SystemConfiguration"),
                .linkedFramework("CoreGraphics"),
                .linkedLibrary("sqlite3"),
            ]
        ),
        .executableTarget(
            name: "MacMonitorPlugin",
            dependencies: ["MacMonitorCore"]
        ),
        .testTarget(
            name: "MacMonitorPluginTests",
            dependencies: ["MacMonitorCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
