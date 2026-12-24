// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacPowerMonitor",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MacPowerMonitorCore",
            targets: ["MacPowerMonitorCore"]
        ),
        .executable(
            name: "MacPowerMonitor",
            targets: ["MacPowerMonitor"]
        )
    ],
    targets: [
        .target(
            name: "MacPowerMonitorCore",
            path: "Sources/MacPowerMonitorCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "MacPowerMonitor",
            dependencies: ["MacPowerMonitorCore"],
            path: "Sources/MacPowerMonitor"
        ),
        .testTarget(
            name: "MacPowerMonitorTests",
            dependencies: ["MacPowerMonitorCore"],
            path: "Tests/MacPowerMonitorTests"
        )
    ]
)
