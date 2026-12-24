import AppKit
import Combine
import Darwin
import Foundation

/// Lightweight observable dedicated solely to the macOS Menu Bar label so
/// background wattage updates never trigger `PowerMonitorStore` view invalidations.
@MainActor
public final class MenuBarStatusModel: ObservableObject {
    @Published public var title: String
    @Published public var showsIcon: Bool

    public init(title: String = "-- W", showsIcon: Bool = true) {
        self.title = title
        self.showsIcon = showsIcon
    }
}

@MainActor
public final class PowerMonitorStore: ObservableObject {
    // MARK: - Persistence Keys

    private enum DefaultsKey {
        static let samplingInterval = "MacPowerMonitor.samplingInterval"
        static let electricityRatePerKWh = "MacPowerMonitor.electricityRatePerKWh"
        static let currencySymbol = "MacPowerMonitor.currencySymbol"
        static let highPowerAlertEnabled = "MacPowerMonitor.highPowerAlertEnabled"
        static let highPowerThresholdWatts = "MacPowerMonitor.highPowerThresholdWatts"
        static let menuBarDisplayMode = "MacPowerMonitor.menuBarDisplayMode"
        static let chartTimeWindow = "MacPowerMonitor.chartTimeWindow"
    }

    // MARK: - Lightweight Menu Bar Sub-Model

    public let menuBarModel: MenuBarStatusModel

    // MARK: - Published Telemetry State

    @Published public private(set) var hardwareProfile: HardwareProfile
    @Published public private(set) var currentSample: PowerSample?
    @Published public private(set) var history: [PowerHistoryPoint] = []
    @Published public private(set) var sessionStats: SessionStats
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var isHighPowerAlertActive: Bool = false
    @Published public private(set) var lastExportMessage: String?

    // MARK: - Visibility State

    @Published public private(set) var isMainWindowVisible: Bool = true
    @Published public private(set) var isPopoverVisible: Bool = false

    // MARK: - Published Navigation & Settings

    @Published public var selectedTab: NavigationTab

    @Published public var chartTimeWindow: ChartTimeWindow {
        didSet {
            userDefaults.set(chartTimeWindow.rawValue, forKey: DefaultsKey.chartTimeWindow)
        }
    }

    @Published public var samplingInterval: SamplingInterval {
        didSet {
            userDefaults.set(samplingInterval.rawValue, forKey: DefaultsKey.samplingInterval)
            if isRunning && !isPaused {
                restartSamplingLoop()
            }
        }
    }

