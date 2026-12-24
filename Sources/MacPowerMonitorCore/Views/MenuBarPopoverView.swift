import AppKit
import Charts
import SwiftUI

@MainActor
public struct MenuBarPopoverView: View {
    @ObservedObject private var store: PowerMonitorStore

    public init(store: PowerMonitorStore) {
        self.store = store
    }

    private var currentSample: PowerSample? {
        store.currentSample
    }

    private var recentPoints: [PowerHistoryPoint] {
        store.samples(in: .oneMinute)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            heroPowerRow

            if let alert = store.highPowerAlertMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                    Text(alert)
                        .font(.system(size: 11, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.red.opacity(0.11))
                )
            }

            sparklineSection
            subsystemPillsRow
            topAppsSection
            Divider()
            footerActions
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            store.setPopoverVisible(true)
        }
        .onDisappear {
            store.setPopoverVisible(false)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(PowerPalette.systemTotal)
                    .frame(width: 20, height: 20)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.white)
            }

            Text("MacPowerMonitor")
                .font(.system(size: 12.5, weight: .semibold))
                .lineLimit(1)

            Spacer()

            StatusBadge(
                store.isPaused ? "已暂停" : "实时",
                tint: store.isPaused ? .orange : .green,
                showDot: true
            )

            Button {
                store.togglePause()
            } label: {
                Image(systemName: store.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 10.5, weight: .semibold))
                    .frame(width: 22, height: 22)
                    .background(Circle().fill(PowerPalette.subtleFill))
            }
            .buttonStyle(.plain)
            .help(store.isPaused ? "恢复实时采样" : "暂停实时采样")
        }
    }

    // MARK: - Hero Wattage

    private var heroPowerRow: some View {
        HStack(alignment: .bottom, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("整机功耗")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(currentSample.map { PowerFormatting.wattsValue($0.totalSystemWatts, forceOneDecimal: true) } ?? "--")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(store.isHighPowerAlertActive ? .red : PowerPalette.systemTotal)
                    Text("W")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 4) {
                VStack(alignment: .trailing, spacing: 1) {
                    Text("SoC 芯片")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(currentSample.map { PowerFormatting.watts($0.socPackageWatts) } ?? "-- W")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(PowerPalette.socPackage)
                }

                if let sample = currentSample {
                    Text(powerSourceCompactLabel(sample.powerSource))
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(PowerPalette.hairlineBorder, lineWidth: 1)
        )
    }

    // MARK: - Mini 60s Sparkline

    private var sparklineSection: some View {
        let points = recentPoints
        let maxW = max(points.map(\.totalSystemWatts).max() ?? 10.0, 5.0) * 1.15

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("近 60 秒趋势")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !points.isEmpty {
                    let peak = points.map(\.totalSystemWatts).max() ?? 0
                    let avg = points.reduce(0.0) { $0 + $1.totalSystemWatts } / Double(points.count)
                    Text("均 \(PowerFormatting.watts(avg, decimals: 1)) · 峰 \(PowerFormatting.watts(peak, decimals: 1))")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            if points.count < 2 {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 13))
                        .foregroundStyle(PowerPalette.systemTotal.opacity(0.75))
                    Text("正在采集 60 秒实时波形…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(PowerPalette.subtleFill)
                )
            } else {
                Chart(points) { point in
                    AreaMark(
                        x: .value("时间", point.timestamp),
                        yStart: .value("零", 0),
                        yEnd: .value("整机", max(0, point.totalSystemWatts))
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(
                        LinearGradient(
                            colors: [
                                PowerPalette.systemTotal.opacity(0.24),
                                PowerPalette.systemTotal.opacity(0.02)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    LineMark(
                        x: .value("时间", point.timestamp),
                        y: .value("整机", max(0, point.totalSystemWatts))
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(PowerPalette.systemTotal)
                    .lineStyle(StrokeStyle(lineWidth: 1.8, lineCap: .round, lineJoin: .round))

                    LineMark(
                        x: .value("时间", point.timestamp),
                        y: .value("SoC", max(0, point.socPackageWatts)),
                        series: .value("系列", "SoC")
                    )
                    .interpolationMethod(.monotone)
                    .foregroundStyle(PowerPalette.cpu.opacity(0.8))
                    .lineStyle(StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                }
                .chartLegend(.hidden)
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartYScale(domain: 0...maxW)
                .frame(height: 58)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(PowerPalette.subtleFill)
                )
            }
        }
    }

    // MARK: - 4-Pill Subsystem Breakdown

    private var subsystemPillsRow: some View {
        HStack(spacing: 6) {
            subsystemPill(label: "CPU", watts: currentSample?.cpuWatts, color: PowerPalette.cpu)
            subsystemPill(label: "GPU", watts: currentSample?.gpuWatts, color: PowerPalette.gpu)
            subsystemPill(label: "ANE", watts: currentSample?.aneWatts, color: PowerPalette.ane)
            subsystemPill(label: "DRAM", watts: currentSample?.dramWatts, color: PowerPalette.dram)
        }
    }

    private func subsystemPill(label: String, watts: Double?, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(watts.map { PowerFormatting.watts($0) } ?? "--")
                .font(.system(size: 11.5, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 6.5)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.09))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color.opacity(0.18), lineWidth: 0.75)
        )
    }

    // MARK: - Top 3 Active Apps

    private var topAppsSection: some View {
        let topApps = Array((currentSample?.topProcesses ?? []).prefix(3))

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("高耗能应用 Top 3")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let temp = currentSample?.averageSocTemperatureCelsius {
                    Text("SoC \(PowerFormatting.temperature(temp))")
                        .font(.system(size: 10.5))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }

            if topApps.isEmpty {
                Text("正在统计进程能耗…")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 8)
            } else {
                VStack(spacing: 5) {
                    ForEach(topApps) { proc in
                        HStack(spacing: 7) {
                            AppIconView(iconPath: proc.iconPath, size: 16)
                            Text(proc.name)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            Text(PowerFormatting.percent(proc.cpuPercent, decimals: 0))
                                .font(.system(size: 10.5))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(minWidth: 42, alignment: .trailing)
                            Text(PowerFormatting.watts(proc.estimatedWatts, adaptiveMilliwatts: true))
                                .font(.system(size: 11, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .frame(minWidth: 54, alignment: .trailing)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4.5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(PowerPalette.subtleFill)
                        )
                    }
                }
            }
        }
    }

    // MARK: - Footer Actions

    private var footerActions: some View {
        HStack(spacing: 8) {
            Button {
                store.openMainWindow()
            } label: {
                Label("打开主面板", systemImage: "macwindow")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(PowerPalette.systemTotal)
            .controlSize(.regular)

            Button(role: .destructive) {
                NSApp.terminate(nil)
            } label: {
                Text("退出")
                    .frame(minWidth: 52)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
        }
    }

    private func powerSourceCompactLabel(_ source: PowerSourceInfo) -> String {
        if source.isDesktopMac {
            return "桌面交流供电"
        }
        if let pct = source.batteryPercent {
            return "\(source.isCharging ? "充电" : "电池") \(Int(pct.rounded()))%"
        }
        return source.statusSummary
    }
}
