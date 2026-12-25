import Foundation
import IOKit
import Darwin

internal struct SystemAndProcessSnapshot: Sendable {
    let cpuUsagePercent: Double
    let gpuUsagePercent: Double
    let gpuRendererPercent: Double
    let gpuTilerPercent: Double
    let gpuMemoryUsedMB: Double
    let gpuStatsAvailable: Bool
    let topProcesses: [ProcessEnergyInfo]
    let notes: [String]
}

internal final class ProcessAndSystemReader: @unchecked Sendable {
    private struct CPUTicks {
        let user: UInt64
        let system: UInt64
        let idle: UInt64
        let nice: UInt64

        var active: UInt64 { user &+ system &+ nice }
        var total: UInt64 { active &+ idle }
    }

    private struct ProcUsageRecord {
        let cpuTicks: UInt64
        let interruptWakeups: UInt64
        let pkgIdleWakeups: UInt64
        let diskRead: UInt64
        let diskWrite: UInt64
        let timestampNs: UInt64
    }

    private struct ProcMetadata {
        let name: String
        let bundleIdentifier: String?
        let iconPath: String?
    }

    private struct BundleMetadata {
        let displayName: String?
        let bundleIdentifier: String?
    }

    private static let maxBundleCacheEntries = 128
    private static let maxProcMetaCacheEntries = 256

    private let lock = NSLock()
    private let coreCount: Int
    private let machTicksToSeconds: Double
    private var prevCPUTicks: [CPUTicks] = []
    private var prevProcUsage: [pid_t: ProcUsageRecord] = [:]
    private var procMetaCache: [pid_t: ProcMetadata] = [:]
    private var bundleMetaCache: [String: BundleMetadata] = [:]
    private var lastCPUPercent: Double = 0

    init(coreCount: Int) {
        self.coreCount = max(coreCount, 1)
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        if tb.denom > 0 {
            self.machTicksToSeconds = (Double(tb.numer) / Double(tb.denom)) / 1_000_000_000.0
        } else {
            self.machTicksToSeconds = 1.0 / 1_000_000_000.0
        }
        // Capture initial baselines so the first active sample yields real deltas
        lock.lock()
        prevCPUTicks = readRawCPUTicks()
        _ = snapshotProcessUsageLocked(attributableWatts: 0, collectMetadata: false)
        lock.unlock()
    }

    // MARK: - Hardware Profile (Pure sysctl, zero instance state required)

    static func readHardwareProfile() -> HardwareProfile {
        let chipName = sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon"
        let modelIdentifier = sysctlString("hw.model") ?? "Mac"
        let totalCores = Int(sysctlInt64("hw.physicalcpu") ?? sysctlInt64("hw.ncpu") ?? Int64(ProcessInfo.processInfo.processorCount))
        let memBytes = sysctlInt64("hw.memsize") ?? Int64(ProcessInfo.processInfo.physicalMemory)
        let totalMemoryGB = Double(memBytes) / 1_073_741_824.0
        let osVersion = ProcessInfo.processInfo.operatingSystemVersionString

        var tiers: [CoreTier] = []
        let nPerfLevels = Int(sysctlInt64("hw.nperflevels") ?? 0)
        let maxLevel = max(nPerfLevels, 3)
        for level in 0..<maxLevel {
            let countKey = "hw.perflevel\(level).physicalcpu"
            guard let count = sysctlInt64(countKey), count > 0 else { continue }
            let rawName = sysctlString("hw.perflevel\(level).name")?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (rawName?.isEmpty == false) ? rawName! : "Level \(level)"
            tiers.append(CoreTier(name: name, count: Int(count), perfLevel: level))
        }

        return HardwareProfile(
            chipName: chipName,
            modelIdentifier: modelIdentifier,
            totalCores: max(totalCores, 1),
            coreTiers: tiers,
            totalMemoryGB: totalMemoryGB,
            osVersion: osVersion
        )
    }

    /// Releases cached per-process delta baselines and bundle metadata when entering `.minimal` background mode
    /// so heap pages can be reclaimed immediately and returning to `.popover`/`.full` starts with zero stale deltas.
    func resetCaches() {
        lock.lock()
        prevProcUsage.removeAll(keepingCapacity: false)
        procMetaCache.removeAll(keepingCapacity: false)
        bundleMetaCache.removeAll(keepingCapacity: false)
        prevCPUTicks.removeAll(keepingCapacity: false)
        lock.unlock()
    }