    @Published public var electricityRatePerKWh: Double {
        didSet {
            let sanitized = max(0, electricityRatePerKWh)
            if sanitized != electricityRatePerKWh {
                electricityRatePerKWh = sanitized
                return
            }
            userDefaults.set(sanitized, forKey: DefaultsKey.electricityRatePerKWh)
            rebuildSessionStats(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var currencySymbol: String {
        didSet {
            let trimmed = currencySymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = trimmed.isEmpty ? "¥" : trimmed
            userDefaults.set(effective, forKey: DefaultsKey.currencySymbol)
            rebuildSessionStats(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var highPowerAlertEnabled: Bool {
        didSet {
            userDefaults.set(highPowerAlertEnabled, forKey: DefaultsKey.highPowerAlertEnabled)
            updateHighPowerAlert(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var highPowerThresholdWatts: Double {
        didSet {
            let sanitized = min(max(highPowerThresholdWatts, 5), 500)
            if sanitized != highPowerThresholdWatts {
                highPowerThresholdWatts = sanitized
                return
            }
            userDefaults.set(sanitized, forKey: DefaultsKey.highPowerThresholdWatts)
            updateHighPowerAlert(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            userDefaults.set(menuBarDisplayMode.rawValue, forKey: DefaultsKey.menuBarDisplayMode)
            syncMenuBarModel()
        }
    }

    // MARK: - Public Constants

    public let maxHistoryCount: Int

    // MARK: - Private Dependencies & Background Backing Buffers

    private let provider: any PowerTelemetryProviding
    private let userDefaults: UserDefaults
    private nonisolated(unsafe) var samplingTask: Task<Void, Never>?
    private nonisolated(unsafe) var memoryReliefTask: Task<Void, Never>?

    private var bufferedHistory: [PowerHistoryPoint] = []
    private var bufferedSessionStats: SessionStats
    private var bufferedLatestSample: PowerSample?
    private var bufferedHighPowerAlertActive: Bool = false
    private var backgroundTickCounter: Int = 0

    private var sessionStartTime: Date
    private var totalSampleCount: Int = 0
    private var activeElapsedSeconds: TimeInterval = 0
    private var sumSystemWatts: Double = 0
    private var peakSystemWatts: Double = 0
    private var minSystemWatts: Double = .greatestFiniteMagnitude
    private var sumSocWatts: Double = 0
    private var peakSocWatts: Double = 0
    private var totalEnergyWh: Double = 0
    private var lastIntegratedTimestamp: Date?
    private var lastIntegratedSystemWatts: Double = 0
    private var hasPausedGap: Bool = false

    // MARK: - Initialization

    public init(
        provider: any PowerTelemetryProviding,
        maxHistoryCount: Int = 1800,
        userDefaults: UserDefaults = .standard,
        initialTab: NavigationTab = .overview
    ) {
        self.provider = provider
        self.maxHistoryCount = max(10, maxHistoryCount)
        self.userDefaults = userDefaults
        self.selectedTab = initialTab
        self.hardwareProfile = provider.readHardwareProfile()

        let savedIntervalRaw = userDefaults.object(forKey: DefaultsKey.samplingInterval) as? Double
        let initialInterval = savedIntervalRaw.flatMap(SamplingInterval.init(rawValue:)) ?? .oneSecond

        let savedRate = userDefaults.object(forKey: DefaultsKey.electricityRatePerKWh) as? Double ?? 0.6
        let savedCurrency = userDefaults.string(forKey: DefaultsKey.currencySymbol) ?? "¥"
        let savedAlertEnabled = userDefaults.object(forKey: DefaultsKey.highPowerAlertEnabled) as? Bool ?? true
        let savedAlertThreshold = userDefaults.object(forKey: DefaultsKey.highPowerThresholdWatts) as? Double ?? 65.0
        let savedMenuBarMode = userDefaults.string(forKey: DefaultsKey.menuBarDisplayMode)
            .flatMap(MenuBarDisplayMode.init(rawValue:)) ?? .iconAndTotalWatts
        let savedWindow = (userDefaults.object(forKey: DefaultsKey.chartTimeWindow) as? Int)
            .flatMap(ChartTimeWindow.init(rawValue:)) ?? .fiveMinutes

        let now = Date()
        let initialStats = SessionStats.empty(
            startTime: now,
            electricityRatePerKWh: max(0, savedRate),
            currencySymbol: savedCurrency.isEmpty ? "¥" : savedCurrency
        )

        self.sessionStartTime = now
        self.samplingInterval = initialInterval
        self.electricityRatePerKWh = max(0, savedRate)
        self.currencySymbol = savedCurrency.isEmpty ? "¥" : savedCurrency
        self.highPowerAlertEnabled = savedAlertEnabled
        self.highPowerThresholdWatts = min(max(savedAlertThreshold, 5), 500)
        self.menuBarDisplayMode = savedMenuBarMode
        self.chartTimeWindow = savedWindow
        self.sessionStats = initialStats
        self.bufferedSessionStats = initialStats
        self.menuBarModel = MenuBarStatusModel(
            title: savedMenuBarMode == .iconOnly ? "" : "-- W",
            showsIcon: savedMenuBarMode == .iconAndTotalWatts || savedMenuBarMode == .iconOnly
        )
    }

    deinit {
        samplingTask?.cancel()
        memoryReliefTask?.cancel()
    }

    // MARK: - Visibility & Detail Level

    public var isAnyUIVisible: Bool {
        isMainWindowVisible || isPopoverVisible
    }

    public var activeSamplingDetail: SamplingDetailLevel {
        if isMainWindowVisible {
            return .full
        }
        if isPopoverVisible {
            return .popover
        }
        return .minimal
    }

    public func setMainWindowVisible(_ visible: Bool) {
        guard isMainWindowVisible != visible else { return }
        let wasBackground = !isAnyUIVisible
        let previousDetail = activeSamplingDetail
        isMainWindowVisible = visible
        handleVisibilityTransition(wasBackground: wasBackground, previousDetail: previousDetail)
    }

    public func setPopoverVisible(_ visible: Bool) {
        guard isPopoverVisible != visible else { return }
        let wasBackground = !isAnyUIVisible
        let previousDetail = activeSamplingDetail
        isPopoverVisible = visible
        handleVisibilityTransition(wasBackground: wasBackground, previousDetail: previousDetail)
    }

    /// Synchronizes any silent background samples into the published UI properties.
    public func flushBackgroundBuffer() {
        currentSample = bufferedLatestSample
        history = bufferedHistory
        sessionStats = bufferedSessionStats
        isHighPowerAlertActive = bufferedHighPowerAlertActive
        syncMenuBarModel()
    }

    // MARK: - Lifecycle Controls

    public func start() {
        if isRunning && samplingTask != nil {
            if isPaused {
                resume()
            }
            return
        }
        isRunning = true
        isPaused = false
        spawnSamplingLoop()
    }

    public func stop() {
        samplingTask?.cancel()
        samplingTask = nil
        memoryReliefTask?.cancel()
        memoryReliefTask = nil
        isRunning = false
        isPaused = false
        hasPausedGap = true
    }

    public func pause() {
        guard !isPaused else { return }
        isPaused = true
        hasPausedGap = true
    }

    public func resume() {
        guard isPaused else { return }
        isPaused = false
        if !isRunning {
            start()
        }
    }

    public func togglePause() {
        if isPaused {
            resume()
        } else {
            pause()
        }
    }

    public func clearHistory() {
        let now = Date()
        let emptyStats = SessionStats.empty(
            startTime: now,
            electricityRatePerKWh: electricityRatePerKWh,
            currencySymbol: effectiveCurrencySymbol
        )

        bufferedHistory.removeAll(keepingCapacity: false)
        bufferedLatestSample = nil
        bufferedSessionStats = emptyStats
        bufferedHighPowerAlertActive = false

        sessionStartTime = now
        totalSampleCount = 0
        activeElapsedSeconds = 0
        sumSystemWatts = 0
        peakSystemWatts = 0
        minSystemWatts = .greatestFiniteMagnitude
        sumSocWatts = 0
        peakSocWatts = 0
        totalEnergyWh = 0
        lastIntegratedTimestamp = nil
        lastIntegratedSystemWatts = 0
        hasPausedGap = false

        history.removeAll(keepingCapacity: false)
        currentSample = nil
        sessionStats = emptyStats
        isHighPowerAlertActive = false
        syncMenuBarModel()
    }

    public func sampleNow() async {
        let detail = activeSamplingDetail
        let provider = self.provider
        let priority: TaskPriority = detail == .minimal ? .utility : .userInitiated
        let sample = await Task.detached(priority: priority) {
            await provider.sample(detail: detail)
        }.value
        ingestSample(sample)
    }

    /// Deterministically ingests a single `PowerSample` into rolling history and live session stats.
    /// In pure background (`!isMainWindowVisible && !isPopoverVisible`), updates only private
    /// backing buffers and `menuBarModel` without firing `PowerMonitorStore.objectWillChange`.
    public func ingestSample(_ sample: PowerSample) {
        let systemWatts = max(0, sample.totalSystemWatts.isFinite ? sample.totalSystemWatts : 0)
        let socWatts = max(0, sample.socPackageWatts.isFinite ? sample.socPackageWatts : 0)

        if totalSampleCount == 0 {
            sessionStartTime = sample.timestamp
        } else if !hasPausedGap, let prevTimestamp = lastIntegratedTimestamp {
            let dt = sample.timestamp.timeIntervalSince(prevTimestamp)
            if dt > 0 {
                let avgIntervalWatts = 0.5 * (lastIntegratedSystemWatts + systemWatts)
                totalEnergyWh += avgIntervalWatts * (dt / 3600.0)
                activeElapsedSeconds += dt
            }
        }

        hasPausedGap = false
        lastIntegratedTimestamp = sample.timestamp
        lastIntegratedSystemWatts = systemWatts

        totalSampleCount += 1
        sumSystemWatts += systemWatts
        peakSystemWatts = max(peakSystemWatts, systemWatts)
        minSystemWatts = min(minSystemWatts, systemWatts)
        sumSocWatts += socWatts
        peakSocWatts = max(peakSocWatts, socWatts)

        let point = sample.toHistoryPoint()
        bufferedLatestSample = sample
        bufferedHistory.append(point)
        if bufferedHistory.count > maxHistoryCount {
            bufferedHistory.removeFirst(bufferedHistory.count - maxHistoryCount)
        }

        let publishToUI = isAnyUIVisible
        rebuildSessionStats(publishToUI: publishToUI)
        updateHighPowerAlert(publishToUI: publishToUI)

        if publishToUI {
            currentSample = sample
            history = bufferedHistory
        } else {
            backgroundTickCounter += 1
            if backgroundTickCounter >= 30 {
                backgroundTickCounter = 0
                Self.releaseMallocPressure()
            }
        }

        syncMenuBarModel()
    }

    // MARK: - UI Computed Helpers

    public func samples(in window: ChartTimeWindow) -> [PowerHistoryPoint] {
        guard !history.isEmpty else { return [] }
        let referenceDate = currentSample?.timestamp ?? history.last?.timestamp ?? Date()
        let cutoff = referenceDate.addingTimeInterval(-window.seconds)
        return history.filter { $0.timestamp >= cutoff }
    }

    public var menuBarShowsIcon: Bool {
        menuBarModel.showsIcon
    }

    public var menuBarTitle: String {
        menuBarModel.title
    }

    public var highPowerAlertMessage: String? {
        guard isHighPowerAlertActive, let sample = currentSample else { return nil }
        return String(
            format: "高功耗预警：当前整机功耗 %.1f W，已超过设定阈值 %.0f W",
            sample.totalSystemWatts,
            highPowerThresholdWatts
        )
    }

    // MARK: - Window Helpers

    public func openMainWindow() {
        NSApp.setActivationPolicy(.regular)
        setMainWindowVisible(true)
        NotificationCenter.default.post(name: .macPowerMonitorOpenMainWindow, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - Export Helpers

    public func makeCSVString() -> String {
        ExportService.generateCSV(samples: bufferedHistory)
    }

    public func makeJSONData() throws -> Data {
        try ExportService.generateJSON(
            samples: bufferedHistory,
            hardwareProfile: hardwareProfile,
            sessionStats: bufferedSessionStats
        )
    }

    public func exportCSV() {
        do {
            if let url = try ExportService.saveCSVWithPanel(samples: bufferedHistory) {
                lastExportMessage = "已导出 CSV：\(url.lastPathComponent)"
            }
        } catch {
            lastExportMessage = "导出 CSV 失败：\(error.localizedDescription)"
        }
    }

    public func exportJSON() {
        do {
            if let url = try ExportService.saveJSONWithPanel(
                samples: bufferedHistory,
                hardwareProfile: hardwareProfile,
                sessionStats: bufferedSessionStats
            ) {
                lastExportMessage = "已导出 JSON：\(url.lastPathComponent)"
            }
        } catch {
            lastExportMessage = "导出 JSON 失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Private Helpers

    private var effectiveCurrencySymbol: String {
        let trimmed = currencySymbol.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "¥" : trimmed
    }

    private func handleVisibilityTransition(wasBackground: Bool, previousDetail: SamplingDetailLevel) {
        let nowBackground = !isAnyUIVisible

        if nowBackground {
            backgroundTickCounter = 0
            // Release any heavy foreground process/sensor arrays retained in published `currentSample`
            if let latest = bufferedLatestSample {
                let slimSample = PowerSample(
                    timestamp: latest.timestamp,
                    totalSystemWatts: latest.totalSystemWatts,
                    socPackageWatts: latest.socPackageWatts,
                    cpuWatts: latest.cpuWatts,
                    gpuWatts: latest.gpuWatts,
                    aneWatts: latest.aneWatts,
                    dramWatts: latest.dramWatts,
                    otherSocWatts: latest.otherSocWatts,
                    wallEstimateWatts: latest.wallEstimateWatts,
                    adapterLossWatts: latest.adapterLossWatts,
                    systemVoltageV: latest.systemVoltageV,
                    systemCurrentA: latest.systemCurrentA,
                    thermalState: latest.thermalState,
                    powerSource: latest.powerSource
                )
                bufferedLatestSample = slimSample
                currentSample = slimSample
            }
            NotificationCenter.default.post(name: .macPowerMonitorDidEnterBackground, object: nil)
            scheduleBackgroundMemoryRelief()
            return
        }

        // Entering foreground (main window or popover became visible)
        memoryReliefTask?.cancel()
        memoryReliefTask = nil

        if wasBackground {
            flushBackgroundBuffer()
        }

        let newDetail = activeSamplingDetail
        if isRunning && !isPaused && detailRank(newDetail) > detailRank(previousDetail) {
            Task { @MainActor [weak self] in
                await self?.sampleNow()
            }
        }
    }

    private func detailRank(_ level: SamplingDetailLevel) -> Int {
        switch level {
        case .minimal: return 0
        case .popover: return 1
        case .full: return 2
        }
    }

    private func scheduleBackgroundMemoryRelief() {
        memoryReliefTask?.cancel()
        memoryReliefTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard let self, !Task.isCancelled, !self.isAnyUIVisible else { return }
            Self.releaseMallocPressure()
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, !self.isAnyUIVisible else { return }
            Self.releaseMallocPressure()
        }
    }

    private nonisolated static func releaseMallocPressure() {
        _ = malloc_zone_pressure_relief(nil, 0)
    }

    private func syncMenuBarModel() {
        let showsIcon: Bool
        switch menuBarDisplayMode {
        case .iconAndTotalWatts, .iconOnly:
            showsIcon = true
        case .totalWattsOnly, .totalAndSocWatts:
            showsIcon = false
        }

        let title: String
        if let sample = bufferedLatestSample {
            switch menuBarDisplayMode {
            case .iconAndTotalWatts, .totalWattsOnly:
                title = String(format: "%.1fW", sample.totalSystemWatts)
            case .totalAndSocWatts:
                title = String(format: "%.1fW · %.1fW", sample.totalSystemWatts, sample.socPackageWatts)
            case .iconOnly:
                title = ""
            }
        } else {
            title = menuBarDisplayMode == .iconOnly ? "" : "-- W"
        }

        if menuBarModel.showsIcon != showsIcon {
            menuBarModel.showsIcon = showsIcon
        }
        if menuBarModel.title != title {
            menuBarModel.title = title
        }
    }

    private func rebuildSessionStats(publishToUI: Bool) {
        let computed: SessionStats
        if totalSampleCount == 0 {
            computed = SessionStats.empty(
                startTime: sessionStartTime,
                electricityRatePerKWh: electricityRatePerKWh,
                currencySymbol: effectiveCurrencySymbol
            )
        } else {
            let avgSystem = sumSystemWatts / Double(totalSampleCount)
            let avgSoc = sumSocWatts / Double(totalSampleCount)
            let minSystem = minSystemWatts.isFinite ? minSystemWatts : 0
            let cost = (totalEnergyWh / 1000.0) * electricityRatePerKWh

            computed = SessionStats(
                startTime: sessionStartTime,
                sampleCount: totalSampleCount,
                elapsedSeconds: activeElapsedSeconds,
                avgSystemWatts: avgSystem,
                peakSystemWatts: peakSystemWatts,
                minSystemWatts: minSystem,
                avgSocWatts: avgSoc,
                peakSocWatts: peakSocWatts,
                totalEnergyWh: totalEnergyWh,
                estimatedCost: cost,
                electricityRatePerKWh: electricityRatePerKWh,
                currencySymbol: effectiveCurrencySymbol
            )
        }

        bufferedSessionStats = computed
        if publishToUI {
            sessionStats = computed
        }
    }

    private func updateHighPowerAlert(publishToUI: Bool) {
        let active: Bool
        if highPowerAlertEnabled, let sample = bufferedLatestSample {
            active = sample.totalSystemWatts >= highPowerThresholdWatts
        } else {
            active = false
        }
        bufferedHighPowerAlertActive = active
        if publishToUI && isHighPowerAlertActive != active {
            isHighPowerAlertActive = active
        }
    }

    private func restartSamplingLoop() {
        samplingTask?.cancel()
        samplingTask = nil
        spawnSamplingLoop()
    }

    private func spawnSamplingLoop() {
        samplingTask?.cancel()
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if !self.isPaused {
                    let detail = self.activeSamplingDetail
                    let provider = self.provider
                    let priority: TaskPriority = detail == .minimal ? .utility : .userInitiated
                    let sample = await Task.detached(priority: priority) {
                        await provider.sample(detail: detail)
                    }.value
                    if Task.isCancelled { break }
                    if !self.isPaused {
                        self.ingestSample(sample)
                    }
                }
                let sleepNs = UInt64(max(0.1, self.samplingInterval.seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }
}
