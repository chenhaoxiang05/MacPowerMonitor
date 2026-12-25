import Foundation
import IOKit
import CoreFoundation
import Darwin

internal struct SMCAndThermalSnapshot: Sendable {
    let smcAvailable: Bool
    let smcSensorCount: Int
    let thermalState: ThermalStateLevel
    let temperatures: [SensorReading]
    let fans: [FanReading]
    let systemTotalPowerWatts: Double?   // PSTR
    let dcInPowerWatts: Double?          // PDTR / PD0R
    let socRailPowerWatts: Double?       // PPMR
    let cpuRailPowerWatts: Double?       // PP0b (fast SMC CPU buck rail fallback)
    let dramPowerWatts: Double?          // PHPM
    let dcInVoltageV: Double?            // VD0R
    let dcInCurrentA: Double?            // ID0R
    let notes: [String]
}

internal final class SMCAndThermalReader: @unchecked Sendable {
    // Exact 80-byte C struct layout matching AppleSMC user client (selector 2)
    private struct SMCKeyData_vers_t {
        var major: CChar = 0
        var minor: CChar = 0
        var build: CChar = 0
        var reserved: CChar = 0
        var release: UInt16 = 0
    }

    private struct SMCKeyData_pLimitData_t {
        var version: UInt16 = 0
        var length: UInt16 = 0
        var cpuPLimit: UInt32 = 0
        var gpuPLimit: UInt32 = 0
        var memPLimit: UInt32 = 0
    }

    private struct SMCKeyData_keyInfo_t {
        var dataSize: UInt32 = 0
        var dataType: UInt32 = 0
        var dataAttributes: UInt8 = 0
        var _pad0: UInt8 = 0
        var _pad1: UInt8 = 0
        var _pad2: UInt8 = 0
    }

