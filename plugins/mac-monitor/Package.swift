// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "MacMonitorPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-mac-monitor", targets: ["MacMonitorPlugin"]),
    ],
    targets: [
        .executableTarget(
            name: "MacMonitorPlugin",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
