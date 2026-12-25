import Foundation
import IOKit

internal struct BatteryAndWallSnapshot: Sendable {
    let powerSource: PowerSourceInfo
    let powerTelemetryAvailable: Bool
    let powerTelemetryUpdateAgeSeconds: Double?
    let notes: [String]
}

internal final class BatteryAndWallPowerReader: @unchecked Sendable {
    private let lock = NSLock()
    private var cachedService: io_service_t = 0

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

        var updateAge: Double?
        if let updateTime = intValue(props["UpdateTime"]), updateTime > 0 {
            let now = Date().timeIntervalSince1970
            updateAge = max(0, now - Double(updateTime))
        }

        // Parse PowerTelemetryData (available on Apple Silicon Desktop Macs & MacBooks)
        var powerTelemetryAvailable = false
        var systemPowerInWatts: Double?
        var systemLoadWatts: Double?
        var systemVoltageInV: Double?
        var systemCurrentInA: Double?
        var wallEstimateWatts: Double?
        var adapterLossWatts: Double?
        var telemetryBatteryPowerWatts: Double?
        var notes: [String] = []

        if let ptd = props["PowerTelemetryData"] as? [String: Any] {
            if let loadMW = doubleValue(ptd["SystemLoad"]), loadMW > 0 {
                systemLoadWatts = loadMW / 1000.0
                powerTelemetryAvailable = true
            }
            if let powerInMW = doubleValue(ptd["SystemPowerIn"]), powerInMW > 0 {
                systemPowerInWatts = powerInMW / 1000.0
                powerTelemetryAvailable = true
            }
            if let voltMV = doubleValue(ptd["SystemVoltageIn"]), voltMV > 0 {
                systemVoltageInV = voltMV / 1000.0
                powerTelemetryAvailable = true
            }
            if let currMA = doubleValue(ptd["SystemCurrentIn"]), currMA > 0 {
                systemCurrentInA = currMA / 1000.0
                powerTelemetryAvailable = true
            }
            if let battPowMW = signedDoubleValue(ptd["BatteryPower"]), battPowMW != 0 {
                telemetryBatteryPowerWatts = battPowMW / 1000.0
            }

            // WallEnergyEstimate, AdapterEfficiencyLoss, and SystemEnergyConsumed in AppleSmartBattery
            // are energy per 1s tick in µWh (1 µWh / 1s = 3.6 mW = 0.0036 W).
            // Verify dynamically against SystemEnergyConsumed vs SystemPowerIn if available.
            var energyTickToWatts = 0.0036
            if let sysPowerInW = systemPowerInWatts ?? systemLoadWatts,
               let sysEnergyConsumed = doubleValue(ptd["SystemEnergyConsumed"]),
               sysEnergyConsumed > 0, sysPowerInW > 0.1 {
                let impliedFactor = sysPowerInW / sysEnergyConsumed
                if impliedFactor > 0.002 && impliedFactor < 0.005 {
                    energyTickToWatts = impliedFactor
                } else if impliedFactor > 0.0005 && impliedFactor < 0.002 {
                    // Fallback in case a future OS reports mW directly
                    energyTickToWatts = 0.001
                }
            }

            if let wallRaw = doubleValue(ptd["WallEnergyEstimate"]), wallRaw > 0 {
                let candidate = wallRaw * energyTickToWatts
                if candidate > 0.1 && candidate < 1000.0 {
                    wallEstimateWatts = candidate
                }
            }
            if let lossRaw = doubleValue(ptd["AdapterEfficiencyLoss"]), lossRaw >= 0 {
                let candidate = lossRaw * energyTickToWatts
                if candidate >= 0 && candidate < 300.0 {
                    adapterLossWatts = candidate
                }
            }

            // Sanity check: wall estimate should never be below system power in when on AC
            if let sysIn = systemPowerInWatts ?? systemLoadWatts,
               let loss = adapterLossWatts,
               let wall = wallEstimateWatts,
               wall < sysIn * 0.95 {
                wallEstimateWatts = sysIn + loss
            }

            if powerTelemetryAvailable && includeNotes {
                notes.append(isDesktopMac ? "桌面 Mac 交流供电遥测 (PowerTelemetryData)" : "AppleSmartBattery 供电遥测活跃")
            }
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

            if let tbp = telemetryBatteryPowerWatts {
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
            systemPowerInWatts: systemPowerInWatts,
            systemLoadWatts: systemLoadWatts,
            systemVoltageInV: systemVoltageInV,
            systemCurrentInA: systemCurrentInA,
            wallEstimateWatts: wallEstimateWatts,
            adapterEfficiencyLossWatts: adapterLossWatts
        )

        return BatteryAndWallSnapshot(
            powerSource: info,
            powerTelemetryAvailable: powerTelemetryAvailable,
            powerTelemetryUpdateAgeSeconds: updateAge,
            notes: notes
        )
    }

    // MARK: - IORegistry Helpers

    private func readPowerSourceProperties() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }

        if cachedService == 0 {
            cachedService = Self.openPowerSourceService()
        }
        guard cachedService != 0 else { return nil }

        var propsRef: Unmanaged<CFMutableDictionary>?
        var kr = IORegistryEntryCreateCFProperties(cachedService, &propsRef, kCFAllocatorDefault, 0)
        if kr != KERN_SUCCESS {
            // Re-open service once in case the registry handle invalidated across sleep/wake
            IOObjectRelease(cachedService)
            cachedService = Self.openPowerSourceService()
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