    private struct SMCKeyData_t {
        var key: UInt32 = 0
        var vers: SMCKeyData_vers_t = .init()
        var _padVers: UInt16 = 0
        var pLimitData: SMCKeyData_pLimitData_t = .init()
        var keyInfo: SMCKeyData_keyInfo_t = .init()
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var _padData8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        ) = (0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0, 0,0,0,0,0,0,0,0)
    }

    private struct CachedKeyMeta {
        let code: UInt32
        let dataSize: UInt32
        let dataType: UInt32
    }

    private struct TempSensorSpec {
        let key: String
        let label: String
        let category: SensorCategory
    }

    // Known human-readable Apple Silicon (M1–M6) temperature sensor specs
    private static let curatedTempSpecs: [TempSensorSpec] = [
        // CPU
        TempSensorSpec(key: "TVDC", label: "CPU 核心峰值", category: .cpu),
        TempSensorSpec(key: "TVDP", label: "CPU 性能/超大核", category: .cpu),
        TempSensorSpec(key: "TVDE", label: "CPU 能效核", category: .cpu),
        TempSensorSpec(key: "Tp01", label: "CPU 性能核 1", category: .cpu),
        TempSensorSpec(key: "Tp05", label: "CPU 性能核 A", category: .cpu),
        TempSensorSpec(key: "Tp09", label: "CPU 性能核 B", category: .cpu),
        TempSensorSpec(key: "Tp0g", label: "CPU 超大核 A", category: .cpu),
        TempSensorSpec(key: "Tp0j", label: "CPU 超大核 B", category: .cpu),
        TempSensorSpec(key: "Tp0D", label: "CPU 核心 D", category: .cpu),
        TempSensorSpec(key: "Tp0H", label: "CPU 核心 H", category: .cpu),
        TempSensorSpec(key: "Tp0L", label: "CPU 核心 L", category: .cpu),
        TempSensorSpec(key: "Tp0P", label: "CPU 核心 P", category: .cpu),
        TempSensorSpec(key: "Te05", label: "CPU 能效核 A", category: .cpu),
        TempSensorSpec(key: "Te07", label: "CPU 能效核 A", category: .cpu),
        TempSensorSpec(key: "Te08", label: "CPU 能效核 B", category: .cpu),
        TempSensorSpec(key: "TC0P", label: "CPU 封装", category: .cpu),
        // GPU
        TempSensorSpec(key: "TVDG", label: "GPU 核心峰值", category: .gpu),
        TempSensorSpec(key: "Tg05", label: "GPU 核心集群 1", category: .gpu),
        TempSensorSpec(key: "Tg01", label: "GPU 核心集群 1", category: .gpu),
        TempSensorSpec(key: "Tg07", label: "GPU 核心集群 2", category: .gpu),
        TempSensorSpec(key: "Tg0D", label: "GPU 核心集群 2", category: .gpu),
        TempSensorSpec(key: "Tg0L", label: "GPU 核心集群 3", category: .gpu),
        TempSensorSpec(key: "Tg1a", label: "GPU 着色器核心", category: .gpu),
        TempSensorSpec(key: "TG0P", label: "GPU 封装", category: .gpu),
        // SoC / ANE / PMU
        TempSensorSpec(key: "TVDA", label: "神经网络引擎 ANE", category: .soc),
        TempSensorSpec(key: "TVD0", label: "SoC 芯片热点", category: .soc),
        TempSensorSpec(key: "TPMP", label: "SoC 电源管理芯片", category: .soc),
        TempSensorSpec(key: "TPDX", label: "主 PMU 热点", category: .soc),
        TempSensorSpec(key: "TRDX", label: "副 PMU 热点", category: .soc),
        TempSensorSpec(key: "Ta0P", label: "SoC 互连结构", category: .soc),
        // Memory / Package
        TempSensorSpec(key: "TCMb", label: "SoC 核心封装", category: .soc),
        TempSensorSpec(key: "TMVR", label: "内存供电 VRM", category: .memory),
        // SSD
        TempSensorSpec(key: "TH0a", label: "NAND 闪存 A", category: .ssd),
        TempSensorSpec(key: "TH0b", label: "NAND 闪存 B", category: .ssd),
        TempSensorSpec(key: "TN00", label: "NVMe 控制器", category: .ssd),
        // Power supply
        TempSensorSpec(key: "TPSD", label: "电源供电模块", category: .powerSupply),
        TempSensorSpec(key: "TPSP", label: "主供电通路", category: .powerSupply),
        TempSensorSpec(key: "TVN1", label: "核心稳压模块", category: .powerSupply),
        // Battery (MacBooks)
        TempSensorSpec(key: "TB0T", label: "电池主传感", category: .battery),
        TempSensorSpec(key: "TB1T", label: "电池电芯 1", category: .battery),
        TempSensorSpec(key: "TB2T", label: "电池电芯 2", category: .battery),
        // Ambient / Wireless / Enclosure
        TempSensorSpec(key: "TW0P", label: "Wi-Fi 无线模块", category: .ambient),
        TempSensorSpec(key: "TVS0", label: "系统风道/机身", category: .ambient),
        TempSensorSpec(key: "Ts00", label: "主板传感 1", category: .ambient),
        TempSensorSpec(key: "Ts01", label: "主板传感 2", category: .ambient),
        TempSensorSpec(key: "Ts0P", label: "掌托/机身", category: .ambient),
        TempSensorSpec(key: "Ts0S", label: "机箱传感", category: .ambient),
        TempSensorSpec(key: "TaLP", label: "进风环境", category: .ambient),
        TempSensorSpec(key: "TaRF", label: "机身风道", category: .ambient),
    ]

    private let lock = NSLock()
    private var smcConn: io_connect_t = 0
    private var smcAvailable = false
    private var keyCache: [String: CachedKeyMeta?] = [:]
    private var activeTempSpecs: [TempSensorSpec] = []
    private var coreTempSpecs: [TempSensorSpec] = []
    private var totalDiscoveredTempSensors: Int = 0
    private var fanCount: Int = 0
    private var socPowerRailDetected = false
    private var fullSensorsDiscovered = false
    private var initNotes: [String] = []

    // Direct stored metadata for hot-path power rails (zero Dictionary/String lookups in .minimal ticks)
    private var railMetaPSTR: CachedKeyMeta?
    private var railMetaPDTR: CachedKeyMeta?
    private var railMetaPD0R: CachedKeyMeta?
    private var railMetaPPMR: CachedKeyMeta?
    private var railMetaPP0b: CachedKeyMeta?
    private var railMetaPP4b: CachedKeyMeta?
    private var railMetaPP2b: CachedKeyMeta?
    private var railMetaPHPM: CachedKeyMeta?
    private var railMetaVD0R: CachedKeyMeta?
    private var railMetaID0R: CachedKeyMeta?

    private static let typeFlt  = fourCC("flt ")
    private static let typeSp78 = fourCC("sp78")
    private static let typeFpe2 = fourCC("fpe2")
    private static let typeUi8  = fourCC("ui8 ")
    private static let typeUi16 = fourCC("ui16")
    private static let typeUi32 = fourCC("ui32")
    private static let typeSi16 = fourCC("si16")
    private static let typeSi32 = fourCC("si32")
    private static let typeIoft = fourCC("ioft")
    private static let typeFlag = fourCC("flag")

    // IOHID fallback symbols
    private typealias FnHIDCreate = @convention(c) (CFAllocator?) -> Unmanaged<AnyObject>?
    private typealias FnHIDSetMatching = @convention(c) (AnyObject, CFDictionary?) -> Void
    private typealias FnHIDCopyServices = @convention(c) (AnyObject) -> Unmanaged<CFArray>?
    private typealias FnHIDServiceCopyProperty = @convention(c) (AnyObject, CFString) -> Unmanaged<AnyObject>?
    private typealias FnHIDServiceCopyEvent = @convention(c) (AnyObject, Int64, Int32, Int64) -> Unmanaged<AnyObject>?
    private typealias FnHIDEventGetFloatValue = @convention(c) (AnyObject, UInt32) -> Double

    private var iokitHandle: UnsafeMutableRawPointer?

    init() {
        openSMCAndDiscoverLocked()
    }

    deinit {
        if smcConn != 0 {
            IOServiceClose(smcConn)
            smcConn = 0
        }
        if let handle = iokitHandle {
            dlclose(handle)
        }
    }

    var hasSocPowerRail: Bool {
        lock.lock()
        defer { lock.unlock() }
        return socPowerRailDetected
    }

    /// Minimal background read: ONLY the cached power/electrical rail keys + thermalState.
    /// Skips all 25 temperature sensors, IOHID fallback, and fan reads for ~1ms execution.
    func readPowerRailsOnly() -> SMCAndThermalSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let thermalState = ThermalStateLevel(processInfoState: ProcessInfo.processInfo.thermalState)
        let rails = readPowerRailsLocked(includeCPUBuckRails: true)

        return SMCAndThermalSnapshot(
            smcAvailable: smcAvailable,
            smcSensorCount: totalDiscoveredTempSensors,
            thermalState: thermalState,
            temperatures: [],
            fans: [],
            systemTotalPowerWatts: rails.pstr,
            dcInPowerWatts: rails.pdtr,
            socRailPowerWatts: rails.ppmr,
            cpuRailPowerWatts: rails.cpuRails,
            dramPowerWatts: rails.phpm,
            dcInVoltageV: rails.vd0r,
            dcInCurrentA: rails.id0r,
            notes: []
        )
    }

    /// Lightweight popover read: power rails + up to 3 core SoC/CPU/GPU temperature sensors + thermalState.
    /// Skips full 25-sensor sweep, IOHID fallback, and fan queries.
    func readPowerRailsAndCoreTemps() -> SMCAndThermalSnapshot {
        lock.lock()
        defer { lock.unlock() }

        ensureFullSensorsDiscoveredLocked()

        let thermalState = ThermalStateLevel(processInfoState: ProcessInfo.processInfo.thermalState)
        let rails = readPowerRailsLocked(includeCPUBuckRails: false)
        var temperatures: [SensorReading] = []
        temperatures.reserveCapacity(coreTempSpecs.count)

        if smcAvailable && smcConn != 0 {
            for spec in coreTempSpecs {
                if let temp = readDoubleLocked(spec.key), temp.isFinite, temp >= 5.0, temp <= 120.0 {
                    temperatures.append(SensorReading(
                        id: "smc-\(spec.key)",
                        name: spec.label,
                        category: spec.category,
                        valueCelsius: temp
                    ))
                }
            }
        }

        return SMCAndThermalSnapshot(
            smcAvailable: smcAvailable,
            smcSensorCount: max(totalDiscoveredTempSensors, temperatures.count),
            thermalState: thermalState,
            temperatures: temperatures,
            fans: [],
            systemTotalPowerWatts: rails.pstr,
            dcInPowerWatts: rails.pdtr,
            socRailPowerWatts: rails.ppmr,
            cpuRailPowerWatts: rails.cpuRails,
            dramPowerWatts: rails.phpm,
            dcInVoltageV: rails.vd0r,
            dcInCurrentA: rails.id0r,
            notes: initNotes
        )
    }

    private struct PowerRails {
        var pstr: Double?
        var pdtr: Double?
        var ppmr: Double?
        var cpuRails: Double?
        var phpm: Double?
        var vd0r: Double?
        var id0r: Double?
    }

    private func readPowerRailsLocked(includeCPUBuckRails: Bool) -> PowerRails {
        var rails = PowerRails()
        guard smcAvailable && smcConn != 0 else { return rails }

        rails.pstr = readValidPowerMetaLocked(railMetaPSTR, minW: 0.2, maxW: 600.0)
        // Only query PDTR/PD0R DC-in fallback when PSTR is unavailable (saves an SMC ioctl every tick)
        if rails.pstr == nil {
            rails.pdtr = readValidPowerMetaLocked(railMetaPDTR, minW: 0.2, maxW: 600.0)
                ?? readValidPowerMetaLocked(railMetaPD0R, minW: 0.2, maxW: 600.0)
        }
        rails.ppmr = readValidPowerMetaLocked(railMetaPPMR, minW: 0.1, maxW: 400.0)
        if includeCPUBuckRails {
            // Sum P/S-cluster buck (PP0b) + E-cluster bucks (PP4b, PP2b) so deep idle still reports real E-core watts
            let pRail = readValidPowerMetaLocked(railMetaPP0b, minW: 0.0, maxW: 300.0)
            let eRailA = readValidPowerMetaLocked(railMetaPP4b, minW: 0.0, maxW: 50.0)
            let eRailB = readValidPowerMetaLocked(railMetaPP2b, minW: 0.0, maxW: 50.0)
            if pRail != nil || eRailA != nil || eRailB != nil {
                rails.cpuRails = (pRail ?? 0) + (eRailA ?? 0) + (eRailB ?? 0)
            }
        }
        rails.phpm = readValidPowerMetaLocked(railMetaPHPM, minW: 0.05, maxW: 60.0)

        if let v = readDoubleMetaLocked(railMetaVD0R), v.isFinite, v > 1.0, v < 60.0 {
            rails.vd0r = v
        }
        if let a = readDoubleMetaLocked(railMetaID0R), a.isFinite, a >= 0.0, a < 40.0 {
            rails.id0r = a
        }
        return rails
    }

    func read() -> SMCAndThermalSnapshot {
        lock.lock()
        defer { lock.unlock() }

        ensureFullSensorsDiscoveredLocked()

        let thermalState = ThermalStateLevel(processInfoState: ProcessInfo.processInfo.thermalState)
        var temperatures: [SensorReading] = []
        var fans: [FanReading] = []
        var notes = initNotes

        let rails = readPowerRailsLocked(includeCPUBuckRails: false)

        if smcAvailable && smcConn != 0 {
            // Read fans
            let currentFanCount = min(max(Int(readDoubleLocked("FNum") ?? Double(fanCount)), 0), 4)
            for idx in 0..<currentFanCount {
                let actual = readDoubleLocked("F\(idx)Ac") ?? 0
                let minRPM = readDoubleLocked("F\(idx)Mn") ?? 0
                let maxRPM = readDoubleLocked("F\(idx)Mx") ?? 0
                if actual.isFinite && actual >= 0 && actual < 20000 {
                    let fanName: String
                    if currentFanCount == 1 {
                        fanName = "系统风扇"
                    } else if currentFanCount == 2 {
                        fanName = idx == 0 ? "左侧风扇" : "右侧风扇"
                    } else {
                        fanName = "风扇 \(idx + 1)"
                    }
                    fans.append(FanReading(
                        id: idx,
                        name: fanName,
                        currentRPM: actual,
                        minRPM: (minRPM.isFinite && minRPM >= 0) ? minRPM : 0,
                        maxRPM: (maxRPM.isFinite && maxRPM > 0) ? maxRPM : max(actual, 4000)
                    ))
                }
            }

            // Read curated SMC temperature sensors
            var seenLabels = Set<String>()
            for spec in activeTempSpecs {
                if let temp = readDoubleLocked(spec.key), temp.isFinite, temp >= 5.0, temp <= 120.0 {
                    let displayName = seenLabels.contains(spec.label) ? "\(spec.label) (\(spec.key))" : spec.label
                    seenLabels.insert(spec.label)
                    temperatures.append(SensorReading(
                        id: "smc-\(spec.key)",
                        name: displayName,
                        category: spec.category,
                        valueCelsius: temp
                    ))
                }
            }
        }

        // Automatic IOHIDEventSystemClient fallback if SMC unavailable or yielded too few sensors
        if temperatures.count < 3 {
            let hidSensors = readIOHIDThermalSensorsLocked()
            if !hidSensors.isEmpty {
                temperatures.append(contentsOf: hidSensors)
                notes.append("已启用 IOHID 热传感器回退 (\(hidSensors.count) 路)")
            }
        }

        let sensorCount = max(totalDiscoveredTempSensors, temperatures.count)

        return SMCAndThermalSnapshot(
            smcAvailable: smcAvailable,
            smcSensorCount: sensorCount,
            thermalState: thermalState,
            temperatures: temperatures,
            fans: fans,
            systemTotalPowerWatts: rails.pstr,
            dcInPowerWatts: rails.pdtr,
            socRailPowerWatts: rails.ppmr,
            cpuRailPowerWatts: rails.cpuRails,
            dramPowerWatts: rails.phpm,
            dcInVoltageV: rails.vd0r,
            dcInCurrentA: rails.id0r,
            notes: notes
        )
    }

    // MARK: - SMC Discovery & Low-Level I/O

    private func openSMCAndDiscoverLocked() {
        guard let matching = IOServiceMatching("AppleSMC") else {
            initNotes.append("无法创建 AppleSMC 匹配字典")
            return
        }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else {
            initNotes.append("未找到 AppleSMC 服务")
            return
        }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        let kr = IOServiceOpen(service, mach_task_self_, 0, &conn)
        guard kr == KERN_SUCCESS else {
            initNotes.append("打开 AppleSMC 失败 (kr=\(kr))")
            return
        }

        self.smcConn = conn
        self.smcAvailable = true

        // Minimal init: pre-cache ONLY the fast power/electrical rail keys (<2ms, zero Dictionary lookup on hot path).
        // Full thermal sensor & fan discovery (#KEY scan) is deferred lazily to the first .popover / .full sample.
        railMetaPSTR = resolveKeyMetaLocked("PSTR")
        railMetaPDTR = resolveKeyMetaLocked("PDTR")
        railMetaPD0R = resolveKeyMetaLocked("PD0R")
        railMetaPPMR = resolveKeyMetaLocked("PPMR")
        railMetaPP0b = resolveKeyMetaLocked("PP0b")
        railMetaPP4b = resolveKeyMetaLocked("PP4b")
        railMetaPP2b = resolveKeyMetaLocked("PP2b")
        railMetaPHPM = resolveKeyMetaLocked("PHPM")
        railMetaVD0R = resolveKeyMetaLocked("VD0R")
        railMetaID0R = resolveKeyMetaLocked("ID0R")
        socPowerRailDetected = (readValidPowerMetaLocked(railMetaPPMR, minW: 0.1, maxW: 400.0) != nil)
    }

    private func ensureFullSensorsDiscoveredLocked() {
        guard !fullSensorsDiscovered, smcAvailable, smcConn != 0 else { return }
        fullSensorsDiscovered = true

        _ = resolveKeyMetaLocked("FNum")
        if let fnum = readDoubleLocked("FNum"), fnum.isFinite, fnum >= 0, fnum <= 4 {
            fanCount = Int(fnum)
            for idx in 0..<fanCount {
                _ = resolveKeyMetaLocked("F\(idx)Ac")
                _ = resolveKeyMetaLocked("F\(idx)Mn")
                _ = resolveKeyMetaLocked("F\(idx)Mx")
            }
        }

        // Discover curated temperature sensors first
        var discovered: [TempSensorSpec] = []
        var validCuratedKeys = Set<String>()
        for spec in Self.curatedTempSpecs {
            if let temp = readDoubleLocked(spec.key), temp.isFinite, temp >= 5.0, temp <= 120.0 {
                discovered.append(spec)
                validCuratedKeys.insert(spec.key)
            }
        }

        // Enumerate total valid T* sensors via #KEY for accurate sensor count & fallback discovery on unknown Mac models
        if let keyCountDouble = readDoubleLocked("#KEY"), keyCountDouble > 0, keyCountDouble < 10000 {
            let totalKeys = UInt32(keyCountDouble)
            var validTempKeyCount = 0
            var dynamicExtras: [TempSensorSpec] = []

            for idx in 0..<totalKeys {
                var input = SMCKeyData_t()
                var output = SMCKeyData_t()
                input.data8 = 8 // kSMCGetKeyFromIndex
                input.data32 = idx
                guard smcCallLocked(input: &input, output: &output) == KERN_SUCCESS, output.result == 0 else {
                    continue
                }
                let firstByte = UInt8((output.key >> 24) & 0xFF)
                guard firstByte == UInt8(ascii: "T") else { continue }
                let keyName = Self.fromFourCC(output.key)
                if let val = readDoubleLocked(keyName), val.isFinite, val >= 5.0, val <= 120.0 {
                    validTempKeyCount += 1
                    if discovered.count < 12 && !validCuratedKeys.contains(keyName) && dynamicExtras.count < 12 {
                        dynamicExtras.append(TempSensorSpec(
                            key: keyName,
                            label: "温度传感器 \(keyName)",
                            category: Self.inferCategory(smcKey: keyName)
                        ))
                    }
                }
            }
            totalDiscoveredTempSensors = validTempKeyCount
            if discovered.count < 8 {
                discovered.append(contentsOf: dynamicExtras)
            }
        } else {
            totalDiscoveredTempSensors = discovered.count
        }

        // Keep UI crisp: cap per category if there are many redundant probes while preserving all major categories
        var perCategoryCount: [SensorCategory: Int] = [:]
        var trimmed: [TempSensorSpec] = []
        for spec in discovered {
            let limit: Int
            switch spec.category {
            case .cpu: limit = 6
            case .gpu: limit = 4
            case .soc: limit = 5
            default: limit = 3
            }
            let current = perCategoryCount[spec.category, default: 0]
            if current < limit {
                trimmed.append(spec)
                perCategoryCount[spec.category] = current + 1
            }
        }
        self.activeTempSpecs = trimmed

        // Select up to 3 core sensors (CPU / GPU / SoC) for fast popover mode
        var coreSelection: [TempSensorSpec] = []
        for targetCat in [SensorCategory.cpu, .gpu, .soc] {
            if let match = trimmed.first(where: { $0.category == targetCat }) {
                coreSelection.append(match)
            }
        }
        if coreSelection.isEmpty {
            coreSelection = Array(trimmed.prefix(3))
        }
        self.coreTempSpecs = coreSelection

        initNotes.append("AppleSMC 免提权就绪 (共 \(totalDiscoveredTempSensors) 路温度传感, \(fanCount) 路风扇)")
    }

    private func smcCallLocked(input: inout SMCKeyData_t, output: inout SMCKeyData_t) -> kern_return_t {
        let inSize = MemoryLayout<SMCKeyData_t>.stride
        var outSize = MemoryLayout<SMCKeyData_t>.stride
        return IOConnectCallStructMethod(smcConn, 2, &input, inSize, &output, &outSize)
    }

    private func resolveKeyMetaLocked(_ key: String) -> CachedKeyMeta? {
        if let cached = keyCache[key] {
            return cached
        }
        let code = Self.fourCC(key)
        var input = SMCKeyData_t()
        var output = SMCKeyData_t()
        input.key = code
        input.data8 = 9 // kSMCGetKeyInfo
        guard smcCallLocked(input: &input, output: &output) == KERN_SUCCESS,
              output.result == 0,
              output.keyInfo.dataSize > 0,
              output.keyInfo.dataSize <= 32 else {
            keyCache[key] = .some(nil)
            return nil
        }
        let meta = CachedKeyMeta(
            code: code,
            dataSize: output.keyInfo.dataSize,
            dataType: output.keyInfo.dataType
        )
        keyCache[key] = meta
        return meta
    }

    private func readDoubleLocked(_ key: String) -> Double? {
        guard let meta = resolveKeyMetaLocked(key) else { return nil }
        return readDoubleMetaLocked(meta)
    }

    private func readDoubleMetaLocked(_ meta: CachedKeyMeta?) -> Double? {
        guard smcConn != 0, let meta else { return nil }
        var input = SMCKeyData_t()
        var output = SMCKeyData_t()
        input.key = meta.code
        input.keyInfo.dataSize = meta.dataSize
        input.data8 = 5 // kSMCReadKey
        guard smcCallLocked(input: &input, output: &output) == KERN_SUCCESS, output.result == 0 else {
            return nil
        }
        let count = Int(min(meta.dataSize, 32))
        return withUnsafeBytes(of: output.bytes) { rawBuf in
            Self.decodeNumeric(dataType: meta.dataType, buffer: rawBuf, count: count)
        }
    }

    private func readValidPowerMetaLocked(_ meta: CachedKeyMeta?, minW: Double, maxW: Double) -> Double? {
        guard let val = readDoubleMetaLocked(meta), val.isFinite, val >= minW, val <= maxW else {
            return nil
        }
        return val
    }

    private static func decodeNumeric(dataType: UInt32, buffer: UnsafeRawBufferPointer, count: Int) -> Double? {
        switch dataType {
        case typeFlt where count >= 4:
            return Double(buffer.loadUnaligned(as: Float.self))
        case typeSp78 where count >= 2:
            let raw = Int16(bitPattern: (UInt16(buffer[0]) << 8) | UInt16(buffer[1]))
            return Double(raw) / 256.0
        case typeFpe2 where count >= 2:
            let raw = (UInt16(buffer[0]) << 8) | UInt16(buffer[1])
            return Double(raw) / 4.0
        case typeUi8 where count >= 1:
            return Double(buffer[0])
        case typeUi16 where count >= 2:
            return Double((UInt16(buffer[0]) << 8) | UInt16(buffer[1]))
        case typeUi32 where count >= 4:
            let raw = (UInt32(buffer[0]) << 24) | (UInt32(buffer[1]) << 16) | (UInt32(buffer[2]) << 8) | UInt32(buffer[3])
            return Double(raw)
        case typeSi16 where count >= 2:
            return Double(Int16(bitPattern: (UInt16(buffer[0]) << 8) | UInt16(buffer[1])))
        case typeSi32 where count >= 4:
            return Double(buffer.loadUnaligned(as: Int32.self))
        case typeIoft where count >= 8:
            let raw = buffer.loadUnaligned(as: UInt64.self)
            return Double(raw) / 65536.0
        case typeFlag where count >= 1:
            return Double(buffer[0])
        default:
            return nil
        }
    }

    private static func inferCategory(smcKey: String) -> SensorCategory {
        if smcKey.hasPrefix("Tp") || smcKey.hasPrefix("Te") || smcKey.hasPrefix("TC") || smcKey == "TVDC" || smcKey == "TVDP" || smcKey == "TVDE" {
            return .cpu
        }
        if smcKey.hasPrefix("Tg") || smcKey.hasPrefix("TG") || smcKey == "TVDG" {
            return .gpu
        }
        if smcKey.hasPrefix("TH") || smcKey.hasPrefix("TN") {
            return .ssd
        }
        if smcKey.hasPrefix("TB") {
            return .battery
        }
        if smcKey.hasPrefix("TM") {
            return .memory
        }
        if smcKey.hasPrefix("TPS") || smcKey.hasPrefix("TVN") {
            return .powerSupply
        }
        if smcKey.hasPrefix("Ts") || smcKey.hasPrefix("TW") || smcKey.hasPrefix("TaL") || smcKey.hasPrefix("TaR") {
            return .ambient
        }
        return .soc
    }

    private static func fourCC(_ str: String) -> UInt32 {
        var res: UInt32 = 0
        for b in str.utf8.prefix(4) {
            res = (res << 8) | UInt32(b)
        }
        return res
    }

    private static func fromFourCC(_ val: UInt32) -> String {
        let bytes: [UInt8] = [
            UInt8((val >> 24) & 0xFF),
            UInt8((val >> 16) & 0xFF),
            UInt8((val >> 8) & 0xFF),
            UInt8(val & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    // MARK: - IOHIDEventSystemClient Fallback

    private func readIOHIDThermalSensorsLocked() -> [SensorReading] {
        if iokitHandle == nil {
            iokitHandle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW)
        }
        guard let handle = iokitHandle else { return [] }

        func loadSym<T>(_ name: String, as type: T.Type) -> T? {
            guard let p = dlsym(handle, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }

        guard let hidCreate = loadSym("IOHIDEventSystemClientCreate", as: FnHIDCreate.self),
              let hidSetMatch = loadSym("IOHIDEventSystemClientSetMatching", as: FnHIDSetMatching.self),
              let hidCopyServices = loadSym("IOHIDEventSystemClientCopyServices", as: FnHIDCopyServices.self),
              let hidCopyProp = loadSym("IOHIDServiceClientCopyProperty", as: FnHIDServiceCopyProperty.self),
              let hidCopyEvent = loadSym("IOHIDServiceClientCopyEvent", as: FnHIDServiceCopyEvent.self),
              let hidGetFloat = loadSym("IOHIDEventGetFloatValue", as: FnHIDEventGetFloatValue.self) else {
            return []
        }

        guard let client = hidCreate(kCFAllocatorDefault)?.takeRetainedValue() else {
            return []
        }
        let matching: [String: Any] = ["PrimaryUsagePage": 0xff00, "PrimaryUsage": 5]
        hidSetMatch(client, matching as CFDictionary)

        guard let cfArray = hidCopyServices(client)?.takeRetainedValue() else {
            return []
        }
        let services = cfArray as [AnyObject]

        var readings: [SensorReading] = []
        var seen = Set<String>()
        for (idx, svc) in services.enumerated() {
            let product = (hidCopyProp(svc, "Product" as CFString)?.takeRetainedValue() as? String) ?? "Sensor \(idx)"
            // Skip calibration channels
            if product.lowercased().contains("tcal") { continue }
            guard let event = hidCopyEvent(svc, 15, 0, 0)?.takeRetainedValue() else { continue }
            let temp = hidGetFloat(event, 15 << 16)
            guard temp.isFinite, temp >= 5.0, temp <= 120.0 else { continue }
            let dedupKey = "\(product)"
            if seen.contains(dedupKey) { continue }
            seen.insert(dedupKey)

            let low = product.lowercased()
            let category: SensorCategory
            if low.contains("nand") || low.contains("ssd") {
                category = .ssd
            } else if low.contains("gas gauge") || low.contains("battery") {
                category = .battery
            } else if low.contains("tdie") {
                category = .soc
            } else {
                category = .ambient
            }

            readings.append(SensorReading(
                id: "hid-\(product)-\(idx)",
                name: product,
                category: category,
                valueCelsius: temp
            ))
            if readings.count >= 16 { break }
        }
        return readings.sorted { $0.name < $1.name }
    }
}
