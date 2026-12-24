import SwiftUI

@MainActor
public struct MainDashboardView: View {
    @ObservedObject private var store: PowerMonitorStore

    public init(store: PowerMonitorStore) {
        self.store = store
    }

    private var sidebarSelectionBinding: Binding<NavigationTab?> {
        Binding(
            get: { store.selectedTab },
            set: { newValue in
                if let newValue {
                    store.selectedTab = newValue
                }
            }
        )
    }

    public var body: some View {
        Group {
            if store.isMainWindowVisible {
                NavigationSplitView {
                    sidebarContent
                        .navigationSplitViewColumnWidth(min: 196, ideal: 214, max: 244)
                } detail: {
                    detailContent
                }
                .navigationTitle(store.selectedTab.title)
                .navigationSubtitle(navigationSubtitleText)
                .toolbar {
                    dashboardToolbar
                }
            } else {
                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            sidebarBrandHeader

            List(NavigationTab.allCases, selection: sidebarSelectionBinding) { tab in
                Label {
                    Text(tab.title)
                        .font(.system(size: 13, weight: .medium))
                } icon: {
                    Image(systemName: tab.systemImage)
                        .foregroundStyle(iconTint(for: tab))
                }
                .padding(.vertical, 3)
                .tag(tab)
            }
            .listStyle(.sidebar)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            sidebarLiveFooter
        }
    }

    private var sidebarBrandHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [PowerPalette.systemTotal, PowerPalette.socPackage],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 28, height: 28)
                Image(systemName: "bolt.fill")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("MacPowerMonitor")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text(store.hardwareProfile.chipName)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    private var sidebarLiveFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()

            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(statusDotText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(store.samplingInterval.shortLabel)
                        .font(.system(size: 10, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(PowerPalette.subtleFill))
                }

                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if let sample = store.currentSample {
                        Text(PowerFormatting.wattsValue(sample.totalSystemWatts, forceOneDecimal: true))
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(store.isHighPowerAlertActive ? .red : PowerPalette.systemTotal)
                        Text("W")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 1) {
                            Text("SoC \(PowerFormatting.watts(sample.socPackageWatts, decimals: 1))")
                                .font(.system(size: 11, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                            Text(sidebarPowerSourceCompact(sample))
                                .font(.system(size: 10))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    } else {
                        Text("--")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                        Text("W")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("采样初始化…")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                HStack {
                    Text("已采样 \(store.sessionStats.sampleCount) 次")
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text(PowerFormatting.duration(store.sessionStats.elapsedSeconds))
                        .font(.system(size: 10))
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(11)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(PowerPalette.cardBackground.opacity(0.85))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        store.isHighPowerAlertActive ? Color.red.opacity(0.35) : PowerPalette.hairlineBorder,
                        lineWidth: 1
                    )
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
            .padding(.top, 6)
        }
    }

    // MARK: - Detail Content

    private var detailContent: some View {
        VStack(spacing: 0) {
            if let alertMessage = store.highPowerAlertMessage {
                highPowerAlertBanner(message: alertMessage)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            Group {
                switch store.selectedTab {
                case .overview:
                    OverviewView(store: store)
                case .processes:
                    ProcessEnergyView(store: store)
                case .hardware:
                    HardwareDetailsView(store: store)
                case .settings:
                    SessionSettingsView(store: store)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(PowerPalette.windowBackground)
        .animation(.easeInOut(duration: 0.2), value: store.isHighPowerAlertActive)
    }

    private func highPowerAlertBanner(message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.red)
            Text(message)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            if store.selectedTab != .settings {
                Button("调整阈值") {
                    store.selectedTab = .settings
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color.red.opacity(0.11))
        .overlay(alignment: .bottom) {
            Divider().overlay(Color.red.opacity(0.22))
        }
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var dashboardToolbar: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Menu {
                ForEach(SamplingInterval.allCases) { interval in
                    Button {
                        store.samplingInterval = interval
                    } label: {
                        if store.samplingInterval == interval {
                            Label("间隔 \(interval.label)", systemImage: "checkmark")
                        } else {
                            Text("间隔 \(interval.label)")
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "timer")
                        .font(.system(size: 12, weight: .medium))
                    Text(store.samplingInterval.shortLabel)
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                }
                .padding(.horizontal, 4)
                .fixedSize()
            }
            .help("调整功耗传感器采样间隔（当前 \(store.samplingInterval.label)）")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                store.togglePause()
            } label: {
                Label(
                    store.isPaused ? "恢复采样" : "暂停采样",
                    systemImage: store.isPaused ? "play.fill" : "pause.fill"
                )
            }
            .help(store.isPaused ? "恢复实时功耗采集" : "暂停实时功耗采集")
            .tint(store.isPaused ? .orange : nil)

            Button {
                store.clearHistory()
            } label: {
                Label("清空历史", systemImage: "trash")
            }
            .disabled(store.history.isEmpty)
            .help("清空当前会话历史与统计数据")

            Menu {
                Button {
                    store.exportCSV()
                } label: {
                    Label("导出 CSV 表格…", systemImage: "tablecells")
                }

                Button {
                    store.exportJSON()
                } label: {
                    Label("导出 JSON 报告…", systemImage: "doc.text")
                }
            } label: {
                Label("导出数据", systemImage: "square.and.arrow.up")
            }
            .disabled(store.history.isEmpty)
            .help("导出实时功耗历史记录")
        }
    }

    // MARK: - Helpers

    private var navigationSubtitleText: String {
        let profile = store.hardwareProfile
        if let sample = store.currentSample {
            return "\(profile.chipName) · 整机 \(PowerFormatting.watts(sample.totalSystemWatts, decimals: 1)) · \(sample.powerSource.statusSummary)"
        }
        return "\(profile.chipName) · \(profile.modelIdentifier)"
    }

    private var statusDotColor: Color {
        if store.isPaused { return .orange }
        if store.isHighPowerAlertActive { return .red }
        return store.isRunning ? .green : .secondary
    }

    private var statusDotText: String {
        if store.isPaused { return "已暂停" }
        if store.isHighPowerAlertActive { return "高功耗预警" }
        return store.isRunning ? "实时监测中" : "已停止"
    }

    private func sidebarPowerSourceCompact(_ sample: PowerSample) -> String {
        if sample.powerSource.isDesktopMac {
            return "桌面交流供电"
        }
        if let pct = sample.powerSource.batteryPercent {
            let prefix = sample.powerSource.isCharging ? "充电" : "电池"
            return "\(prefix) \(Int(pct.rounded()))%"
        }
        return sample.powerSource.statusSummary
    }

    private func iconTint(for tab: NavigationTab) -> Color {
        switch tab {
        case .overview: return PowerPalette.systemTotal
        case .processes: return PowerPalette.cpu
        case .hardware: return PowerPalette.dram
        case .settings: return .secondary
        }
    }
}
