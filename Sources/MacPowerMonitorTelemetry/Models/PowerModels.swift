import Foundation

// MARK: - App Notifications

public extension Notification.Name {
    static let macPowerMonitorOpenMainWindow = Notification.Name("MacPowerMonitor.openMainWindow")
    static let macPowerMonitorDidEnterBackground = Notification.Name("MacPowerMonitor.didEnterBackground")
}

// MARK: - Navigation & Settings Enums

public enum NavigationTab: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case overview
    case processes
    case hardware
    case settings

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .overview: return "功耗总览"
        case .processes: return "进程能耗"
        case .hardware: return "硬件与传感"
        case .settings: return "统计与设置"
        }
    }

    public var systemImage: String {
        switch self {
        case .overview: return "bolt.fill"
        case .processes: return "cpu"
        case .hardware: return "thermometer.medium"
        case .settings: return "slider.horizontal.3"
        }
    }

    public init?(cliArgument: String) {
        switch cliArgument.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "overview", "dashboard", "home":
            self = .overview
        case "processes", "process", "apps":
            self = .processes
        case "hardware", "sensors", "details":
            self = .hardware
        case "settings", "session", "stats":
            self = .settings
        default:
            return nil
        }
    }
}

public enum SamplingInterval: Double, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case halfSecond = 0.5
    case oneSecond = 1.0
    case twoSeconds = 2.0
    case fiveSeconds = 5.0

    public var id: Double { rawValue }

    public var seconds: TimeInterval { rawValue }

    public var label: String {
        switch self {
        case .halfSecond: return "0.5 秒"
        case .oneSecond: return "1 秒"
        case .twoSeconds: return "2 秒"
        case .fiveSeconds: return "5 秒"
        }
    }

    public var shortLabel: String {
        switch self {
        case .halfSecond: return "0.5s"
        case .oneSecond: return "1s"
        case .twoSeconds: return "2s"
        case .fiveSeconds: return "5s"
        }
    }
}

public enum SamplingDetailLevel: String, CaseIterable, Codable, Sendable, Hashable {
    /// Background resident mode (pure-AppKit menu bar agent): fast wattage only.
    case minimal
    /// Menu bar popover mode: wattage + core SoC temps + top apps.
    case popover
    /// Main dashboard visible: full sensors, fans, GPU stats, and process attribution.
    case full
}

public enum ChartTimeWindow: Int, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900
    case thirtyMinutes = 1800

    public var id: Int { rawValue }

    public var seconds: TimeInterval { TimeInterval(rawValue) }

    public var label: String {
        switch self {
        case .oneMinute: return "1 分钟"
        case .fiveMinutes: return "5 分钟"
        case .fifteenMinutes: return "15 分钟"
        case .thirtyMinutes: return "30 分钟"
        }
    }
}

public enum MenuBarDisplayMode: String, CaseIterable, Identifiable, Codable, Sendable, Hashable {
    case iconAndTotalWatts
    case totalWattsOnly
    case totalAndSocWatts
    case iconOnly

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .iconAndTotalWatts: return "图标 + 整机功耗"
        case .totalWattsOnly: return "仅显示整机功耗"
        case .totalAndSocWatts: return "整机 / SoC 功耗"
        case .iconOnly: return "仅显示图标"
        }
    }
}

public enum ThermalStateLevel: String, CaseIterable, Codable, Sendable, Hashable {
    case nominal
    case fair
    case serious
    case critical

    public var localizedTitle: String {
        switch self {
        case .nominal: return "正常"
        case .fair: return "偏暖"
        case .serious: return "较高"
        case .critical: return "过热"
        }
    }

    public init(processInfoState: ProcessInfo.ThermalState) {
        switch processInfoState {
        case .nominal:
            self = .nominal
        case .fair:
            self = .fair
        case .serious:
            self = .serious
        case .critical:
            self = .critical
        @unknown default:
            self = .nominal
        }
    }
}

public enum SensorCategory: String, CaseIterable, Codable, Sendable, Hashable {
    case cpu
    case gpu
    case soc
    case memory
    case battery
    case ssd
    case ambient
    case powerSupply
    case other

