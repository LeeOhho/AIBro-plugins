// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "MarketTrendsPlugin",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "aibro-plugin-market-trends", targets: ["MarketTrendsPlugin"]),
    ],
    targets: [
        .target(
            name: "MarketTrendsCore"
        ),
        .executableTarget(
            name: "MarketTrendsPlugin",
            dependencies: ["MarketTrendsCore"]
        ),
        .testTarget(
            name: "MarketTrendsPluginTests",
            dependencies: ["MarketTrendsCore"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
