import Foundation

// MARK: - Shared Bundle Identifiers & UserDefaults Keys

public enum PowerMonitorAppIdentity {
    public static let agentBundleIdentifier = "io.github.chenhaoxiang05.MacPowerMonitor"
    public static let dashboardBundleIdentifier = "io.github.chenhaoxiang05.MacPowerMonitor.Dashboard"
    public static let sharedDefaultsSuiteName = "io.github.chenhaoxiang05.MacPowerMonitor"

    public static var sharedUserDefaults: UserDefaults {
        UserDefaults(suiteName: sharedDefaultsSuiteName) ?? .standard
    }
}

public enum PowerMonitorDefaultsKey {
    public static let samplingInterval = "MacPowerMonitor.samplingInterval"
    public static let electricityRatePerKWh = "MacPowerMonitor.electricityRatePerKWh"
    public static let currencySymbol = "MacPowerMonitor.currencySymbol"
    public static let highPowerAlertEnabled = "MacPowerMonitor.highPowerAlertEnabled"
    public static let highPowerThresholdWatts = "MacPowerMonitor.highPowerThresholdWatts"
    public static let menuBarDisplayMode = "MacPowerMonitor.menuBarDisplayMode"
    public static let chartTimeWindow = "MacPowerMonitor.chartTimeWindow"
    public static let isPaused = "MacPowerMonitor.isPaused"
}

// MARK: - Cross-Process Distributed Notification Topics

public enum AgentIPCNotification {
    public static let openDashboard = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.openDashboard")
    public static let closeDashboard = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.closeDashboard")
    public static let dashboardDidOpen = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.dashboardDidOpen")
    public static let dashboardDidClose = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.dashboardDidClose")
    public static let settingsDidChange = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.settingsDidChange")
    public static let historyDidClear = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.historyDidClear")
    public static let pauseStateDidChange = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.pauseStateDidChange")
    public static let quitAll = Notification.Name("io.github.chenhaoxiang05.MacPowerMonitor.quitAll")
}

// MARK: - Shared Session Snapshot & Accumulator

public struct AgentSessionSnapshot: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let lastSavedAt: Date
    public let sessionStartTime: Date
    public let totalSampleCount: Int
    public let activeElapsedSeconds: TimeInterval
    public let sumSystemWatts: Double
    public let peakSystemWatts: Double
    public let minSystemWatts: Double?
    public let sumSocWatts: Double
    public let peakSocWatts: Double
    public let totalEnergyWh: Double
    public let lastIntegratedTimestamp: Date?
    public let lastIntegratedSystemWatts: Double
    public let isPaused: Bool
    public let history: [PowerHistoryPoint]

    public init(
        schemaVersion: Int = AgentSessionSnapshot.currentSchemaVersion,
        lastSavedAt: Date = Date(),
        sessionStartTime: Date = Date(),
        totalSampleCount: Int = 0,
        activeElapsedSeconds: TimeInterval = 0,
        sumSystemWatts: Double = 0,
        peakSystemWatts: Double = 0,
        minSystemWatts: Double? = nil,
        sumSocWatts: Double = 0,
        peakSocWatts: Double = 0,
        totalEnergyWh: Double = 0,
        lastIntegratedTimestamp: Date? = nil,
        lastIntegratedSystemWatts: Double = 0,
        isPaused: Bool = false,
        history: [PowerHistoryPoint] = []
    ) {
        self.schemaVersion = schemaVersion
        self.lastSavedAt = lastSavedAt
        self.sessionStartTime = sessionStartTime
        self.totalSampleCount = totalSampleCount
        self.activeElapsedSeconds = activeElapsedSeconds
        self.sumSystemWatts = sumSystemWatts
        self.peakSystemWatts = peakSystemWatts
        self.minSystemWatts = minSystemWatts
        self.sumSocWatts = sumSocWatts
        self.peakSocWatts = peakSocWatts
        self.totalEnergyWh = totalEnergyWh
        self.lastIntegratedTimestamp = lastIntegratedTimestamp
        self.lastIntegratedSystemWatts = lastIntegratedSystemWatts
        self.isPaused = isPaused
        self.history = history
    }
}

