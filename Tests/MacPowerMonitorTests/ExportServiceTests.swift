import Foundation
import XCTest
@testable import MacPowerMonitorCore

final class ExportServiceTests: XCTestCase {

    private func makeSampleFixtures() -> (HardwareProfile, SessionStats, [PowerSample]) {
        let profile = HardwareProfile(
            chipName: "Apple M6",
            modelIdentifier: "Mac18,5",
            totalCores: 12,
            coreTiers: [
                CoreTier(name: "Super", count: 2, perfLevel: 0),
                CoreTier(name: "Performance", count: 4, perfLevel: 1),
                CoreTier(name: "Efficiency", count: 6, perfLevel: 2)
            ],
            totalMemoryGB: 32,
            osVersion: "macOS 27.4"
        )

        let baseTime = Date(timeIntervalSince1970: 1_760_000_000)
        let sample1 = PowerSample(
            timestamp: baseTime,
            totalSystemWatts: 24.5,
            socPackageWatts: 9.2,
            cpuWatts: 4.1,
            gpuWatts: 2.3,
            aneWatts: 0.4,
            dramWatts: 1.8,
            otherSocWatts: 0.6,
            cpuClusterWatts: ["Super": 1.8, "Performance": 1.5, "Efficiency": 0.8],
            wallEstimateWatts: 27.0,
            adapterLossWatts: 2.5,
            systemVoltageV: 12.05,
            systemCurrentA: 2.03,
            cpuUsagePercent: 18.4,
            gpuUsagePercent: 11.2,
            gpuRendererPercent: 9.5,
            gpuTilerPercent: 4.0,
            gpuMemoryUsedMB: 1024.5,
            thermalState: .nominal,
            temperatures: [
                SensorReading(id: "cpu0", name: "CPU Die", category: .cpu, valueCelsius: 48.2),
                SensorReading(id: "gpu0", name: "GPU Die", category: .gpu, valueCelsius: 44.0)
            ],
            fans: [],
            powerSource: PowerSourceInfo(
                isDesktopMac: true,
                externalConnected: true,
                isCharging: false,
                systemPowerInWatts: 24.5,
                systemLoadWatts: 24.1,
                systemVoltageInV: 12.05,
                systemCurrentInA: 2.03
            ),
            topProcesses: [
                ProcessEnergyInfo(
                    pid: 4242,
                    name: "Xcode, \"Build\" Helper",
                    bundleIdentifier: "com.apple.dt.Xcode",
                    cpuPercent: 45.2,
                    wakeupsPerSec: 120.0,
                    memoryMB: 812.0,
                    energyImpact: 52.0,
                    estimatedWatts: 3.125
                )
            ],
            backendStatus: TelemetryBackendStatus(
                ioReportAvailable: true,
                ioReportChannelsSummary: "Energy Model",
                powerTelemetryAvailable: true,
                smcAvailable: true,
                smcSensorCount: 12,
                gpuStatsAvailable: true
            )
        )

        let sample2 = PowerSample(
            timestamp: baseTime.addingTimeInterval(2.0),
            totalSystemWatts: 32.0,
            socPackageWatts: 15.0,
            cpuWatts: 8.0,
            gpuWatts: 4.5,
            aneWatts: 0.5,
            dramWatts: 2.0,
            otherSocWatts: 0.0,
            cpuUsagePercent: 35.0,
            gpuUsagePercent: 22.0,
            thermalState: .fair,
            powerSource: PowerSourceInfo(
                isDesktopMac: false,
                externalConnected: false,
                isCharging: false,
                batteryPercent: 84.5
            ),
            topProcesses: [
                ProcessEnergyInfo(
                    pid: 99,
                    name: "WindowServer",
                    cpuPercent: 12.0,
                    estimatedWatts: 1.5
                )
            ]
        )

        let stats = SessionStats(
            startTime: baseTime,
            sampleCount: 2,
            elapsedSeconds: 2.0,
            avgSystemWatts: 28.25,
            peakSystemWatts: 32.0,
            minSystemWatts: 24.5,
            avgSocWatts: 12.1,
            peakSocWatts: 15.0,
            totalEnergyWh: 0.01569,
            estimatedCost: 0.0000094,
            electricityRatePerKWh: 0.6,
            currencySymbol: "¥"
        )

        return (profile, stats, [sample1, sample2])
    }

    func testCSVSerializationHeadersEscapingAndRows() {
        let (_, _, samples) = makeSampleFixtures()
        let csv = ExportService.generateCSV(samples: samples)
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)

        XCTAssertEqual(lines.count, 3, "Expected header plus 2 data rows")

        let headerColumns = lines[0].split(separator: ",").map(String.init)
        XCTAssertEqual(headerColumns.count, 26)
        XCTAssertEqual(headerColumns.first, "timestamp")
        XCTAssertEqual(headerColumns[1], "total_system_w")
        XCTAssertEqual(headerColumns[2], "soc_package_w")
        XCTAssertEqual(headerColumns[20], "is_desktop_mac")
        XCTAssertEqual(headerColumns[24], "top_process")
        XCTAssertEqual(headerColumns[25], "top_process_w")

        // Verify CSV escaping of comma & quotes in process name
        XCTAssertTrue(lines[1].contains("\"Xcode, \"\"Build\"\" Helper\""), "Process name with commas/quotes must be RFC 4180 escaped")
        XCTAssertTrue(lines[1].contains(",24.500,9.200,4.100,2.300,0.400,1.800,0.600,"))
        XCTAssertTrue(lines[1].contains(",true,true,false,"))

        // Second row is MacBook battery mode
        XCTAssertTrue(lines[2].contains(",false,false,false,84.5,WindowServer,1.500"))
    }

    func testCSVSerializationEmptySamplesHasHeaderOnly() {
        let csv = ExportService.generateCSV(samples: [])
        let lines = csv.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)
        XCTAssertTrue(lines[0].hasPrefix("timestamp,total_system_w,"))
    }

    func testJSONSerializationRoundTrip() throws {
        let (profile, stats, samples) = makeSampleFixtures()
        let data = try ExportService.generateJSON(
            samples: samples,
            hardwareProfile: profile,
            sessionStats: stats
        )
        XCTAssertGreaterThan(data.count, 100)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ExportService.ExportPayload.self, from: data)

        XCTAssertEqual(decoded.hardwareProfile.chipName, "Apple M6")
        XCTAssertEqual(decoded.hardwareProfile.totalCores, 12)
        XCTAssertEqual(decoded.sessionStats.sampleCount, 2)
        XCTAssertEqual(decoded.sessionStats.peakSystemWatts, 32.0, accuracy: 0.001)
        XCTAssertEqual(decoded.samples.count, 2)
        XCTAssertEqual(decoded.samples[0].totalSystemWatts, 24.5, accuracy: 0.001)
        XCTAssertEqual(decoded.samples[0].topProcesses.first?.name, "Xcode, \"Build\" Helper")
        XCTAssertEqual(decoded.samples[1].powerSource.isDesktopMac, false)
        XCTAssertEqual(decoded.samples[1].powerSource.batteryPercent ?? 0, 84.5, accuracy: 0.001)
    }
}
