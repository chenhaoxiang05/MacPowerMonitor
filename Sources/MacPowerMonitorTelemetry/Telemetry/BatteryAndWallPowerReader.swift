import Foundation
import IOKit
import CoreFoundation

internal struct BatteryAndWallSnapshot: Sendable {
    let powerSource: PowerSourceInfo
    let powerTelemetryAvailable: Bool
    let powerTelemetryUpdateAgeSeconds: Double?
    let notes: [String]
}

internal final class BatteryAndWallPowerReader: @unchecked Sendable {
    private struct CachedTelemetryData {
        var available: Bool = false
        var systemPowerInWatts: Double?
        var systemLoadWatts: Double?
        var systemVoltageInV: Double?
        var systemCurrentInA: Double?
        var wallEstimateWatts: Double?
        var adapterLossWatts: Double?
        var telemetryBatteryPowerWatts: Double?
        var updateTimeEpoch: Double?
    }

    // Pre-allocated immutable CFString keys (instance properties on lock-guarded reader for strict Swift 6 concurrency)
    private let keyBatteryInstalled: CFString = "BatteryInstalled" as CFString
    private let keyMaxCapacity: CFString = "MaxCapacity" as CFString
    private let keyCurrentCapacity: CFString = "CurrentCapacity" as CFString
    private let keyAppleRawMaxCapacity: CFString = "AppleRawMaxCapacity" as CFString
    private let keyDesignCapacity: CFString = "DesignCapacity" as CFString
    private let keyExternalConnected: CFString = "ExternalConnected" as CFString
    private let keyIsCharging: CFString = "IsCharging" as CFString
    private let keyVoltage: CFString = "Voltage" as CFString
    private let keyInstantAmperage: CFString = "InstantAmperage" as CFString
    private let keyAmperage: CFString = "Amperage" as CFString
    private let keyUpdateTime: CFString = "UpdateTime" as CFString
    private let keyPowerTelemetryData: CFString = "PowerTelemetryData" as CFString

    private static let desktopTelemetryRefreshIntervalNs: UInt64 = 15_000_000_000 // 15s (PTD refreshes every 15-30s; SMC updates 1Hz)
    private static let laptopTelemetryRefreshIntervalNs: UInt64 = 5_000_000_000   // 5s on MacBook

    private let lock = NSLock()
    private var cachedService: io_service_t = 0
    private var knownDesktopMode: Bool?
    private var cachedTelemetry = CachedTelemetryData()
    private var lastTelemetryRefreshNs: UInt64 = 0
    private var lastMinimalSnapshot: BatteryAndWallSnapshot?
    private var lastMinimalSnapshotNs: UInt64 = 0

    init() {
        lock.lock()
        cachedService = Self.openPowerSourceService()
        lock.unlock()
    }

    deinit {
        if cachedService != 0 {
            IOObjectRelease(cachedService)
            cachedService = 0
        }
    }

    /// Resets cached telemetry and refreshes the IOKit service handle (called on sleep/wake recovery).
    func resetCache() {
        lock.lock()
        defer { lock.unlock() }
        if cachedService != 0 {
            IOObjectRelease(cachedService)
            cachedService = 0
        }
        cachedService = Self.openPowerSourceService()
        lastTelemetryRefreshNs = 0
        lastMinimalSnapshot = nil
        lastMinimalSnapshotNs = 0
        cachedTelemetry = CachedTelemetryData()
    }

    /// Ultra-low-allocation read for `.minimal` background mode using targeted `IORegistryEntryCreateCFProperty`
    /// instead of dumping all ~80 properties via `IORegistryEntryCreateCFProperties`.
    /// On Desktop Macs, caches `PowerTelemetryData` for 15s so 14/15 ticks perform ZERO CF allocations.
    func readMinimal(forceRefreshTelemetry: Bool = false) -> BatteryAndWallSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let nowNs = DispatchTime.now().uptimeNanoseconds

