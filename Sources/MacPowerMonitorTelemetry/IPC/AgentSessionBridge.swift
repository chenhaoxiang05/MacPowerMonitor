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
    public static let defaultMaxIntegrationGapSeconds: TimeInterval = 15.0

    public static func recommendedMaxIntegrationGap(for interval: SamplingInterval) -> TimeInterval {
        max(interval.seconds * 5.0, defaultMaxIntegrationGapSeconds)
    }

    public let maxHistoryCount: Int
    /// Maximum elapsed gap (`dt`) between consecutive samples eligible for Wh integration.
    /// Gaps exceeding this threshold (e.g., Mac sleep/suspend) are skipped to prevent phantom Wh spikes.
    public var maxIntegrationGapSeconds: TimeInterval

    private var points: [PowerHistoryPoint] = []
    private var oldestIndex = 0

    /// Only materialize chronological order for the dashboard, exports and snapshots.
    /// The menu bar agent can keep sampling without shifting the entire history.
    public var history: [PowerHistoryPoint] {
        guard oldestIndex != 0 else { return points }
        var ordered: [PowerHistoryPoint] = []
        ordered.reserveCapacity(points.count)
        ordered.append(contentsOf: points[oldestIndex...])
        ordered.append(contentsOf: points[..<oldestIndex])
        return ordered
    }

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

    public init(
        maxHistoryCount: Int = 1800,
        startTime: Date = Date(),
        maxIntegrationGapSeconds: TimeInterval = SessionAccumulator.defaultMaxIntegrationGapSeconds
    ) {
        self.maxHistoryCount = max(10, maxHistoryCount)
        self.sessionStartTime = startTime
        self.maxIntegrationGapSeconds = max(1.0, maxIntegrationGapSeconds)
    }

    public mutating func markPausedGap() {
        hasPausedGap = true
    }

    public mutating func clear(now: Date = Date()) {
        points.removeAll(keepingCapacity: false)
        oldestIndex = 0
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
            if dt > 0 && dt <= maxIntegrationGapSeconds {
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

        if points.count < maxHistoryCount {
            points.append(point)
        } else {
            points[oldestIndex] = point
            oldestIndex += 1
            if oldestIndex == maxHistoryCount { oldestIndex = 0 }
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
        hasPausedGap = snapshot.isPaused || (totalSampleCount > 0 && lastIntegratedTimestamp == nil)

        oldestIndex = 0
        if snapshot.history.count > maxHistoryCount {
            points = Array(snapshot.history.suffix(maxHistoryCount))
        } else {
            points = snapshot.history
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
            // A resumed session may still be waiting for its first post-gap sample.
            // Omit the baseline so v1 readers also skip the paused interval.
            lastIntegratedTimestamp: hasPausedGap ? nil : lastIntegratedTimestamp,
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

// MARK: - Compact Zero-Foundation-Overhead Packed Binary Snapshot Bridge

public struct AgentSessionBridge: Sendable {
    public let snapshotURL: URL

    public static var cacheDirectoryURL: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent(PowerMonitorAppIdentity.agentBundleIdentifier, isDirectory: true)
    }

    public static var defaultSnapshotURL: URL {
        cacheDirectoryURL.appendingPathComponent("session_snapshot.bin", isDirectory: false)
    }

    public static var legacyPlistSnapshotURL: URL {
        cacheDirectoryURL.appendingPathComponent("session_snapshot.plist", isDirectory: false)
    }

    public static let shared = AgentSessionBridge(snapshotURL: defaultSnapshotURL)

    public init(snapshotURL: URL = AgentSessionBridge.defaultSnapshotURL) {
        self.snapshotURL = snapshotURL
    }

    public func save(_ snapshot: AgentSessionSnapshot) throws {
        let directory = snapshotURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = BinarySnapshotCodec.encode(snapshot)
        try data.write(to: snapshotURL, options: .atomic)
    }

    public func load(maxAgeSeconds: TimeInterval? = nil, referenceDate: Date = Date()) -> AgentSessionSnapshot? {
        if let snapshot = loadFromURL(snapshotURL) {
            return filterByAge(snapshot, maxAgeSeconds: maxAgeSeconds, referenceDate: referenceDate)
        }
        // Seamless one-time migration fallback if upgrading from v1.2.0 plist cache
        if snapshotURL == Self.defaultSnapshotURL,
           let legacy = loadFromURL(Self.legacyPlistSnapshotURL) {
            return filterByAge(legacy, maxAgeSeconds: maxAgeSeconds, referenceDate: referenceDate)
        }
        return nil
    }

    public func clearSnapshot() {
        try? FileManager.default.removeItem(at: snapshotURL)
        if snapshotURL == Self.defaultSnapshotURL {
            try? FileManager.default.removeItem(at: Self.legacyPlistSnapshotURL)
        }
    }

    public static func post(_ name: Notification.Name, senderID: String? = nil) {
        DistributedNotificationCenter.default().postNotificationName(
            name,
            object: senderID,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    // MARK: - Private Decode Helpers

    private func loadFromURL(_ url: URL) -> AgentSessionSnapshot? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            return nil
        }
        if let binary = BinarySnapshotCodec.decode(data) {
            return binary
        }
        // Fallback for legacy binary-plist files written by v1.2.0
        let decoder = PropertyListDecoder()
        guard let legacy = try? decoder.decode(AgentSessionSnapshot.self, from: data),
              legacy.schemaVersion == AgentSessionSnapshot.currentSchemaVersion else {
            return nil
        }
        return legacy
    }

    private func filterByAge(
        _ snapshot: AgentSessionSnapshot,
        maxAgeSeconds: TimeInterval?,
        referenceDate: Date
    ) -> AgentSessionSnapshot? {
        if let maxAgeSeconds {
            let age = referenceDate.timeIntervalSince(snapshot.lastSavedAt)
            if age < -60 || age > maxAgeSeconds {
                return nil
            }
        }
        return snapshot
    }
}

// MARK: - Packed Little-Endian Binary Codec ("MPMS" v1 — 112B header + 112B/point)

private enum BinarySnapshotCodec {
    private static let magic: [UInt8] = [0x4D, 0x50, 0x4D, 0x53] // "MPMS"
    private static let formatVersion: UInt32 = 1
    private static let headerSize = 112
    private static let recordSize = 112
    private static let maxAllowedPoints = 100_000

    private static let headerFlagPaused: UInt32 = 1 << 0
    private static let headerFlagHasMinSystem: UInt32 = 1 << 1
    private static let headerFlagHasLastIntegrated: UInt32 = 1 << 2

    private static let pointFlagDesktop: UInt8 = 1 << 0
    private static let pointFlagExternal: UInt8 = 1 << 1
    private static let pointFlagCharging: UInt8 = 1 << 2
    private static let pointFlagHasMaxTemp: UInt8 = 1 << 3
    private static let pointFlagHasAvgTemp: UInt8 = 1 << 4
    private static let pointFlagHasBatteryPct: UInt8 = 1 << 5
    private static let pointFlagHasBatteryPower: UInt8 = 1 << 6

    static func encode(_ snapshot: AgentSessionSnapshot) -> Data {
        let count = snapshot.history.count
        var data = Data()
        data.reserveCapacity(headerSize + count * recordSize)

        var headerFlags: UInt32 = 0
        if snapshot.isPaused { headerFlags |= headerFlagPaused }
        if snapshot.minSystemWatts != nil { headerFlags |= headerFlagHasMinSystem }
        if snapshot.lastIntegratedTimestamp != nil { headerFlags |= headerFlagHasLastIntegrated }

        data.append(contentsOf: magic)
        appendUInt32(formatVersion, to: &data)
        appendUInt32(headerFlags, to: &data)
        appendUInt32(UInt32(count), to: &data)
        appendDouble(snapshot.lastSavedAt.timeIntervalSinceReferenceDate, to: &data)
        appendDouble(snapshot.sessionStartTime.timeIntervalSinceReferenceDate, to: &data)
        appendInt64(Int64(snapshot.totalSampleCount), to: &data)
        appendDouble(snapshot.activeElapsedSeconds, to: &data)
        appendDouble(snapshot.sumSystemWatts, to: &data)
        appendDouble(snapshot.peakSystemWatts, to: &data)
        appendDouble(snapshot.minSystemWatts ?? 0, to: &data)
        appendDouble(snapshot.sumSocWatts, to: &data)
        appendDouble(snapshot.peakSocWatts, to: &data)
        appendDouble(snapshot.totalEnergyWh, to: &data)
        appendDouble(snapshot.lastIntegratedTimestamp?.timeIntervalSinceReferenceDate ?? 0, to: &data)
        appendDouble(snapshot.lastIntegratedSystemWatts, to: &data)

        for point in snapshot.history {
            appendDouble(point.timestamp.timeIntervalSinceReferenceDate, to: &data)
            appendDouble(point.totalSystemWatts, to: &data)
            appendDouble(point.socPackageWatts, to: &data)
            appendDouble(point.cpuWatts, to: &data)
            appendDouble(point.gpuWatts, to: &data)
            appendDouble(point.aneWatts, to: &data)
            appendDouble(point.dramWatts, to: &data)
            appendDouble(point.otherSocWatts, to: &data)

            appendFloat(Float(point.wallEstimateWatts), to: &data)
            appendFloat(Float(point.adapterLossWatts), to: &data)
            appendFloat(Float(point.systemVoltageV), to: &data)
            appendFloat(Float(point.systemCurrentA), to: &data)
            appendFloat(Float(point.cpuUsagePercent), to: &data)
            appendFloat(Float(point.gpuUsagePercent), to: &data)
            appendFloat(Float(point.gpuMemoryUsedMB), to: &data)
            appendFloat(Float(point.maxTemperatureC ?? 0), to: &data)
            appendFloat(Float(point.averageTemperatureC ?? 0), to: &data)
            appendFloat(Float(point.batteryPercent ?? 0), to: &data)
            appendFloat(Float(point.batteryPowerWatts ?? 0), to: &data)

            var flags: UInt8 = 0
            if point.isDesktopMac { flags |= pointFlagDesktop }
            if point.externalConnected { flags |= pointFlagExternal }
            if point.isCharging { flags |= pointFlagCharging }
            if point.maxTemperatureC != nil { flags |= pointFlagHasMaxTemp }
            if point.averageTemperatureC != nil { flags |= pointFlagHasAvgTemp }
            if point.batteryPercent != nil { flags |= pointFlagHasBatteryPct }
            if point.batteryPowerWatts != nil { flags |= pointFlagHasBatteryPower }

            let thermalByte = encodeThermalState(point.thermalState)
            data.append(thermalByte)
            data.append(flags)
            data.append(0)
            data.append(0)
        }

        return data
    }

    static func decode(_ data: Data) -> AgentSessionSnapshot? {
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { rawBuffer -> AgentSessionSnapshot? in
            guard let base = rawBuffer.baseAddress else { return nil }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            guard bytes[0] == magic[0],
                  bytes[1] == magic[1],
                  bytes[2] == magic[2],
                  bytes[3] == magic[3] else {
                return nil
            }

            var offset = 4
            let version = readUInt32(rawBuffer, offset: &offset)
            guard version == formatVersion else { return nil }

            let headerFlags = readUInt32(rawBuffer, offset: &offset)
            let pointCountU32 = readUInt32(rawBuffer, offset: &offset)
            guard pointCountU32 <= UInt32(maxAllowedPoints) else { return nil }
            let pointCount = Int(pointCountU32)
            guard data.count == headerSize + pointCount * recordSize else { return nil }

            let lastSavedRef = readDouble(rawBuffer, offset: &offset)
            let sessionStartRef = readDouble(rawBuffer, offset: &offset)
            let totalSampleCount64 = readInt64(rawBuffer, offset: &offset)
            let activeElapsed = readDouble(rawBuffer, offset: &offset)
            let sumSystem = readDouble(rawBuffer, offset: &offset)
            let peakSystem = readDouble(rawBuffer, offset: &offset)
            let minSystemRaw = readDouble(rawBuffer, offset: &offset)
            let sumSoc = readDouble(rawBuffer, offset: &offset)
            let peakSoc = readDouble(rawBuffer, offset: &offset)
            let totalEnergyWh = readDouble(rawBuffer, offset: &offset)
            let lastIntegratedRef = readDouble(rawBuffer, offset: &offset)
            let lastIntegratedWatts = readDouble(rawBuffer, offset: &offset)

            guard lastSavedRef.isFinite,
                  sessionStartRef.isFinite,
                  totalSampleCount64 >= 0,
                  activeElapsed.isFinite,
                  sumSystem.isFinite,
                  peakSystem.isFinite,
                  sumSoc.isFinite,
                  peakSoc.isFinite,
                  totalEnergyWh.isFinite,
                  lastIntegratedWatts.isFinite else {
                return nil
            }

            let isPaused = (headerFlags & headerFlagPaused) != 0
            let minSystemWatts: Double? = (headerFlags & headerFlagHasMinSystem) != 0 && minSystemRaw.isFinite
                ? minSystemRaw
                : nil
            let lastIntegratedTimestamp: Date? = (headerFlags & headerFlagHasLastIntegrated) != 0 && lastIntegratedRef.isFinite
                ? Date(timeIntervalSinceReferenceDate: lastIntegratedRef)
                : nil

            var points: [PowerHistoryPoint] = []
            points.reserveCapacity(pointCount)

            for _ in 0..<pointCount {
                let tsRef = readDouble(rawBuffer, offset: &offset)
                let totalSystemW = readDouble(rawBuffer, offset: &offset)
                let socPackageW = readDouble(rawBuffer, offset: &offset)
                let cpuW = readDouble(rawBuffer, offset: &offset)
                let gpuW = readDouble(rawBuffer, offset: &offset)
                let aneW = readDouble(rawBuffer, offset: &offset)
                let dramW = readDouble(rawBuffer, offset: &offset)
                let otherSocW = readDouble(rawBuffer, offset: &offset)

                let wallW = Double(readFloat(rawBuffer, offset: &offset))
                let adapterLossW = Double(readFloat(rawBuffer, offset: &offset))
                let voltageV = Double(readFloat(rawBuffer, offset: &offset))
                let currentA = Double(readFloat(rawBuffer, offset: &offset))
                let cpuPct = Double(readFloat(rawBuffer, offset: &offset))
                let gpuPct = Double(readFloat(rawBuffer, offset: &offset))
                let gpuMemMB = Double(readFloat(rawBuffer, offset: &offset))
                let maxTempRaw = Double(readFloat(rawBuffer, offset: &offset))
                let avgTempRaw = Double(readFloat(rawBuffer, offset: &offset))
                let battPctRaw = Double(readFloat(rawBuffer, offset: &offset))
                let battPowerRaw = Double(readFloat(rawBuffer, offset: &offset))

                let thermalByte = rawBuffer.load(fromByteOffset: offset, as: UInt8.self)
                let flags = rawBuffer.load(fromByteOffset: offset + 1, as: UInt8.self)
                offset += 4

                guard tsRef.isFinite, let thermalState = decodeThermalState(thermalByte) else {
                    return nil
                }

                let point = PowerHistoryPoint(
                    timestamp: Date(timeIntervalSinceReferenceDate: tsRef),
                    totalSystemWatts: totalSystemW,
                    socPackageWatts: socPackageW,
                    cpuWatts: cpuW,
                    gpuWatts: gpuW,
                    aneWatts: aneW,
                    dramWatts: dramW,
                    otherSocWatts: otherSocW,
                    wallEstimateWatts: wallW,
                    adapterLossWatts: adapterLossW,
                    systemVoltageV: voltageV,
                    systemCurrentA: currentA,
                    cpuUsagePercent: cpuPct,
                    gpuUsagePercent: gpuPct,
                    gpuMemoryUsedMB: gpuMemMB,
                    maxTemperatureC: (flags & pointFlagHasMaxTemp) != 0 ? maxTempRaw : nil,
                    averageTemperatureC: (flags & pointFlagHasAvgTemp) != 0 ? avgTempRaw : nil,
                    thermalState: thermalState,
                    batteryPercent: (flags & pointFlagHasBatteryPct) != 0 ? battPctRaw : nil,
                    batteryPowerWatts: (flags & pointFlagHasBatteryPower) != 0 ? battPowerRaw : nil,
                    isDesktopMac: (flags & pointFlagDesktop) != 0,
                    externalConnected: (flags & pointFlagExternal) != 0,
                    isCharging: (flags & pointFlagCharging) != 0
                )
                points.append(point)
            }

            return AgentSessionSnapshot(
                schemaVersion: AgentSessionSnapshot.currentSchemaVersion,
                lastSavedAt: Date(timeIntervalSinceReferenceDate: lastSavedRef),
                sessionStartTime: Date(timeIntervalSinceReferenceDate: sessionStartRef),
                totalSampleCount: Int(totalSampleCount64),
                activeElapsedSeconds: activeElapsed,
                sumSystemWatts: sumSystem,
                peakSystemWatts: peakSystem,
                minSystemWatts: minSystemWatts,
                sumSocWatts: sumSoc,
                peakSocWatts: peakSoc,
                totalEnergyWh: totalEnergyWh,
                lastIntegratedTimestamp: lastIntegratedTimestamp,
                lastIntegratedSystemWatts: lastIntegratedWatts,
                isPaused: isPaused,
                history: points
            )
        }
    }

    private static func encodeThermalState(_ state: ThermalStateLevel) -> UInt8 {
        switch state {
        case .nominal: return 0
        case .fair: return 1
        case .serious: return 2
        case .critical: return 3
        }
    }

    private static func decodeThermalState(_ byte: UInt8) -> ThermalStateLevel? {
        switch byte {
        case 0: return .nominal
        case 1: return .fair
        case 2: return .serious
        case 3: return .critical
        default: return nil
        }
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendInt64(_ value: Int64, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendDouble(_ value: Double, to data: inout Data) {
        var le = value.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendFloat(_ value: Float, to data: inout Data) {
        var le = value.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func readUInt32(_ buffer: UnsafeRawBufferPointer, offset: inout Int) -> UInt32 {
        var value: UInt32 = 0
        withUnsafeMutableBytes(of: &value) { dest in
            dest.copyBytes(from: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + 4)]))
        }
        offset += 4
        return UInt32(littleEndian: value)
    }

    private static func readInt64(_ buffer: UnsafeRawBufferPointer, offset: inout Int) -> Int64 {
        var value: Int64 = 0
        withUnsafeMutableBytes(of: &value) { dest in
            dest.copyBytes(from: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + 8)]))
        }
        offset += 8
        return Int64(littleEndian: value)
    }

    private static func readDouble(_ buffer: UnsafeRawBufferPointer, offset: inout Int) -> Double {
        var bits: UInt64 = 0
        withUnsafeMutableBytes(of: &bits) { dest in
            dest.copyBytes(from: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + 8)]))
        }
        offset += 8
        return Double(bitPattern: UInt64(littleEndian: bits))
    }

    private static func readFloat(_ buffer: UnsafeRawBufferPointer, offset: inout Int) -> Float {
        var bits: UInt32 = 0
        withUnsafeMutableBytes(of: &bits) { dest in
            dest.copyBytes(from: UnsafeRawBufferPointer(rebasing: buffer[offset..<(offset + 4)]))
        }
        offset += 4
        return Float(bitPattern: UInt32(littleEndian: bits))
    }
}
