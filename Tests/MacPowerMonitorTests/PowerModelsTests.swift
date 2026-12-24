import Foundation
import XCTest
@testable import MacPowerMonitorCore

final class PowerModelsTests: XCTestCase {

    // MARK: - Desktop vs MacBook Adaptation

    func testPowerSourceStatusSummaryDesktopMac() {
        let desktop = PowerSourceInfo(
            isDesktopMac: true,
            externalConnected: true,
            isCharging: false,
            batteryPercent: nil,
            systemPowerInWatts: 22.5,
            systemLoadWatts: 21.8,
            systemVoltageInV: 12.1,
            systemCurrentInA: 1.85,
            wallEstimateWatts: 25.0,
            adapterEfficiencyLossWatts: 2.5
        )
        XCTAssertTrue(desktop.isDesktopMac)
        XCTAssertEqual(desktop.statusSummary, "桌面交流供电")
        XCTAssertNil(desktop.batteryPercent)
        XCTAssertEqual(desktop.systemPowerInWatts, 22.5)
    }

    func testPowerSourceStatusSummaryMacBookModes() {
        let onBattery = PowerSourceInfo(
            isDesktopMac: false,
            externalConnected: false,
            isCharging: false,
            batteryPercent: 68.0,
            batteryPowerWatts: -14.2,
            batteryVoltageV: 11.8,
            batteryAmperageA: -1.2,
            batteryTempC: 31.5,
            cycleCount: 120,
            healthPercent: 95.0,
            timeRemainingMinutes: 240
        )
        XCTAssertFalse(onBattery.isDesktopMac)
        XCTAssertEqual(onBattery.statusSummary, "电池供电中")

        let charging = PowerSourceInfo(
            isDesktopMac: false,
            externalConnected: true,
            isCharging: true,
            batteryPercent: 55.0,
            adapterWatts: 96.0
        )
        XCTAssertEqual(charging.statusSummary, "交流充电中")

        let fullOnAC = PowerSourceInfo(
            isDesktopMac: false,
            externalConnected: true,
            isCharging: false,
            batteryPercent: 100.0,
            adapterWatts: 96.0
        )
        XCTAssertEqual(fullOnAC.statusSummary, "交流供电 · 已充满")

        let holdChargeOnAC = PowerSourceInfo(
            isDesktopMac: false,
            externalConnected: true,
            isCharging: false,
            batteryPercent: 80.0,
            adapterWatts: 96.0
        )
        XCTAssertEqual(holdChargeOnAC.statusSummary, "交流适配器供电")
    }

    // MARK: - PowerSample Computed Properties

    func testPowerSampleComputedMetrics() {
        let sample = PowerSample(
            totalSystemWatts: 30.0,
            socPackageWatts: 12.5,
            temperatures: [
                SensorReading(id: "cpu0", name: "CPU Core 0", category: .cpu, valueCelsius: 50.0),
                SensorReading(id: "gpu0", name: "GPU Die", category: .gpu, valueCelsius: 60.0),
                SensorReading(id: "soc0", name: "SoC Die", category: .soc, valueCelsius: 55.0),
                SensorReading(id: "amb0", name: "Ambient", category: .ambient, valueCelsius: 28.0)
            ]
        )

        XCTAssertEqual(sample.unattributedSystemWatts, 17.5, accuracy: 0.001)
        XCTAssertEqual(sample.peakTemperatureCelsius ?? 0, 60.0, accuracy: 0.001)
        // Average of CPU(50), GPU(60), SoC(55) = 55.0 (Ambient excluded because SoC sensors exist)
        XCTAssertEqual(sample.averageSocTemperatureCelsius ?? 0, 55.0, accuracy: 0.001)

        // When SoC > Total, unattributed clamps to 0
        let clamped = PowerSample(totalSystemWatts: 10.0, socPackageWatts: 12.0)
        XCTAssertEqual(clamped.unattributedSystemWatts, 0.0, accuracy: 0.001)
        XCTAssertNil(clamped.peakTemperatureCelsius)
        XCTAssertNil(clamped.averageSocTemperatureCelsius)

        // Fallback when only non-SoC sensors exist
        let ambientOnly = PowerSample(
            temperatures: [
                SensorReading(id: "ssd0", name: "SSD", category: .ssd, valueCelsius: 40.0),
                SensorReading(id: "amb0", name: "Ambient", category: .ambient, valueCelsius: 30.0)
            ]
        )
        XCTAssertEqual(ambientOnly.averageSocTemperatureCelsius ?? 0, 35.0, accuracy: 0.001)
    }

    // MARK: - FanReading, CoreTier, HardwareProfile, NavigationTab

    func testFanReadingSpeedPercent() {
        let mid = FanReading(id: 0, name: "Fan 0", currentRPM: 3000, minRPM: 1000, maxRPM: 5000)
        XCTAssertEqual(mid.speedPercent, 50.0, accuracy: 0.001)

        let zero = FanReading(id: 1, name: "Fan 1", currentRPM: 0, minRPM: 1200, maxRPM: 5000)
        XCTAssertEqual(zero.speedPercent, 0.0, accuracy: 0.001)

        let over = FanReading(id: 2, name: "Fan 2", currentRPM: 6500, minRPM: 1200, maxRPM: 5000)
        XCTAssertEqual(over.speedPercent, 100.0, accuracy: 0.001)

        let noMax = FanReading(id: 3, name: "Fan 3", currentRPM: 1000, minRPM: 0, maxRPM: 0)
        XCTAssertEqual(noMax.speedPercent, 0.0, accuracy: 0.001)
    }