    public var localizedTitle: String {
        switch self {
        case .cpu: return "CPU 核心"
        case .gpu: return "GPU 图形"
        case .soc: return "SoC 芯片"
        case .memory: return "内存"
        case .battery: return "电池"
        case .ssd: return "固态硬盘"
        case .ambient: return "机身与环境"
        case .powerSupply: return "供电模块"
        case .other: return "其他传感器"
        }
    }
}

// MARK: - Telemetry Models

public struct SensorReading: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let category: SensorCategory
    public let valueCelsius: Double

    public init(
        id: String,
        name: String,
        category: SensorCategory,
        valueCelsius: Double
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.valueCelsius = valueCelsius
    }
}

public struct FanReading: Identifiable, Codable, Sendable, Hashable {
    public let id: Int
    public let name: String
    public let currentRPM: Double
    public let minRPM: Double
    public let maxRPM: Double

    public var speedPercent: Double {
        guard maxRPM > 0 else { return 0 }
        let span = maxRPM - minRPM
        if span > 0 {
            let ratio = (currentRPM - minRPM) / span
            return min(max(ratio * 100.0, 0), 100)
        }
        return min(max((currentRPM / maxRPM) * 100.0, 0), 100)
    }

    public init(
        id: Int,
        name: String,
        currentRPM: Double,
        minRPM: Double,
        maxRPM: Double
    ) {
        self.id = id
        self.name = name
        self.currentRPM = currentRPM
        self.minRPM = minRPM
        self.maxRPM = maxRPM
    }
}

public struct ProcessEnergyInfo: Identifiable, Codable, Sendable, Hashable {
    public let pid: Int32
    public var id: Int32 { pid }
    public let name: String
    public let bundleIdentifier: String?
    public let cpuPercent: Double
    public let wakeupsPerSec: Double
    public let diskReadBytesPerSec: Double
    public let diskWriteBytesPerSec: Double
    public let memoryMB: Double
    public let energyImpact: Double
    public let estimatedWatts: Double
    public let iconPath: String?

    public init(
        pid: Int32,
        name: String,
        bundleIdentifier: String? = nil,
        cpuPercent: Double = 0,
        wakeupsPerSec: Double = 0,
        diskReadBytesPerSec: Double = 0,
        diskWriteBytesPerSec: Double = 0,
        memoryMB: Double = 0,
        energyImpact: Double = 0,
        estimatedWatts: Double = 0,
        iconPath: String? = nil
    ) {
        self.pid = pid
        self.name = name
        self.bundleIdentifier = bundleIdentifier
        self.cpuPercent = cpuPercent
        self.wakeupsPerSec = wakeupsPerSec
        self.diskReadBytesPerSec = diskReadBytesPerSec
        self.diskWriteBytesPerSec = diskWriteBytesPerSec
        self.memoryMB = memoryMB
        self.energyImpact = energyImpact
        self.estimatedWatts = estimatedWatts
        self.iconPath = iconPath
    }
}

public struct PowerSourceInfo: Codable, Sendable, Hashable {
    public let isDesktopMac: Bool
    public let externalConnected: Bool
    public let isCharging: Bool
    public let batteryPercent: Double?
    public let batteryPowerWatts: Double?
    public let batteryVoltageV: Double?
    public let batteryAmperageA: Double?
    public let batteryTempC: Double?
    public let cycleCount: Int?
    public let healthPercent: Double?
    public let timeRemainingMinutes: Int?
    public let adapterWatts: Double?
    public let systemPowerInWatts: Double?
    public let systemLoadWatts: Double?
    public let systemVoltageInV: Double?
    public let systemCurrentInA: Double?
    public let wallEstimateWatts: Double?
    public let adapterEfficiencyLossWatts: Double?

    public var statusSummary: String {
        if isDesktopMac {
            return "桌面交流供电"
        }
        if externalConnected {
            if isCharging {
                return "交流充电中"
            }
            if let pct = batteryPercent, pct >= 99 {
                return "交流供电 · 已充满"
            }
            return "交流适配器供电"
        }
        return "电池供电中"
    }

