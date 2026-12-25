import AppKit
import CoreGraphics
import Darwin
import Foundation
import MacPowerMonitorTelemetry

// MARK: - CLI Options

struct AgentLaunchOptions {
    let backgroundOnly: Bool
    let closeDashboardAfterSeconds: Double?
    let forwardedDashboardArgs: [String]

    static func parse(_ args: [String] = CommandLine.arguments) -> AgentLaunchOptions {
        var backgroundOnly = false
        var closeAfter: Double?
        var forwarded: [String] = []

        var index = 1
        while index < args.count {
            let arg = args[index]
            if arg == "--background" {
                backgroundOnly = true
                index += 1
            } else if arg == "--close-dashboard-after", index + 1 < args.count {
                if let parsed = Double(args[index + 1]), parsed >= 0.5 {
                    closeAfter = parsed
                }
                index += 2
            } else if arg.hasPrefix("--close-dashboard-after=") {
                let raw = String(arg.dropFirst("--close-dashboard-after=".count))
                if let parsed = Double(raw), parsed >= 0.5 {
                    closeAfter = parsed
                }
                index += 1
            } else if arg == "--tab" || arg == "--interval" || arg == "--appearance" {
                forwarded.append(arg)
                if index + 1 < args.count {
                    forwarded.append(args[index + 1])
                    index += 2
                } else {
                    index += 1
                }
            } else if arg.hasPrefix("--tab=") || arg.hasPrefix("--interval=") || arg.hasPrefix("--appearance=") {
                forwarded.append(arg)
                index += 1
            } else {
                index += 1
            }
        }

        return AgentLaunchOptions(
            backgroundOnly: backgroundOnly,
            closeDashboardAfterSeconds: closeAfter,
            forwardedDashboardArgs: forwarded
        )
    }
}

// MARK: - Pure-AppKit Menu Bar Resident Agent

