import AppKit
import Combine
import Foundation

public extension Notification.Name {
    static let macPowerMonitorOpenMainWindow = Notification.Name("MacPowerMonitor.openMainWindow")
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

    // MARK: - Published Telemetry State

    @Published public private(set) var hardwareProfile: HardwareProfile
    @Published public private(set) var currentSample: PowerSample?
    @Published public private(set) var history: [PowerSample] = []
    @Published public private(set) var sessionStats: SessionStats
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var isPaused: Bool = false
    @Published public private(set) var isHighPowerAlertActive: Bool = false
    @Published public private(set) var lastExportMessage: String?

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
            rebuildSessionStats()
        }
    }

    @Published public var currencySymbol: String {
        didSet {
            let trimmed = currencySymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            let effective = trimmed.isEmpty ? "¥" : trimmed
            userDefaults.set(effective, forKey: DefaultsKey.currencySymbol)
            rebuildSessionStats()
        }
    }

    @Published public var highPowerAlertEnabled: Bool {
        didSet {
            userDefaults.set(highPowerAlertEnabled, forKey: DefaultsKey.highPowerAlertEnabled)
            updateHighPowerAlert()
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
            updateHighPowerAlert()
        }
    }

    @Published public var menuBarDisplayMode: MenuBarDisplayMode {
        didSet {
            userDefaults.set(menuBarDisplayMode.rawValue, forKey: DefaultsKey.menuBarDisplayMode)
        }
    }

    // MARK: - Public Constants

    public let maxHistoryCount: Int

    // MARK: - Private Dependencies & Accumulators

    private let provider: any PowerTelemetryProviding
    private let userDefaults: UserDefaults
    private nonisolated(unsafe) var samplingTask: Task<Void, Never>?

    private var sessionStartTime: Date
    private var totalSampleCount: Int = 0
    private var activeElapsedSeconds: TimeInterval = 0
    private var sumSystemWatts: Double = 0
    private var peakSystemWatts: Double = 0
    private var minSystemWatts: Double = .greatestFiniteMagnitude
    private var sumSocWatts: Double = 0
    private var peakSocWatts: Double = 0
    private var totalEnergyWh: Double = 0
    private var lastIntegratedSample: PowerSample?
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
        self.sessionStartTime = now
        self.samplingInterval = initialInterval
        self.electricityRatePerKWh = max(0, savedRate)
        self.currencySymbol = savedCurrency.isEmpty ? "¥" : savedCurrency
        self.highPowerAlertEnabled = savedAlertEnabled
        self.highPowerThresholdWatts = min(max(savedAlertThreshold, 5), 500)
        self.menuBarDisplayMode = savedMenuBarMode
        self.chartTimeWindow = savedWindow
        self.sessionStats = SessionStats.empty(
            startTime: now,
            electricityRatePerKWh: max(0, savedRate),
            currencySymbol: savedCurrency.isEmpty ? "¥" : savedCurrency
        )
    }

    deinit {
        samplingTask?.cancel()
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
        history.removeAll(keepingCapacity: true)
        currentSample = nil
        sessionStartTime = now
        totalSampleCount = 0
        activeElapsedSeconds = 0
        sumSystemWatts = 0
        peakSystemWatts = 0
        minSystemWatts = .greatestFiniteMagnitude
        sumSocWatts = 0
        peakSocWatts = 0
        totalEnergyWh = 0
        lastIntegratedSample = nil
        hasPausedGap = false
        isHighPowerAlertActive = false
        sessionStats = SessionStats.empty(
            startTime: now,
            electricityRatePerKWh: electricityRatePerKWh,
            currencySymbol: effectiveCurrencySymbol
        )
    }

    public func sampleNow() async {
        let provider = self.provider
        let sample = await Task.detached(priority: .userInitiated) {
            await provider.sample()
        }.value
        ingestSample(sample)
    }

    /// Deterministically ingests a single `PowerSample` into rolling history and live session stats.
    public func ingestSample(_ sample: PowerSample) {
        let systemWatts = max(0, sample.totalSystemWatts.isFinite ? sample.totalSystemWatts : 0)
        let socWatts = max(0, sample.socPackageWatts.isFinite ? sample.socPackageWatts : 0)

        if totalSampleCount == 0 {
            sessionStartTime = sample.timestamp
        } else if !hasPausedGap, let previous = lastIntegratedSample {
            let dt = sample.timestamp.timeIntervalSince(previous.timestamp)
            if dt > 0 {
                let prevWatts = max(0, previous.totalSystemWatts.isFinite ? previous.totalSystemWatts : 0)
                let avgIntervalWatts = 0.5 * (prevWatts + systemWatts)
                totalEnergyWh += avgIntervalWatts * (dt / 3600.0)
                activeElapsedSeconds += dt
            }
        }

        hasPausedGap = false
        lastIntegratedSample = sample

        totalSampleCount += 1
        sumSystemWatts += systemWatts
        peakSystemWatts = max(peakSystemWatts, systemWatts)
        minSystemWatts = min(minSystemWatts, systemWatts)
        sumSocWatts += socWatts
        peakSocWatts = max(peakSocWatts, socWatts)

        currentSample = sample
        history.append(sample)
        if history.count > maxHistoryCount {
            history.removeFirst(history.count - maxHistoryCount)
        }

        rebuildSessionStats()
        updateHighPowerAlert()
    }

    // MARK: - UI Computed Helpers

    public func samples(in window: ChartTimeWindow) -> [PowerSample] {
        guard !history.isEmpty else { return [] }
        let referenceDate = currentSample?.timestamp ?? history.last?.timestamp ?? Date()
        let cutoff = referenceDate.addingTimeInterval(-window.seconds)
        return history.filter { $0.timestamp >= cutoff }
    }

    public var menuBarShowsIcon: Bool {
        switch menuBarDisplayMode {
        case .iconAndTotalWatts, .iconOnly:
            return true
        case .totalWattsOnly, .totalAndSocWatts:
            return false
        }
    }

    public var menuBarTitle: String {
        guard let sample = currentSample else {
            return menuBarDisplayMode == .iconOnly ? "" : "-- W"
        }
        switch menuBarDisplayMode {
        case .iconAndTotalWatts, .totalWattsOnly:
            return String(format: "%.1fW", sample.totalSystemWatts)
        case .totalAndSocWatts:
            return String(format: "%.1fW · %.1fW", sample.totalSystemWatts, sample.socPackageWatts)
        case .iconOnly:
            return ""
        }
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
        NotificationCenter.default.post(name: .macPowerMonitorOpenMainWindow, object: nil)
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where window.canBecomeMain {
            window.makeKeyAndOrderFront(nil)
        }
    }

    // MARK: - Export Helpers

    public func makeCSVString() -> String {
        ExportService.generateCSV(samples: history)
    }

    public func makeJSONData() throws -> Data {
        try ExportService.generateJSON(
            samples: history,
            hardwareProfile: hardwareProfile,
            sessionStats: sessionStats
        )
    }

    public func exportCSV() {
        do {
            if let url = try ExportService.saveCSVWithPanel(samples: history) {
                lastExportMessage = "已导出 CSV：\(url.lastPathComponent)"
            }
        } catch {
            lastExportMessage = "导出 CSV 失败：\(error.localizedDescription)"
        }
    }

    public func exportJSON() {
        do {
            if let url = try ExportService.saveJSONWithPanel(
                samples: history,
                hardwareProfile: hardwareProfile,
                sessionStats: sessionStats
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

    private func rebuildSessionStats() {
        guard totalSampleCount > 0 else {
            sessionStats = SessionStats.empty(
                startTime: sessionStartTime,
                electricityRatePerKWh: electricityRatePerKWh,
                currencySymbol: effectiveCurrencySymbol
            )
            return
        }

        let avgSystem = sumSystemWatts / Double(totalSampleCount)
        let avgSoc = sumSocWatts / Double(totalSampleCount)
        let minSystem = minSystemWatts.isFinite ? minSystemWatts : 0
        let cost = (totalEnergyWh / 1000.0) * electricityRatePerKWh

        sessionStats = SessionStats(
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

    private func updateHighPowerAlert() {
        guard highPowerAlertEnabled, let sample = currentSample else {
            isHighPowerAlertActive = false
            return
        }
        isHighPowerAlertActive = sample.totalSystemWatts >= highPowerThresholdWatts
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
                    let provider = self.provider
                    let sample = await Task.detached(priority: .userInitiated) {
                        await provider.sample()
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