    public init(
        isDesktopMac: Bool = true,
        externalConnected: Bool = true,
        isCharging: Bool = false,
        batteryPercent: Double? = nil,
        batteryPowerWatts: Double? = nil,
        batteryVoltageV: Double? = nil,
        batteryAmperageA: Double? = nil,
        batteryTempC: Double? = nil,
        cycleCount: Int? = nil,
        healthPercent: Double? = nil,
        timeRemainingMinutes: Int? = nil,
        adapterWatts: Double? = nil,
        systemPowerInWatts: Double? = nil,
        systemLoadWatts: Double? = nil,
        systemVoltageInV: Double? = nil,
        systemCurrentInA: Double? = nil,
        wallEstimateWatts: Double? = nil,
        adapterEfficiencyLossWatts: Double? = nil
    ) {
        self.isDesktopMac = isDesktopMac
        self.externalConnected = externalConnected
        self.isCharging = isCharging
        self.batteryPercent = batteryPercent
        self.batteryPowerWatts = batteryPowerWatts
        self.batteryVoltageV = batteryVoltageV
        self.batteryAmperageA = batteryAmperageA
        self.batteryTempC = batteryTempC
        self.cycleCount = cycleCount
        self.healthPercent = healthPercent
        self.timeRemainingMinutes = timeRemainingMinutes
        self.adapterWatts = adapterWatts
        self.systemPowerInWatts = systemPowerInWatts
        self.systemLoadWatts = systemLoadWatts
        self.systemVoltageInV = systemVoltageInV
        self.systemCurrentInA = systemCurrentInA
        self.wallEstimateWatts = wallEstimateWatts
        self.adapterEfficiencyLossWatts = adapterEfficiencyLossWatts
    }
}

public struct TelemetryBackendStatus: Codable, Sendable, Hashable {
    public let ioReportAvailable: Bool
    public let ioReportChannelsSummary: String
    public let powerTelemetryAvailable: Bool
    public let smcAvailable: Bool
    public let smcSensorCount: Int
    public let gpuStatsAvailable: Bool
    public let notes: [String]

    public init(
        ioReportAvailable: Bool = false,
        ioReportChannelsSummary: String = "",
        powerTelemetryAvailable: Bool = false,
        smcAvailable: Bool = false,
        smcSensorCount: Int = 0,
        gpuStatsAvailable: Bool = false,
        notes: [String] = []
    ) {
        self.ioReportAvailable = ioReportAvailable
        self.ioReportChannelsSummary = ioReportChannelsSummary
        self.powerTelemetryAvailable = powerTelemetryAvailable
        self.smcAvailable = smcAvailable
        self.smcSensorCount = smcSensorCount
        self.gpuStatsAvailable = gpuStatsAvailable
        self.notes = notes
    }
}

public struct CoreTier: Identifiable, Codable, Sendable, Hashable {
    public var id: String { "\(perfLevel)-\(name)" }
    public let name: String
    public let localizedName: String
    public let count: Int
    public let perfLevel: Int

    public init(
        name: String,
        localizedName: String? = nil,
        count: Int,
        perfLevel: Int = 0
    ) {
        self.name = name
        if let localizedName {
            self.localizedName = localizedName
        } else {
            switch name.lowercased() {
            case "super": self.localizedName = "超大核"
            case "performance": self.localizedName = "性能核"
            case "efficiency": self.localizedName = "能效核"
            default: self.localizedName = name
            }
        }
        self.count = count
        self.perfLevel = perfLevel
    }
}

public struct HardwareProfile: Codable, Sendable, Hashable {
    public let chipName: String
    public let modelIdentifier: String
    public let totalCores: Int
    public let coreTiers: [CoreTier]
    public let totalMemoryGB: Double
    public let osVersion: String

    public var coreTopologySummary: String {
        guard !coreTiers.isEmpty else {
            return "\(totalCores) 核"
        }
        let breakdown = coreTiers
            .map { "\($0.count) \($0.name)" }
            .joined(separator: " + ")
        return "\(totalCores) 核 (\(breakdown))"
    }

