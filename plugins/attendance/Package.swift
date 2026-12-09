// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AttendancePlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-attendance", targets: ["AttendancePlugin"]),
    ],
    targets: [
        .target(
            name: "AttendanceCore",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("OSLog"),
            ]
        ),
        .executableTarget(
            name: "AttendancePlugin",
            dependencies: ["AttendanceCore"]
        ),
        .testTarget(
            name: "AttendancePluginTests",
            dependencies: ["AttendanceCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
