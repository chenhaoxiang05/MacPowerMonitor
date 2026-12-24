import SwiftUI

@MainActor
struct ProcessEnergyView: View {
    @ObservedObject var store: PowerMonitorStore

    @State private var searchText: String = ""
    @State private var activeOnly: Bool = false
    @State private var selectedProcessID: Int32?
    @State private var sortOrder: [KeyPathComparator<ProcessEnergyInfo>] = [
        KeyPathComparator(\ProcessEnergyInfo.energyImpact, order: .reverse)
    ]

    private var allProcesses: [ProcessEnergyInfo] {
        store.currentSample?.topProcesses ?? []
    }

    private var filteredProcesses: [ProcessEnergyInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = allProcesses.filter { proc in
            if activeOnly && proc.cpuPercent < 0.05 && proc.energyImpact < 0.1 && proc.estimatedWatts < 0.01 {
                return false
            }
            if query.isEmpty { return true }
            if proc.name.lowercased().contains(query) { return true }
            if String(proc.pid).contains(query) { return true }
            if let bundle = proc.bundleIdentifier?.lowercased(), bundle.contains(query) { return true }
            return false
        }
        return filtered.sorted(using: sortOrder)
    }

    private var maxImpactInList: Double {
        max(filteredProcesses.map(\.energyImpact).max() ?? 1.0, 1.0)
    }

    private var selectedProcess: ProcessEnergyInfo? {
        guard let selectedProcessID else { return nil }
        return filteredProcesses.first { $0.id == selectedProcessID }
            ?? allProcesses.first { $0.id == selectedProcessID }
    }

    var body: some View {
        VStack(spacing: 14) {
            summaryStrip
            filterBar
            processTableCard
        }
        .padding(20)
    }

    // MARK: - Top Summary Strip

