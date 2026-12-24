import Foundation
import XCTest
@testable import MacPowerMonitorCore

final class PowerTelemetryIntegrationTests: XCTestCase {

    func testLiveAppleM6HardwareProfile() {
        let engine = PowerTelemetryEngine()
        let profile = engine.readHardwareProfile()

        XCTAssertTrue(
            profile.chipName.contains("Apple M6"),
            "Expected Apple M6 chip name, got: '\(profile.chipName)'"
        )
        XCTAssertEqual(profile.totalCores, 12, "Expected 12 total cores on this Apple M6 Mac")
        XCTAssertGreaterThan(profile.totalMemoryGB, 0, "Expected positive system memory")
        XCTAssertFalse(profile.modelIdentifier.isEmpty, "Expected non-empty model identifier")
        XCTAssertFalse(profile.osVersion.isEmpty, "Expected non-empty OS version")

        if !profile.coreTiers.isEmpty {
            let tierSum = profile.coreTiers.reduce(0) { $0 + $1.count }
            XCTAssertEqual(tierSum, profile.totalCores, "Core tier counts should sum to totalCores")
        }
    }

    func testLivePowerTelemetrySamplingOnAppleM6() async throws {
        let engine = PowerTelemetryEngine()

        // Warm-up baseline sample + 3 timed delta samples separated by ~0.6s
        let warmup = await engine.sample()
        XCTAssertTrue(warmup.totalSystemWatts.isFinite)

        var samples: [PowerSample] = []
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 600_000_000)
            let sample = await engine.sample()
            samples.append(sample)
        }

        XCTAssertEqual(samples.count, 3)

        for (idx, sample) in samples.enumerated() {
            let tag = "sample[\(idx)]"

            // Total system power must be live, positive, and realistic (2W - 250W)
            XCTAssertGreaterThan(sample.totalSystemWatts, 2.0, "\(tag): totalSystemWatts (\(sample.totalSystemWatts)W) should be > 2W")
            XCTAssertLessThan(sample.totalSystemWatts, 250.0, "\(tag): totalSystemWatts (\(sample.totalSystemWatts)W) should be < 250W")

            // SoC package power via IOReport must be live and positive
            XCTAssertGreaterThan(sample.socPackageWatts, 0.0, "\(tag): socPackageWatts should be > 0 (IOReport live)")
            XCTAssertLessThan(sample.socPackageWatts, 200.0, "\(tag): socPackageWatts should be realistic (< 200W)")

            // Subsystems must be finite & non-negative
            XCTAssertGreaterThanOrEqual(sample.cpuWatts, 0.0, "\(tag): cpuWatts must be >= 0")
            XCTAssertGreaterThanOrEqual(sample.gpuWatts, 0.0, "\(tag): gpuWatts must be >= 0")
            XCTAssertGreaterThanOrEqual(sample.aneWatts, 0.0, "\(tag): aneWatts must be >= 0")
            XCTAssertGreaterThanOrEqual(sample.dramWatts, 0.0, "\(tag): dramWatts must be >= 0")

            // CPU & GPU utilization bounds
            XCTAssertTrue((0.0...100.0).contains(sample.cpuUsagePercent), "\(tag): cpuUsagePercent out of range: \(sample.cpuUsagePercent)")
            XCTAssertTrue((0.0...100.0).contains(sample.gpuUsagePercent), "\(tag): gpuUsagePercent out of range: \(sample.gpuUsagePercent)")

            // Top processes populated with valid names and PIDs
            XCTAssertFalse(sample.topProcesses.isEmpty, "\(tag): topProcesses should not be empty")
            for proc in sample.topProcesses {
                XCTAssertGreaterThan(proc.pid, 0, "\(tag): process PID must be > 0")
                XCTAssertFalse(proc.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, "\(tag): process name must be non-empty")
                XCTAssertGreaterThanOrEqual(proc.cpuPercent, 0.0)
                XCTAssertGreaterThanOrEqual(proc.estimatedWatts, 0.0)
            }

            // Desktop Mac (Mac18,5) PowerTelemetryData checks
            XCTAssertTrue(sample.powerSource.isDesktopMac, "\(tag): Mac18,5 must be detected as desktop Mac")
            XCTAssertTrue(sample.powerSource.externalConnected, "\(tag): desktop Mac must have external AC connected")
            XCTAssertGreaterThan(sample.powerSource.systemVoltageInV ?? 0, 0.0, "\(tag): systemVoltageInV must be > 0")
            XCTAssertGreaterThan(sample.powerSource.systemPowerInWatts ?? 0, 0.0, "\(tag): systemPowerInWatts must be > 0")

            // Temperature sanity check (any reported sensors must be physically valid 5°C..120°C)
            for sensor in sample.temperatures {
                XCTAssertTrue(
                    (5.0...120.0).contains(sensor.valueCelsius),
                    "\(tag): temperature sensor \(sensor.name) out of physical range: \(sensor.valueCelsius)°C"
                )
            }

            // Fan sanity check
            for fan in sample.fans {
                XCTAssertGreaterThanOrEqual(fan.currentRPM, 0.0)
                XCTAssertGreaterThanOrEqual(fan.maxRPM, 0.0)
            }

            // Backends reported active on this host
            XCTAssertTrue(sample.backendStatus.ioReportAvailable, "\(tag): IOReport should be available on Apple M6")
            XCTAssertTrue(sample.backendStatus.powerTelemetryAvailable, "\(tag): PowerTelemetryData should be available on Apple M6")
            XCTAssertTrue(sample.backendStatus.smcAvailable, "\(tag): AppleSMC should be available rootless on Apple M6")
            XCTAssertTrue(sample.backendStatus.gpuStatsAvailable, "\(tag): IOAccelerator GPU stats should be available on Apple M6")
            XCTAssertFalse(sample.temperatures.isEmpty, "\(tag): Expected live SMC/HID temperature sensors on Apple M6")
        }

        // Verify at least one sampled process reports non-zero wakeup rate across the 3 live samples
        let maxWakeups = samples.flatMap(\.topProcesses).map(\.wakeupsPerSec).max() ?? 0
        XCTAssertGreaterThan(maxWakeups, 0.0, "Expected non-zero live process wakeup rates across samples")
    }
}
