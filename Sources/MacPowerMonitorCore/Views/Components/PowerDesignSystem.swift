import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Color Palette & Theme Tokens

public enum PowerPalette {
    public static let systemTotal: Color = .blue
    public static let socPackage: Color = .indigo
    public static let cpu: Color = .orange
    public static let gpu: Color = .purple
    public static let ane: Color = .pink
    public static let dram: Color = .teal
    public static let otherSystem: Color = Color.secondary.opacity(0.38)

    public static let cardBackground: Color = Color(nsColor: .controlBackgroundColor)
    public static let windowBackground: Color = Color(nsColor: .windowBackgroundColor)
    public static let subtleFill: Color = Color.primary.opacity(0.045)
    public static let hairlineBorder: Color = Color.primary.opacity(0.08)

    public static func thermalColor(for state: ThermalStateLevel) -> Color {
        switch state {
        case .nominal: return .green
        case .fair: return .orange
        case .serious: return Color(red: 0.92, green: 0.34, blue: 0.14)
        case .critical: return .red
        }
    }

    public static func temperatureColor(for celsius: Double) -> Color {
        switch celsius {
        case ..<45: return .teal
        case 45..<62: return .green
        case 62..<78: return .orange
        default: return .red
        }
    }

    public static func batteryColor(percent: Double?, isCharging: Bool) -> Color {
        if isCharging { return .green }
        guard let percent else { return .green }
        if percent <= 15 { return .red }
        if percent <= 30 { return .orange }
        return .green
    }
}

// MARK: - Formatting Helpers

public enum PowerFormatting {
    public static func wattsValue(_ watts: Double, forceOneDecimal: Bool = false) -> String {
        let clamped = watts.isFinite ? max(0, watts) : 0
        if forceOneDecimal {
            return String(format: "%.1f", clamped)
        }
        if clamped >= 100 {
            return String(format: "%.0f", clamped)
        } else if clamped >= 10 {
            return String(format: "%.1f", clamped)
        } else {
            return String(format: "%.2f", clamped)
        }
    }

    public static func watts(_ watts: Double, decimals: Int? = nil, adaptiveMilliwatts: Bool = false) -> String {
        let clamped = watts.isFinite ? max(0, watts) : 0
        if adaptiveMilliwatts && clamped > 0 && clamped < 0.1 {
            return String(format: "%.0f mW", clamped * 1000.0)
        }
        if let decimals {
            return String(format: "%.\(decimals)f W", clamped)
        }
        if clamped >= 10 {
            return String(format: "%.1f W", clamped)
        }
        return String(format: "%.2f W", clamped)
    }

    public static func optionalWatts(_ watts: Double?, decimals: Int? = nil) -> String {
        guard let watts, watts.isFinite else { return "--" }
        return self.watts(watts, decimals: decimals)
    }

    public static func voltage(_ volts: Double?) -> String {
        guard let volts, volts.isFinite else { return "--" }
        return String(format: "%.2f V", volts)
    }

    public static func current(_ amps: Double?) -> String {
        guard let amps, amps.isFinite else { return "--" }
        return String(format: "%.2f A", amps)
    }

    public static func temperature(_ celsius: Double?) -> String {
        guard let celsius, celsius.isFinite else { return "--" }
        return String(format: "%.1f °C", celsius)
    }

    public static func percent(_ value: Double, decimals: Int = 1) -> String {
        let clamped = value.isFinite ? max(0, value) : 0
        return String(format: "%.\(decimals)f%%", clamped)
    }

    public static func sharePercent(part: Double, total: Double) -> String {
        guard total > 0.0001, part.isFinite, total.isFinite else { return "0%" }
        let ratio = min(max((part / total) * 100.0, 0), 100)
        if ratio > 0 && ratio < 1 {
            return String(format: "%.1f%%", ratio)
        }
        return String(format: "%.0f%%", ratio)
    }

    public static func energyWh(_ wh: Double) -> String {
        let clamped = wh.isFinite ? max(0, wh) : 0
        if clamped >= 100 {
            return String(format: "%.1f Wh", clamped)
        } else if clamped >= 10 {
            return String(format: "%.2f Wh", clamped)
        }
        return String(format: "%.3f Wh", clamped)
    }

    public static func energyKWh(_ kwh: Double) -> String {
        let clamped = kwh.isFinite ? max(0, kwh) : 0
        if clamped >= 10 {
            return String(format: "%.2f kWh", clamped)
        } else if clamped >= 1 {
            return String(format: "%.3f kWh", clamped)
        }
        return String(format: "%.4f kWh", clamped)
    }