    private var summaryStrip: some View {
        let topProcess = allProcesses.max { $0.energyImpact < $1.energyImpact }
        let totalEstimatedWatts = allProcesses.reduce(0.0) { $0 + max(0, $1.estimatedWatts) }
        let totalCpuPercent = store.currentSample?.cpuUsagePercent ?? 0

        return LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 200), spacing: 12)],
            spacing: 12
        ) {
            PowerCard(padding: 13) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(PowerPalette.cpu.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: "flame.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PowerPalette.cpu)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前最高能耗进程")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        if let topProcess {
                            HStack(spacing: 5) {
                                AppIconView(iconPath: topProcess.iconPath, size: 15)
                                Text(topProcess.name)
                                    .font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1)
                            }
                            Text("预估 \(PowerFormatting.watts(topProcess.estimatedWatts, adaptiveMilliwatts: true)) · CPU \(PowerFormatting.percent(topProcess.cpuPercent))")
                                .font(.system(size: 11))
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        } else {
                            Text("采集初始化中…")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }

            PowerCard(padding: 13) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(PowerPalette.systemTotal.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: "bolt.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PowerPalette.systemTotal)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("进程归因总功耗")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text(PowerFormatting.watts(totalEstimatedWatts))
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("CPU 总利用率 \(PowerFormatting.percent(totalCpuPercent))")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
            }

            PowerCard(padding: 13) {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(PowerPalette.dram.opacity(0.14))
                            .frame(width: 32, height: 32)
                        Image(systemName: "list.bullet.rectangle.portrait")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(PowerPalette.dram)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已追踪高耗能进程")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        Text("\(filteredProcesses.count) / \(allProcesses.count)")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                            .monospacedDigit()
                        Text("点击列标题可实时升降序排列")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // MARK: - Search & Filter Bar

    private var filterBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("搜索进程名称、Bundle ID 或 PID…", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 13))
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(PowerPalette.cardBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(PowerPalette.hairlineBorder, lineWidth: 1)
            )
            .frame(maxWidth: 340)

            Toggle("仅显示活跃进程", isOn: $activeOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 12))

            Spacer()

            if let sample = store.currentSample {
                Text("最近更新 \(PowerFormatting.clockTime(sample.timestamp))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Sortable Process Table

    private var processTableCard: some View {
        PowerCard(padding: 0) {
            VStack(spacing: 0) {
                if allProcesses.isEmpty {
                    WarmupPlaceholderView(
                        title: "正在采集进程能耗排行…",
                        subtitle: "首次采样需对比进程 CPU 时间与唤醒增量，约 1 秒后呈现完整列表",
                        height: 320
                    )
                    .padding(16)
                } else if filteredProcesses.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 24))
                            .foregroundStyle(.tertiary)
                        Text("未找到匹配的进程")
                            .font(.system(size: 13, weight: .semibold))
                        Text("请尝试清空搜索关键词或取消“仅显示活跃进程”筛选")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(40)
                } else {
                    Table(filteredProcesses, selection: $selectedProcessID, sortOrder: $sortOrder) {
                        TableColumn("进程名称", value: \.name) { proc in
                            HStack(spacing: 8) {
                                AppIconView(iconPath: proc.iconPath, size: 18)
                                Text(proc.name)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .help(proc.iconPath ?? proc.bundleIdentifier ?? proc.name)
                        }
                        .width(min: 165, ideal: 215, max: 320)

                        TableColumn("PID", value: \.pid) { proc in
                            Text(String(proc.pid))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .width(min: 52, ideal: 62, max: 76)

                        TableColumn("CPU %", value: \.cpuPercent) { proc in
                            Text(PowerFormatting.percent(proc.cpuPercent))
                                .font(.system(size: 12, weight: proc.cpuPercent >= 15 ? .semibold : .regular))
                                .monospacedDigit()
                                .foregroundStyle(proc.cpuPercent >= 25 ? PowerPalette.cpu : .primary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .width(min: 62, ideal: 72, max: 88)

                        TableColumn("唤醒/秒", value: \.wakeupsPerSec) { proc in
                            Text(PowerFormatting.wakeups(proc.wakeupsPerSec))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .width(min: 64, ideal: 76, max: 96)

                        TableColumn("内存", value: \.memoryMB) { proc in
                            Text(PowerFormatting.memoryMB(proc.memoryMB))
                                .font(.system(size: 12))
                                .monospacedDigit()
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .width(min: 70, ideal: 82, max: 100)

                        TableColumn("预估功耗", value: \.estimatedWatts) { proc in
                            Text(PowerFormatting.watts(proc.estimatedWatts, adaptiveMilliwatts: true))
                                .font(.system(size: 12, weight: .semibold))
                                .monospacedDigit()
                                .foregroundStyle(proc.estimatedWatts >= 2.0 ? PowerPalette.systemTotal : .primary)
                                .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                        .width(min: 74, ideal: 86, max: 106)

                        TableColumn("能耗影响", value: \.energyImpact) { proc in
                            HStack(spacing: 8) {
                                Text(String(format: "%.1f", proc.energyImpact))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .trailing)
                                LinearMetricBar(
                                    fraction: min(max(proc.energyImpact / maxImpactInList, 0), 1),
                                    tint: impactColor(for: proc.energyImpact),
                                    height: 6
                                )
                            }
                        }
                        .width(min: 116, ideal: 150)
                    }
                    .tableStyle(.inset(alternatesRowBackgrounds: true))
                }

                if let selected = selectedProcess {
                    Divider()
                    selectedProcessFooter(selected)
                }
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func selectedProcessFooter(_ proc: ProcessEnergyInfo) -> some View {
        HStack(spacing: 14) {
            AppIconView(iconPath: proc.iconPath, size: 18)
            Text(proc.name)
                .font(.system(size: 12, weight: .semibold))
                .lineLimit(1)
            if let bundle = proc.bundleIdentifier, !bundle.isEmpty {
                Text(bundle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text("磁盘读 \(PowerFormatting.bytesPerSecond(proc.diskReadBytesPerSec))")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text("磁盘写 \(PowerFormatting.bytesPerSecond(proc.diskWriteBytesPerSec))")
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(PowerPalette.subtleFill)
    }

    private func impactColor(for impact: Double) -> Color {
        if impact >= 40 { return .red }
        if impact >= 15 { return PowerPalette.cpu }
        if impact >= 5 { return PowerPalette.systemTotal }
        return PowerPalette.dram
    }
}
