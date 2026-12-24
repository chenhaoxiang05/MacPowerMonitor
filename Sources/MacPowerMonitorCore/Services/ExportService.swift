import AppKit
import Foundation
import UniformTypeIdentifiers

public enum ExportService {
    public struct ExportPayload: Codable, Sendable {
        public let exportedAt: Date
        public let hardwareProfile: HardwareProfile
        public let sessionStats: SessionStats
        public let samples: [PowerSample]

        public init(
            exportedAt: Date = Date(),
            hardwareProfile: HardwareProfile,
            sessionStats: SessionStats,
            samples: [PowerSample]
        ) {
            self.exportedAt = exportedAt
            self.hardwareProfile = hardwareProfile
            self.sessionStats = sessionStats
            self.samples = samples
        }
    }

    public static func generateCSV(samples: [PowerSample]) -> String {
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
            "gpu_renderer_pct",
            "gpu_tiler_pct",
            "gpu_memory_mb",
            "thermal_state",
            "peak_temp_c",
            "avg_soc_temp_c",
            "is_desktop_mac",
            "external_connected",
            "is_charging",
            "battery_pct",
            "top_process",
            "top_process_w"
        ].joined(separator: ",")

        var lines: [String] = []
        lines.reserveCapacity(samples.count + 1)
        lines.append(header)

        for sample in samples {
            let topProcess = sample.topProcesses.first
            let fields: [String] = [
                csvEscape(formatter.string(from: sample.timestamp)),
                formatDecimal(sample.totalSystemWatts, digits: 3),
                formatDecimal(sample.socPackageWatts, digits: 3),
                formatDecimal(sample.cpuWatts, digits: 3),
                formatDecimal(sample.gpuWatts, digits: 3),
                formatDecimal(sample.aneWatts, digits: 3),
                formatDecimal(sample.dramWatts, digits: 3),
                formatDecimal(sample.otherSocWatts, digits: 3),
                formatOptionalDecimal(sample.wallEstimateWatts, digits: 3),
                formatOptionalDecimal(sample.adapterLossWatts, digits: 3),
                formatOptionalDecimal(sample.systemVoltageV, digits: 3),
                formatOptionalDecimal(sample.systemCurrentA, digits: 3),
                formatDecimal(sample.cpuUsagePercent, digits: 1),
                formatDecimal(sample.gpuUsagePercent, digits: 1),
                formatDecimal(sample.gpuRendererPercent, digits: 1),
                formatDecimal(sample.gpuTilerPercent, digits: 1),
                formatDecimal(sample.gpuMemoryUsedMB, digits: 1),
                csvEscape(sample.thermalState.rawValue),
                formatOptionalDecimal(sample.peakTemperatureCelsius, digits: 1),
                formatOptionalDecimal(sample.averageSocTemperatureCelsius, digits: 1),
                sample.powerSource.isDesktopMac ? "true" : "false",
                sample.powerSource.externalConnected ? "true" : "false",
                sample.powerSource.isCharging ? "true" : "false",
                formatOptionalDecimal(sample.powerSource.batteryPercent, digits: 1),
                csvEscape(topProcess?.name ?? ""),
                formatOptionalDecimal(topProcess?.estimatedWatts, digits: 3)
            ]
            lines.append(fields.joined(separator: ","))
        }

        return lines.joined(separator: "\n") + "\n"
    }

    public static func generateJSON(
        samples: [PowerSample],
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

    @MainActor
    public static func saveCSVWithPanel(samples: [PowerSample]) throws -> URL? {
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
        samples: [PowerSample],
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