    public init(
        chipName: String,
        modelIdentifier: String,
        totalCores: Int,
        coreTiers: [CoreTier] = [],
        totalMemoryGB: Double,
        osVersion: String
    ) {
        self.chipName = chipName
        self.modelIdentifier = modelIdentifier
        self.totalCores = totalCores
        self.coreTiers = coreTiers
        self.totalMemoryGB = totalMemoryGB
        self.osVersion = osVersion
    }

    public static let unknown = HardwareProfile(
        chipName: "Apple Silicon",
        modelIdentifier: "Mac",
        totalCores: ProcessInfo.processInfo.processorCount,
        coreTiers: [],
        totalMemoryGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824.0,
        osVersion: ProcessInfo.processInfo.operatingSystemVersionString
    )
}

/// Compact value-type time-series record retained in rolling history (zero heap allocations per point).
public struct PowerHistoryPoint: Identifiable, Codable, Sendable, Hashable {
    public var id: Date { timestamp }

    public let timestamp: Date
    public let totalSystemWatts: Double
    public let socPackageWatts: Double
    public let cpuWatts: Double
    public let gpuWatts: Double
    public let aneWatts: Double
    public let dramWatts: Double
    public let otherSocWatts: Double
    public let wallEstimateWatts: Double
    public let adapterLossWatts: Double
    public let systemVoltageV: Double
    public let systemCurrentA: Double
    public let cpuUsagePercent: Double
    public let gpuUsagePercent: Double
    public let gpuMemoryUsedMB: Double
    public let maxTemperatureC: Double?
    public let averageTemperatureC: Double?
    public let thermalState: ThermalStateLevel
    public let batteryPercent: Double?
    public let batteryPowerWatts: Double?
    public let isDesktopMac: Bool
    public let externalConnected: Bool
    public let isCharging: Bool

    public init(
        timestamp: Date = Date(),
        totalSystemWatts: Double = 0,
        socPackageWatts: Double = 0,
        cpuWatts: Double = 0,
        gpuWatts: Double = 0,
        aneWatts: Double = 0,
        dramWatts: Double = 0,
        otherSocWatts: Double = 0,
        wallEstimateWatts: Double = 0,
        adapterLossWatts: Double = 0,
        systemVoltageV: Double = 0,
        systemCurrentA: Double = 0,
        cpuUsagePercent: Double = 0,
        gpuUsagePercent: Double = 0,
        gpuMemoryUsedMB: Double = 0,
        maxTemperatureC: Double? = nil,
        averageTemperatureC: Double? = nil,
        thermalState: ThermalStateLevel = .nominal,
        batteryPercent: Double? = nil,
        batteryPowerWatts: Double? = nil,
        isDesktopMac: Bool = true,
        externalConnected: Bool = true,
        isCharging: Bool = false
    ) {
        self.timestamp = timestamp
        self.totalSystemWatts = totalSystemWatts
        self.socPackageWatts = socPackageWatts
        self.cpuWatts = cpuWatts
        self.gpuWatts = gpuWatts
        self.aneWatts = aneWatts
        self.dramWatts = dramWatts
        self.otherSocWatts = otherSocWatts
        self.wallEstimateWatts = wallEstimateWatts
        self.adapterLossWatts = adapterLossWatts
        self.systemVoltageV = systemVoltageV
        self.systemCurrentA = systemCurrentA
        self.cpuUsagePercent = cpuUsagePercent
        self.gpuUsagePercent = gpuUsagePercent
        self.gpuMemoryUsedMB = gpuMemoryUsedMB
        self.maxTemperatureC = maxTemperatureC
        self.averageTemperatureC = averageTemperatureC
        self.thermalState = thermalState
        self.batteryPercent = batteryPercent
        self.batteryPowerWatts = batteryPowerWatts
        self.isDesktopMac = isDesktopMac
        self.externalConnected = externalConnected
        self.isCharging = isCharging
    }
}

