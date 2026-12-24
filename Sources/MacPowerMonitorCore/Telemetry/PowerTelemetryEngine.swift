import Foundation

public final class PowerTelemetryEngine: PowerTelemetryProviding, @unchecked Sendable {
    private let hardwareProfile: HardwareProfile
    private let ioReportReader: IOReportPowerReader
    private let batteryReader: BatteryAndWallPowerReader
    private let smcReader: SMCAndThermalReader
    private let processReader: ProcessAndSystemReader
    private let samplingLock = NSLock()
    private var hasCompletedFirstSample = false

    public init() {
        let profile = ProcessAndSystemReader.readHardwareProfile()
        self.hardwareProfile = profile
        self.ioReportReader = IOReportPowerReader(hasThreePerfLevels: profile.coreTiers.count >= 3)
        self.batteryReader = BatteryAndWallPowerReader()
        self.smcReader = SMCAndThermalReader()
        self.processReader = ProcessAndSystemReader(coreCount: profile.totalCores)
    }

    public func readHardwareProfile() -> HardwareProfile {
        hardwareProfile
    }

    public func sample() async -> PowerSample {
        // Ensure a brief baseline delta window on the very first cold call so sample #1 has live readings
        let needsWarmupWait: UInt64 = samplingLock.withLock {
            if !hasCompletedFirstSample {
                let elapsed = ioReportReader.timeSinceLastSampleSeconds
                if elapsed < 0.08 {
                    return UInt64((0.10 - elapsed) * 1_000_000_000)
                }
            }
            return 0
        }

        if needsWarmupWait > 0 {
            try? await Task.sleep(nanoseconds: needsWarmupWait)
        }

        return await Task.detached(priority: .userInitiated) { [self] in
            self.collectSampleSync()
        }.value
    }