    public static func cost(_ amount: Double, currencySymbol: String) -> String {
        let clamped = amount.isFinite ? max(0, amount) : 0
        if clamped > 0 && clamped < 0.01 {
            return "\(currencySymbol)\(String(format: "%.4f", clamped))"
        }
        return "\(currencySymbol)\(String(format: "%.2f", clamped))"
    }

    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return String(format: "%02d:%02d:%02d", hours, minutes, secs)
    }

    public static func timeRemaining(minutes: Int?) -> String {
        guard let minutes, minutes > 0 else { return "计算中" }
        let hours = minutes / 60
        let rem = minutes % 60
        if hours > 0 {
            return "\(hours) 小时 \(rem) 分钟"
        }
        return "\(rem) 分钟"
    }

    public static func memoryMB(_ mb: Double) -> String {
        let clamped = mb.isFinite ? max(0, mb) : 0
        if clamped >= 1024 {
            return String(format: "%.2f GB", clamped / 1024.0)
        }
        return String(format: "%.0f MB", clamped)
    }

    public static func memoryGB(_ gb: Double) -> String {
        let clamped = gb.isFinite ? max(0, gb) : 0
        if abs(clamped - clamped.rounded()) < 0.05 {
            return String(format: "%.0f GB", clamped.rounded())
        }
        return String(format: "%.1f GB", clamped)
    }

    public static func wakeups(_ value: Double) -> String {
        let clamped = value.isFinite ? max(0, value) : 0
        if clamped >= 1000 {
            return String(format: "%.1fk", clamped / 1000.0)
        }
        return String(format: "%.0f", clamped)
    }

    public static func bytesPerSecond(_ bps: Double) -> String {
        let clamped = bps.isFinite ? max(0, bps) : 0
        if clamped >= 1_048_576 {
            return String(format: "%.1f MB/s", clamped / 1_048_576.0)
        } else if clamped >= 1024 {
            return String(format: "%.0f KB/s", clamped / 1024.0)
        }
        return String(format: "%.0f B/s", clamped)
    }

    public static func rpm(_ rpm: Double) -> String {
        let clamped = rpm.isFinite ? max(0, rpm) : 0
        return "\(Int(clamped.rounded())) RPM"
    }

    public static func clockTime(_ date: Date) -> String {
        clockFormatter.string(from: date)
    }

    public static func clusterDisplayName(_ rawKey: String) -> String {
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower == "efficiency" || lower == "ecpu" || lower == "e-core" || lower == "eacc0" {
            return "能效核 (E-Core)"
        }
        if lower == "performance + super" || lower == "super + performance" || lower == "pacc0" {
            return "性能核 + 超大核"
        }
        if lower == "performance" || lower == "pcpu" || lower == "p-core" {
            return "性能核 (P-Core)"
        }
        if lower == "super" || lower == "scpu" || lower == "s-core" {
            return "超大核 (S-Core)"
        }
        if lower.contains("perf") && lower.contains("super") {
            return "性能核 + 超大核"
        }
        if lower.contains("scpu") || lower.contains("super") {
            return "超大核 (\(trimmed))"
        }
        if lower.contains("pcpu") || lower.contains("perf") || lower.contains("pacc") {
            return "性能核 (\(trimmed))"
        }
        if lower.contains("ecpu") || lower.contains("eff") || lower.contains("eacc") {
            return "能效核 (\(trimmed))"
        }
        return trimmed
    }

    public static func clusterSortRank(_ rawKey: String) -> Int {
        let lower = rawKey.lowercased()
        if lower.contains("super") || lower.contains("scpu") {
            return lower.contains("perf") ? 1 : 0
        }
        if lower.contains("perf") || lower.contains("pcpu") || lower.contains("pacc") {
            return 1
        }
        if lower.contains("eff") || lower.contains("ecpu") || lower.contains("eacc") {
            return 2
        }
        return 3
    }

    private static let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

// MARK: - Reusable Surface & Card Components

struct PowerCard<Content: View>: View {
    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let fillHeight: Bool
    @ViewBuilder private let content: () -> Content

    init(
        padding: CGFloat = 16,
        cornerRadius: CGFloat = 13,
        fillHeight: Bool = false,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.fillHeight = fillHeight
        self.content = content
    }

    var body: some View {
        content()
            .padding(padding)
            .frame(
                maxWidth: .infinity,
                maxHeight: fillHeight ? .infinity : nil,
                alignment: .topLeading
            )
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(PowerPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(PowerPalette.hairlineBorder, lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.035), radius: 5, x: 0, y: 1.5)
    }
}

struct SectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let systemImage: String
    let tint: Color
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        tint: Color = .blue,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.tint = tint
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(tint.opacity(0.14))
                    .frame(width: 26, height: 26)
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(tint)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            trailing()
        }
    }
}

extension SectionHeader where Trailing == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        systemImage: String,
        tint: Color = .blue
    ) {
        self.init(title: title, subtitle: subtitle, systemImage: systemImage, tint: tint) {
            EmptyView()
        }
    }
}

struct StatusBadge: View {
    let text: String
    let tint: Color
    let systemImage: String?
    let showDot: Bool

    init(
        _ text: String,
        tint: Color,
        systemImage: String? = nil,
        showDot: Bool = false
    ) {
        self.text = text
        self.tint = tint
        self.systemImage = systemImage
        self.showDot = showDot
    }

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
            } else if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
            }
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            Capsule(style: .continuous)
                .fill(tint.opacity(0.12))
        )
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(tint.opacity(0.22), lineWidth: 0.75)
        )
        .fixedSize()
    }
}