        // Fast path on Desktop Macs: 14 out of 15 ticks return cached snapshot with ZERO IOKit/CF allocations
        if !forceRefreshTelemetry,
           knownDesktopMode == true,
           let cached = lastMinimalSnapshot,
           nowNs >= lastTelemetryRefreshNs,
           (nowNs - lastTelemetryRefreshNs) < Self.desktopTelemetryRefreshIntervalNs {
            let extraAge = nowNs >= lastMinimalSnapshotNs ? Double(nowNs - lastMinimalSnapshotNs) / 1e9 : 0
            let adjustedAge = cached.powerTelemetryUpdateAgeSeconds.map { $0 + extraAge }
            return BatteryAndWallSnapshot(
                powerSource: cached.powerSource,
                powerTelemetryAvailable: cached.powerTelemetryAvailable,
                powerTelemetryUpdateAgeSeconds: adjustedAge,
                notes: []
            )
        }

        return autoreleasepool {
            ensureServiceOpenLocked()
            guard cachedService != 0 else {
                return BatteryAndWallSnapshot(
                    powerSource: PowerSourceInfo(
                        isDesktopMac: knownDesktopMode ?? true,
                        externalConnected: true,
                        isCharging: false
                    ),
                    powerTelemetryAvailable: false,
                    powerTelemetryUpdateAgeSeconds: nil,
                    notes: []
                )
            }

            // Detect Desktop Mac vs MacBook once via targeted scalar reads
            if knownDesktopMode == nil {
                var batteryInstalled = boolValue(readPropertyLocked(keyBatteryInstalled)) ?? false
                var maxCap = intValue(readPropertyLocked(keyMaxCapacity)) ?? 0
                var rawMaxCap = intValue(readPropertyLocked(keyAppleRawMaxCapacity)) ?? 0
                var designCap = intValue(readPropertyLocked(keyDesignCapacity)) ?? 0

                // If service handle looked stale on first probe, reopen once and retry
                if !batteryInstalled && maxCap == 0 && readPropertyLocked(keyExternalConnected) == nil {
                    reopenServiceLocked()
                    batteryInstalled = boolValue(readPropertyLocked(keyBatteryInstalled)) ?? false
                    maxCap = intValue(readPropertyLocked(keyMaxCapacity)) ?? 0
                    rawMaxCap = intValue(readPropertyLocked(keyAppleRawMaxCapacity)) ?? 0
                    designCap = intValue(readPropertyLocked(keyDesignCapacity)) ?? 0
                }

                let hasBattery = batteryInstalled && (maxCap > 0 || rawMaxCap > 0 || designCap > 0)
                knownDesktopMode = !hasBattery
            }

            let isDesktopMac = knownDesktopMode ?? true

            if isDesktopMac {
                // Targeted read of ONLY ExternalConnected, UpdateTime, and PowerTelemetryData (every 15s)
                var extConnected = boolValue(readPropertyLocked(keyExternalConnected))
                var ptdObj = readPropertyLocked(keyPowerTelemetryData)
                if extConnected == nil && ptdObj == nil {
                    reopenServiceLocked()
                    extConnected = boolValue(readPropertyLocked(keyExternalConnected))
                    ptdObj = readPropertyLocked(keyPowerTelemetryData)
                }

                let updateTime = intValue(readPropertyLocked(keyUpdateTime))
                let parsed = parsePowerTelemetryData(ptdObj as? [String: Any], updateTime: updateTime)
                cachedTelemetry = parsed
                lastTelemetryRefreshNs = nowNs

                let updateAge: Double? = parsed.updateTimeEpoch.map { max(0, Date().timeIntervalSince1970 - $0) }
                let info = PowerSourceInfo(
                    isDesktopMac: true,
                    externalConnected: extConnected ?? true,
                    isCharging: false,
                    systemPowerInWatts: parsed.systemPowerInWatts,
                    systemLoadWatts: parsed.systemLoadWatts,
                    systemVoltageInV: parsed.systemVoltageInV,
                    systemCurrentInA: parsed.systemCurrentInA,
                    wallEstimateWatts: parsed.wallEstimateWatts,
                    adapterEfficiencyLossWatts: parsed.adapterLossWatts
                )
                let snap = BatteryAndWallSnapshot(
                    powerSource: info,
                    powerTelemetryAvailable: parsed.available,
                    powerTelemetryUpdateAgeSeconds: updateAge,
                    notes: []
                )
                lastMinimalSnapshot = snap
                lastMinimalSnapshotNs = nowNs
                return snap
            } else {
                // MacBook .minimal path: read ONLY the 6 needed battery scalars + PowerTelemetryData every 5s
                let externalConnected = boolValue(readPropertyLocked(keyExternalConnected)) ?? false
                let isCharging = boolValue(readPropertyLocked(keyIsCharging)) ?? false
                let currentCap = intValue(readPropertyLocked(keyCurrentCapacity)) ?? 0
                let maxCap = intValue(readPropertyLocked(keyMaxCapacity)) ?? 0
                let voltMV = doubleValue(readPropertyLocked(keyVoltage))
                let ampMA = signedDoubleValue(readPropertyLocked(keyInstantAmperage))
                    ?? signedDoubleValue(readPropertyLocked(keyAmperage))

                let needsTelemetryRefresh = forceRefreshTelemetry
                    || lastTelemetryRefreshNs == 0
                    || nowNs < lastTelemetryRefreshNs
                    || (nowNs - lastTelemetryRefreshNs) >= Self.laptopTelemetryRefreshIntervalNs

                if needsTelemetryRefresh {
                    let ptdObj = readPropertyLocked(keyPowerTelemetryData)
                    let updateTime = intValue(readPropertyLocked(keyUpdateTime))
                    cachedTelemetry = parsePowerTelemetryData(ptdObj as? [String: Any], updateTime: updateTime)
                    lastTelemetryRefreshNs = nowNs
                }

                let parsed = cachedTelemetry
                let updateAge: Double? = parsed.updateTimeEpoch.map { max(0, Date().timeIntervalSince1970 - $0) }

                let batteryPercent: Double? = (maxCap > 0)
                    ? min(max((Double(currentCap) / Double(maxCap)) * 100.0, 0), 100)
                    : nil
                let batteryVoltageV: Double? = (voltMV ?? 0) > 0 ? voltMV! / 1000.0 : nil
                let batteryAmperageA: Double? = ampMA.map { $0 / 1000.0 }
                let batteryPowerWatts: Double?
                if let tbp = parsed.telemetryBatteryPowerWatts {
                    batteryPowerWatts = tbp
                } else if let v = batteryVoltageV, let a = batteryAmperageA {
                    batteryPowerWatts = v * a
                } else {
                    batteryPowerWatts = nil
                }

                let info = PowerSourceInfo(
                    isDesktopMac: false,
                    externalConnected: externalConnected,
                    isCharging: isCharging,
                    batteryPercent: batteryPercent,
                    batteryPowerWatts: batteryPowerWatts,
                    batteryVoltageV: batteryVoltageV,
                    batteryAmperageA: batteryAmperageA,
                    systemPowerInWatts: parsed.systemPowerInWatts,
                    systemLoadWatts: parsed.systemLoadWatts,
                    systemVoltageInV: parsed.systemVoltageInV,
                    systemCurrentInA: parsed.systemCurrentInA,
                    wallEstimateWatts: parsed.wallEstimateWatts,
                    adapterEfficiencyLossWatts: parsed.adapterLossWatts
                )
                return BatteryAndWallSnapshot(
                    powerSource: info,
                    powerTelemetryAvailable: parsed.available,
                    powerTelemetryUpdateAgeSeconds: updateAge,
                    notes: []
                )
            }
        }
    }

    /// Full read for `.popover` / `.full` dashboard modes (includes cycle count, health%, adapter watts, battery temp, time remaining).
    func read(includeNotes: Bool = true) -> BatteryAndWallSnapshot {
        guard let props = readPowerSourceProperties() else {
            return BatteryAndWallSnapshot(
                powerSource: PowerSourceInfo(
                    isDesktopMac: true,
                    externalConnected: true,
                    isCharging: false
                ),
                powerTelemetryAvailable: false,
                powerTelemetryUpdateAgeSeconds: nil,
                notes: includeNotes ? ["未找到 AppleSmartBattery / IOPMPowerSource 服务"] : []
            )
        }

        let batteryInstalled = boolValue(props["BatteryInstalled"]) ?? false
        let maxCapacity = intValue(props["MaxCapacity"]) ?? 0
        let rawMaxCapacity = intValue(props["AppleRawMaxCapacity"]) ?? 0
        let designCapacity = intValue(props["DesignCapacity"]) ?? 0
        let hasBattery = batteryInstalled && (maxCapacity > 0 || rawMaxCapacity > 0 || designCapacity > 0)
        let isDesktopMac = !hasBattery

        let externalConnected = boolValue(props["ExternalConnected"]) ?? isDesktopMac
        let isCharging = hasBattery ? (boolValue(props["IsCharging"]) ?? false) : false

        let updateTime = intValue(props["UpdateTime"])
        let parsed = parsePowerTelemetryData(props["PowerTelemetryData"] as? [String: Any], updateTime: updateTime)
        let updateAge: Double? = parsed.updateTimeEpoch.map { max(0, Date().timeIntervalSince1970 - $0) }

        var notes: [String] = []
        if parsed.available && includeNotes {
            notes.append(isDesktopMac ? "桌面 Mac 交流供电遥测 (PowerTelemetryData)" : "AppleSmartBattery 供电遥测活跃")
        }

        // Adapter rated wattage (primarily on MacBooks / USB-C PD)
        var adapterWatts: Double?
        if let adapterDetails = props["AdapterDetails"] as? [String: Any],
           let watts = doubleValue(adapterDetails["Watts"]), watts > 0 {
            adapterWatts = watts
        }

        // MacBook battery fields (remain nil on Desktop Macs)
        var batteryPercent: Double?
        var batteryPowerWatts: Double?
        var batteryVoltageV: Double?
        var batteryAmperageA: Double?
        var batteryTempC: Double?
        var cycleCount: Int?
        var healthPercent: Double?
        var timeRemainingMinutes: Int?

        if hasBattery {
            let currentCap = intValue(props["CurrentCapacity"]) ?? 0
            if maxCapacity > 0 {
                let pct = (Double(currentCap) / Double(maxCapacity)) * 100.0
                batteryPercent = min(max(pct, 0), 100)
            }

            if let voltMV = doubleValue(props["Voltage"]), voltMV > 0 {
                batteryVoltageV = voltMV / 1000.0
            }

            if let ampMA = signedDoubleValue(props["InstantAmperage"]) ?? signedDoubleValue(props["Amperage"]) {
                batteryAmperageA = ampMA / 1000.0
            }

            if let tbp = parsed.telemetryBatteryPowerWatts {
                batteryPowerWatts = tbp
            } else if let v = batteryVoltageV, let a = batteryAmperageA {
                batteryPowerWatts = v * a
            }

            if let rawTemp = doubleValue(props["Temperature"]), rawTemp > 0 {
                // AppleSmartBattery reports Temperature in 0.01 °C (e.g., 2985 -> 29.85 °C)
                let celsius = rawTemp > 200 ? rawTemp / 100.0 : rawTemp
                if celsius >= 5.0 && celsius <= 85.0 {
                    batteryTempC = celsius
                }
            }

            if let cycles = intValue(props["CycleCount"]), cycles >= 0 {
                cycleCount = cycles
            }

            if rawMaxCapacity > 0 && designCapacity > 0 {
                let health = (Double(rawMaxCapacity) / Double(designCapacity)) * 100.0
                healthPercent = min(max(health, 0), 100)
            }

            if let rem = intValue(props["TimeRemaining"]), rem > 0 && rem < 65535 {
                timeRemainingMinutes = rem
            } else if !externalConnected, let emptyMin = intValue(props["AvgTimeToEmpty"]), emptyMin > 0 && emptyMin < 65535 {
                timeRemainingMinutes = emptyMin
            } else if isCharging, let fullMin = intValue(props["AvgTimeToFull"]), fullMin > 0 && fullMin < 65535 {
                timeRemainingMinutes = fullMin
            }
        }

        let info = PowerSourceInfo(
            isDesktopMac: isDesktopMac,
            externalConnected: externalConnected,
            isCharging: isCharging,
            batteryPercent: batteryPercent,
            batteryPowerWatts: batteryPowerWatts,
            batteryVoltageV: batteryVoltageV,
            batteryAmperageA: batteryAmperageA,
            batteryTempC: batteryTempC,
            cycleCount: cycleCount,
            healthPercent: healthPercent,
            timeRemainingMinutes: timeRemainingMinutes,
            adapterWatts: adapterWatts,
            systemPowerInWatts: parsed.systemPowerInWatts,
            systemLoadWatts: parsed.systemLoadWatts,
            systemVoltageInV: parsed.systemVoltageInV,
            systemCurrentInA: parsed.systemCurrentInA,
            wallEstimateWatts: parsed.wallEstimateWatts,
            adapterEfficiencyLossWatts: parsed.adapterLossWatts
        )

        // Warm minimal caches too so switching .full -> .minimal avoids redundant immediate re-reads
        let nowNs = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        knownDesktopMode = isDesktopMac
        cachedTelemetry = parsed
        lastTelemetryRefreshNs = nowNs
        if isDesktopMac {
            lastMinimalSnapshot = BatteryAndWallSnapshot(
                powerSource: info,
                powerTelemetryAvailable: parsed.available,
                powerTelemetryUpdateAgeSeconds: updateAge,
                notes: []
            )
            lastMinimalSnapshotNs = nowNs
        }
        lock.unlock()

        return BatteryAndWallSnapshot(
            powerSource: info,
            powerTelemetryAvailable: parsed.available,
            powerTelemetryUpdateAgeSeconds: updateAge,
            notes: notes
        )
    }

    // MARK: - PowerTelemetryData Parsing

    private func parsePowerTelemetryData(_ ptd: [String: Any]?, updateTime: Int?) -> CachedTelemetryData {
        var result = CachedTelemetryData()
        if let ut = updateTime, ut > 0 {
            result.updateTimeEpoch = Double(ut)
        }
        guard let ptd else { return result }

        if let loadMW = doubleValue(ptd["SystemLoad"]), loadMW > 0 {
            result.systemLoadWatts = loadMW / 1000.0
            result.available = true
        }
        if let powerInMW = doubleValue(ptd["SystemPowerIn"]), powerInMW > 0 {
            result.systemPowerInWatts = powerInMW / 1000.0
            result.available = true
        }
        if let voltMV = doubleValue(ptd["SystemVoltageIn"]), voltMV > 0 {
            result.systemVoltageInV = voltMV / 1000.0
            result.available = true
        }
        if let currMA = doubleValue(ptd["SystemCurrentIn"]), currMA > 0 {
            result.systemCurrentInA = currMA / 1000.0
            result.available = true
        }
        if let battPowMW = signedDoubleValue(ptd["BatteryPower"]), battPowMW != 0 {
            result.telemetryBatteryPowerWatts = battPowMW / 1000.0
        }

        // WallEnergyEstimate, AdapterEfficiencyLoss, and SystemEnergyConsumed in AppleSmartBattery
        // are energy per 1s tick in µWh (1 µWh / 1s = 3.6 mW = 0.0036 W).
        // Verify dynamically against SystemEnergyConsumed vs SystemPowerIn if available.
        var energyTickToWatts = 0.0036
        if let sysPowerInW = result.systemPowerInWatts ?? result.systemLoadWatts,
           let sysEnergyConsumed = doubleValue(ptd["SystemEnergyConsumed"]),
           sysEnergyConsumed > 0, sysPowerInW > 0.1 {
            let impliedFactor = sysPowerInW / sysEnergyConsumed
            if impliedFactor > 0.002 && impliedFactor < 0.005 {
                energyTickToWatts = impliedFactor
            } else if impliedFactor > 0.0005 && impliedFactor < 0.002 {
                energyTickToWatts = 0.001
            }
        }

        if let wallRaw = doubleValue(ptd["WallEnergyEstimate"]), wallRaw > 0 {
            let candidate = wallRaw * energyTickToWatts
            if candidate > 0.1 && candidate < 1000.0 {
                result.wallEstimateWatts = candidate
            }
        }
        if let lossRaw = doubleValue(ptd["AdapterEfficiencyLoss"]), lossRaw >= 0 {
            let candidate = lossRaw * energyTickToWatts
            if candidate >= 0 && candidate < 300.0 {
                result.adapterLossWatts = candidate
            }
        }

        // Sanity check: wall estimate should never be below system power in when on AC
        if let sysIn = result.systemPowerInWatts ?? result.systemLoadWatts,
           let loss = result.adapterLossWatts,
           let wall = result.wallEstimateWatts,
           wall < sysIn * 0.95 {
            result.wallEstimateWatts = sysIn + loss
        }

        return result
    }

    // MARK: - IORegistry Helpers

    private func ensureServiceOpenLocked() {
        if cachedService == 0 {
            cachedService = Self.openPowerSourceService()
        }
    }

    private func reopenServiceLocked() {
        if cachedService != 0 {
            IOObjectRelease(cachedService)
            cachedService = 0
        }
        cachedService = Self.openPowerSourceService()
    }

    private func readPropertyLocked(_ key: CFString) -> Any? {
        guard cachedService != 0 else { return nil }
        guard let ref = IORegistryEntryCreateCFProperty(cachedService, key, kCFAllocatorDefault, 0) else {
            return nil
        }
        return ref.takeRetainedValue()
    }

    private func readPowerSourceProperties() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }

        ensureServiceOpenLocked()
        guard cachedService != 0 else { return nil }

        var propsRef: Unmanaged<CFMutableDictionary>?
        var kr = IORegistryEntryCreateCFProperties(cachedService, &propsRef, kCFAllocatorDefault, 0)
        if kr != KERN_SUCCESS {
            reopenServiceLocked()
            guard cachedService != 0 else { return nil }
            propsRef = nil
            kr = IORegistryEntryCreateCFProperties(cachedService, &propsRef, kCFAllocatorDefault, 0)
        }
        if kr == KERN_SUCCESS, let dict = propsRef?.takeRetainedValue() as? [String: Any] {
            return dict
        }
        return nil
    }

    private static func openPowerSourceService() -> io_service_t {
        for serviceName in ["AppleSmartBattery", "IOPMPowerSource"] {
            guard let matching = IOServiceMatching(serviceName) else { continue }
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != 0 {
                return service
            }
        }
        return 0
    }

    private func boolValue(_ raw: Any?) -> Bool? {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return nil
    }

    private func intValue(_ raw: Any?) -> Int? {
        if let i = raw as? Int { return i }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }

    private func doubleValue(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private func signedDoubleValue(_ raw: Any?) -> Double? {
        guard let n = raw as? NSNumber else { return doubleValue(raw) }
        // Handle unsigned 64-bit representation of negative signed integers from IOKit
        let u64 = n.uint64Value
        let s64 = Int64(bitPattern: u64)
        if s64 < 0 && s64 > -1_000_000 {
            return Double(s64)
        }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
}
