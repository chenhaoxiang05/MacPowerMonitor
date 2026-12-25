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
            name: "MacPowerMonitorTelemetry",
            targets: ["MacPowerMonitorTelemetry"]
        ),
        .library(
            name: "MacPowerMonitorCore",
            targets: ["MacPowerMonitorCore"]
        ),
        .executable(
            name: "MacPowerMonitor",
            targets: ["MacPowerMonitor"]
        ),
        .executable(
            name: "MacPowerMonitorDashboard",
            targets: ["MacPowerMonitorDashboard"]
        )
    ],
    targets: [
        // Pure hardware telemetry + models + IPC + CSV/JSON export.
        // Intentionally links ZERO AppKit, SwiftUI, Charts, or Metal.
        .target(
            name: "MacPowerMonitorTelemetry",
            path: "Sources/MacPowerMonitorTelemetry",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        // SwiftUI dashboard views + ObservableObject store + NSSavePanel export.
        .target(
            name: "MacPowerMonitorCore",
            dependencies: ["MacPowerMonitorTelemetry"],
            path: "Sources/MacPowerMonitorCore",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreFoundation")
            ]
        ),
        // Ultra-lean pure-AppKit menu bar resident agent (NO SwiftUI / Charts / Metal / CoreSVG).
        .executableTarget(
            name: "MacPowerMonitor",
            dependencies: ["MacPowerMonitorTelemetry"],
            path: "Sources/MacPowerMonitorAgent",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit")
            ]
        ),
        // On-demand SwiftUI + Swift Charts dashboard helper (exits cleanly on window close).
        .executableTarget(
            name: "MacPowerMonitorDashboard",
            dependencies: ["MacPowerMonitorCore"],
            path: "Sources/MacPowerMonitorDashboard"
        ),
        .testTarget(
            name: "MacPowerMonitorTests",
            dependencies: ["MacPowerMonitorCore", "MacPowerMonitorTelemetry"],
            path: "Tests/MacPowerMonitorTests"
        )
    ]
)
