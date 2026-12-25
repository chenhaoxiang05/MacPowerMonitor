import Foundation

public final class PowerTelemetryEngine: PowerTelemetryProviding, @unchecked Sendable {
    private let hardwareProfile: HardwareProfile
    private let ioReportReader: IOReportPowerReader
    private let batteryReader: BatteryAndWallPowerReader
    private let smcReader: SMCAndThermalReader
    // Lazily instantiated ONLY on .popover / .full so pure-AppKit .minimal resident agent never allocates process state
    private var processReader: ProcessAndSystemReader?
    private let samplingLock = NSLock()
    private var hasCompletedFirstSample = false
    private var lastDetailLevel: SamplingDetailLevel?

    public init() {
        let profile = ProcessAndSystemReader.readHardwareProfile()
        self.hardwareProfile = profile
        self.ioReportReader = IOReportPowerReader(hasThreePerfLevels: profile.coreTiers.count >= 3)
        self.batteryReader = BatteryAndWallPowerReader()
        self.smcReader = SMCAndThermalReader()
        self.processReader = nil
    }

    public func readHardwareProfile() -> HardwareProfile {
        hardwareProfile
    }

    /// Resets delta baselines across IOReport, Battery cache, and Process reader (if allocated)
    /// so the first sample after Mac sleep/wake never produces stale spikes or phantom deltas.
    public func resetSamplingBaselines() {
        samplingLock.lock()
        defer { samplingLock.unlock() }
        autoreleasepool {
            ioReportReader.resetBaseline()
            batteryReader.resetCache()
            processReader?.resetCaches()
        }
    }

    /// Synchronous, thread-safe sampling entry point for zero-Swift-Concurrency GCD callers (e.g., pure-AppKit Agent).
    /// Runs completely on the caller's thread inside `autoreleasepool` without touching Swift Concurrency thread pools.
    public func sampleSync(detail: SamplingDetailLevel) -> PowerSample {
        collectSampleSync(detail: detail)
    }

    public func sample() async -> PowerSample {
        await sample(detail: .full)
    }

    public func sample(detail: SamplingDetailLevel) async -> PowerSample {
        // Prepare lazy baselines & determine whether a short one-time delta warmup is needed
        let needsWarmupWait: UInt64 = samplingLock.withLock {
            if detail != .minimal {
                var didInitLazyBaseline = false
                if processReader == nil {
                    processReader = ProcessAndSystemReader(coreCount: hardwareProfile.totalCores)
                    didInitLazyBaseline = true
                }
                if ioReportReader.needsPMPBaseline {
                    ioReportReader.preparePMPBaseline()
                    didInitLazyBaseline = true
                }
                if didInitLazyBaseline {
                    return 90_000_000 // 90ms so first .popover / .full sample has real process & PMP deltas
                }
            }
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

        let priority: TaskPriority = (detail == .minimal) ? .utility : .userInitiated
        return await Task.detached(priority: priority) { [self] in
            self.sampleSync(detail: detail)
        }.value
    }

    private func collectSampleSync(detail: SamplingDetailLevel) -> PowerSample {
        samplingLock.lock()
        defer {
            hasCompletedFirstSample = true
            lastDetailLevel = detail
            samplingLock.unlock()
        }

        return autoreleasepool {
            // Release ProcessAndSystemReader completely when entering or running .minimal background mode
            if detail == .minimal, let existingReader = processReader {
                existingReader.resetCaches()
                processReader = nil
            }

            let timestamp = Date()
            // In .minimal mode, skip expensive (~14ms) PMP firmware IPC when SMC PPMR or Energy Model CPU
            // is available so background polling completes in ~2–3ms with <0.5% CPU while preserving live wattage.
            let includePMPEnergy = (detail != .minimal) || !(smcReader.hasSocPowerRail || ioReportReader.hasEnergyModelCPU)
            let ioReport = ioReportReader.sample(
                includePMPEnergy: includePMPEnergy,
                includeMetadata: detail != .minimal
            )
            let battery: BatteryAndWallSnapshot
            if detail == .minimal {
                battery = batteryReader.readMinimal()
            } else {
                battery = batteryReader.read(includeNotes: detail == .full)
            }
            let smc: SMCAndThermalSnapshot
            switch detail {
            case .minimal:
                smc = smcReader.readPowerRailsOnly()
            case .popover:
                smc = smcReader.readPowerRailsAndCoreTemps()
            case .full:
                smc = smcReader.read()
            }

            // 1. Reconcile SoC subsystem powers (zero double-counting)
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

            let cpuWatts: Double
            if ioReport.hasEnergyModelCPU || ioReport.hasPMPEnergy {
                cpuWatts = ioReport.cpuWatts
            } else if let smcCpuRail = smc.cpuRailPowerWatts {
                if let socCeiling = smc.socRailPowerWatts {
                    cpuWatts = min(smcCpuRail, max(0, socCeiling - gpuWatts - dramWatts - aneWatts))
                } else {
                    cpuWatts = smcCpuRail
                }
            } else {
                cpuWatts = 0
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

            // 4. Tiered system & process sampling
            let sysAndProc: SystemAndProcessSnapshot
            switch detail {
            case .minimal:
                // Pure background: ProcessAndSystemReader is nil (never instantiated in resident agent)
                sysAndProc = SystemAndProcessSnapshot(
                    cpuUsagePercent: 0,
                    gpuUsagePercent: 0,
                    gpuRendererPercent: 0,
                    gpuTilerPercent: 0,
                    gpuMemoryUsedMB: 0,
                    gpuStatsAvailable: false,
                    topProcesses: [],
                    notes: []
                )
            case .popover:
                let reader = ensureProcessReaderLocked()
                let attributableWatts = max(cpuWatts + gpuWatts * 0.35, socPackageWatts * 0.65)
                sysAndProc = reader.sample(
                    attributableWatts: attributableWatts,
                    maxProcesses: 5,
                    includeGPU: false
                )
            case .full:
                let reader = ensureProcessReaderLocked()
                let attributableWatts = max(cpuWatts + gpuWatts * 0.35, socPackageWatts * 0.65)
                sysAndProc = reader.sample(
                    attributableWatts: attributableWatts,
                    maxProcesses: 25,
                    includeGPU: true
                )
            }

            // 5. Merge temperatures (skip battery temp append in minimal mode)
            var temperatures = smc.temperatures
            if detail != .minimal,
               let battTemp = pSource.batteryTempC,
               !temperatures.contains(where: { $0.category == .battery }) {
                temperatures.append(SensorReading(
                    id: "battery-temp",
                    name: "电池温度",
                    category: .battery,
                    valueCelsius: battTemp
                ))
            }

            // 6. Assemble backend diagnostics (zero unnecessary allocations in minimal mode)
            var notes: [String] = []
            if detail == .full {
                notes.append(contentsOf: ioReport.notes)
                notes.append(contentsOf: battery.notes)
                notes.append(contentsOf: smc.notes)
                notes.append(contentsOf: sysAndProc.notes)
            }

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

    private func ensureProcessReaderLocked() -> ProcessAndSystemReader {
        if let existing = processReader {
            return existing
        }
        let created = ProcessAndSystemReader(coreCount: hardwareProfile.totalCores)
        processReader = created
        return created
    }
}
