import SwiftUI

@MainActor
struct HardwareDetailsView: View {
    @ObservedObject var store: PowerMonitorStore

    private static let categoryOrder: [SensorCategory] = [
        .cpu, .gpu, .soc, .memory, .powerSupply, .ssd, .battery, .ambient, .other
    ]

    private var currentSample: PowerSample? {
        store.currentSample
    }

    private var powerSource: PowerSourceInfo {
        currentSample?.powerSource ?? PowerSourceInfo()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                topHardwareAndPowerRow
                electricalTelemetryCard
                temperatureSensorsCard
                fansCard
                diagnosticsCard
            }
            .padding(20)
        }
    }

    // MARK: - Row 1: Chip Profile + Adaptive Power Source

    private var topHardwareAndPowerRow: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 340), spacing: 14)],
            alignment: .leading,
            spacing: 14
        ) {
            chipProfileCard
            adaptivePowerSourceCard
        }
    }

    private var chipProfileCard: some View {
        let profile = store.hardwareProfile

        return PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "芯片与主机档案",
                    subtitle: profile.modelIdentifier,
                    systemImage: "cpu.fill",
                    tint: PowerPalette.socPackage
                ) {
                    StatusBadge("\(profile.totalCores) 核", tint: PowerPalette.socPackage)
                }

                HStack(alignment: .center, spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [PowerPalette.socPackage.opacity(0.18), PowerPalette.systemTotal.opacity(0.12)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 48, height: 48)
                        Image(systemName: "apple.logo")
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(PowerPalette.socPackage)
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.chipName)
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .lineLimit(1)
                        Text(profile.coreTopologySummary)
                            .font(.system(size: 12))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }

                if !profile.coreTiers.isEmpty {
                    HStack(spacing: 8) {
                        ForEach(profile.coreTiers) { tier in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tier.localizedName)
                                    .font(.system(size: 10.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Text("\(tier.count) 核")
                                    .font(.system(size: 14, weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.primary)
                                Text(tier.name)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(PowerPalette.subtleFill)
                            )
                        }
                    }
                }

                Divider()

                VStack(spacing: 7) {
                    specRow("统一内存", value: PowerFormatting.memoryGB(profile.totalMemoryGB))
                    specRow("机型标识符", value: profile.modelIdentifier)
                    specRow("操作系统", value: profile.osVersion)
                }
            }
        }
    }

    private var adaptivePowerSourceCard: some View {
        Group {
            if powerSource.isDesktopMac {
                desktopACPowerCard
            } else {
                macBookBatteryCard
            }
        }
    }

    private var desktopACPowerCard: some View {
        let systemLoad = powerSource.systemLoadWatts ?? currentSample?.totalSystemWatts
        let powerIn = powerSource.systemPowerInWatts
        let wallEst = powerSource.wallEstimateWatts ?? currentSample?.wallEstimateWatts
        let efficiencyPct: Double? = {
            guard let pIn = powerIn, let wall = wallEst, wall > 0.1, pIn > 0 else { return nil }
            return min(max((pIn / wall) * 100.0, 0), 100)
        }()

        return PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "桌面交流供电模式",
                    subtitle: "台式 Mac 直流供电遥测（无内置电池）",
                    systemImage: "powerplug.fill",
                    tint: .green
                ) {
                    StatusBadge(
                        powerSource.externalConnected ? "交流已连接" : "外接电源",
                        tint: .green,
                        showDot: true
                    )
                }

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    compactMetricTile(
                        title: "系统实时负载",
                        value: PowerFormatting.optionalWatts(systemLoad, decimals: 2),
                        tint: PowerPalette.systemTotal
                    )
                    compactMetricTile(
                        title: "直流输入功率",
                        value: PowerFormatting.optionalWatts(powerIn, decimals: 2),
                        tint: .green
                    )
                    compactMetricTile(
                        title: "墙插估算功率",
                        value: PowerFormatting.optionalWatts(wallEst, decimals: 2),
                        tint: PowerPalette.cpu
                    )
                    compactMetricTile(
                        title: "电源转换效率",
                        value: efficiencyPct.map { PowerFormatting.percent($0, decimals: 1) } ?? "交流直供",
                        tint: PowerPalette.dram
                    )
                }

                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Text("由 AppleSmartBattery PowerTelemetry 与 AppleSMC 实时采集整机供电遥测")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
    }

    private var macBookBatteryCard: some View {
        let pct = powerSource.batteryPercent ?? 0
        let accent = PowerPalette.batteryColor(percent: powerSource.batteryPercent, isCharging: powerSource.isCharging)

        return PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "电池健康与供电",
                    subtitle: powerSource.statusSummary,
                    systemImage: powerSource.isCharging ? "battery.100percent.bolt" : "battery.75percent",
                    tint: accent
                ) {
                    StatusBadge(
                        powerSource.externalConnected ? "外接适配器" : "电池放电",
                        tint: accent,
                        showDot: true
                    )
                }

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(powerSource.batteryPercent.map { String(format: "%.0f", $0) } ?? "--")
                        .font(.system(size: 30, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                    Text("%")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let mins = powerSource.timeRemainingMinutes, mins > 0 {
                        Text(powerSource.isCharging ? "充满约需 \(PowerFormatting.timeRemaining(minutes: mins))" : "预计续航 \(PowerFormatting.timeRemaining(minutes: mins))")
                            .font(.system(size: 12, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }

                LinearMetricBar(fraction: pct / 100.0, tint: accent, height: 8)

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 10
                ) {
                    compactMetricTile(
                        title: "电池健康度",
                        value: powerSource.healthPercent.map { PowerFormatting.percent($0, decimals: 1) } ?? "--",
                        tint: .green
                    )
                    compactMetricTile(
                        title: "循环次数",
                        value: powerSource.cycleCount.map { "\($0) 次" } ?? "--",
                        tint: PowerPalette.systemTotal
                    )
                    compactMetricTile(
                        title: "电池温度",
                        value: PowerFormatting.temperature(powerSource.batteryTempC),
                        tint: PowerPalette.cpu
                    )
                    compactMetricTile(
                        title: "电池功率",
                        value: PowerFormatting.optionalWatts(powerSource.batteryPowerWatts.map(abs), decimals: 1),
                        tint: PowerPalette.gpu
                    )
                    compactMetricTile(
                        title: "电池电压",
                        value: PowerFormatting.voltage(powerSource.batteryVoltageV),
                        tint: PowerPalette.dram
                    )
                    compactMetricTile(
                        title: "适配器规格",
                        value: powerSource.adapterWatts.map { "\(Int($0.rounded())) W" } ?? "--",
                        tint: .secondary
                    )
                }
            }
        }
    }

    // MARK: - Row 2: Power Telemetry Electrical Details

    private var electricalTelemetryCard: some View {
        let voltageIn = powerSource.systemVoltageInV ?? currentSample?.systemVoltageV
        let currentIn = powerSource.systemCurrentInA ?? currentSample?.systemCurrentA
        let powerIn = powerSource.systemPowerInWatts
        let systemLoad = powerSource.systemLoadWatts ?? currentSample?.totalSystemWatts
        let wallEst = powerSource.wallEstimateWatts ?? currentSample?.wallEstimateWatts
        let adapterLoss = powerSource.adapterEfficiencyLossWatts ?? currentSample?.adapterLossWatts

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "电源遥测电气详情",
                    subtitle: "实时输入电压、电流、直流功率与适配器转换损耗",
                    systemImage: "bolt.horizontal.circle.fill",
                    tint: PowerPalette.systemTotal
                ) {
                    if let backend = currentSample?.backendStatus {
                        StatusBadge(
                            backend.powerTelemetryAvailable ? "遥测在线" : "估算模式",
                            tint: backend.powerTelemetryAvailable ? .green : .orange,
                            showDot: true
                        )
                    }
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 215), spacing: 10)],
                    spacing: 10
                ) {
                    electricalTile(label: "输入电压", value: PowerFormatting.voltage(voltageIn), icon: "v.circle", tint: .blue)
                    electricalTile(label: "输入电流", value: PowerFormatting.current(currentIn), icon: "a.circle", tint: .teal)
                    electricalTile(label: "直流输入功率", value: PowerFormatting.optionalWatts(powerIn, decimals: 2), icon: "bolt.circle", tint: .green)
                    electricalTile(label: "系统负载功率", value: PowerFormatting.optionalWatts(systemLoad, decimals: 2), icon: "gauge.medium", tint: .indigo)
                    electricalTile(label: "墙插预估功率", value: PowerFormatting.optionalWatts(wallEst, decimals: 2), icon: "poweroutlet.type.b", tint: .orange)
                    electricalTile(label: "适配器损耗", value: PowerFormatting.optionalWatts(adapterLoss, decimals: 2), icon: "arrow.down.right.circle", tint: .pink)
                }
            }
        }
    }

    // MARK: - Row 3: Temperature Sensors Grid

    private var temperatureSensorsCard: some View {
        let sensors = currentSample?.temperatures ?? []
        let thermalState = currentSample?.thermalState ?? .nominal
        let grouped = Dictionary(grouping: sensors, by: \.category)
        let activeCategories = Self.categoryOrder.filter { !(grouped[$0] ?? []).isEmpty }

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "温度传感器阵列",
                    subtitle: sensors.isEmpty
                        ? "当前未读取到独立温度传感器，显示系统热状态"
                        : "共监测 \(sensors.count) 个实时硬件温度探头",
                    systemImage: "thermometer.high",
                    tint: PowerPalette.thermalColor(for: thermalState)
                ) {
                    HStack(spacing: 8) {
                        if let avg = currentSample?.averageSocTemperatureCelsius,
                           let peak = currentSample?.peakTemperatureCelsius {
                            Text("SoC 均值 \(PowerFormatting.temperature(avg)) · 最高 \(PowerFormatting.temperature(peak))")
                                .font(.system(size: 11.5, weight: .medium))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        StatusBadge("热状态：\(thermalState.localizedTitle)", tint: PowerPalette.thermalColor(for: thermalState))
                    }
                }

                if activeCategories.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "thermometer.medium")
                            .font(.system(size: 18))
                            .foregroundStyle(.secondary)
                        Text("正在等待 AppleSMC / IOHID 温度传感器读数…")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PowerPalette.subtleFill))
                } else {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(activeCategories, id: \.self) { category in
                            if let readings = grouped[category], !readings.isEmpty {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 6) {
                                        Text(category.localizedTitle)
                                            .font(.system(size: 12, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                        Text("(\(readings.count))")
                                            .font(.system(size: 11))
                                            .monospacedDigit()
                                            .foregroundStyle(.tertiary)
                                    }

                                    LazyVGrid(
                                        columns: [GridItem(.adaptive(minimum: 168), spacing: 10)],
                                        spacing: 8
                                    ) {
                                        ForEach(readings.sorted { $0.valueCelsius > $1.valueCelsius }) { sensor in
                                            sensorTile(sensor)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func sensorTile(_ sensor: SensorReading) -> some View {
        let tint = PowerPalette.temperatureColor(for: sensor.valueCelsius)
        let normalized = min(max((sensor.valueCelsius - 20.0) / 80.0, 0.04), 1.0)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(sensor.name)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(PowerFormatting.temperature(sensor.valueCelsius))
                    .font(.system(size: 12.5, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(tint)
            }
            LinearMetricBar(fraction: normalized, tint: tint, height: 4.5)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }

    // MARK: - Row 4: Fan Speeds

    private var fansCard: some View {
        let fans = currentSample?.fans ?? []

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "散热风扇转速",
                    subtitle: fans.isEmpty ? "被动散热或未暴露风扇通道" : "检测到 \(fans.count) 个系统散热风扇",
                    systemImage: "fan.fill",
                    tint: PowerPalette.dram
                ) {
                    StatusBadge(
                        fans.isEmpty ? "静音待机" : "\(fans.count) 风扇在线",
                        tint: PowerPalette.dram
                    )
                }

                if fans.isEmpty {
                    HStack(spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(PowerPalette.dram.opacity(0.12))
                                .frame(width: 36, height: 36)
                            Image(systemName: "wind")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(PowerPalette.dram)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("无风扇 / 静音待机")
                                .font(.system(size: 13, weight: .semibold))
                            Text("当前未检测到主动风扇转速（无风扇机型、静音停转或 SMC 未暴露风扇键）")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(PowerPalette.subtleFill))
                } else {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: 260), spacing: 12)],
                        spacing: 10
                    ) {
                        ForEach(fans) { fan in
                            fanTile(fan)
                        }
                    }
                }
            }
        }
    }

    private func fanTile(_ fan: FanReading) -> some View {
        let isIdleMin = fan.currentRPM <= fan.minRPM + 40
        let pct = fan.speedPercent
        let barFraction: Double = fan.currentRPM > 0 ? max(0.08, pct / 100.0) : 0
        let tint: Color = pct >= 70 ? .orange : PowerPalette.dram
        let badgeLabel: String = {
            if fan.currentRPM < 50 { return "停转静音" }
            if isIdleMin { return "静音待机" }
            if pct >= 70 { return "高负载散热" }
            return "主动散热"
        }()

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(fan.name)
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                StatusBadge(badgeLabel, tint: tint)
            }

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text("\(Int(fan.currentRPM.rounded()))")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .monospacedDigit()
                Text("RPM")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("占调速区间 \(PowerFormatting.percent(pct, decimals: 0))")
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            LinearMetricBar(fraction: barFraction, tint: tint, height: 6)

            HStack {
                Text("最低 \(PowerFormatting.rpm(fan.minRPM))")
                Spacer()
                Text("最高 \(PowerFormatting.rpm(fan.maxRPM))")
            }
            .font(.system(size: 10.5))
            .monospacedDigit()
            .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }

    // MARK: - Row 5: Telemetry Backend Diagnostics

    private var diagnosticsCard: some View {
        let status = currentSample?.backendStatus ?? TelemetryBackendStatus()

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "遥测后端诊断",
                    subtitle: "硬件底层数据通道实时健康状态",
                    systemImage: "stethoscope",
                    tint: .secondary
                ) {
                    StatusBadge("无需 Root 权限", tint: .green, systemImage: "checkmark.shield.fill")
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 188), spacing: 10)],
                    spacing: 10
                ) {
                    diagnosticTile(
                        title: "IOReport",
                        available: status.ioReportAvailable,
                        detail: status.ioReportChannelsSummary.isEmpty
                            ? (status.ioReportAvailable ? "SoC 能耗通道在线" : "未检测到通道")
                            : status.ioReportChannelsSummary
                    )
                    diagnosticTile(
                        title: "PowerTelemetry",
                        available: status.powerTelemetryAvailable,
                        detail: status.powerTelemetryAvailable ? "AppleSmartBattery 直流遥测在线" : "使用回退功率源"
                    )
                    diagnosticTile(
                        title: "AppleSMC / 热传感",
                        available: status.smcAvailable,
                        detail: status.smcAvailable
                            ? "SMC 已连接 · \(status.smcSensorCount) 个读数"
                            : "回退 IOHID · \(status.smcSensorCount) 个读数"
                    )
                    diagnosticTile(
                        title: "IOAccelerator",
                        available: status.gpuStatsAvailable,
                        detail: status.gpuStatsAvailable ? "GPU 利用率与显存统计在线" : "未获取到 GPU 统计"
                    )
                }

                if !status.notes.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("诊断备注")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(status.notes.enumerated()), id: \.offset) { _, note in
                            Text("• \(note)")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(PowerPalette.subtleFill))
                }
            }
        }
    }

    // MARK: - Small Reusable Tiles

    private func specRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func compactMetricTile(title: String, value: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }

    private func electricalTile(label: String, value: String, icon: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(tint)
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 11)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }

    private func diagnosticTile(title: String, available: Bool, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(available ? Color.green : Color.orange)
                    .frame(width: 7, height: 7)
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(available ? "已启用" : "降级")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(available ? .green : .orange)
            }
            Text(detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(11)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }
}
