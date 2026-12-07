import SwiftUI
import SSHMonCore

extension PanelView {
    var embeddedInspectorHeader: some View {
        HStack(spacing: 6) {
            PanelHeaderStatusDot(model: model, terminalExpanded: true)
            Text(hostSummary)
                .font(.system(size: 10.5))
                .foregroundStyle(MonitorColor.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(hostSummary)
            Spacer(minLength: 4)
            if !demo {
                Button {
                    if model.isMonitoring { model.disconnect() } else { model.connectSelected?() }
                } label: {
                    Image(systemName: model.isMonitoring ? "stop.fill" : "play.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(model.isMonitoring ? MonitorColor.copper : MonitorColor.mint)
                }
                .buttonStyle(MonitorControlStyle(icon: true, compact: true))
                .disabled(model.connecting || model.isManagingCredentials || model.isShuttingDown)
                .help(model.isMonitoring ? "断开监控连接" : "开始实时监控")
                .accessibilityLabel(model.isMonitoring ? "断开监控连接" : "开始实时监控")
            }
            Button { toggleHistory() } label: {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 10.5, weight: model.historyVisible ? .semibold : .medium))
                    .foregroundStyle(model.historyVisible ? MonitorColor.mint : MonitorColor.secondary)
            }
            .buttonStyle(MonitorControlStyle(icon: true, compact: true))
            .help(model.historyVisible ? "收起历史曲线" : "查看历史曲线")
            .accessibilityLabel(model.historyVisible ? "收起历史曲线" : "查看历史曲线")
        }
        .padding(.horizontal, horizontalInset)
        .frame(height: 30)
        .overlay(alignment: .bottom) { AirTTYPalette.Border.divider.frame(height: 0.75) }
    }

    func resourceOverview(_ modules: [PanelModule]) -> some View {
        module {
            HStack(alignment: .top, spacing: 14 - 4 * terminalCompression) {
                ForEach(modules, id: \.self) { item in
                    if item == .cpu { cpuOverview.frame(maxWidth: .infinity, alignment: .leading) }
                    else { memoryOverview.frame(maxWidth: .infinity, alignment: .leading) }
                }
            }
            if cpuExpanded { cpuDetails }
            moduleNote("cpu"); moduleNote("temperatures"); moduleNote("memory")
        }
    }

    var cpuSection: some View {
        module { cpuOverview; if cpuExpanded { cpuDetails }; moduleNote("cpu"); moduleNote("temperatures") }
    }

    var memorySection: some View { module { memoryOverview; moduleNote("memory") } }