    private func collectSampleSync() -> PowerSample {
        samplingLock.lock()
        defer {
            hasCompletedFirstSample = true
            samplingLock.unlock()
        }

        let timestamp = Date()
        let ioReport = ioReportReader.sample()
        let battery = batteryReader.read()
        let smc = smcReader.read()

        // 1. Reconcile SoC subsystem powers (zero double-counting)
        let cpuWatts = ioReport.cpuWatts
        let gpuWatts = ioReport.gpuWatts
        let aneWatts = ioReport.aneWatts
        let dramWatts: Double
        if ioReport.hasEnergyModelDRAM {
            dramWatts = ioReport.dramWatts
        } else if let smcDram = smc.dramPowerWatts {
            dramWatts = smcDram
        } else {
            dramWatts = 0
        }

        let coreSubsystemsSum = cpuWatts + gpuWatts + aneWatts + dramWatts
        var otherSocWatts = ioReport.otherSocWatts
        let socPackageWatts: Double

        // If SMC PMU/SoC package rail (PPMR) is live and captures uncore/fabric/media/display overhead,
        // fold the remainder cleanly into otherSocWatts so subsystems sum exactly to socPackageWatts.
        if let smcSocRail = smc.socRailPowerWatts, smcSocRail > coreSubsystemsSum + otherSocWatts {
            otherSocWatts = smcSocRail - coreSubsystemsSum
            socPackageWatts = smcSocRail
        } else {
            socPackageWatts = coreSubsystemsSum + otherSocWatts
        }

        // 2. Reconcile Total System Power
        // AppleSmartBattery PowerTelemetryData refreshes periodically (~15–30s), while SMC PSTR
        // provides a live ~1Hz feed of the same system power rail. Prefer PowerTelemetryData when fresh
        // or when SMC PSTR is unavailable; otherwise use live SMC PSTR for crisp real-time curves.
        let pSource = battery.powerSource
        let ptdPrimaryWatts = pSource.systemLoadWatts ?? pSource.systemPowerInWatts
        let ptdIsFresh = (battery.powerTelemetryUpdateAgeSeconds ?? 999) <= 3.0

        var rawSystemWatts: Double = 0
        if ptdIsFresh, let ptdW = ptdPrimaryWatts, ptdW > 0.1 {
            rawSystemWatts = ptdW
        } else if let smcTotal = smc.systemTotalPowerWatts, smcTotal > 0.1 {
            rawSystemWatts = smcTotal
        } else if let ptdW = ptdPrimaryWatts, ptdW > 0.1 {
            rawSystemWatts = ptdW
        } else if let smcDCIn = smc.dcInPowerWatts, smcDCIn > 0.1 {
            rawSystemWatts = smcDCIn
        } else if let battW = pSource.batteryPowerWatts, abs(battW) > 0.1 {
            rawSystemWatts = abs(battW)
        } else {
            rawSystemWatts = socPackageWatts
        }

        let totalSystemWatts = max(rawSystemWatts, socPackageWatts)

        // 3. Reconcile Voltage, Current, Wall Estimate & Adapter Loss
        let systemVoltageV = smc.dcInVoltageV ?? pSource.systemVoltageInV ?? pSource.batteryVoltageV
        let systemCurrentA = smc.dcInCurrentA ?? pSource.systemCurrentInA ?? pSource.batteryAmperageA

        var wallEstimateWatts = pSource.wallEstimateWatts
        var adapterLossWatts = pSource.adapterEfficiencyLossWatts

        if pSource.externalConnected,
           let baseSysIn = pSource.systemPowerInWatts ?? pSource.systemLoadWatts,
           baseSysIn > 0.5,
           let baseLoss = pSource.adapterEfficiencyLossWatts,
           baseLoss >= 0 {
            let lossRatio = min(max(baseLoss / baseSysIn, 0.03), 0.50)
            // Keep wall power & adapter loss physically consistent with live totalSystemWatts
            if abs(totalSystemWatts - baseSysIn) > baseSysIn * 0.08 || (wallEstimateWatts ?? 0) < totalSystemWatts {
                let dynamicLoss = totalSystemWatts * lossRatio
                adapterLossWatts = dynamicLoss
                wallEstimateWatts = totalSystemWatts + dynamicLoss
            }
        }

        // 4. Sample CPU/GPU utilization & attribute live power to top processes
        let attributableWatts = max(cpuWatts + gpuWatts * 0.35, socPackageWatts * 0.65)
        let sysAndProc = processReader.sample(attributableWatts: attributableWatts)

        // 5. Merge temperatures (add MacBook battery temp if reported by battery but absent from SMC)
        var temperatures = smc.temperatures
        if let battTemp = pSource.batteryTempC,
           !temperatures.contains(where: { $0.category == .battery }) {
            temperatures.append(SensorReading(
                id: "battery-temp",
                name: "电池温度",
                category: .battery,
                valueCelsius: battTemp
            ))
        }

        // 6. Assemble backend diagnostics
        var notes: [String] = []
        notes.append(contentsOf: ioReport.notes)
        notes.append(contentsOf: battery.notes)
        notes.append(contentsOf: smc.notes)
        notes.append(contentsOf: sysAndProc.notes)

        let backendStatus = TelemetryBackendStatus(
            ioReportAvailable: ioReport.available,
            ioReportChannelsSummary: ioReport.channelsSummary,
            powerTelemetryAvailable: battery.powerTelemetryAvailable,
            smcAvailable: smc.smcAvailable,
            smcSensorCount: smc.smcSensorCount,
            gpuStatsAvailable: sysAndProc.gpuStatsAvailable,
            notes: notes
        )

        return PowerSample(
            timestamp: timestamp,
            totalSystemWatts: totalSystemWatts,
            socPackageWatts: socPackageWatts,
            cpuWatts: cpuWatts,
            gpuWatts: gpuWatts,
            aneWatts: aneWatts,
            dramWatts: dramWatts,
            otherSocWatts: otherSocWatts,
            cpuClusterWatts: ioReport.cpuClusterWatts,
            wallEstimateWatts: wallEstimateWatts,
            adapterLossWatts: adapterLossWatts,
            systemVoltageV: systemVoltageV,
            systemCurrentA: systemCurrentA,
            cpuUsagePercent: sysAndProc.cpuUsagePercent,
            gpuUsagePercent: sysAndProc.gpuUsagePercent,
            gpuRendererPercent: sysAndProc.gpuRendererPercent,
            gpuTilerPercent: sysAndProc.gpuTilerPercent,
            gpuMemoryUsedMB: sysAndProc.gpuMemoryUsedMB,
            thermalState: smc.thermalState,
            temperatures: temperatures,
            fans: smc.fans,
            powerSource: pSource,
            topProcesses: sysAndProc.topProcesses,
            backendStatus: backendStatus
        )
    }
}