public struct PowerSample: Identifiable, Codable, Sendable, Hashable {
    public let id: UUID
    public let timestamp: Date
    public let totalSystemWatts: Double
    public let socPackageWatts: Double
    public let cpuWatts: Double
    public let gpuWatts: Double
    public let aneWatts: Double
    public let dramWatts: Double
    public let otherSocWatts: Double
    public let cpuClusterWatts: [String: Double]
    public let wallEstimateWatts: Double?
    public let adapterLossWatts: Double?
    public let systemVoltageV: Double?
    public let systemCurrentA: Double?
    public let cpuUsagePercent: Double
    public let gpuUsagePercent: Double
    public let gpuRendererPercent: Double
    public let gpuTilerPercent: Double
    public let gpuMemoryUsedMB: Double
    public let thermalState: ThermalStateLevel
    public let temperatures: [SensorReading]
    public let fans: [FanReading]
    public let powerSource: PowerSourceInfo
    public let topProcesses: [ProcessEnergyInfo]
    public let backendStatus: TelemetryBackendStatus

    public var unattributedSystemWatts: Double {
        max(0, totalSystemWatts - socPackageWatts)
    }

    public var peakTemperatureCelsius: Double? {
        temperatures.map(\.valueCelsius).max()
    }

    public var averageSocTemperatureCelsius: Double? {
        let socSensors = temperatures.filter {
            $0.category == .cpu || $0.category == .gpu || $0.category == .soc
        }
        let target = socSensors.isEmpty ? temperatures : socSensors
        guard !target.isEmpty else { return nil }
        return target.reduce(0.0) { $0 + $1.valueCelsius } / Double(target.count)
    }

    public func toHistoryPoint() -> PowerHistoryPoint {
        PowerHistoryPoint(
            timestamp: timestamp,
            totalSystemWatts: totalSystemWatts,
            socPackageWatts: socPackageWatts,
            cpuWatts: cpuWatts,
            gpuWatts: gpuWatts,
            aneWatts: aneWatts,
            dramWatts: dramWatts,
            otherSocWatts: otherSocWatts,
            wallEstimateWatts: wallEstimateWatts ?? powerSource.wallEstimateWatts ?? 0,
            adapterLossWatts: adapterLossWatts ?? powerSource.adapterEfficiencyLossWatts ?? 0,
            systemVoltageV: systemVoltageV ?? powerSource.systemVoltageInV ?? 0,
            systemCurrentA: systemCurrentA ?? powerSource.systemCurrentInA ?? 0,
            cpuUsagePercent: cpuUsagePercent,
            gpuUsagePercent: gpuUsagePercent,
            gpuMemoryUsedMB: gpuMemoryUsedMB,
            maxTemperatureC: peakTemperatureCelsius,
            averageTemperatureC: averageSocTemperatureCelsius,
            thermalState: thermalState,
            batteryPercent: powerSource.batteryPercent,
            batteryPowerWatts: powerSource.batteryPowerWatts,
            isDesktopMac: powerSource.isDesktopMac,
            externalConnected: powerSource.externalConnected,
            isCharging: powerSource.isCharging
        )
    }

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        totalSystemWatts: Double = 0,
        socPackageWatts: Double = 0,
        cpuWatts: Double = 0,
        gpuWatts: Double = 0,
        aneWatts: Double = 0,
        dramWatts: Double = 0,
        otherSocWatts: Double = 0,
        cpuClusterWatts: [String: Double] = [:],
        wallEstimateWatts: Double? = nil,
        adapterLossWatts: Double? = nil,
        systemVoltageV: Double? = nil,
        systemCurrentA: Double? = nil,
        cpuUsagePercent: Double = 0,
        gpuUsagePercent: Double = 0,
        gpuRendererPercent: Double = 0,
        gpuTilerPercent: Double = 0,
        gpuMemoryUsedMB: Double = 0,
        thermalState: ThermalStateLevel = .nominal,
        temperatures: [SensorReading] = [],
        fans: [FanReading] = [],
        powerSource: PowerSourceInfo = PowerSourceInfo(),
        topProcesses: [ProcessEnergyInfo] = [],
        backendStatus: TelemetryBackendStatus = TelemetryBackendStatus()
    ) {
        self.id = id
        self.timestamp = timestamp
        self.totalSystemWatts = totalSystemWatts
        self.socPackageWatts = socPackageWatts
        self.cpuWatts = cpuWatts
        self.gpuWatts = gpuWatts
        self.aneWatts = aneWatts
        self.dramWatts = dramWatts
        self.otherSocWatts = otherSocWatts
        self.cpuClusterWatts = cpuClusterWatts
        self.wallEstimateWatts = wallEstimateWatts
        self.adapterLossWatts = adapterLossWatts
        self.systemVoltageV = systemVoltageV
        self.systemCurrentA = systemCurrentA
        self.cpuUsagePercent = cpuUsagePercent
        self.gpuUsagePercent = gpuUsagePercent
        self.gpuRendererPercent = gpuRendererPercent
        self.gpuTilerPercent = gpuTilerPercent
        self.gpuMemoryUsedMB = gpuMemoryUsedMB
        self.thermalState = thermalState
        self.temperatures = temperatures
        self.fans = fans
        self.powerSource = powerSource
        self.topProcesses = topProcesses
        self.backendStatus = backendStatus
    }
}

