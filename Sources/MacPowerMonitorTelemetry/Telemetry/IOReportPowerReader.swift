import Foundation
import CoreFoundation
import Darwin

internal struct IOReportPowerSnapshot: Sendable {
    let available: Bool
    let channelsSummary: String
    let cpuWatts: Double
    let gpuWatts: Double
    let aneWatts: Double
    let dramWatts: Double
    let otherSocWatts: Double
    let cpuClusterWatts: [String: Double]
    let hasEnergyModelCPU: Bool
    let hasEnergyModelGPU: Bool
    let hasEnergyModelANE: Bool
    let hasEnergyModelDRAM: Bool
    let hasPMPEnergy: Bool
    let notes: [String]
}

internal final class IOReportPowerReader: @unchecked Sendable {
    private typealias FnCopyChannelsInGroup = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias FnCreateSubscription = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias FnCreateSamples = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias FnCreateSamplesDelta = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias FnChannelGetGroup = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias FnChannelGetSubGroup = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias FnChannelGetChannelName = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias FnChannelGetUnitLabel = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias FnChannelGetFormat = @convention(c) (CFDictionary) -> UInt8
    private typealias FnSimpleGetIntegerValue = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias FnStateGetCount = @convention(c) (CFDictionary) -> Int32
    private typealias FnStateGetNameForIndex = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias FnStateGetResidency = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias IOReportIterateBlock = @convention(block) (CFDictionary) -> Int32
    private typealias FnIterate = @convention(c) (CFDictionary, IOReportIterateBlock) -> Void

    private struct Symbols {
        let copyChannelsInGroup: FnCopyChannelsInGroup
        let createSubscription: FnCreateSubscription
        let createSamples: FnCreateSamples
        let createSamplesDelta: FnCreateSamplesDelta
        let getGroup: FnChannelGetGroup
        let getSubGroup: FnChannelGetSubGroup
        let getChannelName: FnChannelGetChannelName
        let getUnitLabel: FnChannelGetUnitLabel
        let getFormat: FnChannelGetFormat
        let simpleGetInt: FnSimpleGetIntegerValue
        let stateGetCount: FnStateGetCount?
        let stateGetName: FnStateGetNameForIndex?
        let stateGetResidency: FnStateGetResidency?
        let iterate: FnIterate
    }

    private final class SubscriptionState {
        let subscription: UnsafeMutableRawPointer
        let subbedChannels: CFMutableDictionary
        var lastSample: CFDictionary?
        var lastTimestampNs: UInt64 = 0

        init(subscription: UnsafeMutableRawPointer, subbedChannels: CFMutableDictionary) {
            self.subscription = subscription
            self.subbedChannels = subbedChannels
        }

        deinit {
            Unmanaged<AnyObject>.fromOpaque(subscription).release()
        }
    }

    private let lock = NSLock()
    private var dylibHandle: UnsafeMutableRawPointer?
    private var symbols: Symbols?
    private var energyModelSub: SubscriptionState?
    private var pmpEnergySub: SubscriptionState?
    private let hasThreePerfLevels: Bool
    private var initNotes: [String] = []
    private var lastValidSnapshot: IOReportPowerSnapshot?
    private var energyModelHasCPUDetected = false

    init(hasThreePerfLevels: Bool = false) {
        self.hasThreePerfLevels = hasThreePerfLevels
        loadIOReport()
        captureBaselineLocked()
    }

    deinit {
        energyModelSub = nil
        pmpEnergySub = nil
        if let handle = dylibHandle {
            dlclose(handle)
        }
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return energyModelSub != nil || pmpEnergySub != nil
    }

    var timeSinceLastSampleSeconds: Double {
        lock.lock()
        defer { lock.unlock() }
        let ts = max(energyModelSub?.lastTimestampNs ?? 0, pmpEnergySub?.lastTimestampNs ?? 0)
        guard ts > 0 else { return 0 }
        let now = DispatchTime.now().uptimeNanoseconds
        guard now >= ts else { return 0 }
        return Double(now - ts) / 1e9
    }

    var hasEnergyModelCPU: Bool {
        lock.lock()
        defer { lock.unlock() }
        return energyModelHasCPUDetected
    }

