import SwiftUI

@MainActor
struct SessionSettingsView: View {
    @ObservedObject var store: PowerMonitorStore

    private let currencyPresets = ["¥", "$", "€", "HK$", "NT$"]
    private let ratePresets: [Double] = [0.50, 0.60, 0.80, 1.00]
    private let thresholdPresets: [Double] = [35, 65, 100, 150]

    private var stats: SessionStats {
        store.sessionStats
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                sessionEnergyCard
                settingsColumns
                dataExportCard
            }
            .padding(20)
        }
    }

    // MARK: - Card 1: Session Energy Accumulation

    private var sessionEnergyCard: some View {
        let dailyKWh = (stats.avgSystemWatts * 24.0) / 1000.0
        let dailyCost = dailyKWh * store.electricityRatePerKWh

        return PowerCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionHeader(
                    title: "本次会话能耗统计",
                    subtitle: "起始于 \(PowerFormatting.clockTime(stats.startTime)) · 已累计 \(stats.sampleCount) 次采样",
                    systemImage: "bolt.batteryblock.fill",
                    tint: PowerPalette.systemTotal
                ) {
                    Button {
                        store.clearHistory()
                    } label: {
                        Label("重置统计", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(store.history.isEmpty)
                }

                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 220), spacing: 10)],
                    spacing: 10
                ) {
                    sessionMetricTile(
                        title: "运行时长",
                        value: PowerFormatting.duration(stats.elapsedSeconds),
                        caption: store.isPaused ? "当前已暂停计入" : "按实际采样间隔积分",
                        tint: .primary
                    )
                    sessionMetricTile(
                        title: "平均整机功耗",
                        value: PowerFormatting.watts(stats.avgSystemWatts, decimals: 1),
                        caption: "SoC 均值 \(PowerFormatting.watts(stats.avgSocWatts))",
                        tint: PowerPalette.systemTotal
                    )
                    sessionMetricTile(
                        title: "峰值整机功耗",
                        value: PowerFormatting.watts(stats.peakSystemWatts, decimals: 1),
                        caption: "最低 \(PowerFormatting.watts(stats.minSystemWatts, decimals: 1)) · SoC 峰 \(PowerFormatting.watts(stats.peakSocWatts, decimals: 1))",
                        tint: PowerPalette.cpu
                    )
                    sessionMetricTile(
                        title: "累计耗电 (Wh)",
                        value: PowerFormatting.energyWh(stats.totalEnergyWh),
                        caption: "梯形法实时能耗积分",
                        tint: PowerPalette.dram
                    )
                    sessionMetricTile(
                        title: "累计耗电 (kWh)",
                        value: PowerFormatting.energyKWh(stats.totalEnergyKWh),
                        caption: "折合标准度数",
                        tint: PowerPalette.socPackage
                    )
                    sessionMetricTile(
                        title: "预估电费",
                        value: PowerFormatting.cost(stats.estimatedCost, currencySymbol: stats.currencySymbol),
                        caption: "电价 \(stats.currencySymbol)\(String(format: "%.2f", stats.electricityRatePerKWh)) / kWh",
                        tint: .green
                    )
                }

                if stats.sampleCount > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(PowerPalette.systemTotal)
                        Text("按当前平均功耗 \(PowerFormatting.watts(stats.avgSystemWatts, decimals: 1)) 推算：持续运行 24 小时约耗电 \(String(format: "%.2f", dailyKWh)) kWh，约 \(PowerFormatting.cost(dailyCost, currencySymbol: stats.currencySymbol))")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(PowerPalette.systemTotal.opacity(0.08))
                    )
                }
            }
        }
    }

    private func sessionMetricTile(title: String, value: String, caption: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.system(size: 18, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(caption)
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(PowerPalette.subtleFill)
        )
    }

    // MARK: - Row 2: Two-Column Settings

    private var settingsColumns: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 340), spacing: 14)],
            alignment: .leading,
            spacing: 14
        ) {
            samplingAndMenuBarCard
            tariffAndAlertCard
        }
    }

    private var samplingAndMenuBarCard: some View {
        PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 13) {
                SectionHeader(
                    title: "采样与菜单栏显示",
                    subtitle: "调整刷新精度、后台自启与状态栏样式",
                    systemImage: "slider.horizontal.3",
                    tint: PowerPalette.socPackage
                ) {
                    StatusBadge("极轻常驻", tint: .green, systemImage: "leaf.fill")
                }

                // Sampling Interval
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("采样间隔")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Text("当前 \(store.samplingInterval.label)")
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Picker("采样间隔", selection: $store.samplingInterval) {
                        ForEach(SamplingInterval.allCases) { interval in
                            Text(interval.label).tag(interval)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("间隔越短曲线越细腻；推荐 1 秒兼顾实时响应与极低 CPU 开销")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                Divider()

                // Chart Window
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("图表默认时间窗口")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Text("缓存上限 \(store.maxHistoryCount) 条")
                            .font(.system(size: 11))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Picker("默认时间窗口", selection: $store.chartTimeWindow) {
                        ForEach(ChartTimeWindow.allCases) { window in
                            Text(window.label).tag(window)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Divider()

                // Launch at Login (Opt-in Background Resident)
                Toggle(isOn: $store.launchAtLoginEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开机自动后台启动")
                            .font(.system(size: 12.5, weight: .semibold))
                        Text("登录 macOS 时以极轻纯菜单栏模式自动在后台启动，不弹出主窗口")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toggleStyle(.switch)

                Divider()

                // Menu Bar Style + Live Preview
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("菜单栏显示样式")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        // Live preview capsule
                        HStack(spacing: 4) {
                            if store.menuBarShowsIcon {
                                Image(systemName: "bolt.fill")
                                    .font(.system(size: 10, weight: .bold))
                            }
                            if !store.menuBarTitle.isEmpty {
                                Text(store.menuBarTitle)
                                    .font(.system(size: 11, weight: .medium))
                                    .monospacedDigit()
                            }
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(0.09))
                        )
                        .help("实时菜单栏显示预览")
                    }

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                        spacing: 7
                    ) {
                        ForEach(MenuBarDisplayMode.allCases) { mode in
                            let isSelected = store.menuBarDisplayMode == mode
                            Button {
                                store.menuBarDisplayMode = mode
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(isSelected ? PowerPalette.systemTotal : .secondary)
                                    Text(mode.label)
                                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 6.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(isSelected ? PowerPalette.systemTotal.opacity(0.11) : PowerPalette.subtleFill)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            isSelected ? PowerPalette.systemTotal.opacity(0.35) : PowerPalette.hairlineBorder,
                                            lineWidth: 0.9
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "leaf.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2.5) {
                            HStack(spacing: 6) {
                                Text("极轻常驻架构")
                                    .font(.system(size: 11.5, weight: .semibold))
                                    .foregroundStyle(.primary)
                                StatusBadge("自动释放内存", tint: .green)
                            }
                            Text("关闭主窗口后自动释放全部图表与界面内存，仅保留极轻原生菜单栏常驻进程持续采样。")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.green.opacity(0.08))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(Color.green.opacity(0.18), lineWidth: 0.75)
                    )
                }
            }
        }
    }

    private var tariffAndAlertCard: some View {
        PowerCard(fillHeight: true) {
            VStack(alignment: .leading, spacing: 16) {
                SectionHeader(
                    title: "电费参数与高功耗预警",
                    subtitle: "自定义当地电价并设定整机功耗提醒阈值",
                    systemImage: "bell.badge.fill",
                    tint: PowerPalette.cpu
                )

                // Currency Symbol
                VStack(alignment: .leading, spacing: 7) {
                    Text("货币符号")
                        .font(.system(size: 12.5, weight: .semibold))
                    HStack(spacing: 6) {
                        ForEach(currencyPresets, id: \.self) { symbol in
                            Button(symbol) {
                                store.currencySymbol = symbol
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(store.currencySymbol == symbol ? PowerPalette.systemTotal : nil)
                        }
                        TextField("符号", text: $store.currencySymbol)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 58)
                    }
                }

                // Electricity Rate
                VStack(alignment: .leading, spacing: 7) {
                    HStack {
                        Text("电价设置（每度 / kWh）")
                            .font(.system(size: 12.5, weight: .semibold))
                        Spacer()
                        Text("\(store.currencySymbol)\(String(format: "%.2f", store.electricityRatePerKWh)) / kWh")
                            .font(.system(size: 12, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.green)
                    }

                    HStack(spacing: 8) {
                        TextField(
                            "电价",
                            value: $store.electricityRatePerKWh,
                            format: .number.precision(.fractionLength(2))
                        )
                        .textFieldStyle(.roundedBorder)
                        .monospacedDigit()
                        .frame(width: 86)

                        Stepper(
                            "",
                            value: $store.electricityRatePerKWh,
                            in: 0...10,
                            step: 0.05
                        )
                        .labelsHidden()

                        Spacer(minLength: 4)

                        ForEach(ratePresets, id: \.self) { preset in
                            Button(String(format: "%.2f", preset)) {
                                store.electricityRatePerKWh = preset
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .monospacedDigit()
                        }
                    }
                }

                Divider()

                // High-Power Alert
                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $store.highPowerAlertEnabled) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("开启高功耗预警横幅")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("当整机功耗超过设定阈值时在界面顶部显示警示横幅")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .toggleStyle(.switch)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("预警功耗阈值")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(store.highPowerAlertEnabled ? .primary : .secondary)
                            Spacer()
                            StatusBadge(
                                "\(Int(store.highPowerThresholdWatts.rounded())) W",
                                tint: store.isHighPowerAlertActive ? .red : PowerPalette.cpu
                            )
                        }

                        Slider(
                            value: $store.highPowerThresholdWatts,
                            in: 15...200,
                            step: 5
                        )
                        .disabled(!store.highPowerAlertEnabled)

                        HStack(spacing: 6) {
                            ForEach(thresholdPresets, id: \.self) { preset in
                                Button("\(Int(preset)) W") {
                                    store.highPowerThresholdWatts = preset
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                .monospacedDigit()
                                .disabled(!store.highPowerAlertEnabled)
                            }
                            Spacer()
                        }
                    }
                    .opacity(store.highPowerAlertEnabled ? 1 : 0.55)
                }
            }
        }
    }

    // MARK: - Card 3: Data Export

    private var dataExportCard: some View {
        PowerCard {
            VStack(alignment: .leading, spacing: 12) {
                SectionHeader(
                    title: "数据导出",
                    subtitle: "将本次会话的功耗采样历史保存为 CSV 或结构化 JSON 文件",
                    systemImage: "square.and.arrow.up.fill",
                    tint: PowerPalette.dram
                ) {
                    StatusBadge("已缓存 \(store.history.count) 条样本", tint: PowerPalette.dram)
                }

                HStack(spacing: 12) {
                    Button {
                        store.exportCSV()
                    } label: {
                        Label("导出 CSV 表格…", systemImage: "tablecells")
                            .frame(minWidth: 136)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(PowerPalette.systemTotal)
                    .disabled(store.history.isEmpty)

                    Button {
                        store.exportJSON()
                    } label: {
                        Label("导出 JSON 报告…", systemImage: "doc.text")
                            .frame(minWidth: 136)
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.history.isEmpty)

                    Spacer()

                    if let message = store.lastExportMessage {
                        HStack(spacing: 5) {
                            Image(systemName: message.contains("失败") ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(message.contains("失败") ? .red : .green)
                            Text(message)
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }
}
