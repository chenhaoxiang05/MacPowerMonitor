import AppKit
import Foundation
import UniformTypeIdentifiers

public enum ExportService {
    public struct ExportPayload: Codable, Sendable {
        public let exportedAt: Date
        public let hardwareProfile: HardwareProfile
        public let sessionStats: SessionStats
        public let samples: [PowerHistoryPoint]

        public init(
            exportedAt: Date = Date(),
            hardwareProfile: HardwareProfile,
            sessionStats: SessionStats,
            samples: [PowerHistoryPoint]
        ) {
            self.exportedAt = exportedAt
            self.hardwareProfile = hardwareProfile
            self.sessionStats = sessionStats
            self.samples = samples
        }
    }

    public static func generateCSV(samples: [PowerHistoryPoint]) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        let header = [
            "timestamp",
            "total_system_w",
            "soc_package_w",
            "cpu_w",
            "gpu_w",
            "ane_w",
            "dram_w",
            "other_soc_w",
            "wall_estimate_w",
            "adapter_loss_w",
            "system_voltage_v",
            "system_current_a",
            "cpu_usage_pct",
            "gpu_usage_pct",
            "gpu_memory_mb",
            "thermal_state",
            "max_temp_c",
            "avg_temp_c",
            "is_desktop_mac",
            "external_connected",
            "is_charging",
            "battery_pct",
            "battery_power_w"
        ].joined(separator: ",")

        var lines: [String] = []
        lines.reserveCapacity(samples.count + 1)
        lines.append(header)

        for point in samples {
            let fields: [String] = [
                csvEscape(formatter.string(from: point.timestamp)),
                formatDecimal(point.totalSystemWatts, digits: 3),
                formatDecimal(point.socPackageWatts, digits: 3),
                formatDecimal(point.cpuWatts, digits: 3),
                formatDecimal(point.gpuWatts, digits: 3),
                formatDecimal(point.aneWatts, digits: 3),
                formatDecimal(point.dramWatts, digits: 3),
                formatDecimal(point.otherSocWatts, digits: 3),
                formatDecimal(point.wallEstimateWatts, digits: 3),
                formatDecimal(point.adapterLossWatts, digits: 3),
                formatDecimal(point.systemVoltageV, digits: 3),
                formatDecimal(point.systemCurrentA, digits: 3),
                formatDecimal(point.cpuUsagePercent, digits: 1),
                formatDecimal(point.gpuUsagePercent, digits: 1),
                formatDecimal(point.gpuMemoryUsedMB, digits: 1),
                csvEscape(point.thermalState.rawValue),
                formatOptionalDecimal(point.maxTemperatureC, digits: 1),
                formatOptionalDecimal(point.averageTemperatureC, digits: 1),
                point.isDesktopMac ? "true" : "false",
                point.externalConnected ? "true" : "false",
                point.isCharging ? "true" : "false",
                formatOptionalDecimal(point.batteryPercent, digits: 1),
                formatOptionalDecimal(point.batteryPowerWatts, digits: 3)
            ]
            lines.append(fields.joined(separator: ","))
        }

        return lines.joined(separator: "\n") + "\n"
    }

    public static func generateCSV(fullSamples: [PowerSample]) -> String {
        generateCSV(samples: fullSamples.map { $0.toHistoryPoint() })
    }

    public static func generateJSON(
        samples: [PowerHistoryPoint],
        hardwareProfile: HardwareProfile,
        sessionStats: SessionStats
    ) throws -> Data {
        let payload = ExportPayload(
            exportedAt: Date(),
            hardwareProfile: hardwareProfile,
            sessionStats: sessionStats,
            samples: samples
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(payload)
    }

    public static func generateJSON(
        fullSamples: [PowerSample],
        hardwareProfile: HardwareProfile,
        sessionStats: SessionStats
    ) throws -> Data {
        try generateJSON(
            samples: fullSamples.map { $0.toHistoryPoint() },
            hardwareProfile: hardwareProfile,
            sessionStats: sessionStats
        )
    }

    @MainActor
    public static func saveCSVWithPanel(samples: [PowerHistoryPoint]) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出功耗记录 (CSV)"
        panel.prompt = "导出"
        panel.nameFieldStringValue = defaultFilename(extension: "csv")
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        let csv = generateCSV(samples: samples)
        try csv.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    @MainActor
    public static func saveJSONWithPanel(
        samples: [PowerHistoryPoint],
        hardwareProfile: HardwareProfile,
        sessionStats: SessionStats
    ) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出功耗记录 (JSON)"
        panel.prompt = "导出"
        panel.nameFieldStringValue = defaultFilename(extension: "json")
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true

        guard panel.runModal() == .OK, let url = panel.url else {
            return nil
        }

        let data = try generateJSON(
            samples: samples,
            hardwareProfile: hardwareProfile,
            sessionStats: sessionStats
        )
        try data.write(to: url, options: .atomic)
        return url
    }

    // MARK: - Private Helpers

    private static func defaultFilename(extension ext: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "MacPowerMonitor-\(formatter.string(from: Date())).\(ext)"
    }

    private static func formatDecimal(_ value: Double, digits: Int) -> String {
        guard value.isFinite else { return "0" }
        return String(format: "%.\(digits)f", value)
    }

    private static func formatOptionalDecimal(_ value: Double?, digits: Int) -> String {
        guard let value, value.isFinite else { return "" }
        return String(format: "%.\(digits)f", value)
    }

    private static func csvEscape(_ raw: String) -> String {
        if raw.contains(",") || raw.contains("\"") || raw.contains("\n") || raw.contains("\r") {
            let escaped = raw.replacingOccurrences(of: "\"", with: "\"\"")
            return "\"\(escaped)\""
        }
        return raw
    }
}
