// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "AITasksPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-ai-tasks", targets: ["AITasksPlugin"]),
    ],
    targets: [
        .target(
            name: "AITasksCore",
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "AITasksPlugin",
            dependencies: ["AITasksCore"]
        ),
        .testTarget(
            name: "AITasksPluginTests",
            dependencies: ["AITasksCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
