import Charts
import SwiftUI

private enum PowerChartSeries: String, CaseIterable, Identifiable {
    case total
    case cpu
    case gpu
    case ane
    case dram

    var id: String { rawValue }

    var label: String {
        switch self {
        case .total: return "整机"
        case .cpu: return "CPU"
        case .gpu: return "GPU"
        case .ane: return "ANE"
        case .dram: return "DRAM"
        }
    }

    var color: Color {
        switch self {
        case .total: return PowerPalette.systemTotal
        case .cpu: return PowerPalette.cpu
        case .gpu: return PowerPalette.gpu
        case .ane: return PowerPalette.ane
        case .dram: return PowerPalette.dram
        }
    }

    func value(in point: PowerHistoryPoint) -> Double {
        switch self {
        case .total: return max(0, point.totalSystemWatts)
        case .cpu: return max(0, point.cpuWatts)
        case .gpu: return max(0, point.gpuWatts)
        case .ane: return max(0, point.aneWatts)
        case .dram: return max(0, point.dramWatts)
        }
    }
}

@MainActor
struct OverviewView: View {
    @ObservedObject var store: PowerMonitorStore

    @State private var visibleSeries: Set<PowerChartSeries> = Set(PowerChartSeries.allCases)
    @State private var hoveredPointID: Date?

    private var currentSample: PowerSample? {
        store.currentSample
    }

    private var windowPoints: [PowerHistoryPoint] {
        store.samples(in: store.chartTimeWindow)
    }

