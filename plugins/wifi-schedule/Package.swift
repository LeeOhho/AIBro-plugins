// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "WifiSchedulePlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-wifi-schedule", targets: ["WifiSchedulePlugin"]),
    ],
    targets: [
        .target(
            name: "WifiScheduleCore",
            linkerSettings: [
                .linkedFramework("CoreWLAN"),
            ]
        ),
        .executableTarget(
            name: "WifiSchedulePlugin",
            dependencies: ["WifiScheduleCore"]
        ),
        .testTarget(
            name: "WifiSchedulePluginTests",
            dependencies: ["WifiScheduleCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
