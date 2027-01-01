@_exported import MacPowerMonitorTelemetry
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
            guard !isApplyingRemoteSync else { return }
            userDefaults.set(chartTimeWindow.rawValue, forKey: PowerMonitorDefaultsKey.chartTimeWindow)
            postSettingsDidChange()
        }
    }

    @Published public var samplingInterval: SamplingInterval {
        didSet {
            if !hasCustomMaxIntegrationGap {
                accumulator.maxIntegrationGapSeconds = SessionAccumulator.recommendedMaxIntegrationGap(for: samplingInterval)
            }
            if !isApplyingRemoteSync {
                userDefaults.set(samplingInterval.rawValue, forKey: PowerMonitorDefaultsKey.samplingInterval)
                postSettingsDidChange()
            }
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
            if !isApplyingRemoteSync {
                userDefaults.set(sanitized, forKey: PowerMonitorDefaultsKey.electricityRatePerKWh)
                postSettingsDidChange()
            }
            rebuildSessionStats(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var currencySymbol: String {
        didSet {
            let trimmed = currencySymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = trimmed.isEmpty ? "¥" : trimmed
            if !isApplyingRemoteSync {
                userDefaults.set(effective, forKey: PowerMonitorDefaultsKey.currencySymbol)
                postSettingsDidChange()
            }
            rebuildSessionStats(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var highPowerAlertEnabled: Bool {
        didSet {
            if !isApplyingRemoteSync {
                userDefaults.set(highPowerAlertEnabled, forKey: PowerMonitorDefaultsKey.highPowerAlertEnabled)
                postSettingsDidChange()
            }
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
            if !isApplyingRemoteSync {
                userDefaults.set(sanitized, forKey: PowerMonitorDefaultsKey.highPowerThresholdWatts)
                postSettingsDidChange()
            }
            updateHighPowerAlert(publishToUI: isAnyUIVisible)
        }
    }

    @Published public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            if !isApplyingRemoteSync {
                userDefaults.set(menuBarDisplayMode.rawValue, forKey: PowerMonitorDefaultsKey.menuBarDisplayMode)
                postSettingsDidChange()
            }
            syncMenuBarModel()
        }
    }

    @Published public var launchAtLoginEnabled: Bool {
        didSet {
            guard !isApplyingRemoteSync else { return }
            guard let manager = launchAtLoginManager else { return }
            do {
                try manager.setEnabled(launchAtLoginEnabled)
                postSettingsDidChange()
            } catch {
                isApplyingRemoteSync = true
                launchAtLoginEnabled = manager.isEnabled
                isApplyingRemoteSync = false
                lastExportMessage = "更新开机自启失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - Public Constants & Integration Configuration

    public let maxHistoryCount: Int

    public var maxIntegrationGapSeconds: TimeInterval {
        get { accumulator.maxIntegrationGapSeconds }
        set {
            hasCustomMaxIntegrationGap = true
            accumulator.maxIntegrationGapSeconds = max(1.0, newValue)
        }
    }

    // MARK: - Private Dependencies & Background Backing Buffers

    private let provider: any PowerTelemetryProviding
    private let userDefaults: UserDefaults
    private let sessionBridge: AgentSessionBridge?
    private let launchAtLoginManager: LaunchAtLoginManager?
    private let enableCrossProcessSync: Bool
    private let ipcSenderID = "dashboard-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"
    private var isApplyingRemoteSync = false
    private var hasCustomMaxIntegrationGap = false

    // A hardware read can finish after a clear, pause, sleep, stop or snapshot restore.
    private var samplingGeneration: UInt64 = 0
    private var isSleeping = false
    private nonisolated(unsafe) var samplingTask: Task<Void, Never>?
    private nonisolated(unsafe) var memoryReliefTask: Task<Void, Never>?
    private nonisolated(unsafe) var ipcObserverTokens: [NSObjectProtocol] = []

    private var accumulator: SessionAccumulator
    private var bufferedSessionStats: SessionStats
    private var bufferedLatestSample: PowerSample?
    private var bufferedHighPowerAlertActive: Bool = false
    private var backgroundTickCounter: Int = 0

    // MARK: - Initialization

    public init(
        provider: any PowerTelemetryProviding,
        maxHistoryCount: Int = 1800,
        userDefaults: UserDefaults = .standard,
        initialTab: NavigationTab = .overview,
        sessionBridge: AgentSessionBridge? = nil,
        enableCrossProcessSync: Bool = false,
        maxIntegrationGapSeconds: TimeInterval? = nil,
        launchAtLoginManager: LaunchAtLoginManager? = nil
    ) {
        self.provider = provider
        self.maxHistoryCount = max(10, maxHistoryCount)
        self.userDefaults = userDefaults
        self.sessionBridge = sessionBridge
        self.enableCrossProcessSync = enableCrossProcessSync
        let resolvedLaunchManager = launchAtLoginManager ?? (enableCrossProcessSync ? .shared : nil)
        self.launchAtLoginManager = resolvedLaunchManager
        self.selectedTab = initialTab
        self.hardwareProfile = provider.readHardwareProfile()

        let savedIntervalRaw = userDefaults.object(forKey: PowerMonitorDefaultsKey.samplingInterval) as? Double
        let initialInterval = savedIntervalRaw.flatMap(SamplingInterval.init(rawValue:)) ?? .oneSecond

        let savedRate = userDefaults.object(forKey: PowerMonitorDefaultsKey.electricityRatePerKWh) as? Double ?? 0.6
        let savedCurrency = userDefaults.string(forKey: PowerMonitorDefaultsKey.currencySymbol) ?? "¥"
        let savedAlertEnabled = userDefaults.object(forKey: PowerMonitorDefaultsKey.highPowerAlertEnabled) as? Bool ?? true
        let savedAlertThreshold = userDefaults.object(forKey: PowerMonitorDefaultsKey.highPowerThresholdWatts) as? Double ?? 65.0
        let savedMenuBarMode = userDefaults.string(forKey: PowerMonitorDefaultsKey.menuBarDisplayMode)
            .flatMap(MenuBarDisplayMode.init(rawValue:)) ?? .iconAndTotalWatts
        let savedWindow = (userDefaults.object(forKey: PowerMonitorDefaultsKey.chartTimeWindow) as? Int)
            .flatMap(ChartTimeWindow.init(rawValue:)) ?? .fiveMinutes

        let resolvedGap = maxIntegrationGapSeconds
            ?? SessionAccumulator.recommendedMaxIntegrationGap(for: initialInterval)
        self.hasCustomMaxIntegrationGap = (maxIntegrationGapSeconds != nil)

        let now = Date()
        let initialAccumulator = SessionAccumulator(
            maxHistoryCount: max(10, maxHistoryCount),
            startTime: now,
            maxIntegrationGapSeconds: resolvedGap
        )
        let initialStats = initialAccumulator.makeSessionStats(
            electricityRatePerKWh: max(0, savedRate),
            currencySymbol: savedCurrency.isEmpty ? "¥" : savedCurrency
        )

        self.accumulator = initialAccumulator
        self.samplingInterval = initialInterval
        self.electricityRatePerKWh = max(0, savedRate)
        self.currencySymbol = savedCurrency.isEmpty ? "¥" : savedCurrency
        self.highPowerAlertEnabled = savedAlertEnabled
        self.highPowerThresholdWatts = min(max(savedAlertThreshold, 5), 500)
        self.menuBarDisplayMode = savedMenuBarMode
        self.chartTimeWindow = savedWindow
        self.launchAtLoginEnabled = resolvedLaunchManager?.isEnabled ?? false
        self.sessionStats = initialStats
        self.bufferedSessionStats = initialStats
        self.menuBarModel = MenuBarStatusModel(
            title: savedMenuBarMode == .iconOnly ? "" : "-- W",
            showsIcon: savedMenuBarMode == .iconAndTotalWatts || savedMenuBarMode == .iconOnly
        )

        if enableCrossProcessSync {
            setupCrossProcessObservers()
        }
    }

    deinit {
        samplingTask?.cancel()
        memoryReliefTask?.cancel()
        let center = DistributedNotificationCenter.default()
        for token in ipcObserverTokens {
            center.removeObserver(token)
        }
    }

    // MARK: - Session Bridge Persistence (Agent <-> Dashboard)

    @discardableResult
    public func restoreSessionSnapshot(maxAgeSeconds: TimeInterval? = 3600) -> Bool {
        guard let bridge = sessionBridge,
              let snapshot = bridge.load(maxAgeSeconds: maxAgeSeconds) else {
            return false
        }
        accumulator.restore(from: snapshot)
        isPaused = snapshot.isPaused
        if isPaused {
            accumulator.markPausedGap()
        }
        if let lastPoint = accumulator.history.last {
            bufferedLatestSample = PowerSample(
                timestamp: lastPoint.timestamp,
                totalSystemWatts: lastPoint.totalSystemWatts,
                socPackageWatts: lastPoint.socPackageWatts,
                cpuWatts: lastPoint.cpuWatts,
                gpuWatts: lastPoint.gpuWatts,
                aneWatts: lastPoint.aneWatts,
                dramWatts: lastPoint.dramWatts,
                otherSocWatts: lastPoint.otherSocWatts,
                wallEstimateWatts: lastPoint.wallEstimateWatts > 0 ? lastPoint.wallEstimateWatts : nil,
                adapterLossWatts: lastPoint.adapterLossWatts > 0 ? lastPoint.adapterLossWatts : nil,
                systemVoltageV: lastPoint.systemVoltageV > 0 ? lastPoint.systemVoltageV : nil,
                systemCurrentA: lastPoint.systemCurrentA > 0 ? lastPoint.systemCurrentA : nil,
                cpuUsagePercent: lastPoint.cpuUsagePercent,
                gpuUsagePercent: lastPoint.gpuUsagePercent,
                gpuMemoryUsedMB: lastPoint.gpuMemoryUsedMB,
                thermalState: lastPoint.thermalState,
                powerSource: PowerSourceInfo(
                    isDesktopMac: lastPoint.isDesktopMac,
                    externalConnected: lastPoint.externalConnected,
                    isCharging: lastPoint.isCharging,
                    batteryPercent: lastPoint.batteryPercent,
                    batteryPowerWatts: lastPoint.batteryPowerWatts,
                    systemVoltageInV: lastPoint.systemVoltageV > 0 ? lastPoint.systemVoltageV : nil,
                    systemCurrentInA: lastPoint.systemCurrentA > 0 ? lastPoint.systemCurrentA : nil,
                    wallEstimateWatts: lastPoint.wallEstimateWatts > 0 ? lastPoint.wallEstimateWatts : nil,
                    adapterEfficiencyLossWatts: lastPoint.adapterLossWatts > 0 ? lastPoint.adapterLossWatts : nil
                )
            )
        } else {
            bufferedLatestSample = nil
        }

        rebuildSessionStats(publishToUI: isAnyUIVisible)
        updateHighPowerAlert(publishToUI: isAnyUIVisible)
        if isAnyUIVisible {
            currentSample = bufferedLatestSample
            history = accumulator.history
        }
        syncMenuBarModel()
        restartSamplingLoop()
        return true
    }

    public func saveSessionSnapshot() {
        guard let bridge = sessionBridge else { return }
        let snapshot = accumulator.makeSnapshot(isPaused: isPaused)
        try? bridge.save(snapshot)
    }

    public func reloadSharedSettings() {
        isApplyingRemoteSync = true
        defer { isApplyingRemoteSync = false }

        if let raw = userDefaults.object(forKey: PowerMonitorDefaultsKey.samplingInterval) as? Double,
           let parsed = SamplingInterval(rawValue: raw),
           parsed != samplingInterval {
            samplingInterval = parsed
        }
        if let rate = userDefaults.object(forKey: PowerMonitorDefaultsKey.electricityRatePerKWh) as? Double,
           max(0, rate) != electricityRatePerKWh {
            electricityRatePerKWh = max(0, rate)
        }
        if let currency = userDefaults.string(forKey: PowerMonitorDefaultsKey.currencySymbol),
           !currency.isEmpty,
           currency != currencySymbol {
            currencySymbol = currency
        }
        if let enabled = userDefaults.object(forKey: PowerMonitorDefaultsKey.highPowerAlertEnabled) as? Bool,
           enabled != highPowerAlertEnabled {
            highPowerAlertEnabled = enabled
        }
        if let threshold = userDefaults.object(forKey: PowerMonitorDefaultsKey.highPowerThresholdWatts) as? Double {
            let clamped = min(max(threshold, 5), 500)
            if clamped != highPowerThresholdWatts {
                highPowerThresholdWatts = clamped
            }
        }
        if let rawMode = userDefaults.string(forKey: PowerMonitorDefaultsKey.menuBarDisplayMode),
           let parsedMode = MenuBarDisplayMode(rawValue: rawMode),
           parsedMode != menuBarDisplayMode {
            menuBarDisplayMode = parsedMode
        }
        if let rawWindow = userDefaults.object(forKey: PowerMonitorDefaultsKey.chartTimeWindow) as? Int,
           let parsedWindow = ChartTimeWindow(rawValue: rawWindow),
           parsedWindow != chartTimeWindow {
            chartTimeWindow = parsedWindow
        }
        if let manager = launchAtLoginManager {
            let loginEnabled = manager.isEnabled
            if loginEnabled != launchAtLoginEnabled {
                launchAtLoginEnabled = loginEnabled
            }
        }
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
        history = accumulator.history
        sessionStats = bufferedSessionStats
        isHighPowerAlertActive = bufferedHighPowerAlertActive
        syncMenuBarModel()
    }

    // MARK: - Lifecycle Controls

    public func start() {
        if isRunning {
            if isPaused {
                resume()
            }
            return
        }
        isRunning = true
        restartSamplingLoop()
    }

    public func stop() {
        cancelSamplingLoop()
        memoryReliefTask?.cancel()
        memoryReliefTask = nil
        isRunning = false
        isPaused = false
        accumulator.markPausedGap()
    }

    public func pause() {
        setPaused(true, notifyPeers: true)
    }

    public func resume() {
        setPaused(false, notifyPeers: true)
    }

    public func togglePause() {
        setPaused(!isPaused, notifyPeers: true)
    }

    public func handleSystemWillSleep() {
        isSleeping = true
        cancelSamplingLoop()
        accumulator.markPausedGap()
    }

    public func handleSystemDidWake() {
        isSleeping = false
        accumulator.markPausedGap()
        provider.resetSamplingBaselines()
        restartSamplingLoop()
    }

    public func clearHistory() {
        clearHistoryInternal(notifyPeers: true)
    }

    public func sampleNow() async {
        guard !isPaused, !isSleeping, !Task.isCancelled else { return }
        let generation = samplingGeneration
        let detail = activeSamplingDetail
        let provider = self.provider
        let priority: TaskPriority = detail == .minimal ? .utility : .userInitiated
        let sample = await Task.detached(priority: priority) {
            await provider.sample(detail: detail)
        }.value
        guard generation == samplingGeneration, !Task.isCancelled else { return }
        ingestSample(sample)
    }

    /// Deterministically ingests a single `PowerSample` into rolling history and live session stats.
    /// Gaps exceeding `maxIntegrationGapSeconds` (e.g., sleep/suspend) skip Wh integration.
    /// In pure background (`!isMainWindowVisible && !isPopoverVisible`), updates only private
    /// backing buffers and `menuBarModel` without firing `PowerMonitorStore.objectWillChange`.
    public func ingestSample(_ sample: PowerSample) {
        _ = accumulator.ingest(sample: sample)
        bufferedLatestSample = sample

        let publishToUI = isAnyUIVisible
        rebuildSessionStats(publishToUI: publishToUI)
        updateHighPowerAlert(publishToUI: publishToUI)

        if publishToUI {
            currentSample = sample
            history = accumulator.history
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
        ExportService.generateCSV(samples: accumulator.history)
    }

    public func makeJSONData() throws -> Data {
        try ExportService.generateJSON(
            samples: accumulator.history,
            hardwareProfile: hardwareProfile,
            sessionStats: bufferedSessionStats
        )
    }

    public func exportCSV() {
        do {
            if let url = try ExportService.saveCSVWithPanel(samples: accumulator.history) {
                lastExportMessage = "已导出 CSV：\(url.lastPathComponent)"
            }
        } catch {
            lastExportMessage = "导出 CSV 失败：\(error.localizedDescription)"
        }
    }

    public func exportJSON() {
        do {
            if let url = try ExportService.saveJSONWithPanel(
                samples: accumulator.history,
                hardwareProfile: hardwareProfile,
                sessionStats: bufferedSessionStats
            ) {
                lastExportMessage = "已导出 JSON：\(url.lastPathComponent)"
            }
        } catch {
            lastExportMessage = "导出 JSON 失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Private Cross-Process Sync

    private func setPaused(_ paused: Bool, notifyPeers: Bool) {
        guard isPaused != paused else { return }
        isPaused = paused
        if paused {
            accumulator.markPausedGap()
        } else if !isRunning {
            isRunning = true
        }
        restartSamplingLoop()
        if enableCrossProcessSync && notifyPeers {
            userDefaults.set(isPaused, forKey: PowerMonitorDefaultsKey.isPaused)
            saveSessionSnapshot()
            AgentSessionBridge.post(AgentIPCNotification.pauseStateDidChange, senderID: ipcSenderID)
        }
    }

    private func clearHistoryInternal(notifyPeers: Bool) {
        samplingGeneration &+= 1
        let now = Date()
        accumulator.clear(now: now)
        let emptyStats = accumulator.makeSessionStats(
            electricityRatePerKWh: electricityRatePerKWh,
            currencySymbol: effectiveCurrencySymbol
        )

        bufferedLatestSample = nil
        bufferedSessionStats = emptyStats
        bufferedHighPowerAlertActive = false

        history.removeAll(keepingCapacity: false)
        currentSample = nil
        sessionStats = emptyStats
        isHighPowerAlertActive = false
        syncMenuBarModel()

        if enableCrossProcessSync && notifyPeers {
            saveSessionSnapshot()
            AgentSessionBridge.post(AgentIPCNotification.historyDidClear, senderID: ipcSenderID)
        }
    }

    private func postSettingsDidChange() {
        guard enableCrossProcessSync else { return }
        AgentSessionBridge.post(AgentIPCNotification.settingsDidChange, senderID: ipcSenderID)
    }

    private func setupCrossProcessObservers() {
        let center = DistributedNotificationCenter.default()
        let senderID = ipcSenderID

        ipcObserverTokens.append(
            center.addObserver(
                forName: AgentIPCNotification.settingsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == senderID { return }
                Task { @MainActor [weak self] in
                    self?.reloadSharedSettings()
                }
            }
        )

        ipcObserverTokens.append(
            center.addObserver(
                forName: AgentIPCNotification.historyDidClear,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == senderID { return }
                Task { @MainActor [weak self] in
                    self?.clearHistoryInternal(notifyPeers: false)
                }
            }
        )

        ipcObserverTokens.append(
            center.addObserver(
                forName: AgentIPCNotification.pauseStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == senderID { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let paused = self.userDefaults.bool(forKey: PowerMonitorDefaultsKey.isPaused)
                    self.setPaused(paused, notifyPeers: false)
                }
            }
        )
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

        memoryReliefTask?.cancel()
        memoryReliefTask = nil

        if wasBackground {
            flushBackgroundBuffer()
        }

        let newDetail = activeSamplingDetail
        if isRunning && !isPaused && detailRank(newDetail) > detailRank(previousDetail) {
            let generation = samplingGeneration
            Task { @MainActor [weak self] in
                guard let self, generation == self.samplingGeneration else { return }
                await self.sampleNow()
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
        let computed = accumulator.makeSessionStats(
            electricityRatePerKWh: electricityRatePerKWh,
            currencySymbol: effectiveCurrencySymbol
        )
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

    private func cancelSamplingLoop() {
        samplingGeneration &+= 1
        samplingTask?.cancel()
        samplingTask = nil
    }

    private func restartSamplingLoop() {
        cancelSamplingLoop()
        guard isRunning, !isPaused, !isSleeping else { return }
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                await self.sampleNow()
                let sleepNs = UInt64(max(0.1, self.samplingInterval.seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }
}