    var cpuOverview: some View {
        VStack(alignment: .leading, spacing: 7) {
            Button { cpuExpanded.toggle() } label: { sectionTitle("CPU", expanded: cpuExpanded) }
                .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            Text(demo ? demoCPU : MetricFormat.percent(model.snapshot?.cpu?.overallPercent))
                .font(.system(size: 23, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
            Sparkline(points: demo ? demoPoints(model.demoMaximum ? [98,99,100,99,100,100] : [18,17,22,20,25,19,23,26,22,24.6]) : model.cpuHistory,
                      color: MonitorColor.mint, ceiling: 100).frame(height: 23)
            HStack(spacing: 3) {
                let load = model.snapshot?.cpu?.loadAverages.first
                Text(demo ? "负载 0.84" : "负载 " + (load.map { String(format: "%.2f", $0) } ?? "—"))
                    .lineLimit(1).help("1 / 5 / 15 分钟负载：" + (model.snapshot?.cpu?.loadAverages.map { String(format: "%.2f", $0) }.joined(separator: " / ") ?? "尚未采样"))
                if let gpu = model.snapshot?.cpu?.gpuPercent {
                    Text("· GPU \(String(format: "%.0f%%", gpu))")
                        .lineLimit(1)
                        .foregroundStyle(gpu >= 85 ? MonitorColor.copper : MonitorColor.secondary)
                        .help(model.snapshot?.cpu?.gpuMemoryBytes.map { "Apple Silicon GPU 利用率 · 显存占用 \(MetricFormat.bytes($0))" } ?? "Apple Silicon GPU 利用率")
                }
                Spacer(minLength: 2)
                temperatureMenu
            }.font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
        }
    }

    var cpuDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            if demo { Text("每核读数在获得服务器样本后显示").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary) }
            else if let cpu = model.snapshot?.cpu {
                Text("1 / 5 / 15 分钟负载：" + cpu.loadAverages.map { String(format: "%.2f", $0) }.joined(separator: " / "))
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                if let gpu = cpu.gpuPercent {
                    HStack {
                        Text("GPU 核心利用率")
                        Spacer()
                        Text(MetricFormat.percent(gpu) + (cpu.gpuMemoryBytes.map { " · \(MetricFormat.bytes($0))" } ?? ""))
                            .monospacedDigit()
                    }
                    .font(.system(size: 10))
                    .foregroundStyle(MonitorColor.secondary)
                }
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                    ForEach(cpu.perCore.keys.sorted(), id: \.self) { core in
                        HStack { Text(core); Spacer(); Text(MetricFormat.percent(cpu.perCore[core])).monospacedDigit() }
                            .font(.system(size: 10))
                    }
                }
            }
        }.padding(.top, 5)
    }

    var temperatureMenu: some View {
        Menu {
            if model.snapshot?.temperatures.isEmpty ?? true { Text(model.moduleDescription("temperatures")) }
            ForEach(model.snapshot?.temperatures ?? []) { sensor in
                Button("\(cleanLabel(sensor.device)) · \(cleanLabel(sensor.label))") { model.temperatureID = sensor.id }
            }
        } label: {
            HStack(spacing: 3 * (1 - terminalCompression)) {
                Image(systemName: "thermometer.medium")
                    .opacity(1 - terminalCompression)
                    .frame(width: 10 * (1 - terminalCompression)).clipped()
                Text(demo ? "56°C" : (terminalExpanded && model.selectedTemperature == nil ? "—" : temperatureText)).lineLimit(1)
            }
        }
            .menuStyle(.borderlessButton).fixedSize()
            .accessibilityLabel("CPU 温度 " + (demo ? "56°C" : temperatureText))
            .help(model.selectedTemperature.map { cleanLabel($0.device + " · " + $0.label) } ?? model.moduleDescription("temperatures"))
    }

    var temperatureText: String {
        guard let sensor = model.selectedTemperature else { return "不可用" }
        return String(format: "%.0f°C", sensor.celsius)
    }

    var memoryOverview: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text("内存").font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                if let level = memory?.pressureLevel, level >= 2 {
                    Text(level >= 4 ? "压力危急" : "压力偏高")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(level >= 4 ? MonitorColor.coral : MonitorColor.copper)
                }
            }
            Text(demo ? demoMemory : MetricFormat.percent(memory?.usedPercent))
                .font(.system(size: 23, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
            Text(demo ? (model.demoMaximum ? "32 / 32 GB" : "12.2 / 32 GB") : memory.map { "\(MetricFormat.bytes($0.usedBytes)) / \(MetricFormat.bytes($0.totalBytes))" } ?? "—")
                .font(.system(size: 10)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
                .help(demo ? "示例数据" : "可用 \(MetricFormat.bytes(memory?.availableBytes)) · 缓存 \(MetricFormat.bytes(memory?.cachedBytes))")
            usageBar(value: demo ? (model.demoMaximum ? 1 : 0.382) : memory.map { $0.usedPercent / 100 }).padding(.vertical, 2)
            HStack(spacing: 3) {
                Text(demo ? (model.demoMaximum ? "可用 0 B" : "可用 19.8 GB") : "可用 \(MetricFormat.bytes(memory?.availableBytes))")
                Spacer(minLength: 1)
                Text(demo ? "Swap 0 B" : "Swap \(MetricFormat.bytes(memory?.swapUsedBytes))")
            }.font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).lineLimit(1).minimumScaleFactor(0.9)
        }
    }

    var networkSection: some View {
        module {
            HStack(spacing: 9) {
                Button { networkExpanded.toggle() } label: { sectionTitle("网络", expanded: networkExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                Menu {
                    ForEach(model.snapshot?.networks ?? []) { network in Button(cleanLabel(network.name)) { model.selectNetwork(network.name) } }
                } label: { Text(demo ? "eth0" : (model.networkName ?? "接口待检测")).lineLimit(1) }
                    .menuStyle(.borderlessButton).fixedSize().font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                Spacer()
                Text("60 秒").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
            }
            HStack(spacing: 12) {
                rateReadout("arrow.up", text: demo ? demoUpload : MetricFormat.rate(model.selectedNetwork?.transmitBytesPerSecond), color: MonitorColor.mint)
                rateReadout("arrow.down", text: demo ? demoDownload : MetricFormat.rate(model.selectedNetwork?.receiveBytesPerSecond), color: MonitorColor.blue)
            }
            ZStack {
                Sparkline(points: uploadPoints, color: MonitorColor.mint, ceiling: networkCeiling)
                Sparkline(points: downloadPoints, color: MonitorColor.blue, ceiling: networkCeiling)
            }.frame(height: 30).help("所选网卡最近 60 秒上下行；两条曲线使用相同刻度")
            moduleNote("network")
            if networkExpanded, let network = model.selectedNetwork {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(network.addresses, id: \.self) { Text(cleanLabel($0)).textSelection(.enabled) }
                    Text("累计 ↑ \(MetricFormat.bytes(network.transmittedBytes))  ↓ \(MetricFormat.bytes(network.receivedBytes))")
                    Text("错误 ↑ \(network.transmitErrors) / ↓ \(network.receiveErrors) · 丢包 ↑ \(network.transmitDrops) / ↓ \(network.receiveDrops)")
                }.font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
            }
        }
    }

    var uploadPoints: [MetricPoint] { demo ? demoPoints([1,1.3,1.1,1.4,1.2,1.1,1.3,1.2]) : model.uploadHistory }
    var downloadPoints: [MetricPoint] { demo ? demoPoints([5,6,5.5,7,6.4,8.6,7.8,8.6]) : model.downloadHistory }
    var networkCeiling: Double {
        let maximum = (uploadPoints + downloadPoints).compactMap(\.value).filter { $0.isFinite && $0 >= 0 }.max() ?? 1
        return pow(2, ceil(log2(max(1, maximum * 1.1))))
    }

    func rateReadout(_ symbol: String, text: String, color: Color) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 13, weight: .medium)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(color).frame(maxWidth: .infinity, alignment: .leading)
    }

    var diskSection: some View {
        module {
            HStack {
                Text("磁盘").font(.system(size: 11, weight: .semibold))
                Spacer()
                Menu {
                    ForEach(model.snapshot?.volumes ?? []) { volume in Button(cleanLabel(volume.mountPoint)) { model.volumeID = volume.id } }
                } label: {
                    Text(demo ? "根目录" : model.selectedVolume.map { $0.mountPoint == "/" ? "根目录" : cleanLabel($0.mountPoint) } ?? "挂载点")
                        .font(.system(size: 10)).lineLimit(1).truncationMode(.middle)
                }.menuStyle(.borderlessButton).frame(maxWidth: 100).foregroundStyle(MonitorColor.secondary)
                    .help(model.selectedVolume.map { cleanLabel($0.mountPoint) } ?? "选择容量挂载点")
            }
            HStack {
                Text(demo ? (model.demoMaximum ? "已用 240 GB · 总量 240 GB" : "已用 148 GB · 总量 240 GB") : model.selectedVolume.map { "已用 \(MetricFormat.bytes($0.usedBytes)) · 总量 \(MetricFormat.bytes($0.totalBytes))" } ?? model.moduleDescription("volumes"))
                    .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).lineLimit(1).minimumScaleFactor(0.9)
                Spacer(minLength: 4)
                Text(demo ? (model.demoMaximum ? "100%" : "62%") : MetricFormat.percent(model.selectedVolume?.capacityPercent))
                    .font(.system(size: 11, weight: .medium)).monospacedDigit().fixedSize()
            }
            usageBar(value: demo ? (model.demoMaximum ? 1 : 0.62) : model.selectedVolume.map { $0.capacityPercent / 100 })
            HStack(spacing: 10) {
                Menu {
                    ForEach(model.snapshot?.disks ?? []) { disk in Button(cleanLabel(disk.name)) { model.selectDisk(disk.id) } }
                } label: { Text(demo ? "nvme0n1" : (model.selectedDisk?.name ?? (model.snapshot?.modules["disks"]?.availability == .unavailable ? "I/O 不可用" : "设备待检测"))).lineLimit(1).font(.system(size: 10)) }
                    .menuStyle(.borderlessButton).frame(width: 70).foregroundStyle(MonitorColor.secondary).help("选择 IO 块设备")
                ioReadout("读", text: demo ? "18 MB/s" : MetricFormat.rate(model.selectedDisk?.readBytesPerSecond),
                          points: demo ? demoPoints([1,3,2,4,2,5,3,4]) : model.diskReadHistory, color: MonitorColor.mint)
                ioReadout("写", text: demo ? "4.2 MB/s" : MetricFormat.rate(model.selectedDisk?.writeBytesPerSecond),
                          points: demo ? demoPoints([1,1,2,1,3,2,4,3]) : model.diskWriteHistory, color: MonitorColor.copper)
            }.padding(.top, 3)
            moduleNote("disks"); moduleNote("volumes")
        }
    }

    func ioReadout(_ title: String, text: String, points: [MetricPoint], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(title) \(text)").font(.system(size: 10)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.9)
            Sparkline(points: points, color: color).frame(height: 14)
        }.frame(maxWidth: .infinity, alignment: .leading).help("\(title) IO · 最近 60 秒")
    }

    var compactContent: some View {
        VStack(spacing: 10) {
            separator
            HStack(spacing: 8) {
                compactMetric("CPU", value: demo ? demoCPU : MetricFormat.percent(model.snapshot?.cpu?.overallPercent),
                              accent: (model.snapshot?.cpu?.overallPercent ?? 0) >= 85 ? MonitorColor.copper : MonitorColor.mint)
                compactMetric("内存", value: demo ? demoMemory : MetricFormat.percent(memory?.usedPercent),
                              accent: (memory?.usedPercent ?? 0) >= 90 ? MonitorColor.copper : MonitorColor.text)
                compactMetric("温度", value: demo ? "56°C" : temperatureText, accent: MonitorColor.text)
            }
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up").font(.system(size: 10, weight: .semibold))
                    Text(demo ? demoUpload : MetricFormat.rate(model.selectedNetwork?.transmitBytesPerSecond))
                }.foregroundStyle(MonitorColor.mint)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down").font(.system(size: 10, weight: .semibold))
                    Text(demo ? demoDownload : MetricFormat.rate(model.selectedNetwork?.receiveBytesPerSecond))
                }.foregroundStyle(MonitorColor.blue)
            }
            .font(.system(size: 11, weight: .medium)).monospacedDigit().padding(.horizontal, 4)
        }
        .padding(.horizontal, horizontalInset).padding(.bottom, 10)
    }

    func toggleHistory() {
        if model.historyVisible { model.historyVisible = false } else { showHistory() }
    }

    func showHistory() {
        if model.preferences.compact && previewActions == nil { model.updatePreferences { $0.compact = false } }
        model.historyVisible = true; model.refreshStoredHistory()
    }

    var storedHistorySection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Label("本地历史", systemImage: "clock").fontWeight(.medium)
                Spacer()
                Button { model.refreshStoredHistory() } label: { Image(systemName: "arrow.clockwise") }.buttonStyle(MonitorControlStyle()).disabled(model.loadingHistory).accessibilityLabel("刷新历史")
                Button { model.historyVisible = false } label: { Image(systemName: "xmark") }.buttonStyle(MonitorControlStyle()).accessibilityLabel("关闭历史")
            }
            Picker("指标", selection: $model.historyMetric) {
                ForEach(HistoryMetric.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Picker("历史范围", selection: $model.historyPeriod) {
                ForEach(HistoryPeriod.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().onChange(of: model.historyPeriod) { _, _ in model.refreshStoredHistory() }
            StoredHistoryChart(points: model.storedHistory, metric: model.historyMetric, period: model.historyPeriod).frame(height: 100)
            HStack { Text(Date().addingTimeInterval(-model.historyPeriod.duration), style: .time); Spacer(); Text("现在") }
                .font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
            HStack(spacing: 5) {
                if model.loadingHistory { ProgressView().controlSize(.mini) }
                Text(model.historyMessage).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
            }
        }.padding(.vertical, 12).overlay(alignment: .bottom) { separator }
    }

    func usageBar(value: Double?) -> some View {
        GeometryReader { proxy in
            Capsule().fill(MonitorColor.line).overlay(alignment: .leading) {
                if let value, value.isFinite { Capsule().fill(MonitorColor.mint).frame(width: proxy.size.width * min(1, max(0, value))) }
            }.overlay(Capsule().stroke(MonitorColor.line, lineWidth: 0.5))
        }.frame(height: 4).accessibilityHidden(true)
    }

    func compactMetric(_ title: String, value: String, accent: Color = MonitorColor.text) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 10, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            Text(value).font(.system(size: 16.5, weight: .semibold, design: .rounded)).foregroundStyle(accent).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 9).padding(.vertical, 7)
        .background(MonitorColor.line.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    func demoPoints(_ values: [Double]) -> [MetricPoint] {
        HostState.demoSparklinePoints(values, stepSeconds: 3)
    }
}
