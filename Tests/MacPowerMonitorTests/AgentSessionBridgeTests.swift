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

    func testRollingHistoryPreservesOrderAcrossWrapRestoreAndClear() throws {
        let bridge = AgentSessionBridge(snapshotURL: tempDir.appendingPathComponent("ring.bin"))
        let points = (0..<36).map {
            PowerHistoryPoint(timestamp: Date(timeIntervalSince1970: Double($0)), totalSystemWatts: Double($0))
        }
        var session = SessionAccumulator(maxHistoryCount: 13)
        for (index, point) in points.enumerated() {
            session.ingest(point: point)
            XCTAssertEqual(session.history, Array(points.prefix(index + 1).suffix(13)))
        }
        let snapshot = session.makeSnapshot(isPaused: false)
        try bridge.save(snapshot)
        session.restore(from: try XCTUnwrap(bridge.load()))
        XCTAssertEqual(session.history, Array(points.suffix(13)))
        var smaller = SessionAccumulator(maxHistoryCount: 10)
        smaller.restore(from: snapshot)
        smaller.ingest(point: PowerHistoryPoint(timestamp: Date(timeIntervalSince1970: 36), totalSystemWatts: 36))
        XCTAssertEqual(smaller.history.map(\.totalSystemWatts), (27...36).map(Double.init))
        XCTAssertEqual(smaller.totalSampleCount, 37)
        XCTAssertEqual(smaller.totalEnergyWh, 18 * 36 / 3600.0, accuracy: 1e-9)
        XCTAssertEqual(snapshot.history, Array(points.suffix(13)))
        smaller.clear()
        smaller.ingest(point: points[0])
        XCTAssertEqual(smaller.history, [points[0]])
        XCTAssertEqual(smaller.totalSampleCount, 1)
    }

    func testResumeThenHandoffBeforeFirstSampleDoesNotChargePausedTime() throws {
        let bridge = AgentSessionBridge(snapshotURL: tempDir.appendingPathComponent("gap.bin"))
        let start = Date(timeIntervalSince1970: 100)
        var agent = SessionAccumulator()
        agent.ingest(point: PowerHistoryPoint(timestamp: start, totalSystemWatts: 36))
        agent.markPausedGap()
        // Resume and open the dashboard before the next timer tick.
        try bridge.save(agent.makeSnapshot(isPaused: false))
        var dashboard = SessionAccumulator()
        let snapshot = try XCTUnwrap(bridge.load())
        XCTAssertFalse(snapshot.isPaused)
        dashboard.restore(from: snapshot)
        dashboard.ingest(point: PowerHistoryPoint(timestamp: start.addingTimeInterval(10), totalSystemWatts: 36))
        XCTAssertEqual(dashboard.activeElapsedSeconds, 0)
        XCTAssertEqual(dashboard.totalEnergyWh, 0)
        dashboard.ingest(point: PowerHistoryPoint(timestamp: start.addingTimeInterval(11), totalSystemWatts: 36))
        XCTAssertEqual(dashboard.activeElapsedSeconds, 1)
        XCTAssertEqual(dashboard.totalEnergyWh, 0.01, accuracy: 1e-9)
    }

    func testSnapshotSaveLoadAndWhContinuityAcrossAgentDashboardHandoff() throws {
        let snapshotURL = tempDir.appendingPathComponent("session_snapshot.bin")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        // Phase 1: Resident Agent accumulates 2 samples over 30 min (10W -> 30W => 10.0 Wh)
        var agentAcc = SessionAccumulator(maxHistoryCount: 1800, startTime: t0, maxIntegrationGapSeconds: 7200)
        agentAcc.ingest(sample: PowerSample(timestamp: t0, totalSystemWatts: 10.0, socPackageWatts: 4.0))
        agentAcc.ingest(sample: PowerSample(timestamp: t0.addingTimeInterval(1800), totalSystemWatts: 30.0, socPackageWatts: 12.0))
        try bridge.save(agentAcc.makeSnapshot(isPaused: false, now: t0.addingTimeInterval(1800)))

        // Phase 2: Dashboard opens, restores snapshot, adds 1 more 30 min sample (30W -> 50W => +20.0 Wh = 30.0 Wh total)
        guard let loadedForDashboard = bridge.load(maxAgeSeconds: 600, referenceDate: t0.addingTimeInterval(1810)) else {
            return XCTFail("Expected valid snapshot on Dashboard open")
        }
        var dashboardAcc = SessionAccumulator(maxHistoryCount: 1800, maxIntegrationGapSeconds: 7200)
        dashboardAcc.restore(from: loadedForDashboard)
        XCTAssertEqual(dashboardAcc.history.count, 2)
        XCTAssertEqual(dashboardAcc.totalEnergyWh, 10.0, accuracy: 0.0001)

        dashboardAcc.ingest(sample: PowerSample(timestamp: t0.addingTimeInterval(3600), totalSystemWatts: 50.0, socPackageWatts: 20.0))
        try bridge.save(dashboardAcc.makeSnapshot(isPaused: false, now: t0.addingTimeInterval(3600)))

        // Phase 3: Dashboard closes and Agent restores updated snapshot seamlessly
        guard let loadedForAgent = bridge.load(maxAgeSeconds: 600, referenceDate: t0.addingTimeInterval(3605)) else {
            return XCTFail("Expected valid snapshot on Dashboard close")
        }
        var resumedAgentAcc = SessionAccumulator(maxHistoryCount: 1800, maxIntegrationGapSeconds: 7200)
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

    func testPackedBinarySnapshot1800PointsCompactSizeAndCorruptHandling() throws {
        let snapshotURL = tempDir.appendingPathComponent("packed_1800.bin")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        var acc = SessionAccumulator(maxHistoryCount: 1800, startTime: t0)
        for i in 0..<1800 {
            let watts = 12.0 + Double(i % 20)
            let point = PowerHistoryPoint(
                timestamp: t0.addingTimeInterval(Double(i)),
                totalSystemWatts: watts,
                socPackageWatts: watts * 0.45,
                cpuWatts: watts * 0.30,
                gpuWatts: watts * 0.05,
                aneWatts: 0.01,
                dramWatts: 0.85,
                otherSocWatts: watts * 0.05,
                wallEstimateWatts: watts * 1.12,
                adapterLossWatts: watts * 0.12,
                systemVoltageV: 12.58,
                systemCurrentA: watts / 12.58,
                cpuUsagePercent: 12.5,
                gpuUsagePercent: 3.0,
                gpuMemoryUsedMB: 256.0,
                maxTemperatureC: i % 2 == 0 ? 52.5 : nil,
                averageTemperatureC: i % 2 == 0 ? 46.2 : nil,
                thermalState: i % 10 == 0 ? .fair : .nominal,
                batteryPercent: i == 1799 ? 88.5 : nil,
                batteryPowerWatts: i == 1799 ? -14.2 : nil,
                isDesktopMac: i != 1799,
                externalConnected: i != 1799,
                isCharging: false
            )
            acc.ingest(point: point)
        }

        let savedSnapshot = acc.makeSnapshot(isPaused: false, now: t0.addingTimeInterval(1800))
        try bridge.save(savedSnapshot)

        let rawData = try Data(contentsOf: snapshotURL)
        // Verify MPMS magic header & compact < 250 KB footprint for full 1,800 points
        XCTAssertEqual(Array(rawData.prefix(4)), Array("MPMS".utf8), "Expected MPMS packed binary magic")
        XCTAssertLessThan(rawData.count, 250_000, "1,800 packed records must fit under 250 KB (got \(rawData.count) B)")

        guard let loaded = bridge.load(maxAgeSeconds: 300, referenceDate: t0.addingTimeInterval(1805)) else {
            return XCTFail("Failed to decode 1,800-point packed binary snapshot")
        }
        XCTAssertEqual(loaded.history.count, 1800)
        XCTAssertEqual(loaded.totalSampleCount, savedSnapshot.totalSampleCount)
        XCTAssertEqual(loaded.totalEnergyWh, savedSnapshot.totalEnergyWh, accuracy: 1e-9)
        XCTAssertEqual(loaded.peakSystemWatts, savedSnapshot.peakSystemWatts, accuracy: 1e-9)
        XCTAssertEqual(loaded.minSystemWatts ?? 0, savedSnapshot.minSystemWatts ?? 0, accuracy: 1e-9)
        XCTAssertEqual(loaded.history.first?.maxTemperatureC ?? 0, 52.5, accuracy: 1e-6)
        XCTAssertNil(loaded.history[1].maxTemperatureC)
        XCTAssertEqual(loaded.history.last?.batteryPercent ?? 0, 88.5, accuracy: 1e-6)
        XCTAssertEqual(loaded.history.last?.batteryPowerWatts ?? 0, -14.2, accuracy: 1e-6)
        XCTAssertEqual(loaded.history.last?.isDesktopMac, false)

        // Corrupted / truncated file must gracefully return nil without crashing
        try Data("MPMS\u{01}corrupted".utf8).write(to: snapshotURL, options: .atomic)
        XCTAssertNil(bridge.load())

        try Data([0xDE, 0xAD, 0xBE, 0xEF]).write(to: snapshotURL, options: .atomic)
        XCTAssertNil(bridge.load())
    }

    func testSleepWakePhantomWhGapGuardInSessionAccumulator() {
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        var acc = SessionAccumulator(maxHistoryCount: 1800, startTime: t0) // default maxIntegrationGapSeconds = 15.0

        // Normal 10s interval at 36W -> 36 * (10 / 3600) = 0.10 Wh
        acc.ingest(sample: PowerSample(timestamp: t0, totalSystemWatts: 36.0, socPackageWatts: 10.0))
        acc.ingest(sample: PowerSample(timestamp: t0.addingTimeInterval(10), totalSystemWatts: 36.0, socPackageWatts: 10.0))
        XCTAssertEqual(acc.totalEnergyWh, 0.10, accuracy: 1e-6)
        XCTAssertEqual(acc.activeElapsedSeconds, 10.0, accuracy: 1e-6)

        // Simulate 8-hour Mac sleep (dt = 28,800s) -> MUST skip integration (ZERO phantom Wh!)
        let afterSleep = t0.addingTimeInterval(10 + 28_800)
        acc.ingest(sample: PowerSample(timestamp: afterSleep, totalSystemWatts: 72.0, socPackageWatts: 20.0))
        XCTAssertEqual(acc.totalEnergyWh, 0.10, accuracy: 1e-6, "8-hour sleep gap must NOT add phantom Wh")
        XCTAssertEqual(acc.activeElapsedSeconds, 10.0, accuracy: 1e-6, "8-hour sleep gap must NOT add to activeElapsedSeconds")

        // Subsequent normal 10s tick at 72W -> resumes integrating accurately (+72 * 10 / 3600 = +0.20 Wh => 0.30 Wh)
        acc.ingest(sample: PowerSample(timestamp: afterSleep.addingTimeInterval(10), totalSystemWatts: 72.0, socPackageWatts: 20.0))
        XCTAssertEqual(acc.totalEnergyWh, 0.30, accuracy: 1e-6)
        XCTAssertEqual(acc.activeElapsedSeconds, 20.0, accuracy: 1e-6)
    }

    func testLaunchAtLoginManagerTempDirectoryRoundTrip() throws {
        let agentsDir = tempDir.appendingPathComponent("LaunchAgents", isDirectory: true)
        let execPath = "/Applications/MacPowerMonitor.app/Contents/MacOS/MacPowerMonitor"
        let manager = LaunchAtLoginManager(launchAgentsDirectory: agentsDir, appExecutablePath: execPath)

        // Strictly disabled by default
        XCTAssertFalse(manager.isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.plistURL.path))

        // Enable -> creates valid LaunchAgent plist with --background & RunAtLoad=true
        try manager.enable()
        XCTAssertTrue(manager.isEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.plistURL.path))

        let data = try Data(contentsOf: manager.plistURL)
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        )
        XCTAssertEqual(plist["Label"] as? String, PowerMonitorAppIdentity.agentBundleIdentifier)
        XCTAssertEqual(plist["ProgramArguments"] as? [String], [execPath, "--background"])
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, false)

        // Disable -> removes plist cleanly
        try manager.disable()
        XCTAssertFalse(manager.isEnabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.plistURL.path))

        // setEnabled toggle helper
        try manager.setEnabled(true)
        XCTAssertTrue(manager.isEnabled)
        try manager.setEnabled(false)
        XCTAssertFalse(manager.isEnabled)
    }

    func testSnapshotMaxAgeExpirationAndClear() throws {
        let snapshotURL = tempDir.appendingPathComponent("expiring_snapshot.bin")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let savedAt = Date(timeIntervalSince1970: 1_760_000_000)

        var acc = SessionAccumulator()
        acc.ingest(sample: PowerSample(timestamp: savedAt, totalSystemWatts: 15.0, socPackageWatts: 5.0))
        try bridge.save(acc.makeSnapshot(isPaused: false, now: savedAt))

        XCTAssertNotNil(bridge.load(maxAgeSeconds: 300, referenceDate: savedAt.addingTimeInterval(120)))
        XCTAssertNil(bridge.load(maxAgeSeconds: 300, referenceDate: savedAt.addingTimeInterval(600)))

        bridge.clearSnapshot()
        XCTAssertNil(bridge.load())
    }

    @MainActor
    func testPowerMonitorStoreSaveAndRestoreSessionSnapshot() throws {
        let suiteName = "AgentSessionBridgeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let snapshotURL = tempDir.appendingPathComponent("store_handoff.bin")
        let bridge = AgentSessionBridge(snapshotURL: snapshotURL)
        let provider = BridgeMockProvider()
        let t0 = Date()

        let storeA = PowerMonitorStore(
            provider: provider,
            maxHistoryCount: 1800,
            userDefaults: defaults,
            sessionBridge: bridge,
            enableCrossProcessSync: false,
            maxIntegrationGapSeconds: 7200
        )
        storeA.ingestSample(PowerSample(timestamp: t0.addingTimeInterval(-3600), totalSystemWatts: 20.0, socPackageWatts: 8.0))
        storeA.ingestSample(PowerSample(timestamp: t0, totalSystemWatts: 40.0, socPackageWatts: 16.0))
        storeA.saveSessionSnapshot()

        let storeB = PowerMonitorStore(
            provider: provider,
            maxHistoryCount: 1800,
            userDefaults: defaults,
            sessionBridge: bridge,
            enableCrossProcessSync: false,
            maxIntegrationGapSeconds: 7200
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
