<div align="center">

# ⚡ MacPowerMonitor

**原生 macOS Apple Silicon 实时功耗监测软件 — 无需 `sudo`，零依赖，开箱即用**

[![macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-0071E3?logo=apple&logoColor=white)](https://www.apple.com/macos/)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-1D1D1F?logo=apple&logoColor=white)](https://support.apple.com/zh-cn/116943)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://www.swift.org/)
[![Rootless](https://img.shields.io/badge/Rootless-%E6%97%A0%E9%9C%80%20sudo-34C759)](#核心特性)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[核心特性](#核心特性) • [后台性能表现](#后台性能表现v130) • [界面预览](#界面预览) • [下载与安装](#下载与安装) • [从源码构建](#从源码构建) • [架构概览](#架构概览) • [开源协议](#开源协议)

</div>

---

## 简介

**MacPowerMonitor** 是一款专为 **Apple Silicon (M 系列)** Mac 打造的原生 SwiftUI 实时功耗与硬件遥测监测工具。它直接调用 macOS 底层硬件框架（`IOReport`、`IOKit` / `AppleSmartBattery`、`AppleSMC`、`IOAccelerator`），**全程无需 `sudo` 管理员权限**，即可提供毫秒级响应的整机功耗、SoC 子系统拆解、温度与风扇、进程能耗归因以及电费估算。

无论你是使用内置电池的 **MacBook Air / MacBook Pro**，还是交流直连供电的 **Mac mini / Mac Studio / iMac**，MacPowerMonitor 均可自动识别供电模式并精准采集实时电气与功耗指标。

---

## 核心特性

- **🔬 无需 `sudo` 的 SoC 精细功耗拆解（`IOReport`）**：实时采集 **CPU、GPU、ANE（神经网络引擎）、DRAM 及其他 SoC 模块**功耗，并结合 SMC 封装功率轨进行一致性对账，避免子项重复计算。
- **🔌 全系 Mac 供电与电池遥测（`AppleSmartBattery` + `PowerTelemetryData`）**：
  - **桌面交流供电模式**：自动识别无内置电池的台式 Mac，实时读取直流输入电压、电流、系统实时负载、墙插预估功率与电源适配器转换损耗。
  - **MacBook 电池模式**：完整监测电池电量、充放电净功率、循环次数、健康度、适配器握手规格与续航估算。
- **🌡️ 硬件温度阵列与散热监测（`AppleSMC`）**：读取多路 SoC / CPU / GPU / 主板温度探头（峰值与均值）、系统热状态以及实时风扇转速（RPM）。
- **📊 GPU 负载与进程能耗归因（`IOAccelerator` + `libproc`）**：监控 GPU 综合/渲染器/分块器利用率与显存占用，并结合 CPU/GPU 时间片估算当前高能耗进程排行。
- **📍 纯 AppKit 极轻状态栏常驻（`v1.3.0` 零并发 GCD 双进程架构）**：单一 `.app` 应用包内分离为**纯 AppKit + 纯 GCD 状态栏常驻 Agent**（`NSStatusItem` + 原生 `NSMenu` + CoreGraphics 矢量闪电图标，**零链接** `SwiftUI` / `Charts` / `Metal` / `CoreSVG`，不启动 Swift Concurrency 线程池，纯后台仅 **4 个线程**）与**按需启动的 SwiftUI 主面板 Helper**（`MacPowerMonitorDashboard.app`）。关闭主窗口即刻完全退出 Dashboard 进程并由 macOS **100% 回收**所有图表、显存与堆碎片内存，后台常驻仅占 **~14.7 MiB** 物理内存与 **0.0%–0.6% CPU**！
- **🚀 极低堆抖动遥测、二进制快照与睡眠防漂移**：采用定点 IOKit 属性读取（台式 Mac 15 次采集中有 14 次实现 **零 CF 堆分配**）、紧凑小端二进制快照 `MPMS`（1,800 点仅约 202 KB，**后台空闲零 SSD 写入**）、IOKit `IORegisterForSystemPower` 休眠唤醒基线重置与断层防误积分保护（杜绝电脑合盖休眠导致虚假 Wh 飙升）；支持**可选开启的纯菜单栏后台开机自启**（默认关闭）及关窗状态下菜单栏高功耗 `⚠` 实时预警。
- **📈 交互式实时功耗曲线（`Swift Charts`）**：支持 `1 / 5 / 15 / 30 分钟` 时间窗口、`0.5s / 1s / 2s / 5s` 采样间隔，支持曲线悬停精确读数与图例按需开关（最多缓存 1,800 条历史采样）。
- **💰 会话能耗统计与电费估算**：采用梯形法实时积分累计耗电量（`Wh` / `kWh`），支持自定义币种（`¥` / `$` / `€` / `HK$` / `NT$`）与电价、自动推算 24 小时持续运行耗电与费用，并提供可调阈值的高功耗预警横幅。
- **📁 一键导出结构化数据**：支持将历史采样与会话统计导出为标准 **CSV** 或包含硬件档案的 **JSON** 文件，便于后续性能基准测试与数据分析。

---

## 后台性能表现（v1.3.0）

在单进程 SwiftUI 应用中，只要打开过一次主窗口，macOS 就会永久保留 `SwiftUI` / `Swift Charts` / `Metal` / `CoreSVG` 运行时元数据与内存碎片（即便关闭窗口仍可能残留 58–110+ MiB）。`v1.2.0` 在**同一个 `MacPowerMonitor.app` 应用包内**拆分为**双进程极轻常驻架构**，而 **`v1.3.0`** 进一步打磨常驻进程与底层遥测链路：

1. **零 Swift Concurrency 纯 GCD 常驻 Agent（`LSUIElement = true`）**：单条 `.utility` 串行队列同步采样（纯后台仅 **4 个线程**），POSIX `flock` 单实例锁（零 `NSWorkspace` / LaunchServices 启动开销），零每秒 `NSAttributedString` 分配，并支持关窗后的菜单栏高功耗 `⚠` 预警与可选 `--background` 开机后台自启。
2. **定点 IOKit 极低堆抖动采样 & 睡眠唤醒防护**：改用 `IORegistryEntryCreateCFProperty` 定点读取（台式 Mac 每 15 秒中 14 次采样实现零 CF 字典分配），结合 `IORegisterForSystemPower` 在休眠唤醒后自动重置采样基线，并在积分层拦截跨休眠时间断层，彻底杜绝虚假 Wh 跳变。
3. **紧凑 `MPMS` 二进制跨进程快照（后台零 SSD 写入）**：主面板关闭时原子写入紧凑小端二进制快照并**完全退出进程**，空闲常驻期间零定时磁盘写入，重新打开主面板无缝还原 30 分钟历史曲线与累计电费。

以下为 Apple Silicon 实机（默认 `1.0s` 采样间隔，实测冷启动纯后台与关窗后连续监测 90 秒以上）四版本实测对比：

| 指标 | v1.0.0 隐藏窗口（90s） | v1.1.0 单进程（关窗 90s / 15m 实测） | v1.2.0 双进程 Agent（关窗后 90s） | **v1.3.0 零并发 GCD Agent（冷启动 / 关窗后 90s）** |
| :--- | ---: | ---: | ---: | ---: |
| **物理内存占用（活动监视器）** | `86.7 MiB`（峰值 `111.1`） | `58.0` / `110.6 MiB`（峰值 `148.1`） | `14.86 MiB`（峰值 `15.11`） | **`14.69 MiB`**（峰值 **`14.84 MiB`**，85s 仅 `+20 KB`） |
| **常驻集内存 `RSS`（`ps`）** | `140.6 MiB` | `145.1 MiB` | `42.72 MiB` | **`42.22 MiB`**（关窗后）/ `44.95 MiB`（冷启动） |
| **活跃堆内存（Malloc Allocated）** | `33.9 MB` / `219k` 节点 | `23.7 MB` / `145k` 节点 | `5.64 MB` / `29.6k` 节点 | **`5.52 MB`** / **`29.3k`** 节点 |
| **纯后台线程数** | SwiftUI + Concurrency | SwiftUI + Concurrency | Swift Concurrency 线程池 | **仅 `4` 个线程**（零 Swift Concurrency 线程池） |
| **图形与显存（`IOSurface` / GPU / CA）** | `28.5 MB` | `3.55 MB` | `0.13 MB` | **`0.13 MB`**（`0 B` IOSurface，`112 KB` CA，`16 KB` IOAccel） |
| **后台 CPU 占用（`ps` 均值 / `top` 1s）** | `4.5%` / `13.2%–14.2%` | `1.0–3.5%` / `0.7%–1.5%` | `0.1%–0.5%` / `0.2%–0.9%` | **`0.0%–0.6%`** / **`0.2%–1.0%`**（同步 `.minimal` `3.8–4.2 ms`） |
| **纯后台 60s 空闲磁盘写入** | — | — | 每 60s 写 1 次 plist | **`0` 次写入**（仅在面板交接或退出时写 `MPMS` 二进制快照） |
| **内存泄漏检测（`leaks`）** | `0 leaks (0 B)` | `0 leaks (0 B)` | `0 leaks (0 B)` | **`0 leaks (0 B)`**（冷启动 60s 与关窗 105s 均为 0） |

> 关窗后常驻进程物理内存稳定在 `14.67 → 14.58 → 14.59 → 14.69 MiB` 几乎零波动；随时重新打开主面板即可从紧凑 `MPMS` 快照瞬时恢复全部历史曲线与累计耗电（Wh）。

---

## 界面预览

### 功耗总览（浅色模式 / 深色模式）

| 浅色模式 | 深色模式 |
| :---: | :---: |
| ![功耗总览 - 浅色模式](docs/screenshots/overview-light.png) | ![功耗总览 - 深色模式](docs/screenshots/overview-dark.png) |

### 硬件传感详情 & 统计设置

| 硬件与传感 | 统计与设置 |
| :---: | :---: |
| ![硬件与传感](docs/screenshots/hardware.png) | ![统计与设置](docs/screenshots/settings.png) |

---

## 下载与安装

### 方式一：通过 GitHub Releases 下载预编译安装包（推荐）

1. 前往 [GitHub Releases](https://github.com/chenhaoxiang05/MacPowerMonitor/releases) 页面，下载最新版本的安装包（当前最新：`v1.3.0`）：
   - **`MacPowerMonitor-1.3.0-arm64.dmg`**：标准 macOS 磁盘映像安装包（推荐）
   - **`MacPowerMonitor-1.3.0-arm64.zip`**：绿色便携压缩包
   - **`SHA256SUMS.txt`**：安装包 SHA-256 校验文件
2. **安装步骤**：
   - 使用 `.dmg`：双击打开映像文件，将 **`MacPowerMonitor.app`** 拖入右侧的 **`Applications`**（应用程序）文件夹即可。
   - 使用 `.zip`：双击解压后将 **`MacPowerMonitor.app`** 移入 `/Applications` 目录。
3. **（可选）校验文件完整性**：
   ```bash
   shasum -a 256 -c SHA256SUMS.txt
   ```

> [!TIP]
> **关于 macOS Gatekeeper 首次打开提示（自签名应用）**
>
> 本项目发布包采用 Ad-hoc 本地签名（未通过付费 Apple Developer ID 公证）。首次打开时如果 macOS 提示“无法验证开发者”或“已损坏，无法打开”，可任选以下方式之一放行：
> - **方式 A（终端移除隔离属性，最快捷）**：
>   ```bash
>   xattr -cr /Applications/MacPowerMonitor.app
>   ```
> - **方式 B（系统图形界面）**：在「应用程序」文件夹中**右键点击** `MacPowerMonitor.app` → 选择「打开」→ 在弹窗中点击「仍要打开」；若系统拦截，可在「系统设置 → 隐私与安全性」底部点击「仍要打开」。

### 系统要求

- **操作系统**：macOS 14.0 (Sonoma) 及以上
- **处理器架构**：Apple Silicon (`arm64` / M 系列芯片)

---

## 快捷键

| 快捷键 | 功能 |
| :--- | :--- |
| `⌘P` | 暂停 / 恢复实时采样 |
| `⌘K` | 清空当前历史记录 |
| `⌘E` | 导出采样数据为 CSV |
| `⇧⌘E` | 导出采样数据与硬件档案为 JSON |
| `⌘1` – `⌘4` | 快速切换侧边栏标签页（总览 / 进程 / 硬件 / 设置） |

---

## 从源码构建

### 环境要求

- macOS 14.0+（Apple Silicon）
- Swift 6.0+（Xcode 16+ 或配套 Command Line Tools）

### 常用命令

```bash
# 克隆仓库
git clone https://github.com/chenhaoxiang05/MacPowerMonitor.git
cd MacPowerMonitor

# 编译调试版本
swift build

# 运行单元测试与硬件遥测集成测试
swift test

# 构建发布版 .app 应用包（输出至 dist/MacPowerMonitor.app）
./scripts/build_app.sh

# 一键打包完整发布产物（.app + .dmg + .zip + SHA256SUMS.txt，输出至 dist/）
./scripts/package_release.sh
```

---

## 架构概览

项目基于 Swift Package Manager 构建，采用清晰的**四 Target + 双进程**分层架构（零第三方依赖）：底层遥测库 `MacPowerMonitorTelemetry` 彻底剥离 `AppKit` / `SwiftUI`，供外层纯 AppKit 菜单栏常驻进程直接复用；内嵌 `MacPowerMonitorDashboard.app` 按需承载完整 SwiftUI + Swift Charts 主界面：

```text
MacPowerMonitor/
├── Package.swift                                  # Swift 6 Package 定义（4 Products，零外部依赖）
├── Resources/
│   ├── Info.plist                                 # 外层常驻 Agent 元数据（LSUIElement = true）
│   └── DashboardInfo.plist                        # 内嵌主面板 Helper 元数据（LSUIElement = false）
├── scripts/
│   ├── build_app.sh                               # 双可执行构建、otool 链接校验、嵌套 .app 组装与签名
│   └── package_release.sh                         # DMG / ZIP 打包与 SHA-256 校验生成脚本
├── Sources/
│   ├── MacPowerMonitorTelemetry/                  # 无 AppKit / SwiftUI 依赖的核心遥测与模型库
│   │   ├── Models/
│   │   │   └── PowerModels.swift                  # 功耗样本、轻量 PowerHistoryPoint 与硬件模型
│   │   ├── Telemetry/
│   │   │   ├── PowerTelemetryEngine.swift         # 三级按需采样（.minimal/.popover/.full）与对账引擎
│   │   │   ├── IOReportPowerReader.swift          # IOReport SoC CPU/GPU/ANE/DRAM 功耗采集
│   │   │   ├── BatteryAndWallPowerReader.swift    # AppleSmartBattery & PowerTelemetryData 采集
│   │   │   ├── SMCAndThermalReader.swift          # AppleSMC 功率轨、温度探头与风扇采集
│   │   │   └── ProcessAndSystemReader.swift       # 无 AppKit 的 IOAccelerator GPU 与进程归因
│   │   ├── IPC/
│   │   │   ├── AgentSessionBridge.swift           # 紧凑 MPMS 二进制快照（历史/Wh 积分/睡眠保护）与 IPC
│   │   │   └── LaunchAtLoginManager.swift         # 可选开启的纯后台 LaunchAgent 开机自启管理
│   │   └── Services/
│   │       └── ExportService.swift                # 纯数据层 CSV / JSON 格式化导出
│   ├── MacPowerMonitorAgent/
│   │   └── main.swift                             # 零并发纯 GCD + AppKit 状态栏常驻进程（NSStatusItem + NSMenu）
│   ├── MacPowerMonitorCore/                       # SwiftUI 主界面状态与视图库
│   │   ├── Services/
│   │   │   ├── PowerMonitorStore.swift            # 响应式状态管理、环形历史缓存与跨进程同步
│   │   │   └── ExportPanelService.swift           # NSSavePanel 原生导出面板封装
│   │   └── Views/
│   │       ├── MainDashboardView.swift            # 侧边栏导航主视图与高功耗预警横幅
│   │       ├── OverviewView.swift                 # 实时总览卡片、Swift Charts 曲线与子系统拆解
│   │       ├── ProcessEnergyView.swift            # 进程能耗排行视图
│   │       ├── HardwareDetailsView.swift          # 芯片档案、电源电气详情与温度传感器阵列
│   │       ├── SessionSettingsView.swift          # 会话统计、电费参数与菜单栏样式设置
│   │       ├── MenuBarPopoverView.swift           # 快捷实时概览视图组件
│   │       └── Components/PowerDesignSystem.swift # 原生视觉样式与图标缓存组件
│   └── MacPowerMonitorDashboard/
│       └── MacPowerMonitorDashboardApp.swift      # 按需启动的 SwiftUI 主面板 Helper（关窗即退出释放内存）
├── Tests/
│   └── MacPowerMonitorTests/                      # 31 项模型、二进制桥接、睡眠防漂移、开机自启与遥测测试
└── docs/
    └── screenshots/                               # 应用界面预览截图
```

### 遥测采集与对账机制

`PowerTelemetryEngine` 在每次采样时协同调度 4 个只读用户态采集器，无需提权即可完成端到端功耗还原：

1. **`IOReportPowerReader`**：订阅 `Energy Model` 频道，通过采样差分计算 CPU、GPU、ANE、DRAM 等 SoC 子系统瞬时功率。
2. **`SMCAndThermalReader`**：读取 `AppleSMC` 键位，获取实时整机系统功率轨、SoC 封装轨、直流输入电压/电流、多路温度传感器与风扇转速。
3. **`BatteryAndWallPowerReader`**：读取 `IOKit` `AppleSmartBattery` 及 `PowerTelemetryData`，精准区分台式交流直连与笔记本电池充放电状态，并计算适配器损耗与墙插估算功率。
4. **`ProcessAndSystemReader`**：采集芯片核心架构与内存信息、`IOAccelerator` GPU 利用率及活跃进程 CPU 占用，完成进程级能耗归因估算。

---

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