    /// True if PMP Energy is needed for CPU power (Energy Model lacks CPU) and not yet warmed up.
    var needsPMPBaseline: Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let sym = symbols,
              sym.stateGetCount != nil, sym.stateGetName != nil, sym.stateGetResidency != nil,
              !energyModelHasCPUDetected else {
            return false
        }
        return pmpEnergySub?.lastSample == nil
    }

    /// Resets previous sample baselines (called after Mac sleep/wake so the next sample never produces a stale delta).
    func resetBaseline() {
        lock.lock()
        defer { lock.unlock() }
        autoreleasepool {
            energyModelSub?.lastSample = nil
            energyModelSub?.lastTimestampNs = 0
            pmpEnergySub?.lastSample = nil
            pmpEnergySub?.lastTimestampNs = 0
            lastValidSnapshot = nil
            captureBaselineLocked()
        }
    }

    /// Lazily creates the PMP Energy subscription and captures its initial baseline (called only for `.popover`/`.full`).
    func preparePMPBaseline() {
        lock.lock()
        defer { lock.unlock() }
        guard let sym = symbols, !energyModelHasCPUDetected else { return }
        ensurePMPSubscriptionAndBaselineLocked(sym: sym)
    }

    func sample(includePMPEnergy: Bool = true, includeMetadata: Bool = true) -> IOReportPowerSnapshot {
        lock.lock()
        defer { lock.unlock() }

        guard let sym = symbols, (energyModelSub != nil || pmpEnergySub != nil || includePMPEnergy) else {
            return IOReportPowerSnapshot(
                available: false,
                channelsSummary: includeMetadata ? "不可用" : "",
                cpuWatts: 0,
                gpuWatts: 0,
                aneWatts: 0,
                dramWatts: 0,
                otherSocWatts: 0,
                cpuClusterWatts: [:],
                hasEnergyModelCPU: false,
                hasEnergyModelGPU: false,
                hasEnergyModelANE: false,
                hasEnergyModelDRAM: false,
                hasPMPEnergy: false,
                notes: includeMetadata ? (initNotes.isEmpty ? ["libIOReport.dylib 未加载"] : initNotes) : []
            )
        }

        let emResult = sampleEnergyModelLocked(sym: sym, collectMetadata: includeMetadata)
        if emResult.hasCPU {
            energyModelHasCPUDetected = true
        }

        let pmpResult: PMPEnergyResult
        if includePMPEnergy && !emResult.hasCPU {
            if pmpEnergySub == nil {
                ensurePMPSubscriptionAndBaselineLocked(sym: sym)
                pmpResult = PMPEnergyResult()
            } else {
                pmpResult = samplePMPEnergyLocked(sym: sym)
            }
        } else {
            // Release PMP subscription completely when entering .minimal so CF dictionaries are reclaimed immediately
            if !includePMPEnergy && pmpEnergySub != nil {
                pmpEnergySub = nil
            }
            pmpResult = PMPEnergyResult()
        }

        // If delta window was too short (e.g., < 20ms), return last valid snapshot if present
        if !emResult.didProduceDelta && !pmpResult.didProduceDelta, let cached = lastValidSnapshot {
            return cached
        }

        // Fuse Energy Model + PMP Energy with zero double-counting
        var cpuWatts = 0.0
        var cpuClusters: [String: Double] = [:]
        if emResult.hasCPU {
            cpuWatts = emResult.cpuWatts
            if includeMetadata {
                cpuClusters = emResult.cpuClusters
            }
        } else if pmpResult.hasCPU {
            cpuWatts = pmpResult.cpuWatts
            if includeMetadata {
                cpuClusters = pmpResult.cpuClusters
            }
        }

        var gpuWatts = 0.0
        if emResult.hasGPU && emResult.gpuWatts > 0 {
            gpuWatts = emResult.gpuWatts
            if !emResult.hasGPUSRAM && pmpResult.gpuSRAMWatts > 0 {
                gpuWatts += pmpResult.gpuSRAMWatts
            }
        } else if pmpResult.hasGPU && pmpResult.gpuWatts > 0 {
            gpuWatts = pmpResult.gpuWatts
        } else if emResult.hasGPU {
            gpuWatts = emResult.gpuWatts
        }

        let aneWatts = emResult.aneWatts
        let dramWatts = emResult.dramWatts
        let otherSocWatts = emResult.otherSocWatts

        let summary: String
        var notes: [String] = []
        if includeMetadata {
            var summaryParts: [String] = []
            if !emResult.channelTags.isEmpty {
                summaryParts.append("Energy Model (\(emResult.channelTags.joined(separator: ", ")))")
            }
            if !pmpResult.channelTags.isEmpty {
                summaryParts.append("PMP Energy (\(pmpResult.channelTags.joined(separator: ", ")))")
            }
            summary = summaryParts.isEmpty ? "已连接" : summaryParts.joined(separator: " + ")
            notes = initNotes
            if !emResult.hasCPU && pmpResult.hasCPU {
                notes.append("CPU 集群功耗来自 IOReport PMP Energy 硬件直方图")
            }
        } else {
            summary = ""
        }

        let sanitizedClusters: [String: Double] = cpuClusters.isEmpty ? [:] : cpuClusters.mapValues { sanitizeWatts($0) }

        let snapshot = IOReportPowerSnapshot(
            available: true,
            channelsSummary: summary,
            cpuWatts: sanitizeWatts(cpuWatts),
            gpuWatts: sanitizeWatts(gpuWatts),
            aneWatts: sanitizeWatts(aneWatts),
            dramWatts: sanitizeWatts(dramWatts),
            otherSocWatts: sanitizeWatts(otherSocWatts),
            cpuClusterWatts: sanitizedClusters,
            hasEnergyModelCPU: emResult.hasCPU,
            hasEnergyModelGPU: emResult.hasGPU,
            hasEnergyModelANE: emResult.hasANE,
            hasEnergyModelDRAM: emResult.hasDRAM,
            hasPMPEnergy: pmpResult.hasCPU || pmpResult.hasGPU,
            notes: notes
        )
        if emResult.didProduceDelta || pmpResult.didProduceDelta {
            lastValidSnapshot = snapshot
        }
        return snapshot
    }

    // MARK: - Setup

    private func loadIOReport() {
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else {
            initNotes.append("无法加载 /usr/lib/libIOReport.dylib")
            return
        }
        dylibHandle = handle

        func loadSym<T>(_ name: String, as type: T.Type) -> T? {
            guard let ptr = dlsym(handle, name) else { return nil }
            return unsafeBitCast(ptr, to: T.self)
        }

        guard let copyChannelsInGroup = loadSym("IOReportCopyChannelsInGroup", as: FnCopyChannelsInGroup.self),
              let createSubscription = loadSym("IOReportCreateSubscription", as: FnCreateSubscription.self),
              let createSamples = loadSym("IOReportCreateSamples", as: FnCreateSamples.self),
              let createSamplesDelta = loadSym("IOReportCreateSamplesDelta", as: FnCreateSamplesDelta.self),
              let getGroup = loadSym("IOReportChannelGetGroup", as: FnChannelGetGroup.self),
              let getSubGroup = loadSym("IOReportChannelGetSubGroup", as: FnChannelGetSubGroup.self),
              let getChannelName = loadSym("IOReportChannelGetChannelName", as: FnChannelGetChannelName.self),
              let getUnitLabel = loadSym("IOReportChannelGetUnitLabel", as: FnChannelGetUnitLabel.self),
              let getFormat = loadSym("IOReportChannelGetFormat", as: FnChannelGetFormat.self),
              let simpleGetInt = loadSym("IOReportSimpleGetIntegerValue", as: FnSimpleGetIntegerValue.self),
              let iterate = loadSym("IOReportIterate", as: FnIterate.self) else {
            initNotes.append("libIOReport.dylib 缺少必要符号")
            return
        }

        let sym = Symbols(
            copyChannelsInGroup: copyChannelsInGroup,
            createSubscription: createSubscription,
            createSamples: createSamples,
            createSamplesDelta: createSamplesDelta,
            getGroup: getGroup,
            getSubGroup: getSubGroup,
            getChannelName: getChannelName,
            getUnitLabel: getUnitLabel,
            getFormat: getFormat,
            simpleGetInt: simpleGetInt,
            stateGetCount: loadSym("IOReportStateGetCount", as: FnStateGetCount.self),
            stateGetName: loadSym("IOReportStateGetNameForIndex", as: FnStateGetNameForIndex.self),
            stateGetResidency: loadSym("IOReportStateGetResidency", as: FnStateGetResidency.self),
            iterate: iterate
        )
        self.symbols = sym

        // Subscribe only to lightweight Energy Model on init; PMP Energy is subscribed lazily for .popover/.full
        self.energyModelSub = subscribe(sym: sym, group: "Energy Model", subGroup: nil)
    }

    private func ensurePMPSubscriptionAndBaselineLocked(sym: Symbols) {
        guard sym.stateGetCount != nil, sym.stateGetName != nil, sym.stateGetResidency != nil else { return }
        if pmpEnergySub == nil {
            pmpEnergySub = subscribe(sym: sym, group: "PMP", subGroup: "Energy")
        }
        if let pmp = pmpEnergySub, pmp.lastSample == nil,
           let sample = sym.createSamples(pmp.subscription, pmp.subbedChannels, nil)?.takeRetainedValue() {
            pmp.lastSample = sample
            pmp.lastTimestampNs = DispatchTime.now().uptimeNanoseconds
        }
    }

    private func subscribe(sym: Symbols, group: String, subGroup: String?) -> SubscriptionState? {
        guard let chUnmanaged = sym.copyChannelsInGroup(group as CFString, subGroup as CFString?, 0, 0, 0) else {
            return nil
        }
        let chDict = chUnmanaged.takeRetainedValue()
        guard let mutableCh = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, chDict) else {
            return nil
        }
        var subbedUnmanaged: Unmanaged<CFMutableDictionary>?
        guard let subPtr = sym.createSubscription(nil, mutableCh, &subbedUnmanaged, 0, nil) else {
            return nil
        }
        guard let subbed = subbedUnmanaged?.takeRetainedValue() else {
            Unmanaged<AnyObject>.fromOpaque(subPtr).release()
            return nil
        }
        return SubscriptionState(subscription: subPtr, subbedChannels: subbed)
    }

    private func captureBaselineLocked() {
        guard let sym = symbols else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if let em = energyModelSub,
           let sample = sym.createSamples(em.subscription, em.subbedChannels, nil)?.takeRetainedValue() {
            em.lastSample = sample
            em.lastTimestampNs = now
        }
        if let pmp = pmpEnergySub,
           let sample = sym.createSamples(pmp.subscription, pmp.subbedChannels, nil)?.takeRetainedValue() {
            pmp.lastSample = sample
            pmp.lastTimestampNs = now
        }
    }

    // MARK: - Energy Model Delta

    private struct EnergyModelResult {
        var didProduceDelta = false
        var hasCPU = false
        var hasGPU = false
        var hasGPUSRAM = false
        var hasANE = false
        var hasDRAM = false
        var cpuWatts = 0.0
        var gpuWatts = 0.0
        var aneWatts = 0.0
        var dramWatts = 0.0
        var otherSocWatts = 0.0
        var cpuClusters: [String: Double] = [:]
        var channelTags: [String] = []
    }

    private func sampleEnergyModelLocked(sym: Symbols, collectMetadata: Bool) -> EnergyModelResult {
        var result = EnergyModelResult()
        guard let state = energyModelSub else { return result }

        let now = DispatchTime.now().uptimeNanoseconds
        guard let currentSample = sym.createSamples(state.subscription, state.subbedChannels, nil)?.takeRetainedValue() else {
            return result
        }

        guard let prevSample = state.lastSample, now > state.lastTimestampNs else {
            state.lastSample = currentSample
            state.lastTimestampNs = now
            return result
        }

        let dt = Double(now - state.lastTimestampNs) / 1e9
        guard dt >= 0.02 else { return result }

        state.lastSample = currentSample
        state.lastTimestampNs = now

        guard let delta = sym.createSamplesDelta(prevSample, currentSample, nil)?.takeRetainedValue() else {
            return result
        }
        result.didProduceDelta = true

        var cpuAggregateWatts: Double?
        var clusterAggregate: [String: Double] = [:]
        var clusterCoreSum: [String: Double] = [:]
        var cpuSramWatts = 0.0

        var gpuAggregateWatts: Double?
        var gpuPerUnitWatts = 0.0
        var gpuSramWatts = 0.0

        var aneAggregateWatts: Double?
        var anePerUnitWatts = 0.0

        var dramWatts = 0.0
        var otherSocWatts = 0.0
        var tags = Set<String>()

        sym.iterate(delta) { item in
            let format = sym.getFormat(item)
            guard format == 1 else { return 0 } // kIOReportFormatSimple

            let rawValue = sym.simpleGetInt(item, 0)
            guard rawValue >= 0 else { return 0 }

            let rawUnit = sym.getUnitLabel(item)?.takeUnretainedValue() as String? ?? ""
            let unit = rawUnit.contains(" ") ? rawUnit.trimmingCharacters(in: .whitespacesAndNewlines) : rawUnit
            guard let watts = Self.convertToWatts(rawValue: rawValue, unit: unit, dt: dt) else {
                return 0
            }

            let rawName = sym.getChannelName(item)?.takeUnretainedValue() as String? ?? ""
            let name = (rawName.first == " " || rawName.last == " ") ? rawName.trimmingCharacters(in: .whitespacesAndNewlines) : rawName

            // Fast path for exact common channel names without allocating .uppercased()
            if name == "GPU Energy" || name == "GPU" {
                gpuAggregateWatts = watts
                if collectMetadata { tags.insert("GPU") }
                return 0
            }
            if name == "CPU Energy" || name == "CPU" {
                cpuAggregateWatts = watts
                if collectMetadata { tags.insert("CPU") }
                return 0
            }

            let upper = name.uppercased()

            // CPU Aggregate
            if upper == "CPU ENERGY" || upper == "CPU" {
                cpuAggregateWatts = watts
                if collectMetadata { tags.insert("CPU") }
                return 0
            }

            // CPU SRAM
            if (upper.contains("CPU") || upper.hasPrefix("ECPU") || upper.hasPrefix("PCPU") || upper.hasPrefix("SCPU") || upper.hasPrefix("EACC") || upper.hasPrefix("PACC")) && upper.contains("SRAM") {
                cpuSramWatts += watts
                if collectMetadata { tags.insert("CPU") }
                return 0
            }

            // CPU Clusters & Per-Core channels
            if let (clusterName, isPerCore) = Self.classifyCPUChannel(upperName: upper) {
                if isPerCore {
                    clusterCoreSum[clusterName, default: 0] += watts
                } else {
                    clusterAggregate[clusterName, default: 0] += watts
                }
                if collectMetadata { tags.insert("CPU") }
                return 0
            }

            // GPU
            if upper == "GPU ENERGY" || upper == "GPU" {
                gpuAggregateWatts = watts
                if collectMetadata { tags.insert("GPU") }
                return 0
            }
            if upper.contains("GPU") && upper.contains("SRAM") {
                gpuSramWatts += watts
                result.hasGPUSRAM = true
                if collectMetadata { tags.insert("GPU") }
                return 0
            }
            if upper.hasPrefix("GPU") && !upper.contains("FILTER") {
                gpuPerUnitWatts += watts
                if collectMetadata { tags.insert("GPU") }
                return 0
            }

            // ANE
            if upper == "ANE" || upper == "ANE ENERGY" {
                aneAggregateWatts = watts
                if collectMetadata { tags.insert("ANE") }
                return 0
            }
            if upper.hasPrefix("ANE") {
                anePerUnitWatts += watts
                if collectMetadata { tags.insert("ANE") }
                return 0
            }

            // DRAM / Memory Controller
            if upper.contains("DRAM") || upper.hasPrefix("DCS") || upper.hasPrefix("AMCC") {
                dramWatts += watts
                result.hasDRAM = true
                if collectMetadata { tags.insert("DRAM") }
                return 0
            }

            // Other SoC / PCIe / Display / Media
            otherSocWatts += watts
            if collectMetadata {
                if upper.contains("PCIE") || upper.contains("APCIEC") {
                    tags.insert("PCIe")
                } else if upper.contains("DISP") {
                    tags.insert("Display")
                } else {
                    tags.insert("SoC")
                }
            }
            return 0
        }

        // Resolve CPU clusters without double-counting cluster vs individual cores
        var resolvedClusters: [String: Double] = [:]
        let allClusterKeys = Set(clusterAggregate.keys).union(clusterCoreSum.keys)
        for key in allClusterKeys {
            if let agg = clusterAggregate[key], agg > 0 {
                resolvedClusters[key] = agg
            } else if let coreSum = clusterCoreSum[key] {
                resolvedClusters[key] = coreSum
            }
        }

        let clusterTotal = resolvedClusters.values.reduce(0, +)
        if let aggCPU = cpuAggregateWatts {
            result.hasCPU = true
            result.cpuWatts = aggCPU > 0 ? aggCPU : (clusterTotal + cpuSramWatts)
            result.cpuClusters = resolvedClusters
        } else if !resolvedClusters.isEmpty {
            result.hasCPU = true
            result.cpuWatts = clusterTotal + cpuSramWatts
            result.cpuClusters = resolvedClusters
        }

        if let aggGPU = gpuAggregateWatts {
            result.hasGPU = true
            result.gpuWatts = aggGPU + gpuSramWatts
        } else if gpuPerUnitWatts > 0 || result.hasGPUSRAM {
            result.hasGPU = true
            result.gpuWatts = gpuPerUnitWatts + gpuSramWatts
        }

        if let aggANE = aneAggregateWatts {
            result.hasANE = true
            result.aneWatts = aggANE
        } else if anePerUnitWatts > 0 {
            result.hasANE = true
            result.aneWatts = anePerUnitWatts
        }

        result.dramWatts = dramWatts
        result.otherSocWatts = otherSocWatts
        result.channelTags = ["CPU", "GPU", "ANE", "DRAM", "PCIe", "Display", "SoC"].filter { tags.contains($0) }
        return result
    }

    // MARK: - PMP Energy Histograms (Apple M6 / modern Apple Silicon)

    private struct PMPEnergyResult {
        var didProduceDelta = false
        var hasCPU = false
        var hasGPU = false
        var cpuWatts = 0.0
        var gpuWatts = 0.0
        var gpuSRAMWatts = 0.0
        var cpuClusters: [String: Double] = [:]
        var channelTags: [String] = []
    }

    private func samplePMPEnergyLocked(sym: Symbols) -> PMPEnergyResult {
        var result = PMPEnergyResult()
        guard let state = pmpEnergySub,
              let stateGetCount = sym.stateGetCount,
              let stateGetName = sym.stateGetName,
              let stateGetResidency = sym.stateGetResidency else {
            return result
        }

        let now = DispatchTime.now().uptimeNanoseconds
        guard let currentSample = sym.createSamples(state.subscription, state.subbedChannels, nil)?.takeRetainedValue() else {
            return result
        }

        guard let prevSample = state.lastSample, now > state.lastTimestampNs else {
            state.lastSample = currentSample
            state.lastTimestampNs = now
            return result
        }

        let dt = Double(now - state.lastTimestampNs) / 1e9
        guard dt >= 0.02 else { return result }

        state.lastSample = currentSample
        state.lastTimestampNs = now

        guard let delta = sym.createSamplesDelta(prevSample, currentSample, nil)?.takeRetainedValue() else {
            return result
        }
        result.didProduceDelta = true

        struct HistogramChannel {
            let name: String
            let totalTicks: Int64
            let weightedPowerTicks: Double
        }

        var channels: [HistogramChannel] = []

        sym.iterate(delta) { item in
            let format = sym.getFormat(item)
            guard format == 2 else { return 0 } // kIOReportFormatState

            let name = (sym.getChannelName(item)?.takeUnretainedValue() as String? ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let count = stateGetCount(item)
            guard count > 0 else { return 0 }

            var binUpperBounds: [Double] = []
            binUpperBounds.reserveCapacity(Int(count))
            for idx in 0..<count {
                let label = stateGetName(item, idx)?.takeUnretainedValue() as String? ?? ""
                binUpperBounds.append(Self.parsePowerLabelWatts(label) ?? -1)
            }

            // Infer step size from first two valid bins
            var stepW = 0.0
            if binUpperBounds.count >= 2 && binUpperBounds[0] > 0 && binUpperBounds[1] > binUpperBounds[0] {
                stepW = binUpperBounds[1] - binUpperBounds[0]
            }

            var totalTicks: Int64 = 0
            var weightedSum = 0.0
            for idx in 0..<Int(count) {
                let res = stateGetResidency(item, Int32(idx))
                guard res > 0 else { continue }
                totalTicks += res
                let upperW = binUpperBounds[idx]
                guard upperW >= 0 else { continue }
                let representativeW: Double
                if idx == 0 {
                    // Bin 0 spans (0, upperW]; idle residency leans slightly below midpoint
                    representativeW = upperW * 0.42
                } else if stepW > 0 {
                    representativeW = max(0, upperW - stepW * 0.5)
                } else {
                    representativeW = upperW
                }
                weightedSum += Double(res) * representativeW
            }

            channels.append(HistogramChannel(name: name, totalTicks: totalTicks, weightedPowerTicks: weightedSum))
            return 0
        }

        guard let maxTicks = channels.map(\.totalTicks).max(), maxTicks > 0 else {
            return result
        }

        var eClusterW = 0.0
        var pClusterW = 0.0
        var sClusterW = 0.0
        var agxCoreW = 0.0
        var agxSramW = 0.0
        var tags: [String] = []

        for ch in channels {
            let avgWatts = ch.weightedPowerTicks / Double(maxTicks)
            let upper = ch.name.uppercased()
            if upper.hasPrefix("EACC") {
                eClusterW += avgWatts
                result.hasCPU = true
                if !upper.contains("SRAM") { tags.append(ch.name) }
            } else if upper.hasPrefix("PACC") {
                pClusterW += avgWatts
                result.hasCPU = true
                if !upper.contains("SRAM") { tags.append(ch.name) }
            } else if upper.hasPrefix("SACC") {
                sClusterW += avgWatts
                result.hasCPU = true
                if !upper.contains("SRAM") { tags.append(ch.name) }
            } else if upper.hasPrefix("AGX") {
                if upper.contains("SRAM") {
                    agxSramW += avgWatts
                } else {
                    agxCoreW += avgWatts
                    tags.append(ch.name)
                }
                result.hasGPU = true
            }
        }

        if result.hasCPU {
            result.cpuWatts = eClusterW + pClusterW + sClusterW
            if eClusterW > 0 || channels.contains(where: { $0.name.uppercased().hasPrefix("EACC") }) {
                result.cpuClusters["Efficiency"] = eClusterW
            }
            if sClusterW > 0 {
                result.cpuClusters["Performance"] = pClusterW
                result.cpuClusters["Super"] = sClusterW
            } else if pClusterW > 0 || channels.contains(where: { $0.name.uppercased().hasPrefix("PACC") }) {
                let pLabel = hasThreePerfLevels ? "Performance + Super" : "Performance"
                result.cpuClusters[pLabel] = pClusterW
            }
        }

        if result.hasGPU {
            result.gpuWatts = agxCoreW + agxSramW
            result.gpuSRAMWatts = agxSramW
        }

        result.channelTags = tags
        return result
    }

    // MARK: - Helpers

    private static func convertToWatts(rawValue: Int64, unit: String, dt: Double) -> Double? {
        guard dt > 0 else { return nil }
        switch unit {
        case "nJ": return Double(rawValue) / (dt * 1e9)
        case "uJ": return Double(rawValue) / (dt * 1e6)
        case "mJ": return Double(rawValue) / (dt * 1e3)
        case "J":  return Double(rawValue) / dt
        case "uW": return Double(rawValue) / 1e6
        case "mW": return Double(rawValue) / 1e3
        case "W":  return Double(rawValue)
        default:   return nil
        }
    }

    private static func parsePowerLabelWatts(_ label: String) -> Double? {
        let s = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasSuffix("mW"), let v = Double(s.dropLast(2).trimmingCharacters(in: .whitespaces)) {
            return v / 1000.0
        }
        if s.hasSuffix("uW"), let v = Double(s.dropLast(2).trimmingCharacters(in: .whitespaces)) {
            return v / 1_000_000.0
        }
        if s.hasSuffix("W"), let v = Double(s.dropLast(1).trimmingCharacters(in: .whitespaces)) {
            return v
        }
        return nil
    }

    private static func classifyCPUChannel(upperName: String) -> (cluster: String, isPerCore: Bool)? {
        if upperName.hasPrefix("ECPU") || upperName.hasPrefix("EACC") {
            let isCore = upperName.contains("_") || (upperName.hasPrefix("ECPU") && upperName.count > 4 && upperName.last?.isNumber == true)
            return ("Efficiency", isCore)
        }
        if upperName.hasPrefix("PCPU") || upperName.hasPrefix("PACC") || upperName.hasPrefix("MCPU") {
            let isCore = upperName.contains("_") || (upperName.hasPrefix("PCPU") && upperName.count > 4 && upperName.last?.isNumber == true)
            return ("Performance", isCore)
        }
        if upperName.hasPrefix("SCPU") || upperName.hasPrefix("SACC") {
            let isCore = upperName.contains("_") || (upperName.hasPrefix("SCPU") && upperName.count > 4 && upperName.last?.isNumber == true)
            return ("Super", isCore)
        }
        return nil
    }

    private func sanitizeWatts(_ value: Double) -> Double {
        guard value.isFinite, value > 0 else { return 0 }
        return min(value, 500.0)
    }
}