@MainActor
final class PowerMonitorAgentController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let options: AgentLaunchOptions
    private let defaults: UserDefaults
    private let bridge: AgentSessionBridge
    private let engine: PowerTelemetryEngine
    private let senderID = "agent-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"

    private var accumulator: SessionAccumulator
    private var latestSample: PowerSample?
    private var isPaused: Bool = false
    private var isDashboardOpen: Bool = false
    private var isMenuOpen: Bool = false
    private var hasConsumedInitialForwardedArgs: Bool = false
    private var tickCount: Int = 0

    // Settings synced with shared UserDefaults
    private var samplingInterval: SamplingInterval = .oneSecond
    private var menuBarDisplayMode: MenuBarDisplayMode = .iconAndTotalWatts
    private var electricityRatePerKWh: Double = 0.6
    private var currencySymbol: String = "¥"

    // Pure AppKit UI (NO SwiftUI / Charts / Metal / CoreSVG)
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private let boltTemplateImage: NSImage
    private let statusFont: NSFont
    private var lastRenderedTitle: String?
    private var lastRenderedShowsIcon: Bool?

    // Reusable NSMenuItems updated only while menu is open
    private let systemSummaryItem = NSMenuItem(title: "整机功耗：采样中...", action: nil, keyEquivalent: "")
    private let subsystemSummaryItem = NSMenuItem(title: "CPU -- · GPU -- · ANE -- · DRAM --", action: nil, keyEquivalent: "")
    private let powerSourceSummaryItem = NSMenuItem(title: "供电：检测中...", action: nil, keyEquivalent: "")
    private let sessionSummaryItem = NSMenuItem(title: "会话：-- Wh · 均值 -- · 峰值 --", action: nil, keyEquivalent: "")
    private let pauseToggleItem = NSMenuItem(title: "暂停监测", action: nil, keyEquivalent: "p")
    private var intervalMenuItems: [SamplingInterval: NSMenuItem] = [:]
    private var displayModeMenuItems: [MenuBarDisplayMode: NSMenuItem] = [:]

    private var samplingTask: Task<Void, Never>?
    private var ipcTokens: [NSObjectProtocol] = []
    private var workspaceTokens: [NSObjectProtocol] = []

    init(options: AgentLaunchOptions) {
        self.options = options
        self.defaults = PowerMonitorAppIdentity.sharedUserDefaults
        self.bridge = AgentSessionBridge.shared
        self.engine = PowerTelemetryEngine()
        self.accumulator = SessionAccumulator(maxHistoryCount: 1800)
        self.boltTemplateImage = Self.makeTemplateBoltImage()
        self.statusFont = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .regular)
        super.init()
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        loadSharedSettings()

        if let snapshot = bridge.load(maxAgeSeconds: 3600) {
            accumulator.restore(from: snapshot)
            isPaused = snapshot.isPaused
            if isPaused {
                accumulator.markPausedGap()
            }
        }

        setupStatusItemAndMenu()
        setupObservers()
        startSamplingLoop()

        if !options.backgroundOnly {
            openDashboard(useInitialForwardedArgs: true)
        }

        if let closeAfter = options.closeDashboardAfterSeconds {
            Task { @MainActor [weak self] in
                let ns = UInt64(closeAfter * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                guard let self else { return }
                AgentSessionBridge.post(AgentIPCNotification.closeDashboard, senderID: self.senderID)
            }
        }

        scheduleDelayedPressureRelief(delaySeconds: 3.0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        samplingTask?.cancel()
        samplingTask = nil
        persistSnapshot()
        let distCenter = DistributedNotificationCenter.default()
        for token in ipcTokens {
            distCenter.removeObserver(token)
        }
        ipcTokens.removeAll()
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            wsCenter.removeObserver(token)
        }
        workspaceTokens.removeAll()
    }

    // MARK: - Pure CoreGraphics Bolt Icon (Zero SF Symbols / Zero CoreSVG)

    private static func makeTemplateBoltImage() -> NSImage {
        let size = NSSize(width: 12, height: 14)
        let image = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let w = rect.width
            let h = rect.height
            let path = CGMutablePath()
            path.move(to: CGPoint(x: w * 0.58, y: h * 0.94))
            path.addLine(to: CGPoint(x: w * 0.14, y: h * 0.46))
            path.addLine(to: CGPoint(x: w * 0.48, y: h * 0.46))
            path.addLine(to: CGPoint(x: w * 0.40, y: h * 0.06))
            path.addLine(to: CGPoint(x: w * 0.86, y: h * 0.56))
            path.addLine(to: CGPoint(x: w * 0.52, y: h * 0.56))
            path.closeSubpath()

            ctx.setFillColor(NSColor.black.cgColor)
            ctx.addPath(path)
            ctx.fillPath()
            return true
        }
        image.isTemplate = true
        return image
    }

    // MARK: - Status Item & Native NSMenu

    private func setupStatusItemAndMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "MacPowerMonitor 实时功耗监测"
        }

        menu = NSMenu(title: "MacPowerMonitor")
        menu.autoenablesItems = false
        menu.delegate = self

        for item in [systemSummaryItem, subsystemSummaryItem, powerSourceSummaryItem, sessionSummaryItem] {
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let openItem = NSMenuItem(
            title: "打开主面板",
            action: #selector(handleOpenDashboard),
            keyEquivalent: "o"
        )
        openItem.target = self
        menu.addItem(openItem)

        pauseToggleItem.target = self
        pauseToggleItem.action = #selector(handleTogglePause)
        menu.addItem(pauseToggleItem)

        let intervalParent = NSMenuItem(title: "采样间隔", action: nil, keyEquivalent: "")
        let intervalSubmenu = NSMenu(title: "采样间隔")
        intervalSubmenu.autoenablesItems = false
        for interval in SamplingInterval.allCases {
            let item = NSMenuItem(
                title: interval.label,
                action: #selector(handleSelectInterval(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = NSNumber(value: interval.rawValue)
            intervalSubmenu.addItem(item)
            intervalMenuItems[interval] = item
        }
        intervalParent.submenu = intervalSubmenu
        menu.addItem(intervalParent)

        let modeParent = NSMenuItem(title: "菜单栏显示", action: nil, keyEquivalent: "")
        let modeSubmenu = NSMenu(title: "菜单栏显示")
        modeSubmenu.autoenablesItems = false
        for mode in MenuBarDisplayMode.allCases {
            let item = NSMenuItem(
                title: mode.label,
                action: #selector(handleSelectDisplayMode(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = mode.rawValue
            modeSubmenu.addItem(item)
            displayModeMenuItems[mode] = item
        }
        modeParent.submenu = modeSubmenu
        menu.addItem(modeParent)

        let clearItem = NSMenuItem(
            title: "清空历史记录",
            action: #selector(handleClearHistory),
            keyEquivalent: "k"
        )
        clearItem.target = self
        menu.addItem(clearItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "退出 MacPowerMonitor",
            action: #selector(handleQuitAll),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        updateStatusButton()
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
        refreshMenuContents()
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    private func refreshMenuContents() {
        autoreleasepool {
            if let sample = latestSample {
                let statusSuffix = isPaused ? " (已暂停)" : ""
                systemSummaryItem.title = String(
                    format: "整机功耗：%.1f W · SoC：%.1f W%@",
                    sample.totalSystemWatts,
                    sample.socPackageWatts,
                    statusSuffix
                )
                subsystemSummaryItem.title = String(
                    format: "CPU %.1fW · GPU %.1fW · ANE %.1fW · DRAM %.1fW",
                    sample.cpuWatts,
                    sample.gpuWatts,
                    sample.aneWatts,
                    sample.dramWatts
                )
                powerSourceSummaryItem.title = formatPowerSourceLine(sample)
            } else {
                systemSummaryItem.title = isPaused ? "整机功耗：已暂停" : "整机功耗：采样中..."
                subsystemSummaryItem.title = "CPU -- · GPU -- · ANE -- · DRAM --"
                powerSourceSummaryItem.title = "供电：等待实时数据..."
            }

            let stats = accumulator.makeSessionStats(
                electricityRatePerKWh: electricityRatePerKWh,
                currencySymbol: currencySymbol
            )
            if stats.sampleCount > 0 {
                sessionSummaryItem.title = String(
                    format: "本次会话：%.2f Wh · 均值 %.1fW · 峰值 %.1fW",
                    stats.totalEnergyWh,
                    stats.avgSystemWatts,
                    stats.peakSystemWatts
                )
            } else {
                sessionSummaryItem.title = "本次会话：0.00 Wh · 均值 -- · 峰值 --"
            }

            pauseToggleItem.title = isPaused ? "恢复监测" : "暂停监测"

            for (interval, item) in intervalMenuItems {
                item.state = (interval == samplingInterval) ? .on : .off
            }
            for (mode, item) in displayModeMenuItems {
                item.state = (mode == menuBarDisplayMode) ? .on : .off
            }
        }
    }

    private func formatPowerSourceLine(_ sample: PowerSample) -> String {
        let src = sample.powerSource
        if src.isDesktopMac {
            if let v = sample.systemVoltageV ?? src.systemVoltageInV,
               let a = sample.systemCurrentA ?? src.systemCurrentInA,
               v > 0 {
                return String(format: "供电：%@ · %.2fV · %.2fA", src.statusSummary, v, a)
            }
            return "供电：\(src.statusSummary)"
        }
        if let pct = src.batteryPercent {
            if let bp = src.batteryPowerWatts {
                return String(format: "供电：%@ · %.0f%% · %+.1fW", src.statusSummary, pct, bp)
            }
            return String(format: "供电：%@ · %.0f%%", src.statusSummary, pct)
        }
        return "供电：\(src.statusSummary)"
    }

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }

        let showsIcon: Bool
        switch menuBarDisplayMode {
        case .iconAndTotalWatts, .iconOnly:
            showsIcon = true
        case .totalWattsOnly, .totalAndSocWatts:
            showsIcon = false
        }

        let title: String
        if isPaused {
            title = menuBarDisplayMode == .iconOnly ? "" : "已暂停"
        } else if let sample = latestSample {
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

        if showsIcon != lastRenderedShowsIcon {
            lastRenderedShowsIcon = showsIcon
            button.image = showsIcon ? boltTemplateImage : nil
            if !showsIcon {
                button.imagePosition = .noImage
            } else if title.isEmpty {
                button.imagePosition = .imageOnly
            } else {
                button.imagePosition = .imageLeading
            }
        }

        if title != lastRenderedTitle {
            lastRenderedTitle = title
            if showsIcon {
                button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            }
            if title.isEmpty {
                button.attributedTitle = NSAttributedString(string: "")
            } else {
                let displayString = showsIcon ? " \(title)" : title
                button.attributedTitle = NSAttributedString(
                    string: displayString,
                    attributes: [.font: statusFont]
                )
            }
        }
    }

    // MARK: - Menu Actions

    @objc private func handleOpenDashboard() {
        openDashboard(useInitialForwardedArgs: false)
    }

    @objc private func handleTogglePause() {
        isPaused.toggle()
        if isPaused {
            accumulator.markPausedGap()
        }
        defaults.set(isPaused, forKey: PowerMonitorDefaultsKey.isPaused)
        persistSnapshot()
        AgentSessionBridge.post(AgentIPCNotification.pauseStateDidChange, senderID: senderID)
        updateStatusButton()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    @objc private func handleSelectInterval(_ sender: NSMenuItem) {
        guard let num = sender.representedObject as? NSNumber,
              let interval = SamplingInterval(rawValue: num.doubleValue),
              interval != samplingInterval else { return }
        samplingInterval = interval
        defaults.set(interval.rawValue, forKey: PowerMonitorDefaultsKey.samplingInterval)
        AgentSessionBridge.post(AgentIPCNotification.settingsDidChange, senderID: senderID)
        restartSamplingLoop()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    @objc private func handleSelectDisplayMode(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = MenuBarDisplayMode(rawValue: raw),
              mode != menuBarDisplayMode else { return }
        menuBarDisplayMode = mode
        defaults.set(mode.rawValue, forKey: PowerMonitorDefaultsKey.menuBarDisplayMode)
        AgentSessionBridge.post(AgentIPCNotification.settingsDidChange, senderID: senderID)
        updateStatusButton()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    @objc private func handleClearHistory() {
        accumulator.clear()
        latestSample = nil
        persistSnapshot()
        AgentSessionBridge.post(AgentIPCNotification.historyDidClear, senderID: senderID)
        updateStatusButton()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    @objc private func handleQuitAll() {
        persistSnapshot()
        AgentSessionBridge.post(AgentIPCNotification.quitAll, senderID: senderID)
        NSApp.terminate(nil)
    }

    // MARK: - Dashboard Helper Process Management

    private func openDashboard(useInitialForwardedArgs: Bool) {
        let runningDashboards = NSRunningApplication.runningApplications(
            withBundleIdentifier: PowerMonitorAppIdentity.dashboardBundleIdentifier
        )
        if let existing = runningDashboards.first {
            isDashboardOpen = true
            existing.activate(options: [.activateAllWindows])
            AgentSessionBridge.post(AgentIPCNotification.openDashboard, senderID: senderID)
            return
        }

        persistSnapshot()

        let argsToPass: [String]
        if useInitialForwardedArgs && !hasConsumedInitialForwardedArgs {
            hasConsumedInitialForwardedArgs = true
            argsToPass = options.forwardedDashboardArgs
        } else {
            argsToPass = []
        }

        let helperBundleURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/MacPowerMonitorDashboard.app", isDirectory: true)

        if FileManager.default.fileExists(atPath: helperBundleURL.path) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            config.createsNewApplicationInstance = false
            config.arguments = argsToPass
            NSWorkspace.shared.openApplication(at: helperBundleURL, configuration: config) { [weak self] app, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if app != nil && error == nil {
                        self.isDashboardOpen = true
                    } else {
                        let directExec = helperBundleURL.appendingPathComponent("Contents/MacOS/MacPowerMonitorDashboard")
                        if FileManager.default.isExecutableFile(atPath: directExec.path) {
                            let process = Process()
                            process.executableURL = directExec
                            process.arguments = argsToPass
                            if (try? process.run()) != nil {
                                self.isDashboardOpen = true
                            }
                        }
                    }
                }
            }
            return
        }

        // Dev fallback when running unbundled from SwiftPM `.build/<config>/`
        let execURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let siblingDashboard = execURL.deletingLastPathComponent().appendingPathComponent("MacPowerMonitorDashboard")
        if FileManager.default.isExecutableFile(atPath: siblingDashboard.path) {
            let process = Process()
            process.executableURL = siblingDashboard
            process.arguments = argsToPass
            if (try? process.run()) != nil {
                isDashboardOpen = true
            }
        }
    }

    // MARK: - Background `.minimal` Sampling Loop

    private func startSamplingLoop() {
        samplingTask?.cancel()
        let engine = self.engine
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if !self.isPaused {
                    let sample = await Task.detached(priority: .utility) {
                        await engine.sample(detail: .minimal)
                    }.value
                    if Task.isCancelled { break }
                    if !self.isPaused {
                        self.handleMinimalSample(sample)
                    }
                }
                let sleepNs = UInt64(max(0.25, self.samplingInterval.seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: sleepNs)
            }
        }
    }

    private func restartSamplingLoop() {
        startSamplingLoop()
    }

    private func handleMinimalSample(_ sample: PowerSample) {
        autoreleasepool {
            latestSample = sample
            _ = accumulator.ingest(sample: sample)
            updateStatusButton()
            if isMenuOpen {
                refreshMenuContents()
            }

            tickCount += 1
            if tickCount >= 60 {
                tickCount = 0
                if !isDashboardOpen {
                    persistSnapshot()
                }
                _ = malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    // MARK: - Settings & IPC Observers

    private func loadSharedSettings() {
        if let raw = defaults.object(forKey: PowerMonitorDefaultsKey.samplingInterval) as? Double,
           let parsed = SamplingInterval(rawValue: raw) {
            samplingInterval = parsed
        } else {
            samplingInterval = .oneSecond
        }

        if let rawMode = defaults.string(forKey: PowerMonitorDefaultsKey.menuBarDisplayMode),
           let parsedMode = MenuBarDisplayMode(rawValue: rawMode) {
            menuBarDisplayMode = parsedMode
        } else {
            menuBarDisplayMode = .iconAndTotalWatts
        }

        if let rate = defaults.object(forKey: PowerMonitorDefaultsKey.electricityRatePerKWh) as? Double {
            electricityRatePerKWh = max(0, rate)
        } else {
            electricityRatePerKWh = 0.6
        }

        if let currency = defaults.string(forKey: PowerMonitorDefaultsKey.currencySymbol), !currency.isEmpty {
            currencySymbol = currency
        } else {
            currencySymbol = "¥"
        }
    }

    private func persistSnapshot() {
        let snapshot = accumulator.makeSnapshot(isPaused: isPaused)
        try? bridge.save(snapshot)
    }

    private func reloadSnapshotFromDashboard() {
        if let snapshot = bridge.load(maxAgeSeconds: 3600) {
            accumulator.restore(from: snapshot)
            isPaused = snapshot.isPaused
            if isPaused {
                accumulator.markPausedGap()
            }
        }
        updateStatusButton()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    private func scheduleDelayedPressureRelief(delaySeconds: Double) {
        Task { @MainActor in
            let ns = UInt64(delaySeconds * 1_000_000_000)
            try? await Task.sleep(nanoseconds: ns)
            _ = malloc_zone_pressure_relief(nil, 0)
        }
    }

    private func setupObservers() {
        let distCenter = DistributedNotificationCenter.default()
        let mySender = senderID

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.openDashboard,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == mySender { return }
                Task { @MainActor [weak self] in
                    self?.openDashboard(useInitialForwardedArgs: false)
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.dashboardDidOpen,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isDashboardOpen = true
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.dashboardDidClose,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isDashboardOpen = false
                    self.reloadSnapshotFromDashboard()
                    self.scheduleDelayedPressureRelief(delaySeconds: 1.0)
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.settingsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == mySender { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let oldInterval = self.samplingInterval
                    self.loadSharedSettings()
                    if self.samplingInterval != oldInterval {
                        self.restartSamplingLoop()
                    }
                    self.updateStatusButton()
                    if self.isMenuOpen {
                        self.refreshMenuContents()
                    }
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.historyDidClear,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == mySender { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.accumulator.clear()
                    self.latestSample = nil
                    self.updateStatusButton()
                    if self.isMenuOpen {
                        self.refreshMenuContents()
                    }
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.pauseStateDidChange,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == mySender { return }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let paused = self.defaults.bool(forKey: PowerMonitorDefaultsKey.isPaused)
                    self.isPaused = paused
                    if paused {
                        self.accumulator.markPausedGap()
                    }
                    self.updateStatusButton()
                    if self.isMenuOpen {
                        self.refreshMenuContents()
                    }
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.quitAll,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                if (notification.object as? String) == mySender { return }
                Task { @MainActor [weak self] in
                    self?.persistSnapshot()
                    NSApp.terminate(nil)
                }
            }
        )

        workspaceTokens.append(
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let terminated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      terminated.bundleIdentifier == PowerMonitorAppIdentity.dashboardBundleIdentifier else {
                    return
                }
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.isDashboardOpen {
                        self.isDashboardOpen = false
                        self.reloadSnapshotFromDashboard()
                        self.scheduleDelayedPressureRelief(delaySeconds: 1.0)
                    }
                }
            }
        )
    }
}

// MARK: - Entry Point

let launchOptions = AgentLaunchOptions.parse()

// Single-instance guard: if the resident agent is already running, ask it to open Dashboard and exit.
let myPID = getpid()
let existingAgents = NSRunningApplication.runningApplications(
    withBundleIdentifier: PowerMonitorAppIdentity.agentBundleIdentifier
).filter { $0.processIdentifier != myPID }

if !existingAgents.isEmpty {
    if !launchOptions.backgroundOnly {
        AgentSessionBridge.post(AgentIPCNotification.openDashboard)
    }
    exit(0)
}

autoreleasepool {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    let controller = PowerMonitorAgentController(options: launchOptions)
    app.delegate = controller
    withExtendedLifetime(controller) {
        app.run()
    }
}
