import Foundation
import XCTest
@testable import MacPowerMonitorCore

final class PowerTelemetryIntegrationTests: XCTestCase {

    // Keep machine-specific sensor and latency checks independent of the
    // telemetry implementation so a regression cannot silently skip them.
    private func hostModel() throws -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        var size = buffer.count
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            throw POSIXError(.EIO)
        }
        return String(decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private func requireReferenceDesktop() throws {
        let model = try hostModel()
        try XCTSkipUnless(model == "Mac18,5", "Requires the Mac18,5 desktop sensor layout, found \(model)")
    }

    func testLiveHardwareProfile() throws {
        let profile = PowerTelemetryEngine().readHardwareProfile()
        XCTAssertEqual(profile.modelIdentifier, try hostModel())
        XCTAssertFalse(profile.chipName.isEmpty)
        XCTAssertGreaterThan(profile.totalCores, 0)
        if profile.modelIdentifier == "Mac18,5" {
            XCTAssertTrue(profile.chipName.contains("Apple M6"))
            XCTAssertEqual(profile.totalCores, 12)
        }
        XCTAssertGreaterThan(profile.totalMemoryGB, 0, "Expected positive system memory")
        XCTAssertFalse(profile.modelIdentifier.isEmpty, "Expected non-empty model identifier")
        XCTAssertFalse(profile.osVersion.isEmpty, "Expected non-empty OS version")

        if !profile.coreTiers.isEmpty {
            let tierSum = profile.coreTiers.reduce(0) { $0 + $1.count }
            XCTAssertEqual(tierSum, profile.totalCores, "Core tier counts should sum to totalCores")
        }
    }

    func testLiveMinimalSamplingAcrossHardware() {
        let engine = PowerTelemetryEngine()
        for _ in 0..<2 {
            let sample = engine.sampleSync(detail: .minimal)
            for watts in [sample.totalSystemWatts, sample.socPackageWatts, sample.cpuWatts, sample.gpuWatts] {
                XCTAssertTrue(watts.isFinite)
                XCTAssertGreaterThanOrEqual(watts, 0)
            }
            XCTAssertTrue(sample.topProcesses.isEmpty)
            XCTAssertTrue(sample.temperatures.isEmpty)
            XCTAssertTrue(sample.fans.isEmpty)
            engine.resetSamplingBaselines()
        }
    }

    func testLivePowerTelemetrySamplingOnAppleM6() async throws {
        try requireReferenceDesktop()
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

    func testTieredSamplingMinimalPopoverFullAndLatencyOnAppleM6() async throws {
        try requireReferenceDesktop()
        let engine = PowerTelemetryEngine()

        // 1. Warm up in full mode
        _ = await engine.sample(detail: .full)
        try await Task.sleep(nanoseconds: 350_000_000)

        let fullStart = DispatchTime.now().uptimeNanoseconds
        let fullSample = await engine.sample(detail: .full)
        let fullMs = Double(DispatchTime.now().uptimeNanoseconds - fullStart) / 1_000_000.0

        XCTAssertGreaterThan(fullSample.totalSystemWatts, 2.0)
        XCTAssertGreaterThan(fullSample.socPackageWatts, 0.0)
        XCTAssertFalse(fullSample.topProcesses.isEmpty)
        XCTAssertFalse(fullSample.temperatures.isEmpty)

        // 2. Switch to .minimal (background mode): skips processes, temps, fans, GPU scan
        var minimalDurationsMs: [Double] = []
        var lastMinimal = PowerSample()
        for _ in 0..<3 {
            try await Task.sleep(nanoseconds: 250_000_000)
            let start = DispatchTime.now().uptimeNanoseconds
            let s = await engine.sample(detail: .minimal)
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000.0
            minimalDurationsMs.append(elapsedMs)
            lastMinimal = s

            XCTAssertGreaterThan(s.totalSystemWatts, 2.0, "minimal mode must still report live totalSystemWatts")
            XCTAssertLessThan(s.totalSystemWatts, 250.0)
            XCTAssertGreaterThan(s.socPackageWatts, 0.0, "minimal mode must still report live socPackageWatts")
            XCTAssertTrue(s.topProcesses.isEmpty, "minimal mode must skip process scanning")
            XCTAssertTrue(s.temperatures.isEmpty, "minimal mode must skip full temperature array")
            XCTAssertTrue(s.fans.isEmpty, "minimal mode must skip fan queries")
            XCTAssertTrue(s.powerSource.isDesktopMac)
        }

        let avgMinimalMs = minimalDurationsMs.reduce(0, +) / Double(minimalDurationsMs.count)
        XCTAssertLessThan(avgMinimalMs, 50.0, "minimal mode should stay very fast (got \(avgMinimalMs)ms)")
        XCTAssertGreaterThan(lastMinimal.totalSystemWatts, 2.0)

        // 3. Step up to .popover mode: wattage + lightweight temps + small top process list, no fans
        try await Task.sleep(nanoseconds: 350_000_000)
        _ = await engine.sample(detail: .popover)
        try await Task.sleep(nanoseconds: 350_000_000)
        let popoverSample = await engine.sample(detail: .popover)

        XCTAssertGreaterThan(popoverSample.totalSystemWatts, 2.0)
        XCTAssertGreaterThan(popoverSample.socPackageWatts, 0.0)
        XCTAssertFalse(popoverSample.topProcesses.isEmpty, "popover mode should return top processes")
        XCTAssertLessThanOrEqual(popoverSample.topProcesses.count, 5, "popover mode should cap topProcesses to <= 5")
        XCTAssertTrue(popoverSample.fans.isEmpty, "popover mode should skip fan queries")

        // 4. Return to .full mode: verify clean recovery after minimal cache reset
        try await Task.sleep(nanoseconds: 350_000_000)
        let recoveredFull = await engine.sample(detail: .full)
        XCTAssertGreaterThan(recoveredFull.totalSystemWatts, 2.0)
        XCTAssertFalse(recoveredFull.topProcesses.isEmpty)
        XCTAssertFalse(recoveredFull.temperatures.isEmpty)
        XCTAssertTrue(recoveredFull.backendStatus.ioReportAvailable)
        print(String(format: "[TieredTelemetry] full=%.2fms, avgMinimal=%.2fms", fullMs, avgMinimalMs))
    }

    func testColdMinimalLazyInitAndAppKitFreeProcessResolution() async throws {
        try requireReferenceDesktop()
        // Fresh engine that ONLY samples .minimal first (matching pure-AppKit Agent cold start)
        let engine = PowerTelemetryEngine()
        let firstMinimal = await engine.sample(detail: .minimal)
        XCTAssertGreaterThan(firstMinimal.totalSystemWatts, 2.0)
        XCTAssertGreaterThan(firstMinimal.socPackageWatts, 0.0)
        XCTAssertTrue(firstMinimal.topProcesses.isEmpty)
        XCTAssertTrue(firstMinimal.temperatures.isEmpty)
        XCTAssertTrue(firstMinimal.fans.isEmpty)

        // Now lazily trigger .full -> AppKit-free ProcessAndSystemReader must resolve real process names & bundle paths
        _ = await engine.sample(detail: .full)
        try await Task.sleep(nanoseconds: 400_000_000)
        let full = await engine.sample(detail: .full)
        XCTAssertFalse(full.topProcesses.isEmpty)
        for proc in full.topProcesses {
            XCTAssertGreaterThan(proc.pid, 0)
            XCTAssertFalse(proc.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    func testSampleSyncMinimalAndResetSamplingBaselinesOnAppleM6() throws {
        try requireReferenceDesktop()
        let engine = PowerTelemetryEngine()

        // Synchronous .minimal sampling (zero Swift Concurrency) matching GCD Agent loop
        _ = engine.sampleSync(detail: .minimal)
        var latenciesMs: [Double] = []
        for _ in 0..<3 {
            Thread.sleep(forTimeInterval: 0.25)
            let t0 = DispatchTime.now().uptimeNanoseconds
            let sample = engine.sampleSync(detail: .minimal)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0
            latenciesMs.append(ms)

            XCTAssertGreaterThan(sample.totalSystemWatts, 2.0)
            XCTAssertLessThan(sample.totalSystemWatts, 250.0)
            XCTAssertGreaterThan(sample.socPackageWatts, 0.0)
            XCTAssertTrue(sample.topProcesses.isEmpty)
            XCTAssertTrue(sample.temperatures.isEmpty)
            XCTAssertTrue(sample.fans.isEmpty)
            XCTAssertTrue(sample.powerSource.isDesktopMac)
        }

        // Simulate sleep/wake baseline reset and confirm clean post-wake sample
        engine.resetSamplingBaselines()
        Thread.sleep(forTimeInterval: 0.25)
        let postWake = engine.sampleSync(detail: .minimal)
        XCTAssertTrue(postWake.totalSystemWatts.isFinite)
        XCTAssertGreaterThan(postWake.totalSystemWatts, 2.0)
        XCTAssertLessThan(postWake.totalSystemWatts, 250.0)
        XCTAssertTrue(postWake.socPackageWatts.isFinite)

        let avgMs = latenciesMs.reduce(0, +) / Double(latenciesMs.count)
        XCTAssertLessThan(avgMs, 40.0, "Synchronous minimal sampling should be fast (got \(avgMs)ms)")
        print(String(format: "[SyncMinimal] avg=%.2fms", avgMs))
    }
}
