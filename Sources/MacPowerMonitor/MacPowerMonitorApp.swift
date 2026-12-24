import AppKit
import MacPowerMonitorCore
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var onLaunch: (@MainActor () -> Void)?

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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.setActivationPolicy(.regular)
        if !flag {
            NotificationCenter.default.post(name: .macPowerMonitorOpenMainWindow, object: nil)
        }
        NSApp.activate(ignoringOtherApps: true)
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

private struct CaptureConfiguration: Sendable {
    let outputDirectory: URL
    let delaySeconds: Double
    let appearanceName: String?
}

@MainActor
final class WindowLifecycleCoordinator: ObservableObject {
    weak var mainWindow: NSWindow?
    private nonisolated(unsafe) var tokens: [NSObjectProtocol] = []
    private weak var boundStore: PowerMonitorStore?
    private var lockVisibleForCapture = false

    func attach(window: NSWindow, store: PowerMonitorStore, lockVisibleForCapture: Bool) {
        if mainWindow === window && boundStore === store {
            return
        }
        detach()
        self.mainWindow = window
        self.boundStore = store
        self.lockVisibleForCapture = lockVisibleForCapture

        let center = NotificationCenter.default

        tokens.append(
            center.addObserver(
                forName: NSWindow.didChangeOcclusionStateNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMainWindowVisibility()
                }
            }
        )

        tokens.append(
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

        tokens.append(
            center.addObserver(
                forName: NSWindow.didDeminiaturizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMainWindowVisibility()
                }
            }
        )

        tokens.append(
            center.addObserver(
                forName: NSWindow.willCloseNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.mainWindow = nil
                    self.boundStore?.setMainWindowVisible(false)
                    if !self.lockVisibleForCapture {
                        // Drop to lightweight menu-bar resident agent mode so macOS releases
                        // Dock/window backing buffers while keeping MenuBarExtra active.
                        NSApp.setActivationPolicy(.accessory)
                    }
                }
            }
        )

        tokens.append(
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

        tokens.append(
            center.addObserver(
                forName: NSApplication.didUnhideNotification,
                object: NSApp,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.syncMainWindowVisibility()
                }
            }
        )

        syncMainWindowVisibility()
    }

    func syncMainWindowVisibility() {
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

    func detach() {
        let center = NotificationCenter.default
        for token in tokens {
            center.removeObserver(token)
        }
        tokens.removeAll()
        mainWindow = nil
    }

    deinit {
        let center = NotificationCenter.default
        for token in tokens {
            center.removeObserver(token)
        }
    }
}

private struct MainWindowAccessor: NSViewRepresentable {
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
struct MacPowerMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store: PowerMonitorStore
    private let captureConfig: CaptureConfiguration?
    private let closeWindowAfterSeconds: Double?

    init() {
        let initialTab = Self.resolveInitialTab()
        let initialInterval = Self.resolveInitialInterval()
        let captureConfig = Self.resolveCaptureConfiguration()
        let closeAfter = Self.resolveCloseWindowAfterSeconds()
        self.captureConfig = captureConfig
        self.closeWindowAfterSeconds = closeAfter

        let engine = PowerTelemetryEngine()
        let store = PowerMonitorStore(
            provider: engine,
            maxHistoryCount: 1800,
            initialTab: captureConfig != nil ? .overview : initialTab
        )
        if let initialInterval {
            store.samplingInterval = initialInterval
        }
        _store = StateObject(wrappedValue: store)
    }

    var body: some Scene {
        WindowGroup("MacPowerMonitor", id: "main") {
            MainWindowHostView(
                store: store,
                appDelegate: appDelegate,
                captureConfig: captureConfig,
                closeWindowAfterSeconds: closeWindowAfterSeconds
            )
            .frame(minWidth: 860, minHeight: 580)
        }
        .defaultSize(width: 1080, height: 720)
        .windowResizability(.contentMinSize)
        .commands {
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

        MenuBarExtra {
            MenuBarPopoverHostView(store: store)
        } label: {
            MenuBarStatusLabel(model: store.menuBarModel)
        }
        .menuBarExtraStyle(.window)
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

    private static func resolveCloseWindowAfterSeconds() -> Double? {
        guard let rawValue = argumentValue(named: "--close-window-after"),
              let seconds = Double(rawValue),
              seconds >= 0.5 else {
            return nil
        }
        return seconds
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

private struct MainWindowHostView: View {
    @ObservedObject var store: PowerMonitorStore
    let appDelegate: AppDelegate
    let captureConfig: CaptureConfiguration?
    let closeWindowAfterSeconds: Double?

    @Environment(\.openWindow) private var openWindow
    @StateObject private var windowCoordinator = WindowLifecycleCoordinator()
    @State private var didStartCapture = false
    @State private var didScheduleAutoClose = false

    var body: some View {
        MainDashboardView(store: store)
            .background(
                MainWindowAccessor { window in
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

                if let captureConfig, !didStartCapture {
                    didStartCapture = true
                    Task { @MainActor in
                        await Self.runTabCapture(store: store, config: captureConfig)
                    }
                }

                if let closeAfter = closeWindowAfterSeconds, !didScheduleAutoClose {
                    didScheduleAutoClose = true
                    Task { @MainActor in
                        let delayNs = UInt64(closeAfter * 1_000_000_000)
                        try? await Task.sleep(nanoseconds: delayNs)
                        if let window = windowCoordinator.mainWindow
                            ?? NSApp.windows.first(where: { $0.canBecomeMain && $0.isVisible }) {
                            window.close()
                        } else {
                            store.setMainWindowVisible(false)
                            NSApp.setActivationPolicy(.accessory)
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPowerMonitorOpenMainWindow)) { _ in
                NSApp.setActivationPolicy(.regular)
                if let existing = windowCoordinator.mainWindow
                    ?? NSApp.windows.first(where: { $0.canBecomeMain }) {
                    existing.deminiaturize(nil)
                    existing.makeKeyAndOrderFront(nil)
                } else {
                    openWindow(id: "main")
                }
                store.setMainWindowVisible(true)
                NSApp.activate(ignoringOtherApps: true)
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

        // Capture MenuBarPopoverView at its real 320pt popover width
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

private struct MenuBarPopoverHostView: View {
    @ObservedObject var store: PowerMonitorStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MenuBarPopoverView(store: store)
            .onAppear {
                if !store.isRunning {
                    store.start()
                }
                store.setPopoverVisible(true)
            }
            .onDisappear {
                store.setPopoverVisible(false)
            }
            .onReceive(NotificationCenter.default.publisher(for: .macPowerMonitorOpenMainWindow)) { _ in
                NSApp.setActivationPolicy(.regular)
                if let existing = NSApp.windows.first(where: { $0.canBecomeMain }) {
                    existing.deminiaturize(nil)
                    existing.makeKeyAndOrderFront(nil)
                } else {
                    openWindow(id: "main")
                }
                store.setMainWindowVisible(true)
                NSApp.activate(ignoringOtherApps: true)
            }
    }
}

/// Observes ONLY `MenuBarStatusModel` so pure-background sampling updates the status bar
/// without observing or invalidating `PowerMonitorStore` or any dashboard views.
private struct MenuBarStatusLabel: View {
    @ObservedObject var model: MenuBarStatusModel

    var body: some View {
        HStack(spacing: 3) {
            if model.showsIcon {
                Image(systemName: "bolt.fill")
            }
            if !model.title.isEmpty {
                Text(model.title)
                    .monospacedDigit()
            }
        }
    }
}