/// Shared deterministic ring buffer and trapezoidal Wh integrator used by both
/// the pure-AppKit resident Agent and the SwiftUI Dashboard helper.
public struct SessionAccumulator: Sendable {
    public let maxHistoryCount: Int
    public private(set) var history: [PowerHistoryPoint] = []
    public private(set) var sessionStartTime: Date
    public private(set) var totalSampleCount: Int = 0
    public private(set) var activeElapsedSeconds: TimeInterval = 0
    public private(set) var sumSystemWatts: Double = 0
    public private(set) var peakSystemWatts: Double = 0
    public private(set) var minSystemWatts: Double? = nil
    public private(set) var sumSocWatts: Double = 0
    public private(set) var peakSocWatts: Double = 0
    public private(set) var totalEnergyWh: Double = 0
    public private(set) var lastIntegratedTimestamp: Date? = nil
    public private(set) var lastIntegratedSystemWatts: Double = 0
    public private(set) var hasPausedGap: Bool = false

    public init(maxHistoryCount: Int = 1800, startTime: Date = Date()) {
        self.maxHistoryCount = max(10, maxHistoryCount)
        self.sessionStartTime = startTime
    }

    public mutating func markPausedGap() {
        hasPausedGap = true
    }

    public mutating func clear(now: Date = Date()) {
        history.removeAll(keepingCapacity: false)
        sessionStartTime = now
        totalSampleCount = 0
        activeElapsedSeconds = 0
        sumSystemWatts = 0
        peakSystemWatts = 0
        minSystemWatts = nil
        sumSocWatts = 0
        peakSocWatts = 0
        totalEnergyWh = 0
        lastIntegratedTimestamp = nil
        lastIntegratedSystemWatts = 0
        hasPausedGap = false
    }

    @discardableResult
    public mutating func ingest(sample: PowerSample) -> PowerHistoryPoint {
        let point = sample.toHistoryPoint()
        ingest(point: point)
        return point
    }

    public mutating func ingest(point: PowerHistoryPoint) {
        let systemWatts = max(0, point.totalSystemWatts.isFinite ? point.totalSystemWatts : 0)
        let socWatts = max(0, point.socPackageWatts.isFinite ? point.socPackageWatts : 0)

        if totalSampleCount == 0 {
            sessionStartTime = point.timestamp
        } else if !hasPausedGap, let prevTimestamp = lastIntegratedTimestamp {
            let dt = point.timestamp.timeIntervalSince(prevTimestamp)
            if dt > 0 {
                let avgIntervalWatts = 0.5 * (lastIntegratedSystemWatts + systemWatts)
                totalEnergyWh += avgIntervalWatts * (dt / 3600.0)
                activeElapsedSeconds += dt
            }
        }

        hasPausedGap = false
        lastIntegratedTimestamp = point.timestamp
        lastIntegratedSystemWatts = systemWatts

        totalSampleCount += 1
        sumSystemWatts += systemWatts
        peakSystemWatts = max(peakSystemWatts, systemWatts)
        if let currentMin = minSystemWatts {
            minSystemWatts = min(currentMin, systemWatts)
        } else {
            minSystemWatts = systemWatts
        }
        sumSocWatts += socWatts
        peakSocWatts = max(peakSocWatts, socWatts)

        history.append(point)
        if history.count > maxHistoryCount {
            history.removeFirst(history.count - maxHistoryCount)
        }
    }

    public mutating func restore(from snapshot: AgentSessionSnapshot) {
        sessionStartTime = snapshot.sessionStartTime
        totalSampleCount = max(0, snapshot.totalSampleCount)
        activeElapsedSeconds = max(0, snapshot.activeElapsedSeconds)
        sumSystemWatts = max(0, snapshot.sumSystemWatts)
        peakSystemWatts = max(0, snapshot.peakSystemWatts)
        minSystemWatts = snapshot.minSystemWatts
        sumSocWatts = max(0, snapshot.sumSocWatts)
        peakSocWatts = max(0, snapshot.peakSocWatts)
        totalEnergyWh = max(0, snapshot.totalEnergyWh)
        lastIntegratedTimestamp = snapshot.lastIntegratedTimestamp
        lastIntegratedSystemWatts = max(0, snapshot.lastIntegratedSystemWatts)
        hasPausedGap = snapshot.isPaused

        if snapshot.history.count > maxHistoryCount {
            history = Array(snapshot.history.suffix(maxHistoryCount))
        } else {
            history = snapshot.history
        }
    }

