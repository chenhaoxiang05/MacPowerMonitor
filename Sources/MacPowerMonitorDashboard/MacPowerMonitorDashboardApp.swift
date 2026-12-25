import AppKit
import MacPowerMonitorCore
import SwiftUI

private struct CaptureConfiguration: Sendable {
    let outputDirectory: URL
    let delaySeconds: Double
    let appearanceName: String?
}

@MainActor
final class DashboardAppDelegate: NSObject, NSApplicationDelegate {
    var onLaunch: (@MainActor () -> Void)?
    var onTerminate: (@MainActor () -> Void)?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        onLaunch?()
        Task { @MainActor in
            NSApp.activate(ignoringOtherApps: true)
            for window in NSApp.windows where window.canBecomeMain {
                window.makeKeyAndOrderFront(nil)
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@MainActor
final class DashboardWindowCoordinator: ObservableObject {
    weak var mainWindow: NSWindow?
    private nonisolated(unsafe) var windowTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var ipcTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceTokens: [NSObjectProtocol] = []
    private weak var boundStore: PowerMonitorStore?
    private var lockVisibleForCapture = false
    private var didFlushForExit = false
    private var isQuittingAll = false

    func attach(
        window: NSWindow,
        store: PowerMonitorStore,
        lockVisibleForCapture: Bool
    ) {
        if mainWindow === window && boundStore === store {
            return
        }
        detachWindowObservers()
        self.mainWindow = window
        self.boundStore = store
        self.lockVisibleForCapture = lockVisibleForCapture

        let center = NotificationCenter.default

        windowTokens.append(
            center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncVisibility()
                }
            }
        )

        windowTokens.append(
            center.addObserver(
                forName: NSWindow.didMiniaturizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.lockVisibleForCapture else { return }
                    self.boundStore?.setMainWindowVisible(false)
                }
            }
        )

        windowTokens.append(
            center.addObserver(
                forName: NSWindow.didDeminiaturizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncVisibility()
                }
            }
        )

        windowTokens.append(
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.mainWindow = nil
                    guard !self.lockVisibleForCapture else { return }
                    self.flushAndTerminateDashboard()
                }
            }
        )

        windowTokens.append(
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, !self.lockVisibleForCapture else { return }
                    self.boundStore?.setMainWindowVisible(false)
                }
            }
        )

        windowTokens.append(
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncVisibility()
                }
            }
        )

        if ipcTokens.isEmpty && !lockVisibleForCapture {
            setupIPCObservers()
        }
        if workspaceTokens.isEmpty && !lockVisibleForCapture {
            setupWorkspaceSleepObservers()
        }

        syncVisibility()
    }

    func flushForTerminationIfNeeded() {
        guard !didFlushForExit, !lockVisibleForCapture else { return }
        didFlushForExit = true
        boundStore?.stop()
        boundStore?.saveSessionSnapshot()
        if !isQuittingAll {
            AgentSessionBridge.post(AgentIPCNotification.dashboardDidClose)
        }
    }

    func flushAndTerminateDashboard() {
        flushForTerminationIfNeeded()
        NSApp.terminate(nil)
    }

    func quitAllProcesses() {
        isQuittingAll = true
        flushForTerminationIfNeeded()
        AgentSessionBridge.post(AgentIPCNotification.quitAll)
        NSApp.terminate(nil)
    }

    private func setupIPCObservers() {
        let distCenter = DistributedNotificationCenter.default()

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.openDashboard,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if let window = self.mainWindow ?? NSApp.windows.first(where: { $0.canBecomeMain }) {
                        window.deminiaturize(nil)
                        window.makeKeyAndOrderFront(nil)
                    }
                    NSApp.activate(ignoringOtherApps: true)
                    self.syncVisibility()
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.closeDashboard,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.flushAndTerminateDashboard()
                }
            }
        )

        ipcTokens.append(
            distCenter.addObserver(
                forName: AgentIPCNotification.quitAll,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isQuittingAll = true
                    self.flushForTerminationIfNeeded()
                    NSApp.terminate(nil)
                }
            }
        )
    }

    private func setupWorkspaceSleepObservers() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        workspaceTokens.append(
            wsCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.boundStore?.handleSystemWillSleep()
                }
            }
        )
        workspaceTokens.append(
            wsCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.boundStore?.handleSystemDidWake()
                }
            }
        )
    }

    private func syncVisibility() {
        if lockVisibleForCapture {
            boundStore?.setMainWindowVisible(true)
            return
        }
        guard let window = mainWindow else {
            boundStore?.setMainWindowVisible(false)
            return
        }
        let visible = window.isVisible
            && !window.isMiniaturized
            && !NSApp.isHidden
            && window.occlusionState.contains(.visible)
        boundStore?.setMainWindowVisible(visible)
    }

    private func detachWindowObservers() {
        let center = NotificationCenter.default
        for token in windowTokens {
            center.removeObserver(token)
        }
        windowTokens.removeAll()
        mainWindow = nil
    }

    deinit {
        let center = NotificationCenter.default
        for token in windowTokens {
            center.removeObserver(token)
        }
        let distCenter = DistributedNotificationCenter.default()
        for token in ipcTokens {
            distCenter.removeObserver(token)
        }
        let wsCenter = NSWorkspace.shared.notificationCenter
        for token in workspaceTokens {
            wsCenter.removeObserver(token)
        }
    }
}

