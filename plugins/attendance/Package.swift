// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AttendancePlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-attendance", targets: ["AttendancePlugin"]),
    ],
    targets: [
        .target(name: "AttendanceArchiveReader"),
        .target(
            name: "AttendanceCore",
            dependencies: ["AttendanceArchiveReader"],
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
        .executableTarget(
            name: "AttendanceArchiveTestProbe",
            dependencies: ["AttendanceArchiveReader"],
            path: "Tests/ArchiveProbe"
        ),
        .testTarget(
            name: "AttendancePluginTests",
            dependencies: ["AttendanceCore", "AttendanceArchiveTestProbe"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