    // MARK: - Live Sampling

    func sample(attributableWatts: Double, maxProcesses: Int = 25, includeGPU: Bool = true) -> SystemAndProcessSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let cpuPercent = sampleCPUUsageLocked()
        let gpu = includeGPU ? readGPUStats() : GPUSnapshot()
        let processes = snapshotProcessUsageLocked(
            attributableWatts: attributableWatts,
            collectMetadata: true,
            maxProcesses: maxProcesses
        )

        var notes: [String] = []
        if gpu.available, let model = gpu.modelDescription {
            notes.append("GPU 加速遥测: \(model)")
        }

        return SystemAndProcessSnapshot(
            cpuUsagePercent: cpuPercent,
            gpuUsagePercent: gpu.devicePercent,
            gpuRendererPercent: gpu.rendererPercent,
            gpuTilerPercent: gpu.tilerPercent,
            gpuMemoryUsedMB: gpu.memoryUsedMB,
            gpuStatsAvailable: gpu.available,
            topProcesses: processes,
            notes: notes
        )
    }

    // MARK: - CPU Usage (host_processor_info)

    private func sampleCPUUsageLocked() -> Double {
        let current = readRawCPUTicks()
        guard !current.isEmpty else { return lastCPUPercent }
        guard current.count == prevCPUTicks.count else {
            prevCPUTicks = current
            return lastCPUPercent
        }

        var deltaActive: UInt64 = 0
        var deltaTotal: UInt64 = 0
        for idx in 0..<current.count {
            let dActive = current[idx].active &- prevCPUTicks[idx].active
            let dTotal = current[idx].total &- prevCPUTicks[idx].total
            deltaActive &+= dActive
            deltaTotal &+= dTotal
        }
        prevCPUTicks = current

        guard deltaTotal > 0 else { return lastCPUPercent }
        let pct = (Double(deltaActive) / Double(deltaTotal)) * 100.0
        let clamped = min(max(pct, 0), 100)
        lastCPUPercent = clamped
        return clamped
    }

    private func readRawCPUTicks() -> [CPUTicks] {
        var numCPUs: natural_t = 0
        var cpuInfo: processor_info_array_t?
        var numCpuInfo: mach_msg_type_number_t = 0
        let kr = host_processor_info(
            mach_host_self(),
            PROCESSOR_CPU_LOAD_INFO,
            &numCPUs,
            &cpuInfo,
            &numCpuInfo
        )
        guard kr == KERN_SUCCESS, let info = cpuInfo else {
            return []
        }
        defer {
            let size = vm_size_t(numCpuInfo) * vm_size_t(MemoryLayout<integer_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), size)
        }

        var result: [CPUTicks] = []
        result.reserveCapacity(Int(numCPUs))
        let stride = Int(CPU_STATE_MAX)
        for cpu in 0..<Int(numCPUs) {
            let base = cpu * stride
            guard base + Int(CPU_STATE_NICE) < Int(numCpuInfo) else { break }
            let user = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_USER)]))
            let system = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_SYSTEM)]))
            let idle = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_IDLE)]))
            let nice = UInt64(UInt32(bitPattern: info[base + Int(CPU_STATE_NICE)]))
            result.append(CPUTicks(user: user, system: system, idle: idle, nice: nice))
        }
        return result
    }

    // MARK: - GPU Usage & VRAM (IOAccelerator)

    private struct GPUSnapshot {
        var available = false
        var devicePercent = 0.0
        var rendererPercent = 0.0
        var tilerPercent = 0.0
        var memoryUsedMB = 0.0
        var modelDescription: String?
    }

    private func readGPUStats() -> GPUSnapshot {
        var snapshot = GPUSnapshot()
        guard let matching = IOServiceMatching("IOAccelerator") else { return snapshot }
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return snapshot
        }
        defer { IOObjectRelease(iterator) }

        var service = IOIteratorNext(iterator)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iterator)
            }

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any],
                  let perf = props["PerformanceStatistics"] as? [String: Any] else {
                continue
            }

            let device = doubleVal(perf["Device Utilization %"]) ?? 0
            let renderer = doubleVal(perf["Renderer Utilization %"]) ?? 0
            let tiler = doubleVal(perf["Tiler Utilization %"]) ?? 0
            let inUseBytes = doubleVal(perf["In use system memory"])
                ?? doubleVal(perf["Alloc system memory"])
                ?? 0

            snapshot.available = true
            snapshot.devicePercent = max(snapshot.devicePercent, min(max(device, 0), 100))
            snapshot.rendererPercent = max(snapshot.rendererPercent, min(max(renderer, 0), 100))
            snapshot.tilerPercent = max(snapshot.tilerPercent, min(max(tiler, 0), 100))
            snapshot.memoryUsedMB += max(inUseBytes, 0) / 1_048_576.0

            if snapshot.modelDescription == nil {
                var className = [CChar](repeating: 0, count: 128)
                IOObjectGetClass(service, &className)
                let cls = Self.decodeCString(className)
                if let cores = (props["gpu-core-count"] as? NSNumber)?.intValue, cores > 0 {
                    snapshot.modelDescription = "\(cls) (\(cores) 核)"
                } else {
                    snapshot.modelDescription = cls
                }
            }
        }
        return snapshot
    }

    // MARK: - Top Energy Processes (proc_listpids + proc_pid_rusage, 100% AppKit-free)

    private struct RawProcessEntry {
        let pid: pid_t
        let cpuPercent: Double
        let wakeupsPerSec: Double
        let diskReadPerSec: Double
        let diskWritePerSec: Double
        let memoryMB: Double
        let energyImpact: Double
    }

    private func snapshotProcessUsageLocked(attributableWatts: Double, collectMetadata: Bool, maxProcesses: Int = 25) -> [ProcessEnergyInfo] {
        let neededBytes = proc_listpids(UInt32(PROC_ALL_PIDS), 0, nil, 0)
        guard neededBytes > 0 else { return [] }
        let estimatedCount = Int(neededBytes) / MemoryLayout<pid_t>.size + 64
        var pids = [pid_t](repeating: 0, count: estimatedCount)
        let actualBytes = proc_listpids(
            UInt32(PROC_ALL_PIDS),
            0,
            &pids,
            Int32(pids.count * MemoryLayout<pid_t>.size)
        )
        guard actualBytes > 0 else { return [] }
        let pidCount = Int(actualBytes) / MemoryLayout<pid_t>.size

        let nowNs = DispatchTime.now().uptimeNanoseconds
        var alivePids = Set<pid_t>()
        alivePids.reserveCapacity(pidCount)

        var entries: [RawProcessEntry] = []
        entries.reserveCapacity(pidCount)
        var totalSystemImpact = 0.0
        let maxCpuPct = Double(coreCount) * 100.0

        for idx in 0..<pidCount {
            let pid = pids[idx]
            guard pid > 0 else { continue }
            alivePids.insert(pid)

            var rusage = rusage_info_v6()
            let ret = withUnsafeMutablePointer(to: &rusage) { ptr -> Int32 in
                let raw = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: rusage_info_t?.self)
                return proc_pid_rusage(pid, RUSAGE_INFO_V6, raw)
            }
            guard ret == 0 else { continue }

            let totalCpuTicks = rusage.ri_user_time &+ rusage.ri_system_time
            let interruptWakeups = rusage.ri_interrupt_wkups
            let pkgIdleWakeups = rusage.ri_pkg_idle_wkups
            let diskRead = rusage.ri_diskio_bytesread
            let diskWrite = rusage.ri_diskio_byteswritten
            let memoryMB = Double(rusage.ri_phys_footprint) / 1_048_576.0

            let currentRecord = ProcUsageRecord(
                cpuTicks: totalCpuTicks,
                interruptWakeups: interruptWakeups,
                pkgIdleWakeups: pkgIdleWakeups,
                diskRead: diskRead,
                diskWrite: diskWrite,
                timestampNs: nowNs
            )

            var cpuPercent = 0.0
            var wakeupsPerSec = 0.0
            var diskReadPerSec = 0.0
            var diskWritePerSec = 0.0

            if let prev = prevProcUsage[pid], nowNs > prev.timestampNs {
                let dt = Double(nowNs - prev.timestampNs) / 1e9
                if dt >= 0.02 {
                    if totalCpuTicks >= prev.cpuTicks {
                        let deltaSec = Double(totalCpuTicks - prev.cpuTicks) * machTicksToSeconds
                        cpuPercent = min(max((deltaSec / dt) * 100.0, 0), maxCpuPct)
                    }
                    let deltaInterruptWkups = interruptWakeups >= prev.interruptWakeups ? (interruptWakeups - prev.interruptWakeups) : 0
                    let deltaPkgIdleWkups = pkgIdleWakeups >= prev.pkgIdleWakeups ? (pkgIdleWakeups - prev.pkgIdleWakeups) : 0
                    let deltaWakeups = max(deltaInterruptWkups, deltaPkgIdleWkups)
                    wakeupsPerSec = Double(deltaWakeups) / dt
                    if diskRead >= prev.diskRead {
                        diskReadPerSec = Double(diskRead - prev.diskRead) / dt
                    }
                    if diskWrite >= prev.diskWrite {
                        diskWritePerSec = Double(diskWrite - prev.diskWrite) / dt
                    }
                }
            }

            prevProcUsage[pid] = currentRecord

            guard collectMetadata else { continue }

            let diskMBPerSec = (diskReadPerSec + diskWritePerSec) / 1_048_576.0
            let energyImpact = cpuPercent + wakeupsPerSec * 0.035 + diskMBPerSec * 0.5
            totalSystemImpact += energyImpact

            entries.append(RawProcessEntry(
                pid: pid,
                cpuPercent: cpuPercent,
                wakeupsPerSec: wakeupsPerSec,
                diskReadPerSec: diskReadPerSec,
                diskWritePerSec: diskWritePerSec,
                memoryMB: memoryMB,
                energyImpact: energyImpact
            ))
        }

        // Prune exited processes from caches
        prevProcUsage = prevProcUsage.filter { alivePids.contains($0.key) }
        procMetaCache = procMetaCache.filter { alivePids.contains($0.key) }

        guard collectMetadata else { return [] }

        // Sort by energyImpact desc, then cpuPercent desc, then memoryMB desc
        entries.sort { a, b in
            if abs(a.energyImpact - b.energyImpact) > 0.001 {
                return a.energyImpact > b.energyImpact
            }
            if abs(a.cpuPercent - b.cpuPercent) > 0.001 {
                return a.cpuPercent > b.cpuPercent
            }
            return a.memoryMB > b.memoryMB
        }

        let topSlice = entries.prefix(max(maxProcesses, 1))
        let poolWatts = max(attributableWatts, 0)
        var results: [ProcessEnergyInfo] = []
        results.reserveCapacity(topSlice.count)

        for entry in topSlice {
            let meta = resolveMetadataLocked(pid: entry.pid)
            let watts: Double
            if totalSystemImpact > 0.01 && entry.energyImpact > 0 {
                watts = min(poolWatts * (entry.energyImpact / totalSystemImpact), poolWatts)
            } else {
                watts = 0
            }

            results.append(ProcessEnergyInfo(
                pid: entry.pid,
                name: meta.name,
                bundleIdentifier: meta.bundleIdentifier,
                cpuPercent: entry.cpuPercent,
                wakeupsPerSec: entry.wakeupsPerSec,
                diskReadBytesPerSec: entry.diskReadPerSec,
                diskWriteBytesPerSec: entry.diskWritePerSec,
                memoryMB: entry.memoryMB,
                energyImpact: entry.energyImpact,
                estimatedWatts: watts,
                iconPath: meta.iconPath
            ))
        }

        return results
    }

    // Pure Foundation metadata lookup: proc_pidpath + cached Info.plist parsing (ZERO AppKit / NSBundle retention)
    private func resolveMetadataLocked(pid: pid_t) -> ProcMetadata {
        if let cached = procMetaCache[pid] {
            return cached
        }

        var name: String?
        var bundleId: String?
        var iconPath: String?

        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        if pathLen > 0 {
            let execPath = Self.decodeCString(pathBuf)
            let outermostApp = Self.extractOutermostAppBundlePath(from: execPath)
            let innermostBundle = Self.extractInnermostBundlePath(from: execPath)

            // Prefer the outermost .app bundle for the displayed app icon so helper binaries inherit the parent app icon
            iconPath = outermostApp ?? innermostBundle ?? execPath

            if let bundlePath = innermostBundle {
                let bMeta = loadBundleMetadataLocked(bundlePath: bundlePath)
                bundleId = bMeta.bundleIdentifier
                if let displayName = bMeta.displayName, !displayName.isEmpty {
                    name = displayName
                }
            }

            if name == nil || name?.isEmpty == true {
                let execName = URL(fileURLWithPath: execPath).lastPathComponent
                if !execName.isEmpty {
                    name = execName
                }
            }
        }

        if name == nil || name?.isEmpty == true {
            var nameBuf = [CChar](repeating: 0, count: 256)
            let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            if nameLen > 0 {
                let procName = Self.decodeCString(nameBuf)
                if !procName.isEmpty {
                    name = procName
                }
            }
        }

        let resolved = ProcMetadata(
            name: name ?? "PID \(pid)",
            bundleIdentifier: bundleId,
            iconPath: iconPath
        )

        if procMetaCache.count >= Self.maxProcMetaCacheEntries {
            procMetaCache.removeAll(keepingCapacity: true)
        }
        procMetaCache[pid] = resolved
        return resolved
    }

    private func loadBundleMetadataLocked(bundlePath: String) -> BundleMetadata {
        if let cached = bundleMetaCache[bundlePath] {
            return cached
        }

        let meta = autoreleasepool { () -> BundleMetadata in
            let plistPath = bundlePath + "/Contents/Info.plist"
            var displayName: String?
            var bundleIdentifier: String?

            if let data = try? Data(contentsOf: URL(fileURLWithPath: plistPath), options: .mappedIfSafe),
               let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] {
                bundleIdentifier = plist["CFBundleIdentifier"] as? String
                if let dn = plist["CFBundleDisplayName"] as? String, !dn.isEmpty {
                    displayName = dn
                } else if let bn = plist["CFBundleName"] as? String, !bn.isEmpty {
                    displayName = bn
                }
            }

            // Check localized Simplified Chinese InfoPlist.strings for top-level macOS apps (e.g., 访达, 微信)
            // without retaining NSBundle instances in Foundation's global cache.
            for lproj in ["zh_CN.lproj", "zh-Hans.lproj"] {
                let stringsPath = bundlePath + "/Contents/Resources/\(lproj)/InfoPlist.strings"
                if let strData = try? Data(contentsOf: URL(fileURLWithPath: stringsPath), options: .mappedIfSafe),
                   let localized = try? PropertyListSerialization.propertyList(from: strData, options: [], format: nil) as? [String: Any] {
                    if let ldn = localized["CFBundleDisplayName"] as? String, !ldn.isEmpty {
                        displayName = ldn
                        break
                    } else if let lbn = localized["CFBundleName"] as? String, !lbn.isEmpty {
                        displayName = lbn
                        break
                    }
                }
            }

            if displayName == nil || displayName?.isEmpty == true {
                let last = URL(fileURLWithPath: bundlePath).deletingPathExtension().lastPathComponent
                if !last.isEmpty {
                    displayName = last
                }
            }

            return BundleMetadata(displayName: displayName, bundleIdentifier: bundleIdentifier)
        }

        if bundleMetaCache.count >= Self.maxBundleCacheEntries {
            bundleMetaCache.removeAll(keepingCapacity: true)
        }
        bundleMetaCache[bundlePath] = meta
        return meta
    }

    private static func extractOutermostAppBundlePath(from execPath: String) -> String? {
        guard let range = execPath.range(of: ".app/") else { return nil }
        return String(execPath[..<range.upperBound].dropLast())
    }

    private static func extractInnermostBundlePath(from execPath: String) -> String? {
        var bestEnd: String.Index?
        for marker in [".app/", ".appex/"] {
            if let range = execPath.range(of: marker, options: .backwards) {
                if let current = bestEnd {
                    if range.upperBound > current {
                        bestEnd = range.upperBound
                    }
                } else {
                    bestEnd = range.upperBound
                }
            }
        }
        guard let end = bestEnd else { return nil }
        return String(execPath[..<end].dropLast())
    }

    // MARK: - Sysctl & Numeric Helpers

    private static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return decodeCString(buf)
    }

    private static func decodeCString(_ buffer: [CChar]) -> String {
        let endIndex = buffer.firstIndex(of: 0) ?? buffer.count
        let bytes = buffer[..<endIndex].map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func sysctlInt64(_ name: String) -> Int64? {
        var val64: Int64 = 0
        var size64 = MemoryLayout<Int64>.size
        if sysctlbyname(name, &val64, &size64, nil, 0) == 0 {
            return val64
        }
        var val32: Int32 = 0
        var size32 = MemoryLayout<Int32>.size
        if sysctlbyname(name, &val32, &size32, nil, 0) == 0 {
            return Int64(val32)
        }
        return nil
    }

    private func doubleVal(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }
}
