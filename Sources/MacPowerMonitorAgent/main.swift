import AppKit
import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt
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

// MARK: - POSIX flock Single-Instance Lock (Zero LaunchServices Overhead)

final class AgentInstanceLock {
    private var fd: Int32 = -1

    func acquire() -> Bool {
        let cacheDir = AgentSessionBridge.cacheDirectoryURL
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let lockPath = cacheDir.appendingPathComponent("agent.lock").path
        let descriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            return true
        }
        if flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            close(descriptor)
            return false
        }
        ftruncate(descriptor, 0)
        lseek(descriptor, 0, SEEK_SET)
        let pidLine = "\(getpid())\n"
        pidLine.utf8.withContiguousStorageIfAvailable { buf in
            if let base = buf.baseAddress {
                _ = write(descriptor, base, buf.count)
            }
        }
        self.fd = descriptor
        return true
    }

    deinit {
        if fd >= 0 {
            flock(fd, LOCK_UN)
            close(fd)
        }
    }
}

// MARK: - Pure IOKit Sleep/Wake Monitor (Zero NSWorkspace Overhead)

private final class SystemPowerSleepMonitor: @unchecked Sendable {
    // Standard IOKit IOMessage.h ABI constants (sys_iokit | sub_iokit_common | msg)
    private static let msgCanSystemSleep: UInt32 = 0xE000_0270
    private static let msgSystemWillSleep: UInt32 = 0xE000_0280
    private static let msgSystemWillNotSleep: UInt32 = 0xE000_0290
    private static let msgSystemHasPoweredOn: UInt32 = 0xE000_0300

    private var rootPort: io_connect_t = 0
    private var notifyPort: IONotificationPortRef?
    private var notifier: io_object_t = 0

    private let onWillSleep: @MainActor @Sendable () -> Void
    private let onDidWake: @MainActor @Sendable () -> Void

    init(
        onWillSleep: @escaping @MainActor @Sendable () -> Void,
        onDidWake: @escaping @MainActor @Sendable () -> Void
    ) {
        self.onWillSleep = onWillSleep
        self.onDidWake = onDidWake
    }

    func start() {
        guard rootPort == 0 else { return }
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        var portRef: IONotificationPortRef?
        var notifierObj: io_object_t = 0
        let root = IORegisterForSystemPower(
            selfPtr,
            &portRef,
            { refcon, _, messageType, messageArgument in
                guard let refcon else { return }
                let monitor = Unmanaged<SystemPowerSleepMonitor>.fromOpaque(refcon).takeUnretainedValue()
                monitor.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
            },
            &notifierObj
        )
        guard root != 0, let portRef else {
            return
        }
        self.rootPort = root
        self.notifyPort = portRef
        self.notifier = notifierObj
        IONotificationPortSetDispatchQueue(portRef, DispatchQueue.main)
    }

    func stop() {
        if notifier != 0 {
            IODeregisterForSystemPower(&notifier)
            notifier = 0
        }
        if let portRef = notifyPort {
            IONotificationPortDestroy(portRef)
            notifyPort = nil
        }
        if rootPort != 0 {
            IOServiceClose(rootPort)
            rootPort = 0
        }
    }

    deinit {
        stop()
    }

    private func handlePowerMessage(messageType: UInt32, messageArgument: UnsafeMutableRawPointer?) {
        let notificationID = Int(bitPattern: messageArgument)
        switch messageType {
        case Self.msgCanSystemSleep:
            IOAllowPowerChange(rootPort, notificationID)
        case Self.msgSystemWillSleep:
            let callback = onWillSleep
            MainActor.assumeIsolated {
                callback()
            }
            IOAllowPowerChange(rootPort, notificationID)
        case Self.msgSystemHasPoweredOn, Self.msgSystemWillNotSleep:
            let callback = onDidWake
            MainActor.assumeIsolated {
                callback()
            }
        default:
            break
        }
    }
}

// MARK: - Pure-AppKit Menu Bar Resident Agent (Zero Swift Concurrency / Zero NSWorkspace)