    func testHardwareProfileCoreTopologyAndLocalization() {
        let tiers = [
            CoreTier(name: "Super", count: 2, perfLevel: 0),
            CoreTier(name: "Performance", count: 4, perfLevel: 1),
            CoreTier(name: "Efficiency", count: 6, perfLevel: 2)
        ]
        XCTAssertEqual(tiers[0].localizedName, "超大核")
        XCTAssertEqual(tiers[1].localizedName, "性能核")
        XCTAssertEqual(tiers[2].localizedName, "能效核")

        let profile = HardwareProfile(
            chipName: "Apple M6",
            modelIdentifier: "Mac18,5",
            totalCores: 12,
            coreTiers: tiers,
            totalMemoryGB: 32,
            osVersion: "Version 27.4"
        )
        XCTAssertEqual(profile.coreTopologySummary, "12 核 (2 Super + 4 Performance + 6 Efficiency)")
    }

    func testNavigationTabCLIParsing() {
        XCTAssertEqual(NavigationTab(cliArgument: "overview"), .overview)
        XCTAssertEqual(NavigationTab(cliArgument: "PROCESSES"), .processes)
        XCTAssertEqual(NavigationTab(cliArgument: " hardware "), .hardware)
        XCTAssertEqual(NavigationTab(cliArgument: "settings"), .settings)
        XCTAssertEqual(NavigationTab(cliArgument: "session"), .settings)
        XCTAssertNil(NavigationTab(cliArgument: "unknown"))
    }

    func testThermalStateMapping() {
        XCTAssertEqual(ThermalStateLevel(processInfoState: .nominal), .nominal)
        XCTAssertEqual(ThermalStateLevel(processInfoState: .fair), .fair)
        XCTAssertEqual(ThermalStateLevel(processInfoState: .serious), .serious)
        XCTAssertEqual(ThermalStateLevel(processInfoState: .critical), .critical)
    }

    func testPowerHistoryPointConversionAndCompactFootprint() {
        let now = Date(timeIntervalSince1970: 1_760_000_123)
        let sample = PowerSample(
            timestamp: now,
            totalSystemWatts: 22.4,
            socPackageWatts: 11.2,
            cpuWatts: 6.1,
            gpuWatts: 2.0,
            aneWatts: 0.3,
            dramWatts: 0.9,
            otherSocWatts: 1.9,
            wallEstimateWatts: 25.0,
            adapterLossWatts: 2.6,
            systemVoltageV: 12.58,
            systemCurrentA: 1.78,
            cpuUsagePercent: 25.5,
            gpuUsagePercent: 8.0,
            gpuMemoryUsedMB: 512.0,
            thermalState: .fair,
            temperatures: [
                SensorReading(id: "c1", name: "CPU", category: .cpu, valueCelsius: 60.0),
                SensorReading(id: "g1", name: "GPU", category: .gpu, valueCelsius: 50.0)
            ],
            powerSource: PowerSourceInfo(
                isDesktopMac: false,
                externalConnected: true,
                isCharging: true,
                batteryPercent: 77.5,
                batteryPowerWatts: 15.0
            )
        )

        let point = sample.toHistoryPoint()
        XCTAssertEqual(point.id, now)
        XCTAssertEqual(point.timestamp, now)
        XCTAssertEqual(point.totalSystemWatts, 22.4, accuracy: 0.001)
        XCTAssertEqual(point.socPackageWatts, 11.2, accuracy: 0.001)
        XCTAssertEqual(point.cpuWatts, 6.1, accuracy: 0.001)
        XCTAssertEqual(point.gpuWatts, 2.0, accuracy: 0.001)
        XCTAssertEqual(point.aneWatts, 0.3, accuracy: 0.001)
        XCTAssertEqual(point.dramWatts, 0.9, accuracy: 0.001)
        XCTAssertEqual(point.otherSocWatts, 1.9, accuracy: 0.001)
        XCTAssertEqual(point.wallEstimateWatts, 25.0, accuracy: 0.001)
        XCTAssertEqual(point.adapterLossWatts, 2.6, accuracy: 0.001)
        XCTAssertEqual(point.systemVoltageV, 12.58, accuracy: 0.001)
        XCTAssertEqual(point.systemCurrentA, 1.78, accuracy: 0.001)
        XCTAssertEqual(point.maxTemperatureC ?? 0, 60.0, accuracy: 0.001)
        XCTAssertEqual(point.averageTemperatureC ?? 0, 55.0, accuracy: 0.001)
        XCTAssertEqual(point.thermalState, .fair)
        XCTAssertFalse(point.isDesktopMac)
        XCTAssertTrue(point.externalConnected)
        XCTAssertTrue(point.isCharging)
        XCTAssertEqual(point.batteryPercent ?? 0, 77.5, accuracy: 0.001)
        XCTAssertEqual(point.batteryPowerWatts ?? 0, 15.0, accuracy: 0.001)

        // Verify compact pure-value memory layout (<= 256 bytes per history point)
        XCTAssertLessThanOrEqual(MemoryLayout<PowerHistoryPoint>.stride, 256)
        XCTAssertEqual(SamplingDetailLevel.allCases, [.minimal, .popover, .full])
    }
}