    private var inspectedPoint: PowerHistoryPoint? {
        if let hoveredPointID,
           let match = windowPoints.first(where: { $0.id == hoveredPointID }) {
            return match
        }
        return currentSample?.toHistoryPoint() ?? windowPoints.last
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                heroKPIRow
                powerHistoryChartCard
                subsystemBreakdownCard
                lowerSplitSection
            }
            .padding(20)
        }
    }

    // MARK: - Row 1: Hero KPI Cards

    private var heroKPIRow: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 188), spacing: 12)],
            spacing: 12
        ) {
            totalPowerKPICard
            socPowerKPICard
            powerSourceKPICard
            thermalKPICard
        }
    }

    private var totalPowerKPICard: some View {
        PowerCard(padding: 14, fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PowerPalette.systemTotal)
                    Text("整机功耗")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if store.isHighPowerAlertActive {
                        StatusBadge("预警", tint: .red)
                    } else {
                        StatusBadge("实时", tint: PowerPalette.systemTotal, showDot: true)
                    }
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(currentSample.map { PowerFormatting.wattsValue($0.totalSystemWatts, forceOneDecimal: true) } ?? "--")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(store.isHighPowerAlertActive ? .red : .primary)
                    Text("W")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("峰值 \(PowerFormatting.watts(store.sessionStats.peakSystemWatts, decimals: 1)) · 均值 \(PowerFormatting.watts(store.sessionStats.avgSystemWatts, decimals: 1))")
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)

                    if let wall = currentSample?.wallEstimateWatts ?? currentSample?.powerSource.wallEstimateWatts, wall > 0 {
                        Text("墙插估算 \(PowerFormatting.watts(wall, decimals: 1))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else if let v = currentSample?.systemVoltageV ?? currentSample?.powerSource.systemVoltageInV,
                              let a = currentSample?.systemCurrentA ?? currentSample?.powerSource.systemCurrentInA {
                        Text("\(PowerFormatting.voltage(v)) · \(PowerFormatting.current(a))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else {
                        Text("会话累计 \(PowerFormatting.energyWh(store.sessionStats.totalEnergyWh))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private var socPowerKPICard: some View {
        let socWatts = currentSample?.socPackageWatts ?? 0
        let totalWatts = currentSample?.totalSystemWatts ?? 0
        let share = totalWatts > 0.01 ? min(max(socWatts / totalWatts, 0), 1) : 0

        return PowerCard(padding: 14, fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(PowerPalette.socPackage)
                    Text("SoC 芯片功耗")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Text(currentSample == nil ? "--" : "占 \(PowerFormatting.sharePercent(part: socWatts, total: totalWatts))")
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(PowerPalette.socPackage)
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Text(currentSample.map { PowerFormatting.wattsValue($0.socPackageWatts, forceOneDecimal: $0.socPackageWatts >= 10) } ?? "--")
                        .font(.system(size: 28, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                    Text("W")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 5) {
                    LinearMetricBar(fraction: share, tint: PowerPalette.socPackage, height: 5)

                    if let sample = currentSample {
                        Text("CPU \(PowerFormatting.watts(sample.cpuWatts)) · GPU \(PowerFormatting.watts(sample.gpuWatts))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    } else {
                        Text("等待 IOReport 通道采样…")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    private var powerSourceKPICard: some View {
        let source = currentSample?.powerSource ?? PowerSourceInfo()
        let isDesktop = source.isDesktopMac
        let accent: Color = isDesktop
            ? .green
            : PowerPalette.batteryColor(percent: source.batteryPercent, isCharging: source.isCharging)

        return PowerCard(padding: 14, fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: isDesktop ? "powerplug.fill" : (source.isCharging ? "battery.100percent.bolt" : "battery.75percent"))
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(accent)
                    Text("电源与供电")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    StatusBadge(
                        isDesktop ? "交流" : (source.externalConnected ? "外接" : "电池"),
                        tint: accent
                    )
                }

                if isDesktop {
                    if let powerIn = source.systemPowerInWatts ?? source.systemLoadWatts, powerIn > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 4) {
                            Text(PowerFormatting.wattsValue(powerIn, forceOneDecimal: true))
                                .font(.system(size: 28, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            Text("W 输入")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        Text("交流供电")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .lineLimit(1)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.statusSummary)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let v = source.systemVoltageInV ?? currentSample?.systemVoltageV,
                           let a = source.systemCurrentInA ?? currentSample?.systemCurrentA {
                            Text("直流 \(PowerFormatting.voltage(v)) · \(PowerFormatting.current(a))")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else {
                            Text(source.externalConnected ? "外接电源已连接" : "电源状态监测中")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(source.batteryPercent.map { String(format: "%.0f", $0) } ?? "--")
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("%")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(source.statusSummary)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let mins = source.timeRemainingMinutes, mins > 0 {
                            Text("预计剩余 \(PowerFormatting.timeRemaining(minutes: mins))")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else if let bw = source.batteryPowerWatts {
                            Text("电池功率 \(PowerFormatting.watts(abs(bw), decimals: 1))")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else {
                            Text("健康度 \(source.healthPercent.map { PowerFormatting.percent($0, decimals: 0) } ?? "--")")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    private var thermalKPICard: some View {
        let thermalState = currentSample?.thermalState ?? .nominal
        let thermalTint = PowerPalette.thermalColor(for: thermalState)
        let avgTemp = currentSample?.averageSocTemperatureCelsius
        let peakTemp = currentSample?.peakTemperatureCelsius
        let activeFan = currentSample?.fans.first

        return PowerCard(padding: 14, fillHeight: true) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "thermometer.medium")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(thermalTint)
                    Text("温度与散热")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    StatusBadge(thermalState.localizedTitle, tint: thermalTint)
                }

                if let temp = avgTemp ?? peakTemp {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text(String(format: "%.1f", temp))
                            .font(.system(size: 28, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("°C")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Text(thermalState.localizedTitle)
                        .font(.system(size: 24, weight: .bold, design: .rounded))
                        .foregroundStyle(thermalTint)
                }

                VStack(alignment: .leading, spacing: 3) {
                    if let peakTemp {
                        Text("最高温度 \(PowerFormatting.temperature(peakTemp))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text("系统热压力：\(thermalState.localizedTitle)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if let fan = activeFan, fan.currentRPM >= 50 {
                        Text("风扇 \(PowerFormatting.rpm(fan.currentRPM))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    } else {
                        Text("风扇：静音待机 / 无主动读数")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: - Row 2: Real-Time Power History Chart (Swift Charts)

    private var powerHistoryChartCard: some View {
        PowerCard {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(
                    title: "实时功耗曲线",
                    subtitle: chartSubtitle,
                    systemImage: "chart.xyaxis.line",
                    tint: PowerPalette.systemTotal
                ) {
                    Picker("时间窗口", selection: $store.chartTimeWindow) {
                        ForEach(ChartTimeWindow.allCases) { window in
                            Text(window.label).tag(window)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 288)
                }

                // Series toggle chips with live / hovered exact values
                HStack(spacing: 6) {
                    ForEach(PowerChartSeries.allCases) { series in
                        seriesLegendButton(series)
                    }
                    Spacer(minLength: 4)
                    if let inspected = inspectedPoint, hoveredPointID != nil {
                        Text("时间 \(PowerFormatting.clockTime(inspected.timestamp))")
                            .font(.system(size: 11, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Capsule().fill(PowerPalette.subtleFill))
                    }
                }

                if windowPoints.count < 2 {
                    WarmupPlaceholderView(
                        title: "正在采集实时功耗曲线…",
                        subtitle: currentSample == nil
                            ? "正在初始化硬件传感器，约 1 秒后呈现曲线"
                            : "已获取首条样本（整机 \(PowerFormatting.watts(currentSample?.totalSystemWatts ?? 0, decimals: 1))），即将绘制趋势",
                        height: 215
                    )
                } else {
                    powerChartView
                        .frame(height: 215)
                }
            }
        }
    }

    private var chartSubtitle: String {
        if hoveredPointID != nil, let inspected = inspectedPoint {
            return "悬停查看 \(PowerFormatting.clockTime(inspected.timestamp)) 瞬时功耗快照"
        }
        return "最近 \(store.chartTimeWindow.label) 功耗变化（悬停曲线查看精确读数，点击图例切换曲线）"
    }

    private func seriesLegendButton(_ series: PowerChartSeries) -> some View {
        let isEnabled = visibleSeries.contains(series)
        let reading = inspectedPoint.map { series.value(in: $0) }

        return Button {
            if isEnabled {
                if visibleSeries.count > 1 {
                    visibleSeries.remove(series)
                }
            } else {
                visibleSeries.insert(series)
            }
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(isEnabled ? series.color : Color.secondary.opacity(0.35))
                    .frame(width: 7, height: 7)
                Text(series.label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(isEnabled ? .primary : .secondary)
                if let reading {
                    Text(PowerFormatting.watts(reading))
                        .font(.system(size: 11))
                        .monospacedDigit()
                        .foregroundStyle(isEnabled ? .secondary : .tertiary)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                Capsule(style: .continuous)
                    .fill(isEnabled ? series.color.opacity(0.11) : PowerPalette.subtleFill)
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(isEnabled ? series.color.opacity(0.28) : Color.clear, lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }

    private var chartMaxY: Double {
        var peak: Double = 5.0
        for point in windowPoints {
            for series in visibleSeries {
                peak = max(peak, series.value(in: point))
            }
        }
        let headroom = max(peak * 1.18, peak + 2.0)
        return ceil(headroom / 5.0) * 5.0
    }

    private var shouldShowThresholdRule: Bool {
        store.highPowerAlertEnabled
            && store.highPowerThresholdWatts > 0
            && store.highPowerThresholdWatts <= chartMaxY * 1.35
    }

    private var chartYUpperBound: Double {
        if shouldShowThresholdRule {
            return max(chartMaxY, store.highPowerThresholdWatts * 1.08)
        }
        return chartMaxY
    }

    private var hoveredPoint: PowerHistoryPoint? {
        guard let hoveredPointID else { return nil }
        return windowPoints.first { $0.id == hoveredPointID }
    }

    private var powerChartView: some View {
        let points = windowPoints
        let yMax = chartYUpperBound

        return Chart {
            if visibleSeries.contains(.total) {
                ForEach(points) { point in
                    AreaMark(
                        x: .value("时间", point.timestamp),
                        yStart: .value("基准", 0),
                        yEnd: .value("整机功耗", max(0, point.totalSystemWatts)),
                        series: .value("系列", "整机")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                PowerPalette.systemTotal.opacity(0.22),
                                PowerPalette.systemTotal.opacity(0.01)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value("时间", point.timestamp),
                        y: .value("功耗", max(0, point.totalSystemWatts)),
                        series: .value("系列", "整机")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(PowerPalette.systemTotal)
                    .lineStyle(StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
                }
            }

            ForEach([PowerChartSeries.cpu, .gpu, .ane, .dram]) { series in
                if visibleSeries.contains(series) {
                    ForEach(points) { point in
                        LineMark(
                            x: .value("时间", point.timestamp),
                            y: .value("功耗", series.value(in: point)),
                            series: .value("系列", series.label)
                        )
                        .interpolationMethod(.monotone)
                        .foregroundStyle(series.color)
                        .lineStyle(StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    }
                }
            }

            if shouldShowThresholdRule {
                RuleMark(y: .value("高功耗预警", store.highPowerThresholdWatts))
                    .foregroundStyle(Color.red.opacity(0.45))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [5, 4]))
                    .annotation(position: .top, alignment: .trailing) {
                        Text("预警 \(Int(store.highPowerThresholdWatts)) W")
                            .font(.system(size: 10, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.red.opacity(0.85))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.red.opacity(0.1)))
                    }
            }

            if let hovered = hoveredPoint {
                RuleMark(x: .value("选中时间", hovered.timestamp))
                    .foregroundStyle(Color.primary.opacity(0.25))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

                ForEach(PowerChartSeries.allCases) { series in
                    if visibleSeries.contains(series) {
                        PointMark(
                            x: .value("选中时间", hovered.timestamp),
                            y: .value("选中功耗", series.value(in: hovered))
                        )
                        .foregroundStyle(series.color)
                        .symbolSize(series == .total ? 44 : 28)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .chartYScale(domain: 0...yMax)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 5)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                    .foregroundStyle(Color.primary.opacity(0.08))
                AxisValueLabel {
                    if let watts = value.as(Double.self) {
                        Text(watts >= 10 || watts == 0 ? "\(Int(watts.rounded())) W" : String(format: "%.1f W", watts))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(preset: .aligned, values: .automatic(desiredCount: 5)) { value in
                AxisGridLine()
                    .foregroundStyle(Color.primary.opacity(0.05))
                AxisValueLabel(collisionResolution: .greedy) {
                    if let date = value.as(Date.self) {
                        Text(PowerFormatting.clockTime(date))
                            .font(.system(size: 10))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                }
            }
        }
        .padding(.trailing, 6)
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle()
                    .fill(.clear)
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let plotFrame = proxy.plotFrame else {
                                hoveredPointID = nil
                                return
                            }
                            let frame = geometry[plotFrame]
                            let relativeX = location.x - frame.origin.x
                            guard relativeX >= 0, relativeX <= frame.width,
                                  let date: Date = proxy.value(atX: relativeX) else {
                                hoveredPointID = nil
                                return
                            }
                            hoveredPointID = nearestPoint(to: date, in: points)?.id
                        case .ended:
                            hoveredPointID = nil
                        }
                    }
            }
        }
    }

    private func nearestPoint(to date: Date, in points: [PowerHistoryPoint]) -> PowerHistoryPoint? {
        guard !points.isEmpty else { return nil }
        return points.min { lhs, rhs in
            abs(lhs.timestamp.timeIntervalSince(date)) < abs(rhs.timestamp.timeIntervalSince(date))
        }
    }

    // MARK: - Row 3: Subsystem Power Breakdown

    private var subsystemBreakdownCard: some View {
        let sample = currentSample
        let total = max(sample?.totalSystemWatts ?? 0, 0)
        let cpu = max(sample?.cpuWatts ?? 0, 0)
        let gpu = max(sample?.gpuWatts ?? 0, 0)
        let ane = max(sample?.aneWatts ?? 0, 0)
        let dram = max(sample?.dramWatts ?? 0, 0)
        let otherSoc = max(sample?.otherSocWatts ?? 0, 0)
        let otherSystem = max(sample?.unattributedSystemWatts ?? 0, 0)

        var segments: [PowerBreakdownSegment] = [
            PowerBreakdownSegment(id: "cpu", label: "CPU", watts: cpu, color: PowerPalette.cpu),
            PowerBreakdownSegment(id: "gpu", label: "GPU", watts: gpu, color: PowerPalette.gpu),
            PowerBreakdownSegment(id: "ane", label: "ANE", watts: ane, color: PowerPalette.ane),
            PowerBreakdownSegment(id: "dram", label: "DRAM", watts: dram, color: PowerPalette.dram)
        ]
        if otherSoc > 0.02 {
            segments.append(
                PowerBreakdownSegment(id: "otherSoc", label: "其他 SoC", watts: otherSoc, color: PowerPalette.socPackage.opacity(0.72))
            )
        }
        segments.append(
            PowerBreakdownSegment(id: "systemOther", label: "系统外围", watts: otherSystem, color: PowerPalette.otherSystem)
        )

        let displayTotal = max(total, segments.reduce(0) { $0 + $1.watts })

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "子系统功耗分布",
                    subtitle: "按实时硬件遥测拆解各模块能耗占比",
                    systemImage: "square.stack.3d.up.fill",
                    tint: PowerPalette.cpu
                ) {
                    if let sample {
                        Text("SoC \(PowerFormatting.watts(sample.socPackageWatts)) / 整机 \(PowerFormatting.watts(sample.totalSystemWatts, decimals: 1))")
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                SegmentedPowerBar(segments: segments, totalWatts: displayTotal, height: 13)

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 118), spacing: 9)],
                    spacing: 9
                ) {
                    ForEach(segments) { segment in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(segment.color)
                                    .frame(width: 7.5, height: 7.5)
                                Text(segment.label)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                Spacer(minLength: 2)
                                Text(PowerFormatting.sharePercent(part: segment.watts, total: displayTotal))
                                    .font(.system(size: 11, weight: .semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }

                            Text(PowerFormatting.watts(segment.watts))
                                .font(.system(size: 15, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(PowerPalette.subtleFill)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Row 4: CPU & GPU Utilization + Top 5 Processes

    private var lowerSplitSection: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 340), spacing: 14)],
            alignment: .leading,
            spacing: 14
        ) {
            computeAndClustersCard
            topProcessesPreviewCard
        }
    }

    private var computeAndClustersCard: some View {
        let sample = currentSample
        let cpuPct = sample?.cpuUsagePercent ?? 0
        let gpuPct = sample?.gpuUsagePercent ?? 0
        let sortedClusters = (sample?.cpuClusterWatts ?? [:]).sorted { lhs, rhs in
            let r1 = PowerFormatting.clusterSortRank(lhs.key)
            let r2 = PowerFormatting.clusterSortRank(rhs.key)
            if r1 != r2 { return r1 < r2 }
            return lhs.key < rhs.key
        }
        let maxClusterWatts = max(sortedClusters.map(\.value).max() ?? 1.0, 0.5)

        return PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "CPU 与 GPU 实时负载",
                    subtitle: store.hardwareProfile.coreTopologySummary,
                    systemImage: "gauge.with.dots.needle.67percent",
                    tint: PowerPalette.gpu
                )

                // CPU Utilization
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("CPU 总体利用率", systemImage: "cpu")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(PowerFormatting.percent(cpuPct))
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(PowerPalette.cpu)
                    }
                    LinearMetricBar(fraction: cpuPct / 100.0, tint: PowerPalette.cpu, height: 7)
                }

                // GPU Utilization + sub-metrics
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label("GPU 图形利用率", systemImage: "sparkles.rectangle.stack")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(PowerFormatting.percent(gpuPct))
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(PowerPalette.gpu)
                    }
                    LinearMetricBar(fraction: gpuPct / 100.0, tint: PowerPalette.gpu, height: 7)

                    if let sample {
                        HStack(spacing: 12) {
                            compactSubMetric("渲染器", value: PowerFormatting.percent(sample.gpuRendererPercent, decimals: 0))
                            compactSubMetric("分块器", value: PowerFormatting.percent(sample.gpuTilerPercent, decimals: 0))
                            compactSubMetric("显存占用", value: PowerFormatting.memoryMB(sample.gpuMemoryUsedMB))
                        }
                        .padding(.top, 2)
                    }
                }

                Divider()

                // Core Clusters Breakdown
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("核心簇实时功耗")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !store.hardwareProfile.coreTiers.isEmpty {
                            HStack(spacing: 6) {
                                ForEach(store.hardwareProfile.coreTiers) { tier in
                                    Text("\(tier.count) \(tier.localizedName)")
                                        .font(.system(size: 10, weight: .medium))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(PowerPalette.subtleFill))
                                }
                            }
                        }
                    }

                    if sortedClusters.isEmpty {
                        Text("当前硬件未单独暴露分簇功耗通道，以总 CPU 功耗汇总显示")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        VStack(spacing: 7) {
                            ForEach(sortedClusters, id: \.key) { key, watts in
                                HStack(spacing: 10) {
                                    Text(PowerFormatting.clusterDisplayName(key))
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(.primary)
                                        .frame(width: 112, alignment: .leading)
                                        .lineLimit(1)
                                    LinearMetricBar(
                                        fraction: min(max(watts / maxClusterWatts, 0), 1),
                                        tint: clusterTint(for: key),
                                        height: 6
                                    )
                                    Text(PowerFormatting.watts(watts))
                                        .font(.system(size: 11, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(.primary)
                                        .frame(width: 62, alignment: .trailing)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func compactSubMetric(_ label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    private func clusterTint(for key: String) -> Color {
        let upper = key.uppercased()
        if upper.contains("SCPU") || upper.contains("SUPER") { return .red.opacity(0.85) }
        if upper.contains("PCPU") || upper.contains("PERF") { return PowerPalette.cpu }
        if upper.contains("ECPU") || upper.contains("EFF") { return .teal }
        return PowerPalette.cpu
    }

    private var topProcessesPreviewCard: some View {
        let processes = Array((currentSample?.topProcesses ?? []).prefix(5))
        let maxImpact = max(processes.map(\.energyImpact).max() ?? 1.0, 1.0)

        return PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(
                    title: "高耗能应用 Top 5",
                    subtitle: "按实时能耗影响排序",
                    systemImage: "flame.fill",
                    tint: .orange
                ) {
                    Button {
                        store.selectedTab = .processes
                    } label: {
                        HStack(spacing: 3) {
                            Text("查看全部")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.link)
                }

                if processes.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "app.dashed")
                            .font(.system(size: 22))
                            .foregroundStyle(.tertiary)
                        Text("正在统计进程能耗…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                } else {
                    VStack(spacing: 8) {
                        ForEach(processes) { proc in
                            HStack(spacing: 10) {
                                AppIconView(iconPath: proc.iconPath, size: 22)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(proc.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .lineLimit(1)
                                        Text("PID \(proc.pid)")
                                            .font(.system(size: 10))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }

                                    LinearMetricBar(
                                        fraction: min(max(proc.energyImpact / maxImpact, 0), 1),
                                        tint: PowerPalette.cpu.opacity(0.85),
                                        height: 4
                                    )
                                }

                                Spacer(minLength: 4)

                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(PowerFormatting.watts(proc.estimatedWatts, adaptiveMilliwatts: true))
                                        .font(.system(size: 12, weight: .semibold))
                                        .monospacedDigit()
                                        .foregroundStyle(.primary)
                                    Text("CPU \(PowerFormatting.percent(proc.cpuPercent))")
                                        .font(.system(size: 10))
                                        .monospacedDigit()
                                        .foregroundStyle(.secondary)
                                }
                                .frame(minWidth: 68, alignment: .trailing)
                            }
                            .padding(.vertical, 3)

                            if proc.id != processes.last?.id {
                                Divider().opacity(0.5)
                            }
                        }
                    }
                }
            }
        }
    }
}
