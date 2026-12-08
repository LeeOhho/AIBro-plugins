// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "CustomTriggersPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-custom-triggers", targets: ["CustomTriggersPlugin"]),
    ],
    targets: [
        .target(
            name: "CustomTriggersCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreServices"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        .executableTarget(
            name: "CustomTriggersPlugin",
            dependencies: ["CustomTriggersCore"]
        ),
        .testTarget(
            name: "CustomTriggersPluginTests",
            dependencies: ["CustomTriggersCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