public struct SessionStats: Codable, Sendable, Hashable {
    public let startTime: Date
    public let sampleCount: Int
    public let elapsedSeconds: TimeInterval
    public let avgSystemWatts: Double
    public let peakSystemWatts: Double
    public let minSystemWatts: Double
    public let avgSocWatts: Double
    public let peakSocWatts: Double
    public let totalEnergyWh: Double
    public let estimatedCost: Double
    public let electricityRatePerKWh: Double
    public let currencySymbol: String

    public var totalEnergyKWh: Double {
        totalEnergyWh / 1000.0
    }

    public init(
        startTime: Date = Date(),
        sampleCount: Int = 0,
        elapsedSeconds: TimeInterval = 0,
        avgSystemWatts: Double = 0,
        peakSystemWatts: Double = 0,
        minSystemWatts: Double = 0,
        avgSocWatts: Double = 0,
        peakSocWatts: Double = 0,
        totalEnergyWh: Double = 0,
        estimatedCost: Double = 0,
        electricityRatePerKWh: Double = 0.6,
        currencySymbol: String = "¥"
    ) {
        self.startTime = startTime
        self.sampleCount = sampleCount
        self.elapsedSeconds = elapsedSeconds
        self.avgSystemWatts = avgSystemWatts
        self.peakSystemWatts = peakSystemWatts
        self.minSystemWatts = minSystemWatts
        self.avgSocWatts = avgSocWatts
        self.peakSocWatts = peakSocWatts
        self.totalEnergyWh = totalEnergyWh
        self.estimatedCost = estimatedCost
        self.electricityRatePerKWh = electricityRatePerKWh
        self.currencySymbol = currencySymbol
    }

    public static func empty(
        startTime: Date = Date(),
        electricityRatePerKWh: Double = 0.6,
        currencySymbol: String = "¥"
    ) -> SessionStats {
        SessionStats(
            startTime: startTime,
            sampleCount: 0,
            elapsedSeconds: 0,
            avgSystemWatts: 0,
            peakSystemWatts: 0,
            minSystemWatts: 0,
            avgSocWatts: 0,
            peakSocWatts: 0,
            totalEnergyWh: 0,
            estimatedCost: 0,
            electricityRatePerKWh: electricityRatePerKWh,
            currencySymbol: currencySymbol
        )
    }
}

// MARK: - Telemetry Provider Protocol

public protocol PowerTelemetryProviding: Sendable {
    func readHardwareProfile() -> HardwareProfile
    func sample() async -> PowerSample
    func sample(detail: SamplingDetailLevel) async -> PowerSample
    func sampleSync(detail: SamplingDetailLevel) -> PowerSample
    func resetSamplingBaselines()
}

public extension PowerTelemetryProviding {
    func sample(detail: SamplingDetailLevel) async -> PowerSample {
        await sample()
    }

    func sampleSync(detail: SamplingDetailLevel) -> PowerSample {
        PowerSample()
    }

    func resetSamplingBaselines() {}
}