@MainActor
final class PowerMonitorAgentController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let options: AgentLaunchOptions
    private let defaults: UserDefaults
    private let bridge: AgentSessionBridge
    private let launchAtLoginManager: LaunchAtLoginManager
    private let engine: PowerTelemetryEngine
    private let senderID = "agent-\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"

    // Dedicated single serial GCD queue for synchronous `.minimal` sampling (zero Swift Concurrency threads)
    private let telemetryQueue = DispatchQueue(
        label: "io.github.chenhaoxiang05.MacPowerMonitor.telemetry",
        qos: .utility
    )
    private var samplingTimer: DispatchSourceTimer?
    private var timerGeneration: UInt64 = 0
    private var sleepMonitor: SystemPowerSleepMonitor?

    private var accumulator: SessionAccumulator
    private var latestSample: PowerSample?
    private var isPaused: Bool = false
    private var isDashboardOpen: Bool = false
    private var isMenuOpen: Bool = false
    private var isSleeping: Bool = false
    private var hasConsumedInitialForwardedArgs: Bool = false
    private var directDashboardPID: pid_t?
    private var tickCount: Int = 0

    // Settings synced with shared UserDefaults
    private var samplingInterval: SamplingInterval = .oneSecond
    private var menuBarDisplayMode: MenuBarDisplayMode = .iconAndTotalWatts
    private var electricityRatePerKWh: Double = 0.6
    private var currencySymbol: String = "¥"
    private var highPowerAlertEnabled: Bool = true
    private var highPowerThresholdWatts: Double = 65.0

    // Pure AppKit UI (NO SwiftUI / Charts / Metal / CoreSVG)
    private var statusItem: NSStatusItem!
    private var menu: NSMenu!
    private let boltTemplateImage: NSImage
    private let statusFont: NSFont
    private var lastRenderedTitle: String?
    private var lastRenderedShowsIcon: Bool?
    private var lastRenderedAlertLevel: Int = 0 // 0 = normal, 1 = warning, 2 = critical

    // Reusable NSMenuItems updated only while menu is open
    private let systemSummaryItem = NSMenuItem(title: "整机功耗：采样中...", action: nil, keyEquivalent: "")
    private let subsystemSummaryItem = NSMenuItem(title: "CPU -- · GPU -- · ANE -- · DRAM --", action: nil, keyEquivalent: "")
    private let powerSourceSummaryItem = NSMenuItem(title: "供电：检测中...", action: nil, keyEquivalent: "")
    private let sessionSummaryItem = NSMenuItem(title: "会话：-- Wh · 均值 -- · 峰值 --", action: nil, keyEquivalent: "")
    private let pauseToggleItem = NSMenuItem(title: "暂停监测", action: nil, keyEquivalent: "p")
    private let launchAtLoginItem = NSMenuItem(title: "开机后台自启", action: nil, keyEquivalent: "")
    private var intervalMenuItems: [SamplingInterval: NSMenuItem] = [:]
    private var displayModeMenuItems: [MenuBarDisplayMode: NSMenuItem] = [:]

    private var ipcTokens: [NSObjectProtocol] = []

    init(options: AgentLaunchOptions) {
        self.options = options
        self.defaults = PowerMonitorAppIdentity.sharedUserDefaults
        self.bridge = AgentSessionBridge.shared
        self.launchAtLoginManager = LaunchAtLoginManager.shared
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
        accumulator.maxIntegrationGapSeconds = SessionAccumulator.recommendedMaxIntegrationGap(for: samplingInterval)

        if let snapshot = bridge.load(maxAgeSeconds: 3600) {
            accumulator.restore(from: snapshot)
            isPaused = snapshot.isPaused
            if isPaused {
                accumulator.markPausedGap()
            }
        }

        setupStatusItemAndMenu()
        setupObservers()
        setupSleepMonitor()
        startSamplingTimer()

        if !options.backgroundOnly {
            openDashboard(useInitialForwardedArgs: true)
        }

        if let closeAfter = options.closeDashboardAfterSeconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + closeAfter) { [weak self] in
                guard let self else { return }
                AgentSessionBridge.post(AgentIPCNotification.closeDashboard, senderID: self.senderID)
            }
        }

        scheduleDelayedPressureRelief(delaySeconds: 3.0)
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopSamplingTimer()
        sleepMonitor?.stop()
        sleepMonitor = nil
        persistSnapshot()
        let distCenter = DistributedNotificationCenter.default()
        for token in ipcTokens {
            distCenter.removeObserver(token)
        }
        ipcTokens.removeAll()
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
            button.font = statusFont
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

        launchAtLoginItem.target = self
        launchAtLoginItem.action = #selector(handleToggleLaunchAtLogin)
        menu.addItem(launchAtLoginItem)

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
                let alertSuffix: String
                if isPaused {
                    alertSuffix = " (已暂停)"
                } else if highPowerAlertEnabled && sample.totalSystemWatts >= highPowerThresholdWatts {
                    alertSuffix = String(format: " (⚠ 超过 %.0fW)", highPowerThresholdWatts)
                } else {
                    alertSuffix = ""
                }
                systemSummaryItem.title = String(
                    format: "整机功耗：%.1f W · SoC：%.1f W%@",
                    sample.totalSystemWatts,
                    sample.socPackageWatts,
                    alertSuffix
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
            launchAtLoginItem.state = launchAtLoginManager.isEnabled ? .on : .off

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
        var alertLevel = 0
        if isPaused {
            title = menuBarDisplayMode == .iconOnly ? "" : "已暂停"
        } else if let sample = latestSample {
            if highPowerAlertEnabled && sample.totalSystemWatts >= highPowerThresholdWatts {
                alertLevel = sample.totalSystemWatts >= (highPowerThresholdWatts * 1.25) ? 2 : 1
            }
            switch menuBarDisplayMode {
            case .iconAndTotalWatts, .totalWattsOnly:
                title = String(format: "%.1fW", sample.totalSystemWatts)
            case .totalAndSocWatts:
                title = String(format: "%.1fW · %.1fW", sample.totalSystemWatts, sample.socPackageWatts)
            case .iconOnly:
                title = alertLevel > 0 ? "⚠" : ""
            }
        } else {
            title = menuBarDisplayMode == .iconOnly ? "" : "-- W"
        }

        let showsIconChanged = (showsIcon != lastRenderedShowsIcon)
        let titleOrAlertChanged = (title != lastRenderedTitle || alertLevel != lastRenderedAlertLevel)

        if showsIconChanged {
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

        if titleOrAlertChanged || showsIconChanged {
            lastRenderedTitle = title
            lastRenderedAlertLevel = alertLevel
            if showsIcon {
                button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
            }
            if title.isEmpty {
                button.title = ""
            } else if alertLevel == 0 {
                // Plain String assignment uses preconfigured `button.font` with zero NSAttributedString churn.
                button.title = showsIcon ? " \(title)" : title
            } else {
                let alertText = title == "⚠"
                    ? (showsIcon ? " ⚠" : "⚠")
                    : (showsIcon ? " ⚠ \(title)" : "⚠ \(title)")
                let color: NSColor = (alertLevel >= 2) ? .systemRed : .systemOrange
                button.attributedTitle = NSAttributedString(
                    string: alertText,
                    attributes: [
                        .font: statusFont,
                        .foregroundColor: color
                    ]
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
            stopSamplingTimer()
        } else {
            startSamplingTimer()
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
        accumulator.maxIntegrationGapSeconds = SessionAccumulator.recommendedMaxIntegrationGap(for: interval)
        defaults.set(interval.rawValue, forKey: PowerMonitorDefaultsKey.samplingInterval)
        AgentSessionBridge.post(AgentIPCNotification.settingsDidChange, senderID: senderID)
        if !isPaused && !isSleeping {
            startSamplingTimer()
        }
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

    @objc private func handleToggleLaunchAtLogin() {
        let nextEnabled = !launchAtLoginManager.isEnabled
        try? launchAtLoginManager.setEnabled(nextEnabled)
        AgentSessionBridge.post(AgentIPCNotification.settingsDidChange, senderID: senderID)
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    @objc private func handleClearHistory() {
        clearLocalHistory()
        persistSnapshot()
        AgentSessionBridge.post(AgentIPCNotification.historyDidClear, senderID: senderID)
    }

    private func clearLocalHistory() {
        accumulator.clear()
        latestSample = nil
        if samplingTimer != nil { startSamplingTimer() }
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

    // MARK: - Dashboard Launch (Zero NSWorkspace Usage)

    private func isTrackedDirectDashboardAlive() -> Bool {
        guard let pid = directDashboardPID else { return false }
        if kill(pid, 0) == 0 {
            return true
        }
        directDashboardPID = nil
        return false
    }

    private func openDashboard(useInitialForwardedArgs: Bool) {
        if isDashboardOpen {
            if directDashboardPID == nil || isTrackedDirectDashboardAlive() {
                AgentSessionBridge.post(AgentIPCNotification.openDashboard, senderID: senderID)
                return
            }
            isDashboardOpen = false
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
            let helperPath = helperBundleURL.path
            let directExecPath = helperBundleURL
                .appendingPathComponent("Contents/MacOS/MacPowerMonitorDashboard")
                .path

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let launcher = Process()
                launcher.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                var openArgs = ["-a", helperPath]
                if !argsToPass.isEmpty {
                    openArgs.append("--args")
                    openArgs.append(contentsOf: argsToPass)
                }
                launcher.arguments = openArgs
                do {
                    try launcher.run()
                    launcher.waitUntilExit()
                    if launcher.terminationStatus == 0 {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.isDashboardOpen = true
                            }
                        }
                        return
                    }
                } catch {
                    // Fall through to direct executable launch below
                }

                guard FileManager.default.isExecutableFile(atPath: directExecPath) else { return }
                let fallback = Process()
                fallback.executableURL = URL(fileURLWithPath: directExecPath)
                fallback.arguments = argsToPass
                if (try? fallback.run()) != nil {
                    let pid = fallback.processIdentifier
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.directDashboardPID = pid
                            self?.isDashboardOpen = true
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
                directDashboardPID = process.processIdentifier
                isDashboardOpen = true
            }
        }
    }

    // MARK: - Synchronous GCD Sampling Timer (Zero Swift Concurrency Overhead)

    private func startSamplingTimer() {
        stopSamplingTimer()
        guard !isPaused, !isSleeping else { return }

        let timer = DispatchSource.makeTimerSource(queue: telemetryQueue)
        let intervalMs = Int(max(250.0, samplingInterval.seconds * 1000.0))
        timer.schedule(
            deadline: .now() + .milliseconds(120),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(200)
        )

        let engine = self.engine
        let generation = timerGeneration
        timer.setEventHandler { [weak self] in
            autoreleasepool {
                let sample = engine.sampleSync(detail: .minimal)
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, self.timerGeneration == generation else { return }
                        self.handleMinimalSample(sample)
                    }
                }
            }
        }
        samplingTimer = timer
        timer.resume()
    }

    private func stopSamplingTimer() {
        // Cancelling a source does not retract a sample already queued on the main thread.
        timerGeneration &+= 1
        samplingTimer?.cancel()
        samplingTimer = nil
    }

    private func handleMinimalSample(_ sample: PowerSample) {
        guard !isPaused, !isSleeping else { return }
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
                // Zero periodic SSD writes during idle; only return unused malloc pages to macOS.
                _ = malloc_zone_pressure_relief(nil, 0)
            }
        }
    }

    // MARK: - Sleep / Wake Handling

    private func setupSleepMonitor() {
        let monitor = SystemPowerSleepMonitor(
            onWillSleep: { [weak self] in
                guard let self else { return }
                self.isSleeping = true
                self.accumulator.markPausedGap()
                self.stopSamplingTimer()
            },
            onDidWake: { [weak self] in
                guard let self else { return }
                self.isSleeping = false
                self.accumulator.markPausedGap()
                let engine = self.engine
                self.telemetryQueue.async {
                    engine.resetSamplingBaselines()
                }
                if !self.isPaused {
                    self.startSamplingTimer()
                }
            }
        )
        monitor.start()
        sleepMonitor = monitor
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

        if let enabled = defaults.object(forKey: PowerMonitorDefaultsKey.highPowerAlertEnabled) as? Bool {
            highPowerAlertEnabled = enabled
        } else {
            highPowerAlertEnabled = true
        }

        if let threshold = defaults.object(forKey: PowerMonitorDefaultsKey.highPowerThresholdWatts) as? Double {
            highPowerThresholdWatts = min(max(threshold, 5), 500)
        } else {
            highPowerThresholdWatts = 65.0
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
                stopSamplingTimer()
            } else if !isSleeping {
                startSamplingTimer()
            }
        }
        updateStatusButton()
        if isMenuOpen {
            refreshMenuContents()
        }
    }

    private func scheduleDelayedPressureRelief(delaySeconds: Double) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delaySeconds) {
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
                MainActor.assumeIsolated {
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
                MainActor.assumeIsolated {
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
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDashboardOpen = false
                    self.directDashboardPID = nil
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
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let oldInterval = self.samplingInterval
                    self.loadSharedSettings()
                    self.accumulator.maxIntegrationGapSeconds = SessionAccumulator.recommendedMaxIntegrationGap(
                        for: self.samplingInterval
                    )
                    if self.samplingInterval != oldInterval && !self.isPaused && !self.isSleeping {
                        self.startSamplingTimer()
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
                MainActor.assumeIsolated {
                    self?.clearLocalHistory()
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
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let paused = self.defaults.bool(forKey: PowerMonitorDefaultsKey.isPaused)
                    self.isPaused = paused
                    if paused {
                        self.accumulator.markPausedGap()
                        self.stopSamplingTimer()
                    } else if !self.isSleeping {
                        self.startSamplingTimer()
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
                MainActor.assumeIsolated {
                    self?.persistSnapshot()
                    NSApp.terminate(nil)
                }
            }
        )
    }
}

// MARK: - Entry Point

let launchOptions = AgentLaunchOptions.parse()
let instanceLock = AgentInstanceLock()

// Single-instance guard via POSIX flock (zero LaunchServices / NSRunningApplication overhead).
if !instanceLock.acquire() {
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
    withExtendedLifetime((instanceLock, controller)) {
        app.run()
    }
}
