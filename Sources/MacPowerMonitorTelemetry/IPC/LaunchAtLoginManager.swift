import Foundation

/// Opt-in LaunchAgent manager for background menu-bar auto-start at macOS login.
/// Strictly disabled by default; creates no plist until explicitly enabled by the user.
public struct LaunchAtLoginManager: Sendable {
    public static let label = PowerMonitorAppIdentity.agentBundleIdentifier
    public static let defaultExecutablePath = "/Applications/MacPowerMonitor.app/Contents/MacOS/MacPowerMonitor"

    public let launchAgentsDirectory: URL
    public let appExecutablePath: String

    public var plistURL: URL {
        launchAgentsDirectory.appendingPathComponent("\(Self.label).plist", isDirectory: false)
    }

    public static var shared: LaunchAtLoginManager {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let executable: String
        let bundlePath = Bundle.main.bundlePath
        if bundlePath == "/Applications/MacPowerMonitor.app",
           let execPath = Bundle.main.executablePath {
            executable = execPath
        } else {
            executable = defaultExecutablePath
        }
        return LaunchAtLoginManager(launchAgentsDirectory: dir, appExecutablePath: executable)
    }

    public init(
        launchAgentsDirectory: URL? = nil,
        appExecutablePath: String? = nil
    ) {
        self.launchAgentsDirectory = launchAgentsDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        self.appExecutablePath = appExecutablePath ?? Self.defaultExecutablePath
    }

    public var isEnabled: Bool {
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let runAtLoad = plist["RunAtLoad"] as? Bool else {
            return false
        }
        return runAtLoad
    }

    public func enable() throws {
        try FileManager.default.createDirectory(
            at: launchAgentsDirectory,
            withIntermediateDirectories: true
        )
        let plist: [String: Any] = [
            "Label": Self.label,
            "ProgramArguments": [appExecutablePath, "--background"],
            "RunAtLoad": true,
            "KeepAlive": false,
            "ProcessType": "Background"
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(to: plistURL, options: .atomic)
    }

    public func disable() throws {
        if FileManager.default.fileExists(atPath: plistURL.path) {
            try FileManager.default.removeItem(at: plistURL)
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        if enabled {
            try enable()
        } else {
            try disable()
        }
    }
}