    public func makeSnapshot(isPaused: Bool, now: Date = Date()) -> AgentSessionSnapshot {
        AgentSessionSnapshot(
            schemaVersion: AgentSessionSnapshot.currentSchemaVersion,
            lastSavedAt: now,
            sessionStartTime: sessionStartTime,
            totalSampleCount: totalSampleCount,
            activeElapsedSeconds: activeElapsedSeconds,
            sumSystemWatts: sumSystemWatts,
            peakSystemWatts: peakSystemWatts,
            minSystemWatts: minSystemWatts,
            sumSocWatts: sumSocWatts,
            peakSocWatts: peakSocWatts,
            totalEnergyWh: totalEnergyWh,
            lastIntegratedTimestamp: lastIntegratedTimestamp,
            lastIntegratedSystemWatts: lastIntegratedSystemWatts,
            isPaused: isPaused,
            history: history
        )
    }

    public func makeSessionStats(
        electricityRatePerKWh: Double,
        currencySymbol: String
    ) -> SessionStats {
        let trimmed = currencySymbol.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveCurrency = trimmed.isEmpty ? "¥" : trimmed
        let sanitizedRate = max(0, electricityRatePerKWh)

        guard totalSampleCount > 0 else {
            return SessionStats.empty(
                startTime: sessionStartTime,
                electricityRatePerKWh: sanitizedRate,
                currencySymbol: effectiveCurrency
            )
        }

        let avgSystem = sumSystemWatts / Double(totalSampleCount)
        let avgSoc = sumSocWatts / Double(totalSampleCount)
        let cost = (totalEnergyWh / 1000.0) * sanitizedRate

        return SessionStats(
            startTime: sessionStartTime,
            sampleCount: totalSampleCount,
            elapsedSeconds: activeElapsedSeconds,
            avgSystemWatts: avgSystem,
            peakSystemWatts: peakSystemWatts,
            minSystemWatts: minSystemWatts ?? 0,
            avgSocWatts: avgSoc,
            peakSocWatts: peakSocWatts,
            totalEnergyWh: totalEnergyWh,
            estimatedCost: cost,
            electricityRatePerKWh: sanitizedRate,
            currencySymbol: effectiveCurrency
        )
    }
}

// MARK: - Atomic Binary-Plist Snapshot Bridge

public struct AgentSessionBridge: Sendable {
    public let snapshotURL: URL

    public static var defaultSnapshotURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base
            .appendingPathComponent(PowerMonitorAppIdentity.agentBundleIdentifier, isDirectory: true)
            .appendingPathComponent("session_snapshot.plist", isDirectory: false)
    }

    public static let shared = AgentSessionBridge(snapshotURL: defaultSnapshotURL)

    public init(snapshotURL: URL = AgentSessionBridge.defaultSnapshotURL) {
        self.snapshotURL = snapshotURL
    }

    public func save(_ snapshot: AgentSessionSnapshot) throws {
        let directory = snapshotURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(snapshot)
        try data.write(to: snapshotURL, options: .atomic)
    }

    public func load(maxAgeSeconds: TimeInterval? = nil, referenceDate: Date = Date()) -> AgentSessionSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL) else {
            return nil
        }
        let decoder = PropertyListDecoder()
        guard let snapshot = try? decoder.decode(AgentSessionSnapshot.self, from: data),
              snapshot.schemaVersion == AgentSessionSnapshot.currentSchemaVersion else {
            return nil
        }
        if let maxAgeSeconds {
            let age = referenceDate.timeIntervalSince(snapshot.lastSavedAt)
            if age < -60 || age > maxAgeSeconds {
                return nil
            }
        }
        return snapshot
    }

    public func clearSnapshot() {
        try? FileManager.default.removeItem(at: snapshotURL)
    }

    public static func post(_ name: Notification.Name, senderID: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: senderID,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