struct LinearMetricBar: View {
    let fraction: Double
    let tint: Color
    var height: CGFloat = 6

    private var clamped: Double {
        guard fraction.isFinite else { return 0 }
        return min(max(fraction, 0), 1)
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                Capsule(style: .continuous)
                    .fill(tint)
                    .frame(width: max(clamped > 0 ? height : 0, proxy.size.width * clamped))
                    .animation(.easeOut(duration: 0.25), value: clamped)
            }
        }
        .frame(height: height)
    }
}

struct PowerBreakdownSegment: Identifiable {
    let id: String
    let label: String
    let watts: Double
    let color: Color
}

struct SegmentedPowerBar: View {
    let segments: [PowerBreakdownSegment]
    let totalWatts: Double
    var height: CGFloat = 12

    private var visibleSegments: [PowerBreakdownSegment] {
        segments.filter { $0.watts > 0.001 }
    }

    private var denominator: Double {
        let sum = visibleSegments.reduce(0.0) { $0 + $1.watts }
        return max(totalWatts, sum, 0.001)
    }

    var body: some View {
        GeometryReader { proxy in
            let gap: CGFloat = 2
            let count = visibleSegments.count
            let totalGap = CGFloat(max(0, count - 1)) * gap
            let usableWidth = max(0, proxy.size.width - totalGap)
            let visibleSum = visibleSegments.reduce(0.0) { $0 + $1.watts }

            if visibleSegments.isEmpty || usableWidth <= 0 {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.08))
            } else {
                let filledTotalWidth = usableWidth * min(1.0, visibleSum / denominator)
                let minSegmentWidth: CGFloat = min(4.0, filledTotalWidth / CGFloat(count))
                let distributableWidth = max(0, filledTotalWidth - minSegmentWidth * CGFloat(count))

                HStack(spacing: gap) {
                    ForEach(visibleSegments) { segment in
                        let proportion = visibleSum > 0 ? (segment.watts / visibleSum) : (1.0 / Double(count))
                        let width = minSegmentWidth + distributableWidth * proportion
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(segment.color)
                            .frame(width: width)
                            .animation(.easeOut(duration: 0.25), value: segment.watts)
                            .help("\(segment.label)：\(PowerFormatting.watts(segment.watts)) (\(PowerFormatting.sharePercent(part: segment.watts, total: denominator)))")
                    }
                }
                .clipShape(Capsule(style: .continuous))
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(0.06))
                )
            }
        }
        .frame(height: height)
    }
}

struct WarmupPlaceholderView: View {
    let title: String
    let subtitle: String
    var height: CGFloat = 210

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(PowerPalette.systemTotal.opacity(0.8))
                .symbolEffect(.pulse, options: .repeating)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            Text(subtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }
}

// MARK: - Cached Native macOS App Icon Loader

@MainActor
public final class AppIconCache {
    public static let shared = AppIconCache()

    public let maxEntries: Int = 64

    private var cache: [String: NSImage] = [:]
    private var insertionOrder: [String] = []
    private var cachedDefaultExecutableIcon: NSImage?
    private nonisolated(unsafe) var observerTokens: [NSObjectProtocol] = []

    private init() {
        let center = NotificationCenter.default
        observerTokens.append(
            center.addObserver(
                forName: .macPowerMonitorDidEnterBackground,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    AppIconCache.shared.clear()
                }
            }
        )
        observerTokens.append(
            center.addObserver(
                forName: NSApplication.didHideNotification,
                object: nil,
                queue: .main
            ) { _ in
                Task { @MainActor in
                    AppIconCache.shared.clear()
                }
            }
        )
    }

    deinit {
        let center = NotificationCenter.default
        for token in observerTokens {
            center.removeObserver(token)
        }
    }

    private var defaultExecutableIcon: NSImage {
        if let cachedDefaultExecutableIcon {
            return cachedDefaultExecutableIcon
        }
        let icon = NSWorkspace.shared.icon(for: .unixExecutable)
        cachedDefaultExecutableIcon = icon
        return icon
    }

    public var count: Int {
        cache.count
    }

    public func clear() {
        cache.removeAll(keepingCapacity: false)
        insertionOrder.removeAll(keepingCapacity: false)
        cachedDefaultExecutableIcon = nil
    }

    public func icon(for path: String?) -> NSImage {
        guard let path, !path.isEmpty else {
            return defaultExecutableIcon
        }
        if let cached = cache[path] {
            return cached
        }
        let icon: NSImage
        if FileManager.default.fileExists(atPath: path) {
            icon = NSWorkspace.shared.icon(forFile: path)
        } else {
            icon = defaultExecutableIcon
        }
        while cache.count >= maxEntries, !insertionOrder.isEmpty {
            let oldest = insertionOrder.removeFirst()
            cache.removeValue(forKey: oldest)
        }
        cache[path] = icon
        insertionOrder.append(path)
        return icon
    }
}

struct AppIconView: View {
    let iconPath: String?
    var size: CGFloat = 20

    var body: some View {
        Image(nsImage: AppIconCache.shared.icon(for: iconPath))
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}
