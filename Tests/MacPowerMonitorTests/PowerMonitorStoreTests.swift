import Foundation
import XCTest
@testable import MacPowerMonitorCore

private final class MockTelemetryProvider: PowerTelemetryProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var samplesToReturn: [PowerSample]
    private var index = 0
    private let profile: HardwareProfile

    init(profile: HardwareProfile, samples: [PowerSample]) {
        self.profile = profile
        self.samplesToReturn = samples
    }

    func readHardwareProfile() -> HardwareProfile {
        profile
    }

    func sample() async -> PowerSample {
        lock.withLock {
            guard !samplesToReturn.isEmpty else { return PowerSample() }
            let s = samplesToReturn[min(index, samplesToReturn.count - 1)]
            index += 1
            return s
        }
    }
}

@MainActor
final class PowerMonitorStoreTests: XCTestCase {

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "MacPowerMonitorTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
        try await super.tearDown()
    }

    private func makeStore(maxHistoryCount: Int = 1800, samples: [PowerSample] = []) -> PowerMonitorStore {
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
        let provider = MockTelemetryProvider(profile: profile, samples: samples)
        return PowerMonitorStore(
            provider: provider,
            maxHistoryCount: maxHistoryCount,
            userDefaults: defaults
        )
    }

    func testSessionEnergyIntegrationAccuracyAndStats() {
        let store = makeStore()
        store.electricityRatePerKWh = 0.8
        store.currencySymbol = "¥"

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        // t=0s: 10W system, 4W SoC
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 10.0, socPackageWatts: 4.0))
        // t=1800s (0.5h): 30W system, 14W SoC -> trapezoidal energy = 0.5*(10+30)*0.5 = 10.0 Wh
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(1800), totalSystemWatts: 30.0, socPackageWatts: 14.0))
        // t=3600s (+0.5h): 50W system, 24W SoC -> trapezoidal energy = 0.5*(30+50)*0.5 = 20.0 Wh -> cumulative = 30.0 Wh
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 50.0, socPackageWatts: 24.0))

        XCTAssertEqual(store.history.count, 3)
        XCTAssertEqual(store.sessionStats.sampleCount, 3)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 3600.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.avgSystemWatts, 30.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.peakSystemWatts, 50.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.minSystemWatts, 10.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.avgSocWatts, 14.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.peakSocWatts, 24.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 30.0, accuracy: 0.0001)
        XCTAssertEqual(store.sessionStats.totalEnergyKWh, 0.03, accuracy: 0.00001)
        XCTAssertEqual(store.sessionStats.estimatedCost, 0.03 * 0.8, accuracy: 0.00001)
        XCTAssertEqual(store.sessionStats.currencySymbol, "¥")
    }

    func testPauseResumeDoesNotIntegratePausedGap() {
        let store = makeStore()
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // 0s -> 3600s at constant 20W => 20 Wh
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 20.0, socPackageWatts: 8.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 20.0, socPackageWatts: 8.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 20.0, accuracy: 0.001)

        // Pause for 10 hours!
        store.pause()
        XCTAssertTrue(store.isPaused)
        store.togglePause()
        XCTAssertFalse(store.isPaused)

        // Next sample arrives 10 hours later; gap should NOT be integrated
        let tAfterPause = t0.addingTimeInterval(3600 + 36_000)
        store.ingestSample(PowerSample(timestamp: tAfterPause, totalSystemWatts: 20.0, socPackageWatts: 8.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 20.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 3600.0, accuracy: 0.001)

        // Subsequent 1800s at 20W => +10 Wh (total 30 Wh)
        store.ingestSample(PowerSample(timestamp: tAfterPause.addingTimeInterval(1800), totalSystemWatts: 20.0, socPackageWatts: 8.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 30.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 5400.0, accuracy: 0.001)
    }

    func testClearHistoryResetsAllSessionMetricsAndAlerts() {
        let store = makeStore()
        store.highPowerAlertEnabled = true
        store.highPowerThresholdWatts = 40.0

        let t0 = Date()
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 55.0, socPackageWatts: 25.0))
        XCTAssertTrue(store.isHighPowerAlertActive)
        XCTAssertNotNil(store.highPowerAlertMessage)

        store.clearHistory()
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertNil(store.currentSample)
        XCTAssertEqual(store.sessionStats.sampleCount, 0)
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0.0)
        XCTAssertEqual(store.sessionStats.peakSystemWatts, 0.0)
        XCTAssertFalse(store.isHighPowerAlertActive)
        XCTAssertNil(store.highPowerAlertMessage)
    }

    func testRollingHistoryBufferAndTimeWindowFiltering() {
        let store = makeStore(maxHistoryCount: 15)
        let base = Date(timeIntervalSince1970: 1_760_000_000)

        // Ingest 20 samples spaced 10s apart -> last 15 kept (indices 5..19, timestamps +50s..+190s)
        for i in 0..<20 {
            store.ingestSample(
                PowerSample(
                    timestamp: base.addingTimeInterval(Double(i) * 10.0),
                    totalSystemWatts: Double(10 + i),
                    socPackageWatts: 5.0
                )
            )
        }

        XCTAssertEqual(store.history.count, 15)
        XCTAssertEqual(store.sessionStats.sampleCount, 20)

        // Latest sample is at +190s; 1-minute window includes +130s..+190s (7 samples)
        let oneMin = store.samples(in: .oneMinute)
        XCTAssertEqual(oneMin.count, 7)

        let fiveMin = store.samples(in: .fiveMinutes)
        XCTAssertEqual(fiveMin.count, 15)
    }

    func testMenuBarFormattingAndExportHelpers() throws {
        let store = makeStore()
        XCTAssertEqual(store.menuBarTitle, "-- W")

        store.ingestSample(PowerSample(totalSystemWatts: 18.4, socPackageWatts: 6.2))

        store.menuBarDisplayMode = .iconAndTotalWatts
        XCTAssertTrue(store.menuBarShowsIcon)
        XCTAssertEqual(store.menuBarTitle, "18.4W")

        store.menuBarDisplayMode = .totalWattsOnly
        XCTAssertFalse(store.menuBarShowsIcon)
        XCTAssertEqual(store.menuBarTitle, "18.4W")

        store.menuBarDisplayMode = .totalAndSocWatts
        XCTAssertFalse(store.menuBarShowsIcon)
        XCTAssertEqual(store.menuBarTitle, "18.4W · 6.2W")

        store.menuBarDisplayMode = .iconOnly
        XCTAssertTrue(store.menuBarShowsIcon)
        XCTAssertEqual(store.menuBarTitle, "")

        let csv = store.makeCSVString()
        XCTAssertTrue(csv.contains("total_system_w"))
        XCTAssertTrue(csv.contains("18.400"))

        let jsonData = try store.makeJSONData()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ExportService.ExportPayload.self, from: jsonData)
        XCTAssertEqual(decoded.samples.count, 1)
        XCTAssertEqual(decoded.samples[0].totalSystemWatts, 18.4, accuracy: 0.001)
    }

    func testSampleNowAndStartStopLifecycle() async throws {
        let s1 = PowerSample(timestamp: Date(), totalSystemWatts: 19.0, socPackageWatts: 7.0)
        let s2 = PowerSample(timestamp: Date().addingTimeInterval(0.5), totalSystemWatts: 21.0, socPackageWatts: 8.5)
        let store = makeStore(samples: [s1, s2])
        store.samplingInterval = .halfSecond

        await store.sampleNow()
        XCTAssertEqual(store.history.count, 1)
        XCTAssertEqual(store.currentSample?.totalSystemWatts ?? 0, 19.0, accuracy: 0.001)

        store.start()
        XCTAssertTrue(store.isRunning)
        XCTAssertFalse(store.isPaused)

        try await Task.sleep(nanoseconds: 250_000_000)
        store.stop()
        XCTAssertFalse(store.isRunning)
        XCTAssertGreaterThanOrEqual(store.history.count, 2)
    }
}