private struct DashboardWindowAccessor: NSViewRepresentable {
    let onWindowAvailable: @MainActor (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        Task { @MainActor in
            if let window = view.window {
                onWindowAvailable(window)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let window = nsView.window {
            Task { @MainActor in
                onWindowAvailable(window)
            }
        }
    }
}

@main
struct MacPowerMonitorDashboardApp: App {
    @NSApplicationDelegateAdaptor(DashboardAppDelegate.self) private var appDelegate
    @StateObject private var store: PowerMonitorStore
    @StateObject private var windowCoordinator = DashboardWindowCoordinator()
    private let captureConfig: CaptureConfiguration?

    init() {
        let initialTab = Self.resolveInitialTab()
        let initialInterval = Self.resolveInitialInterval()
        let captureConfig = Self.resolveCaptureConfiguration()
        self.captureConfig = captureConfig

        let engine = PowerTelemetryEngine()
        let isStandaloneCapture = captureConfig != nil
        let store = PowerMonitorStore(
            provider: engine,
            maxHistoryCount: 1800,
            userDefaults: PowerMonitorAppIdentity.sharedUserDefaults,
            initialTab: isStandaloneCapture ? .overview : initialTab,
            sessionBridge: isStandaloneCapture ? nil : .shared,
            enableCrossProcessSync: !isStandaloneCapture
        )
        if !isStandaloneCapture {
            _ = store.restoreSessionSnapshot(maxAgeSeconds: 3600)
        }
        if let initialInterval {
            store.samplingInterval = initialInterval
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some Scene {
        WindowGroup("MacPowerMonitor", id: "main") {
            DashboardWindowHostView(
                store: store,
                appDelegate: appDelegate,
                windowCoordinator: windowCoordinator,
                captureConfig: captureConfig
            )
            .frame(minWidth: 860, minHeight: 580)
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("关闭主面板（保留菜单栏监测）") {
                    windowCoordinator.flushAndTerminateDashboard()
                }
                .keyboardShortcut("w", modifiers: [.command])

                Divider()

                Button("完全退出 MacPowerMonitor") {
                    windowCoordinator.quitAllProcesses()
                }
                .keyboardShortcut("q", modifiers: [.command])
            }

            CommandMenu("监控") {
                Button(store.isPaused ? "恢复采样" : "暂停采样") {
                    store.togglePause()
                }
                .keyboardShortcut("p", modifiers: [.command])

                Button("清空历史记录") {
                    store.clearHistory()
                }
                .keyboardShortcut("k", modifiers: [.command])

                Divider()

                Button("导出 CSV...") {
                    store.exportCSV()
                }
                .keyboardShortcut("e", modifiers: [.command])

                Button("导出 JSON...") {
                    store.exportJSON()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])

                Divider()

                ForEach(Array(NavigationTab.allCases.enumerated()), id: \.element.id) { index, tab in
                    Button(tab.title) {
                        store.selectedTab = tab
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: [.command])
                }
            }
        }
    }

    private static func argumentValue(named flag: String) -> String? {
        let args = CommandLine.arguments
        let prefix = "\(flag)="
        for index in args.indices {
            let arg = args[index]
            if arg == flag, index + 1 < args.count {
                return args[index + 1]
            } else if arg.hasPrefix(prefix) {
                return String(arg.dropFirst(prefix.count))
            }
        }
        return nil
    }

    private static func resolveInitialTab() -> NavigationTab {
        if let value = argumentValue(named: "--tab"),
           let tab = NavigationTab(cliArgument: value) {
            return tab
        }
        if let envTab = ProcessInfo.processInfo.environment["MACPOWER_INITIAL_TAB"],
           let tab = NavigationTab(cliArgument: envTab) {
            return tab
        }
        return .overview
    }

    private static func resolveInitialInterval() -> SamplingInterval? {
        guard let rawValue = argumentValue(named: "--interval"),
              let seconds = Double(rawValue) else {
            return nil
        }
        return SamplingInterval(rawValue: seconds)
    }

    private static func resolveCaptureConfiguration() -> CaptureConfiguration? {
        guard let rawDir = argumentValue(named: "--capture-tabs"), !rawDir.isEmpty else {
            return nil
        }
        let delay: Double
        if let rawDelay = argumentValue(named: "--capture-delay"),
           let parsed = Double(rawDelay),
           parsed >= 0.5 {
            delay = parsed
        } else {
            delay = 5.0
        }
        let appearance = argumentValue(named: "--appearance")
        return CaptureConfiguration(
            outputDirectory: URL(fileURLWithPath: rawDir, isDirectory: true),
            delaySeconds: delay,
            appearanceName: appearance
        )
    }
}

private struct DashboardWindowHostView: View {
    @ObservedObject var store: PowerMonitorStore
    let appDelegate: DashboardAppDelegate
    @ObservedObject var windowCoordinator: DashboardWindowCoordinator
    let captureConfig: CaptureConfiguration?

    @State private var didStartCapture = false
    @State private var didNotifyOpen = false

    var body: some View {
        MainDashboardView(store: store)
            .background(
                DashboardWindowAccessor { window in
                    windowCoordinator.attach(
                        window: window,
                        store: store,
                        lockVisibleForCapture: captureConfig != nil
                    )
                }
            )
            .onAppear {
                appDelegate.onLaunch = {
                    if !store.isRunning {
                        store.start()
                    }
                }
                appDelegate.onTerminate = {
                    windowCoordinator.flushForTerminationIfNeeded()
                }
                if !store.isRunning {
                    store.start()
                }
                if let appearanceName = captureConfig?.appearanceName?.lowercased() {
                    switch appearanceName {
                    case "dark":
                        NSApp.appearance = NSAppearance(named: .darkAqua)
                    case "light":
                        NSApp.appearance = NSAppearance(named: .aqua)
                    default:
                        break
                    }
                }
                store.setMainWindowVisible(true)
                NSApp.activate(ignoringOtherApps: true)

                if captureConfig == nil && !didNotifyOpen {
                    didNotifyOpen = true
                    AgentSessionBridge.post(AgentIPCNotification.dashboardDidOpen)
                }

                if let captureConfig, !didStartCapture {
                    didStartCapture = true
                    Task { @MainActor in
                        await Self.runTabCapture(store: store, config: captureConfig)
                    }
                }
            }
    }

    @MainActor
    private static func runTabCapture(store: PowerMonitorStore, config: CaptureConfiguration) async {
        do {
            try FileManager.default.createDirectory(
                at: config.outputDirectory,
                withIntermediateDirectories: true
            )
        } catch {
            fputs("Capture error creating directory: \(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
            return
        }

        let initialDelayNs = UInt64(config.delaySeconds * 1_000_000_000)
        try? await Task.sleep(nanoseconds: initialDelayNs)

        var extraWaited = 0
        while store.history.count < 3 && extraWaited < 12 {
            try? await Task.sleep(nanoseconds: 500_000_000)
            extraWaited += 1
        }

        guard let mainWindow = NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible })
            ?? NSApp.windows.first(where: { $0.canBecomeMain }) else {
            fputs("Capture error: main window not found\n", stderr)
            NSApp.terminate(nil)
            return
        }

        mainWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        for tab in NavigationTab.allCases {
            store.selectedTab = tab
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let rootView = mainWindow.contentView?.superview ?? mainWindow.contentView else {
                continue
            }
            let outputURL = config.outputDirectory.appendingPathComponent("tab_\(tab.rawValue).png")
            do {
                try captureView(rootView, in: mainWindow, to: outputURL)
                print("Captured: \(outputURL.path)")
            } catch {
                fputs("Capture error for tab \(tab.rawValue): \(error.localizedDescription)\n", stderr)
            }
        }

        let popoverRoot = MenuBarPopoverView(store: store)
            .background(Color(nsColor: .windowBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            )
        let hostingView = NSHostingView(rootView: popoverRoot)
        hostingView.frame = NSRect(x: 0, y: 0, width: 320, height: 500)
        hostingView.layoutSubtreeIfNeeded()
        let fitted = hostingView.fittingSize
        let popoverSize = NSSize(
            width: max(320, ceil(fitted.width)),
            height: max(240, min(720, ceil(fitted.height)))
        )

        let popoverWindow = NSWindow(
            contentRect: NSRect(origin: .zero, size: popoverSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        popoverWindow.isOpaque = false
        popoverWindow.backgroundColor = .clear
        popoverWindow.hasShadow = false
        popoverWindow.contentView = hostingView
        hostingView.frame = NSRect(origin: .zero, size: popoverSize)
        popoverWindow.center()
        popoverWindow.orderFrontRegardless()

        try? await Task.sleep(nanoseconds: 500_000_000)
        hostingView.layoutSubtreeIfNeeded()
        let updatedFit = hostingView.fittingSize
        if abs(updatedFit.height - popoverSize.height) > 2, updatedFit.height >= 240, updatedFit.height <= 720 {
            let adjusted = NSSize(width: popoverSize.width, height: ceil(updatedFit.height))
            popoverWindow.setContentSize(adjusted)
            hostingView.frame = NSRect(origin: .zero, size: adjusted)
            try? await Task.sleep(nanoseconds: 250_000_000)
        }

        let popoverURL = config.outputDirectory.appendingPathComponent("menubar_popover.png")
        do {
            try captureView(hostingView, in: popoverWindow, to: popoverURL)
            print("Captured: \(popoverURL.path)")
        } catch {
            fputs("Capture error for menubar popover: \(error.localizedDescription)\n", stderr)
        }
        popoverWindow.close()

        NSApp.terminate(nil)
    }

    @MainActor
    private static func captureView(_ view: NSView, in window: NSWindow, to url: URL) throws {
        view.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        view.displayIfNeeded()

        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else {
            throw NSError(
                domain: "MacPowerMonitorCapture",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Invalid view bounds \(bounds)"]
            )
        }
        guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw NSError(
                domain: "MacPowerMonitorCapture",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Failed to allocate bitmapImageRep"]
            )
        }
        rep.size = bounds.size
        view.cacheDisplay(in: bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            throw NSError(
                domain: "MacPowerMonitorCapture",
                code: 3,
                userInfo: [NSLocalizedDescriptionKey: "Failed to encode PNG data"]
            )
        }
        try pngData.write(to: url, options: .atomic)
    }
}
