import Foundation
import XCTest
@testable import MacPowerMonitorCore
@testable import MacPowerMonitorTelemetry

private final class BridgeMockProvider: PowerTelemetryProviding, @unchecked Sendable {
    func readHardwareProfile() -> HardwareProfile {
        HardwareProfile(
            chipName: "Apple M6",
            modelIdentifier: "Mac18,5",
            totalCores: 12,
            totalMemoryGB: 16,
            osVersion: "macOS 27.4"
        )
    }

    func sample() async -> PowerSample {
        PowerSample(totalSystemWatts: 18.0, socPackageWatts: 7.0)
    }
}

final class AgentSessionBridgeTests: XCTestCase {

    private var tempDir: URL!

    override func setUp() {
        super.setUp()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentSessionBridgeTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
        tempDir = nil
        super.tearDown()
    }

    func testSnapshotSaveLoadAndWhContinuityAcrossAgentDashboardHandoff() throws {
        let snapshotURL = tempDir.appendingPathComponent("session_snapshot.plist")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Phase 1: Resident Agent accumulates 2 samples over 30 min (10W -> 30W => 10.0 Wh)
        var agentAcc = SessionAccumulator(maxHistoryCount: 1800, startTime: t0)
        agentAcc.ingest(sample: PowerSample(timestamp: t0, totalSystemWatts: 10.0, socPackageWatts: 4.0))
        agentAcc.ingest(sample: PowerSample(timestamp: t0.addingTimeInterval(1800), totalSystemWatts: 30.0, socPackageWatts: 12.0))
        try bridge.save(agentAcc.makeSnapshot(isPaused: false, now: t0.addingTimeInterval(1800)))

        // Phase 2: Dashboard opens, restores snapshot, adds 1 more 30 min sample (30W -> 50W => +20.0 Wh = 30.0 Wh total)
        guard let loadedForDashboard = bridge.load(maxAgeSeconds: 600, referenceDate: t0.addingTimeInterval(1810)) else {
            return XCTFail("Expected valid snapshot on Dashboard open")
        }
        var dashboardAcc = SessionAccumulator(maxHistoryCount: 1800)
        dashboardAcc.restore(from: loadedForDashboard)
        XCTAssertEqual(dashboardAcc.history.count, 2)
        XCTAssertEqual(dashboardAcc.totalEnergyWh, 10.0, accuracy: 0.0001)

        dashboardAcc.ingest(sample: PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 50.0, socPackageWatts: 20.0))
        try bridge.save(dashboardAcc.makeSnapshot(isPaused: false, now: t0.addingTimeInterval(3600)))

        // Phase 3: Dashboard closes and Agent restores updated snapshot seamlessly
        guard let loadedForAgent = bridge.load(maxAgeSeconds: 600, referenceDate: t0.addingTimeInterval(3605)) else {
            return XCTFail("Expected valid snapshot on Dashboard close")
        }
        var resumedAgentAcc = SessionAccumulator(maxHistoryCount: 1800)
        resumedAgentAcc.restore(from: loadedForAgent)

        let stats = resumedAgentAcc.makeSessionStats(electricityRatePerKWh: 0.6, currencySymbol: "¥")
        XCTAssertEqual(resumedAgentAcc.history.count, 3)
        XCTAssertEqual(stats.sampleCount, 3)
        XCTAssertEqual(stats.elapsedSeconds, 3600.0, accuracy: 0.001)
        XCTAssertEqual(stats.totalEnergyWh, 30.0, accuracy: 0.0001)
        XCTAssertEqual(stats.avgSystemWatts, 30.0, accuracy: 0.001)
        XCTAssertEqual(stats.peakSystemWatts, 50.0, accuracy: 0.001)
        XCTAssertEqual(stats.minSystemWatts, 10.0, accuracy: 0.001)
        XCTAssertEqual(stats.estimatedCost, 0.03 * 0.6, accuracy: 0.00001)
    }

    func testSnapshotMaxAgeExpirationAndClear() throws {
        let snapshotURL = tempDir.appendingPathComponent("expiring_snapshot.plist")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let savedAt = Date(timeIntervalSince1970: 1_760_000_000)

        var acc = SessionAccumulator()
        acc.ingest(sample: PowerSample(timestamp: savedAt, totalSystemWatts: 15.0, socPackageWatts: 5.0))
        try bridge.save(acc.makeSnapshot(isPaused: false, now: savedAt))

        // Within maxAge -> loads
        XCTAssertNotNil(bridge.load(maxAgeSeconds: 300, referenceDate: savedAt.addingTimeInterval(120)))
        // Past maxAge -> returns nil
        XCTAssertNil(bridge.load(maxAgeSeconds: 300, referenceDate: savedAt.addingTimeInterval(600)))

        // Clear removes file
        bridge.clearSnapshot()
        XCTAssertNil(bridge.load())
    }

    @MainActor
    func testPowerMonitorStoreSaveAndRestoreSessionSnapshot() throws {
        let suiteName = "AgentSessionBridgeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let snapshotURL = tempDir.appendingPathComponent("store_handoff.plist")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let provider = BridgeMockProvider()
        let t0 = Date()

        let storeA = PowerMonitorStore(
            provider: provider,
            maxHistoryCount: 1800,
            userDefaults: defaults,
            sessionBridge: bridge,
            enableCrossProcessSync: false
        )
        storeA.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(-3600), totalSystemWatts: 20.0, socPackageWatts: 8.0))
        storeA.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 40.0, socPackageWatts: 16.0))
        storeA.saveSessionSnapshot()

        let storeB = PowerMonitorStore(
            provider: provider,
            maxHistoryCount: 1800,
            userDefaults: defaults,
            sessionBridge: bridge,
            enableCrossProcessSync: false
        )
        XCTAssertTrue(storeB.restoreSessionSnapshot(maxAgeSeconds: 600))
        XCTAssertEqual(storeB.history.count, 2)
        XCTAssertEqual(storeB.sessionStats.sampleCount, 2)
        XCTAssertEqual(storeB.sessionStats.totalEnergyWh, 30.0, accuracy: 0.001)
        XCTAssertEqual(storeB.sessionStats.peakSystemWatts, 40.0, accuracy: 0.001)
        XCTAssertEqual(storeB.sessionStats.minSystemWatts, 20.0, accuracy: 0.001)
        XCTAssertEqual(storeB.menuBarModel.title, "40.0W")
    }
}
