import AppKit
import Foundation
import MacPowerMonitorTelemetry
import UniformTypeIdentifiers

public extension ExportService {
    @MainActor
    static func saveCSVWithPanel(samples: [PowerHistoryPoint]) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出功耗记录 (CSV)"
        panel.prompt = "导出"
        panel.nameFieldStringValue = defaultExportFilename(extension: "csv")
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
    static func saveJSONWithPanel(
        samples: [PowerHistoryPoint],
        hardwareProfile: HardwareProfile,
        sessionStats: SessionStats
    ) throws -> URL? {
        let panel = NSSavePanel()
        panel.title = "导出功耗记录 (JSON)"
        panel.prompt = "导出"
        panel.nameFieldStringValue = defaultExportFilename(extension: "json")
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
}
