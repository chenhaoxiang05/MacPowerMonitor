import Combine
import Foundation
import XCTest
@testable import MacPowerMonitorCore

private final class MockTelemetryProvider: PowerTelemetryProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var samplesToReturn: [PowerSample]
    private var index = 0
    private let profile: HardwareProfile
    private var _requestedDetails: [SamplingDetailLevel] = []
    private var nextAction: (@MainActor @Sendable () -> Void)?

    func beforeNextSampleReturns(_ action: @escaping @MainActor @Sendable () -> Void) {
        lock.withLock { nextAction = action }
    }

    var requestedDetails: [SamplingDetailLevel] {
        lock.withLock { _requestedDetails }
    }

    init(profile: HardwareProfile, samples: [PowerSample]) {
        self.profile = profile
        self.samplesToReturn = samples
    }

    func readHardwareProfile() -> HardwareProfile {
        profile
    }

    func sample() async -> PowerSample {
        await sample(detail: .full)
    }

    func sample(detail: SamplingDetailLevel) async -> PowerSample {
        let action = lock.withLock {
            defer { nextAction = nil }
            return nextAction
        }
        let sample = lock.withLock {
            _requestedDetails.append(detail)
            guard !samplesToReturn.isEmpty else { return PowerSample() }
            let s = samplesToReturn[min(index, samplesToReturn.count - 1)]
            index += 1
            return s
        }
        await action?()
        return sample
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

    private func makeStoreAndProvider(
        maxHistoryCount: Int = 1800,
        samples: [PowerSample] = [],
        maxIntegrationGapSeconds: TimeInterval? = 7200
    ) -> (PowerMonitorStore, MockTelemetryProvider) {
        let profile = HardwareProfile(
            chipName: "Apple M6",
            modelIdentifier: "Mac18,5",
            totalCores: 12,
            coreTiers: [
                CoreTier(name: "Super", count: 2, perfLevel: 0),
                CoreTier(name: "Performance", count: 4, perfLevel: 1),
                CoreTier(name: "Efficiency", count: 6, perfLevel: 2)
            ],
            totalMemoryGB: 16,
            osVersion: "macOS 27.4"
        )
        let provider = MockTelemetryProvider(profile: profile, samples: samples)
        let store = PowerMonitorStore(
            provider: provider,
            maxHistoryCount: maxHistoryCount,
            userDefaults: defaults,
            maxIntegrationGapSeconds: maxIntegrationGapSeconds
        )
        return (store, provider)
    }

    private func makeStore(
        maxHistoryCount: Int = 1800,
        samples: [PowerSample] = [],
        maxIntegrationGapSeconds: TimeInterval? = 7200
    ) -> PowerMonitorStore {
        makeStoreAndProvider(
            maxHistoryCount: maxHistoryCount,
            samples: samples,
            maxIntegrationGapSeconds: maxIntegrationGapSeconds
        ).0
    }

    func testSessionEnergyIntegrationAccuracyAndStats() {
        let store = makeStore()
        store.electricityRatePerKWh = 0.8
        store.currencySymbol = "¥"

        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 10.0, socPackageWatts: 4.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(1800), totalSystemWatts: 30.0, socPackageWatts: 14.0))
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

        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 20.0, socPackageWatts: 8.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 20.0, socPackageWatts: 8.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 20.0, accuracy: 0.001)

        store.pause()
        XCTAssertTrue(store.isPaused)
        store.togglePause()
        XCTAssertFalse(store.isPaused)

        let tAfterPause = t0.addingTimeInterval(3600 + 36_000)
        store.ingestSample(PowerSample(timestamp: tAfterPause, totalSystemWatts: 20.0, socPackageWatts: 8.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 20.0, accuracy: 0.001)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 3600.0, accuracy: 0.001)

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

        let oneMin = store.samples(in: .oneMinute)
        XCTAssertEqual(oneMin.count, 7)

        let fiveMin = store.samples(in: .fiveMinutes)
        XCTAssertEqual(fiveMin.count, 15)
    }

    func testMenuBarFormattingAndExportHelpers() throws {
        let store = makeStore()
        XCTAssertEqual(store.menuBarTitle, "-- W")
        XCTAssertEqual(store.menuBarModel.title, "-- W")

        store.ingestSample(PowerSample(totalSystemWatts: 18.4, socPackageWatts: 6.2))

        store.menuBarDisplayMode = .iconAndTotalWatts
        XCTAssertTrue(store.menuBarShowsIcon)
        XCTAssertEqual(store.menuBarTitle, "18.4W")
        XCTAssertEqual(store.menuBarModel.title, "18.4W")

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
        let decoded = try ExportService.decodeJSON(jsonData)
        XCTAssertEqual(decoded.samples.count, 1)
        XCTAssertEqual(decoded.samples[0].totalSystemWatts, 18.4, accuracy: 0.001)
    }

    func testBackgroundSilentBufferingZeroStoreChurnAndWakeFlush() throws {
        let store = makeStore()
        var cancellables = Set<AnyCancellable>()
        var didReceiveBackgroundNotification = false
        NotificationCenter.default.publisher(for: .macPowerMonitorDidEnterBackground)
            .sink { _ in
                didReceiveBackgroundNotification = true
            }
            .store(in: &cancellables)

        // Transition into pure background
        XCTAssertEqual(store.activeSamplingDetail, .full)
        store.setMainWindowVisible(false)
        XCTAssertFalse(store.isMainWindowVisible)
        XCTAssertFalse(store.isAnyUIVisible)
        XCTAssertEqual(store.activeSamplingDetail, .minimal)
        XCTAssertTrue(didReceiveBackgroundNotification)

        var storeObjectWillChangeCount = 0
        var menuBarObjectWillChangeCount = 0

        store.objectWillChange.sink { _ in
            storeObjectWillChangeCount += 1
        }.store(in: &cancellables)

        store.menuBarModel.objectWillChange.sink { _ in
            menuBarObjectWillChangeCount += 1
        }.store(in: &cancellables)

        // Ingest 3 samples over 1 hour while completely backgrounded
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 10.0, socPackageWatts: 4.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(1800), totalSystemWatts: 30.0, socPackageWatts: 14.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 50.0, socPackageWatts: 24.0))

        // Zero PowerMonitorStore view invalidations in background, while menu bar stays live
        XCTAssertEqual(storeObjectWillChangeCount, 0, "PowerMonitorStore.objectWillChange must NOT fire in pure background")
        XCTAssertEqual(menuBarObjectWillChangeCount, 3, "MenuBarStatusModel should update live for each wattage change")
        XCTAssertEqual(store.menuBarModel.title, "50.0W")

        // Published UI state stays untouched until wake, while exports read buffered history
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertTrue(store.makeCSVString().contains("50.000"))

        // Wake main window -> buffered history & Wh stats flush immediately
        store.setMainWindowVisible(true)
        XCTAssertEqual(store.activeSamplingDetail, .full)
        XCTAssertEqual(store.history.count, 3)
        XCTAssertEqual(store.sessionStats.sampleCount, 3)
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 30.0, accuracy: 0.0001)
        XCTAssertEqual(store.sessionStats.peakSystemWatts, 50.0, accuracy: 0.001)
        XCTAssertEqual(store.currentSample?.totalSystemWatts ?? 0, 50.0, accuracy: 0.001)
    }

    func testVisibilityTransitionsSelectTieredSamplingDetailLevel() async {
        let s = PowerSample(timestamp: Date(), totalSystemWatts: 15.0, socPackageWatts: 6.0)
        let (store, provider) = makeStoreAndProvider(samples: [s])

        // Main window visible -> .full
        XCTAssertEqual(store.activeSamplingDetail, .full)
        await store.sampleNow()

        // Main window hidden -> .minimal
        store.setMainWindowVisible(false)
        XCTAssertEqual(store.activeSamplingDetail, .minimal)
        await store.sampleNow()

        // Popover opened while main window hidden -> .popover
        store.setPopoverVisible(true)
        XCTAssertEqual(store.activeSamplingDetail, .popover)
        await store.sampleNow()

        // Popover closed -> back to .minimal
        store.setPopoverVisible(false)
        XCTAssertEqual(store.activeSamplingDetail, .minimal)

        XCTAssertEqual(provider.requestedDetails, [.full, .minimal, .popover])
    }

    func testSleepWakeGapGuardInPowerMonitorStore() {
        // Use nil so store applies its real default 15.0s sleep-gap guard
        let store = makeStore(maxIntegrationGapSeconds: nil)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Normal 10s tick at 36W -> 0.10 Wh
        store.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 36.0, socPackageWatts: 10.0))
        store.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(10), totalSystemWatts: 36.0, socPackageWatts: 10.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0.10, accuracy: 1e-6)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 10.0, accuracy: 1e-6)

        // Simulate 8-hour Mac sleep (dt = 28,800s) -> ZERO phantom Wh added!
        let afterSleep = t0.addingTimeInterval(10 + 28_800)
        store.ingestSample(PowerSample(timestamp: afterSleep, totalSystemWatts: 36.0, socPackageWatts: 10.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0.10, accuracy: 1e-6)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 10.0, accuracy: 1e-6)

        // Next normal 10s tick at 36W -> +0.10 Wh (total 0.20 Wh, elapsed 20s)
        store.ingestSample(PowerSample(timestamp: afterSleep.addingTimeInterval(10), totalSystemWatts: 36.0, socPackageWatts: 10.0))
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0.20, accuracy: 1e-6)
        XCTAssertEqual(store.sessionStats.elapsedSeconds, 20.0, accuracy: 1e-6)
    }

    func testClearDiscardsInFlightReadingAndAcceptsNextSample() async {
        let (store, provider) = makeStoreAndProvider(samples: [
            PowerSample(totalSystemWatts: 120), PowerSample(totalSystemWatts: 18)
        ])
        store.highPowerAlertEnabled = true
        provider.beforeNextSampleReturns { store.clearHistory() }
        await store.sampleNow()
        XCTAssertNil(store.currentSample)
        XCTAssertTrue(store.history.isEmpty)
        XCTAssertEqual(store.sessionStats.sampleCount, 0)
        XCTAssertFalse(store.isHighPowerAlertActive)
        XCTAssertEqual(store.makeCSVString().split(separator: "\n").count, 1)

        await store.sampleNow()
        XCTAssertEqual(store.history.map(\.totalSystemWatts), [18])
        XCTAssertEqual(store.sessionStats.sampleCount, 1)
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0)
    }

    func testDiscardReadingsAcrossSleepStopAndPause() async {
        let (store, provider) = makeStoreAndProvider()
        provider.beforeNextSampleReturns {
            store.handleSystemWillSleep()
            store.handleSystemDidWake()
        }
        await store.sampleNow()
        provider.beforeNextSampleReturns { store.stop() }
        await store.sampleNow()
        provider.beforeNextSampleReturns { store.pause() }
        await store.sampleNow()
        await store.sampleNow()
        XCTAssertTrue(store.isPaused)
        XCTAssertEqual(provider.requestedDetails.count, 3)
        XCTAssertTrue(store.history.isEmpty)
    }

    func testRapidPauseResumeRestartsFiveSecondLoopWithoutWaitingForOldTick() async throws {
        let (store, provider) = makeStoreAndProvider(samples: [
            PowerSample(totalSystemWatts: 120), PowerSample(totalSystemWatts: 18)
        ])
        store.samplingInterval = .fiveSeconds
        provider.beforeNextSampleReturns {
            store.pause()
            store.resume()
        }
        store.start()
        defer { store.stop() }

        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while store.history.isEmpty && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.history.map(\.totalSystemWatts), [18])
        XCTAssertEqual(provider.requestedDetails.count, 2)
        XCTAssertEqual(store.sessionStats.totalEnergyWh, 0)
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
