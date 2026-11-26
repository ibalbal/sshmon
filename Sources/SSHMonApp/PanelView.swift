import SwiftUI
import SSHMonCore

struct PanelPreviewActions {
    let detach: () -> Void
    let dismiss: () -> Void
    let openTerminal: () -> Void
    var openSFTP: () -> Void = {}
    var resetPosition: (() -> Void)? = nil
}

struct PanelView: View {
    @Bindable var model: HostState
    var previewActions: PanelPreviewActions? = nil
    var isStandardWindow = false
    var showsTrafficLightInset = false
    var terminalExpanded = false
    var sftpExpanded = false
    var terminalCompression: CGFloat = 0
    var visibleColumns: [WorkspaceColumn] = [.monitor]
    var swapVisibleColumns: () -> Void = {}
    var setColumnPreset: ([WorkspaceColumn]) -> Void = { _ in }
    var onToggleTerminal: (() -> Void)? = nil
    var onToggleSFTP: (() -> Void)? = nil
    private var workspaceExpanded: Bool { terminalExpanded || sftpExpanded }
    private var horizontalInset: CGFloat { 15 - 3 * terminalCompression }
    @State private var cpuExpanded = false
    @State private var networkExpanded = false
    @State private var containersExpanded = false
    @State private var processesExpanded = false
    @State private var processQuery = ""
    @State private var containerQuery = ""
    @State private var processSort: ResourceSort = .cpu
    @State private var containerSort: ResourceSort = .cpu
    @State private var runningOnly = false
    private enum SearchField: Hashable { case containers, processes }
    @FocusState private var searchFocus: SearchField?
    private var demo: Bool { model.isDemo }
    private var demoCPU: String { model.demoMaximum ? "100.0%" : "24.6%" }
    private var demoMemory: String { model.demoMaximum ? "100.0%" : "38.2%" }
    private var demoUpload: String { model.demoMaximum ? "999 MB/s" : "1.2 MB/s" }
    private var demoDownload: String { model.demoMaximum ? "999 MB/s" : "8.6 MB/s" }
    private var visibleGroups: [[PanelModule]] {
        PanelModuleGrouping.groups(order: model.preferences.moduleOrder, hidden: model.preferences.hiddenModules)
    }
    private var memory: LinuxMemoryUsage? { model.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil } }

    var body: some View {
        VStack(spacing: 0) {
            header
            if model.preferences.compact && previewActions == nil && !workspaceExpanded { compactContent }
            else {
                ScrollView(showsIndicators: true) {
                    VStack(spacing: 0) {
                        if model.historyVisible { storedHistorySection }
                        if model.hostKeyChanged {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.shield.fill")
                                Text("主机密钥已变化")
                                Spacer(minLength: 4)
                                Button("核对重置…") { model.showSettings?() }
                                    .buttonStyle(.plain)
                                    .underline()
                            }
                            .foregroundStyle(MonitorColor.copper)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.vertical, 8)
                        }
                        if !model.alertMessage.isEmpty {
                            Label(model.alertMessage, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(MonitorColor.copper).font(.system(size: 10)).padding(.vertical, 8)
                        }
                        ForEach(Array(visibleGroups.enumerated()), id: \.offset) { _, group in
                            if group.count == 2 { resourceOverview(group) }
                            else if let module = group.first {
                                switch module {
                                case .cpu: cpuSection
                                case .memory: memorySection
                                case .network: networkSection
                                case .disks: diskSection
                                case .containers: containerSection
                                case .processes: processSection
                                }
                            }
                        }
                        if model.preferences.hiddenModules.count == PanelModule.allCases.count { emptyNote("所有模块已隐藏，可在设置中恢复。") }
                    }.padding(.horizontal, horizontalInset)
                }
            }
            footer
        }
        .font(.system(size: 11.5))
        .foregroundStyle(MonitorColor.text)
        .background(MonitorColor.background)
        .clipShape(RoundedRectangle(cornerRadius: (workspaceExpanded || isStandardWindow) ? 0 : 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke((workspaceExpanded || isStandardWindow) ? .clear : MonitorColor.border, lineWidth: 0.75))
        .preferredColorScheme(model.preferences.appearance.colorScheme)
        .accessibilityElement(children: .contain)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7 - 4 * terminalCompression) {
                PanelHeaderStatusDot(model: model, terminalExpanded: terminalExpanded)
                if previewActions != nil || isStandardWindow {
                    Text(cleanLabel(model.title)).font(.system(size: terminalExpanded ? 13 : 15, weight: .semibold))
                        .lineLimit(1).truncationMode(.middle).help(model.title)
                } else {
                    Menu {
                        ForEach(model.servers) { server in Button(cleanLabel(server.displayName)) { model.selectServer(server.id) } }
                        Divider(); Button("添加服务器…") { model.showSettings?() }
                    } label: {
                        Text(cleanLabel(model.title)).font(.system(size: terminalExpanded ? 13 : 15, weight: .semibold))
                            .lineLimit(1).truncationMode(.middle).help(model.title)
                    }.menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                HStack(spacing: workspaceExpanded ? 1 : 3) {
                    if !isStandardWindow {
                        Button {
                            if let previewActions { previewActions.detach() }
                            else { model.updatePreferences { $0.alwaysOnTop.toggle() } }
                        } label: {
                            Image(systemName: previewActions == nil && model.preferences.alwaysOnTop ? "pin.fill" : "pin")
                                .frame(width: 18, height: 22)
                                .foregroundStyle(previewActions == nil && model.preferences.alwaysOnTop ? MonitorColor.mint : MonitorColor.secondary)
                        }.help(previewActions == nil ? "切换置顶" : "独立显示，保留这个浮窗")
                            .accessibilityLabel(previewActions == nil ? "切换置顶" : "独立显示")
                    }
                    Menu {
                        if visibleColumns.count >= 2 {
                            Menu("工作台排列顺序") {
                                let normalizedOrder = WorkspaceColumn.normalizedOrder(model.preferences.workspaceColumnOrder)
                                if visibleColumns.count == 2 {
                                    Button {
                                        swapVisibleColumns()
                                    } label: {
                                        Label("左右互换当前两栏", systemImage: "arrow.left.arrow.right")
                                    }
                                    Divider()
                                }
                                ForEach(Array(WorkspaceColumn.presets.enumerated()), id: \.offset) { _, preset in
                                    let isDefault = preset == WorkspaceColumn.defaultOrder
                                    let title = WorkspaceColumn.presetTitle(preset) + (isDefault ? "（默认）" : "")
                                    Button {
                                        setColumnPreset(preset)
                                    } label: {
                                        HStack {
                                            Text(title)
                                            if normalizedOrder == preset {
                                                Image(systemName: "checkmark")
                                            }
                                        }
                                    }
                                }
                            }
                            Divider()
                        }
                        Button("服务器设置…") { model.showSettings?() }
                        if !isStandardWindow {
                            Button("复位窗口位置") { resetPosition() }
                        }
                        if previewActions == nil && !isStandardWindow {
                            Button(model.preferences.clickThrough ? "恢复交互" : "启用鼠标穿透") { model.updatePreferences { $0.clickThrough.toggle() } }
                        }
                    } label: { Image(systemName: "ellipsis").frame(width: 16, height: 22) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("更多窗口选项").accessibilityLabel("更多窗口选项")
                    if !isStandardWindow {
                        Button { if let previewActions { previewActions.dismiss() } else { model.hidePanel?() } } label: {
                            Image(systemName: "xmark").font(.system(size: 9)).frame(width: 16, height: 22)
                        }.help(previewActions == nil ? "收纳此浮窗" : "关闭悬停面板")
                            .accessibilityLabel(previewActions == nil ? "收纳此浮窗" : "关闭悬停面板")
                    }
                }
            }
            HStack(spacing: 5) {
                Text(hostSummary).lineLimit(1).help(hostSummary)
                Spacer(minLength: 2)
                if demo {
                    Text(model.demoMaximum ? "DEMO 100%" : "DEMO").font(.system(size: 8, weight: .medium))
                        .foregroundStyle(MonitorColor.copper).fixedSize()
                }
            }.font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
        }.padding(.horizontal, horizontalInset).padding(.top, showsTrafficLightInset ? 32 : 14).padding(.bottom, 12).buttonStyle(MonitorControlStyle(icon: true))
    }

    private var hostSummary: String {
        if demo { return "Ubuntu · 8 核 · 32 GB" }
        guard let host = model.snapshot?.host else { return "SSH · 等待系统信息" }
        return "\(cleanLabel(host.operatingSystem)) · \(host.coreCount) 核" + (memory.map { " · \(MetricFormat.bytes($0.totalBytes))" } ?? "")
    }

    private func resourceOverview(_ modules: [PanelModule]) -> some View {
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
    private var cpuSection: some View {
        module { cpuOverview; if cpuExpanded { cpuDetails }; moduleNote("cpu"); moduleNote("temperatures") }
    }
    private var memorySection: some View { module { memoryOverview; moduleNote("memory") } }
    private var cpuOverview: some View {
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
            }.font(.system(size: 9)).foregroundStyle(MonitorColor.secondary)
        }
    }
    private var cpuDetails: some View {
        VStack(alignment: .leading, spacing: 7) {
            if demo { Text("每核读数在获得服务器样本后显示").font(.system(size: 10)).foregroundStyle(MonitorColor.secondary) }
            else if let cpu = model.snapshot?.cpu {
                Text("1 / 5 / 15 分钟负载：" + cpu.loadAverages.map { String(format: "%.2f", $0) }.joined(separator: " / "))
                    .font(.system(size: 9.5)).foregroundStyle(MonitorColor.secondary)
                if let gpu = cpu.gpuPercent {
                    HStack {
                        Text("GPU 核心利用率")
                        Spacer()
                        Text(MetricFormat.percent(gpu) + (cpu.gpuMemoryBytes.map { " · \(MetricFormat.bytes($0))" } ?? ""))
                            .monospacedDigit()
                    }
                    .font(.system(size: 9.5))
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
    private var temperatureMenu: some View {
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
    private var temperatureText: String {
        guard let sensor = model.selectedTemperature else { return "不可用" }
        return String(format: "%.0f°C", sensor.celsius)
    }
    private var memoryOverview: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 4) {
                Text("内存").font(.system(size: 11, weight: .medium)).foregroundStyle(MonitorColor.secondary)
                if let level = memory?.pressureLevel, level >= 2 {
                    Text(level >= 4 ? "压力危急" : "压力偏高")
                        .font(.system(size: 8.5, weight: .semibold))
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
            }.font(.system(size: 8.5)).foregroundStyle(MonitorColor.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
    }

    private var networkSection: some View {
        module {
            HStack(spacing: 9) {
                Button { networkExpanded.toggle() } label: { sectionTitle("网络", expanded: networkExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                Menu {
                    ForEach(model.snapshot?.networks ?? []) { network in Button(cleanLabel(network.name)) { model.selectNetwork(network.name) } }
                } label: { Text(demo ? "eth0" : (model.networkName ?? "接口待检测")).lineLimit(1) }
                    .menuStyle(.borderlessButton).fixedSize().font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
                Spacer()
                Text("60 秒").font(.system(size: 8.5)).foregroundStyle(MonitorColor.secondary)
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
                }.font(.system(size: 9.5)).foregroundStyle(MonitorColor.secondary)
            }
        }
    }
    private var uploadPoints: [MetricPoint] { demo ? demoPoints([1,1.3,1.1,1.4,1.2,1.1,1.3,1.2]) : model.uploadHistory }
    private var downloadPoints: [MetricPoint] { demo ? demoPoints([5,6,5.5,7,6.4,8.6,7.8,8.6]) : model.downloadHistory }
    private var networkCeiling: Double {
        let maximum = (uploadPoints + downloadPoints).compactMap(\.value).filter { $0.isFinite && $0 >= 0 }.max() ?? 1
        return pow(2, ceil(log2(max(1, maximum * 1.1))))
    }
    private func rateReadout(_ symbol: String, text: String, color: Color) -> some View {
        Label(text, systemImage: symbol).font(.system(size: 13, weight: .medium)).monospacedDigit()
            .lineLimit(1).minimumScaleFactor(0.85).foregroundStyle(color).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var diskSection: some View {
        module {
            HStack {
                Text("磁盘").font(.system(size: 11, weight: .semibold))
                Spacer()
                Menu {
                    ForEach(model.snapshot?.volumes ?? []) { volume in Button(cleanLabel(volume.mountPoint)) { model.volumeID = volume.id } }
                } label: {
                    Text(demo ? "根目录" : model.selectedVolume.map { $0.mountPoint == "/" ? "根目录" : cleanLabel($0.mountPoint) } ?? "挂载点")
                        .font(.system(size: 9)).lineLimit(1).truncationMode(.middle)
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
                } label: { Text(demo ? "nvme0n1" : (model.selectedDisk?.name ?? (model.snapshot?.modules["disks"]?.availability == .unavailable ? "I/O 不可用" : "设备待检测"))).lineLimit(1).font(.system(size: 9)) }
                    .menuStyle(.borderlessButton).frame(width: 70).foregroundStyle(MonitorColor.secondary).help("选择 IO 块设备")
                ioReadout("读", text: demo ? "18 MB/s" : MetricFormat.rate(model.selectedDisk?.readBytesPerSecond),
                          points: demo ? demoPoints([1,3,2,4,2,5,3,4]) : model.diskReadHistory, color: MonitorColor.mint)
                ioReadout("写", text: demo ? "4.2 MB/s" : MetricFormat.rate(model.selectedDisk?.writeBytesPerSecond),
                          points: demo ? demoPoints([1,1,2,1,3,2,4,3]) : model.diskWriteHistory, color: MonitorColor.copper)
            }.padding(.top, 3)
            moduleNote("disks"); moduleNote("volumes")
        }
    }
    private func ioReadout(_ title: String, text: String, points: [MetricPoint], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("\(title) \(text)").font(.system(size: 9.5)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
            Sparkline(points: points, color: color).frame(height: 14)
        }.frame(maxWidth: .infinity, alignment: .leading).help("\(title) IO · 最近 60 秒")
    }

    private var containerSection: some View {
        module {
            HStack(spacing: 7) {
                Button { containersExpanded.toggle() } label: { sectionTitle("容器", expanded: containersExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                let items = model.snapshot?.containers ?? []
                Text(demo ? "18 运行 · 2 停止" : items.isEmpty ? "" : "\(items.filter { $0.state == "running" }.count) 运行 · \(items.filter { $0.state != "running" }.count) 停止")
                    .font(.system(size: 9.5)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                Spacer(minLength: 0)
                Button { containersExpanded = true; searchFocus = .containers } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 20) }
                    .buttonStyle(MonitorControlStyle()).accessibilityLabel("搜索容器")
            }
            if containersExpanded {
                TextField("搜索容器", text: $containerQuery).textFieldStyle(.roundedBorder).font(.system(size: 10))
                    .focused($searchFocus, equals: .containers).onAppear { searchFocus = .containers }
                    .onExitCommand { if containerQuery.isEmpty { containersExpanded = false } else { containerQuery = "" } }
                HStack {
                    Picker("容器排序", selection: $containerSort) { ForEach(ResourceSort.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.labelsHidden().pickerStyle(.segmented)
                    Toggle("仅运行", isOn: $runningOnly).toggleStyle(.checkbox).font(.system(size: 10))
                }
            }
            VStack(spacing: 0) {
                if demo {
                    ForEach(Array(sampleContainers.prefix(containersExpanded ? 100 : 3))) { item in
                        resourceRow(item.name, percent: MetricFormat.percent(item.cpu), memory: MetricFormat.bytes(item.memory), running: item.running)
                            .contextMenu { containerContextMenu(name: item.name, running: item.running) }
                    }
                    if sampleContainers.isEmpty { emptyNote("没有匹配的容器").padding(.vertical, 6) }
                } else {
                    ForEach(Array(filteredContainers.prefix(containersExpanded ? 100 : 3))) { item in
                        resourceRow(cleanLabel(item.name), percent: MetricFormat.percent(item.cpuPercent), memory: MetricFormat.bytes(item.memoryBytes), running: item.state == "running")
                            .help("\(cleanLabel(item.status))（右键可快速查看日志或进入容器终端）")
                            .contextMenu { containerContextMenu(name: item.name, running: item.state == "running") }
                    }
                    if filteredContainers.isEmpty { emptyNote(model.moduleDescription("containers")).padding(.vertical, 6) }
                }
            }
            if !demo, containersExpanded && filteredContainers.count > 100 { emptyNote("显示资源占用最高的 100 项，可通过搜索定位") }
            if model.snapshot?.containers.isEmpty == false { moduleNote("containers") }
        }
    }
    private var sampleContainers: [PanelSampleResource] {
        let samples = [PanelSampleResource(name: "api-server", cpu: 6.8, memory: 680 * 1_048_576),
                       PanelSampleResource(name: "postgres", cpu: 12.4, memory: 2_254_857_830),
                       PanelSampleResource(name: "redis", cpu: 1.6, memory: 128 * 1_048_576),
                       PanelSampleResource(name: "nginx", cpu: 0.4, memory: 42 * 1_048_576, running: false)]
        return samples.filter { (!runningOnly || $0.running) && (containerQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(containerQuery)) }
            .sorted { containerSort == .cpu ? $0.cpu > $1.cpu : $0.memory > $1.memory }
    }

    private var filteredContainers: [LinuxContainerUsage] {
        (model.snapshot?.containers ?? []).filter { (!runningOnly || $0.state == "running") && (containerQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(containerQuery)) }
            .sorted { first, second in
                let a = containerSort == .cpu ? first.cpuPercent ?? -1 : first.memoryBytes.map(Double.init) ?? -1
                let b = containerSort == .cpu ? second.cpuPercent ?? -1 : second.memoryBytes.map(Double.init) ?? -1
                return a == b ? first.id < second.id : a > b
            }
    }

    private var processSection: some View {
        module(showSeparator: false) {
            HStack(spacing: 8) {
                Button { processesExpanded.toggle() } label: { sectionTitle("进程", expanded: processesExpanded) }
                    .buttonStyle(MonitorControlStyle()).font(.system(size: 11, weight: .semibold))
                Menu {
                    ForEach(ResourceSort.allCases, id: \.self) { item in Button(item.rawValue) { processSort = item } }
                } label: { Text(processSort.rawValue).font(.system(size: 10)) }
                    .menuStyle(.borderlessButton).fixedSize().foregroundStyle(MonitorColor.secondary)
                Spacer()
                Button { processesExpanded = true; searchFocus = .processes } label: { Image(systemName: "magnifyingglass").frame(width: 20, height: 20) }
                    .buttonStyle(MonitorControlStyle()).accessibilityLabel("搜索进程")
            }
            if processesExpanded {
                TextField("搜索名称或 PID", text: $processQuery).textFieldStyle(.roundedBorder).font(.system(size: 10))
                    .focused($searchFocus, equals: .processes).onAppear { searchFocus = .processes }
                    .onExitCommand { if processQuery.isEmpty { processesExpanded = false } else { processQuery = "" } }
            }
            VStack(spacing: 0) {
                if demo {
                    ForEach(Array(sampleProcesses.prefix(processesExpanded ? 100 : 3))) { item in
                        resourceRow(item.name, percent: MetricFormat.percent(item.cpu), memory: MetricFormat.bytes(item.memory), running: nil)
                            .contextMenu { processContextMenu(pid: 101, name: item.name) }
                    }
                    if sampleProcesses.isEmpty { emptyNote("没有匹配的进程").padding(.vertical, 6) }
                } else {
                    ForEach(Array(filteredProcesses.prefix(processesExpanded ? 100 : 3))) { process in
                        VStack(alignment: .leading, spacing: 3) {
                            resourceRow(cleanLabel(process.name), percent: MetricFormat.percent(process.cpuPercent), memory: MetricFormat.bytes(process.residentBytes), running: nil)
                            if processesExpanded { Text("PID \(process.pid) · \(cleanLabel(process.state))")
                                .font(.system(size: 9)).foregroundStyle(MonitorColor.secondary).padding(.bottom, 4) }
                        }
                        .help("PID \(process.pid) · \(cleanLabel(process.state))（右键可在终端定位或复制 PID）")
                        .contextMenu { processContextMenu(pid: process.pid, name: process.name) }
                    }
                    if filteredProcesses.isEmpty { emptyNote(model.moduleDescription("processes")).padding(.vertical, 6) }
                }
            }
            if !demo, processesExpanded && filteredProcesses.count > 100 { emptyNote("显示资源占用最高的 100 项，可通过搜索定位") }
            if model.snapshot?.processes.isEmpty == false { moduleNote("processes") }
        }
    }
    private var sampleProcesses: [PanelSampleResource] {
        let samples = [PanelSampleResource(name: "postgres", cpu: 12.4, memory: 2_254_857_830),
                       PanelSampleResource(name: "api-server", cpu: 6.8, memory: 680 * 1_048_576),
                       PanelSampleResource(name: "kernel", cpu: 0.9, memory: 48 * 1_048_576)]
        return samples.filter { processQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(processQuery) }
            .sorted { processSort == .cpu ? $0.cpu > $1.cpu : $0.memory > $1.memory }
    }

    private var filteredProcesses: [LinuxProcessUsage] {
        (model.snapshot?.processes ?? []).filter { processQuery.isEmpty || $0.name.localizedCaseInsensitiveContains(processQuery) || String($0.pid).contains(processQuery) }
            .sorted { first, second in
                let a = processSort == .cpu ? first.cpuPercent ?? -1 : Double(first.residentBytes)
                let b = processSort == .cpu ? second.cpuPercent ?? -1 : Double(second.residentBytes)
                return a == b ? first.pid < second.pid : a > b
            }
    }

    @ViewBuilder
    private func containerContextMenu(name: String, running: Bool) -> some View {
        let trimmed = cleanLabel(name)
        let escaped = SSHShellView.shellEscapePath(trimmed)
        Button {
            dispatchTerminalCommand("docker logs -f --tail 100 \(escaped)", execute: true)
        } label: {
            Label("在终端查看实时日志", systemImage: "doc.text.magnifyingglass")
        }
        if running {
            Button {
                dispatchTerminalCommand("docker exec -it \(escaped) /bin/sh", execute: true)
            } label: {
                Label("进入容器终端 (/bin/sh)", systemImage: "terminal")
            }
        }
        Button {
            dispatchTerminalCommand("docker restart \(escaped)", execute: false)
        } label: {
            Label("预填重启容器命令（不立即回车）", systemImage: "arrow.clockwise")
        }
        Divider()
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(trimmed, forType: .string)
        } label: {
            Label("复制容器名称", systemImage: "doc.on.doc")
        }
    }

    @ViewBuilder
    private func processContextMenu(pid: Int, name: String) -> some View {
        let trimmed = cleanLabel(name)
        Button {
            dispatchTerminalCommand("ps -fp \(pid)", execute: true)
        } label: {
            Label("在终端查看进程详情 (PID \(pid))", systemImage: "magnifyingglass")
        }
        Button {
            dispatchTerminalCommand("kill \(pid)", execute: false)
        } label: {
            Label("预填结束进程命令（kill \(pid)，不立即回车）", systemImage: "xmark.octagon")
        }
        Divider()
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString("\(pid)", forType: .string)
        } label: {
            Label("复制 PID (\(pid))", systemImage: "number")
        }
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(trimmed, forType: .string)
        } label: {
            Label("复制进程名称", systemImage: "doc.on.doc")
        }
    }

    private func dispatchTerminalCommand(_ command: String, execute: Bool) {
        model.runInTerminal?(command, execute)
    }

    private var compactContent: some View {
        VStack(spacing: 10) {
            separator
            HStack(spacing: 8) {
                compactMetric(
                    "CPU",
                    value: demo ? demoCPU : MetricFormat.percent(model.snapshot?.cpu?.overallPercent),
                    accent: (model.snapshot?.cpu?.overallPercent ?? 0) >= 85 ? MonitorColor.copper : MonitorColor.mint
                )
                compactMetric(
                    "内存",
                    value: demo ? demoMemory : MetricFormat.percent(memory?.usedPercent),
                    accent: (memory?.usedPercent ?? 0) >= 90 ? MonitorColor.copper : MonitorColor.text
                )
                compactMetric(
                    "温度",
                    value: demo ? "56°C" : temperatureText,
                    accent: MonitorColor.text
                )
            }
            HStack(spacing: 12) {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.up").font(.system(size: 9.5, weight: .semibold))
                    Text(demo ? demoUpload : MetricFormat.rate(model.selectedNetwork?.transmitBytesPerSecond))
                }
                .foregroundStyle(MonitorColor.mint)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: "arrow.down").font(.system(size: 9.5, weight: .semibold))
                    Text(demo ? demoDownload : MetricFormat.rate(model.selectedNetwork?.receiveBytesPerSecond))
                }
                .foregroundStyle(MonitorColor.blue)
            }
            .font(.system(size: 11, weight: .medium))
            .monospacedDigit()
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, horizontalInset)
        .padding(.bottom, 10)
    }

    private var footer: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                if !demo {
                    Button {
                        if model.isMonitoring { model.disconnect() } else { model.connectSelected?() }
                    } label: {
                        Image(systemName: model.isMonitoring ? "stop.fill" : "play.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(model.isMonitoring ? MonitorColor.copper : MonitorColor.mint)
                    }
                    .buttonStyle(FooterIconButtonStyle())
                    .disabled(model.connecting || model.isManagingCredentials || model.isShuttingDown)
                    .help(model.isMonitoring ? "断开监控连接" : "开始实时监控")
                    .accessibilityLabel(model.isMonitoring ? "断开监控连接" : "开始实时监控")
                }

                Button {
                    if let onToggleTerminal { onToggleTerminal() }
                    else if let previewActions { previewActions.openTerminal() }
                    else { model.openTerminal?() }
                } label: {
                    Image(systemName: terminalExpanded ? "terminal.fill" : "terminal")
                        .font(.system(size: 10.5, weight: terminalExpanded ? .semibold : .medium))
                        .foregroundStyle(terminalExpanded ? MonitorColor.mint : MonitorColor.secondary)
                }
                .buttonStyle(FooterIconButtonStyle(active: terminalExpanded))
                .help(
                    terminalExpanded
                        ? ((sftpExpanded || !isStandardWindow) ? "收起 SSH 终端面板" : "SSH 终端已打开")
                        : (model.isDemo ? "预览 SSH 终端" : "打开此服务器的 SSH 终端")
                )
                .accessibilityLabel(terminalExpanded ? "SSH 终端（已打开）" : "打开 \(cleanLabel(model.title)) SSH 终端")

                Button {
                    if let onToggleSFTP { onToggleSFTP() }
                    else if let previewActions { previewActions.openSFTP() }
                    else { model.openSFTP?() }
                } label: {
                    Image(systemName: sftpExpanded ? "folder.fill" : "folder")
                        .font(.system(size: 10.5, weight: sftpExpanded ? .semibold : .medium))
                        .foregroundStyle(sftpExpanded ? MonitorColor.mint : MonitorColor.secondary)
                }
                .buttonStyle(FooterIconButtonStyle(active: sftpExpanded))
                .help(
                    sftpExpanded
                        ? ((terminalExpanded || !isStandardWindow) ? "收起 SFTP 文件面板" : "SFTP 文件管理已打开")
                        : (model.isDemo ? "预览 SFTP 文件管理" : "打开此服务器的 SFTP 文件管理")
                )
                .accessibilityLabel(sftpExpanded ? "SFTP 文件管理（已打开）" : "打开 \(cleanLabel(model.title)) SFTP 文件管理")

                Button { toggleHistory() } label: {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 10.5, weight: model.historyVisible ? .semibold : .medium))
                        .foregroundStyle(model.historyVisible ? MonitorColor.mint : MonitorColor.secondary)
                }
                .buttonStyle(FooterIconButtonStyle(active: model.historyVisible))
                .help(model.historyVisible ? "收起历史曲线" : "查看 CPU / 内存历史曲线")
                .accessibilityLabel(model.historyVisible ? "收起历史曲线" : "查看历史曲线")
            }
            .fixedSize()

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                if !model.diagnostic.isEmpty {
                    Image(systemName: "exclamationmark.circle")
                        .foregroundStyle(MonitorColor.copper)
                        .help(model.diagnostic)
                        .accessibilityLabel(model.diagnostic)
                }
                if !model.persistenceWarning.isEmpty {
                    Image(systemName: "externaldrive.badge.exclamationmark")
                        .foregroundStyle(MonitorColor.copper)
                        .help(model.persistenceWarning)
                        .accessibilityLabel(model.persistenceWarning)
                }
                PanelFooterTimestamp(
                    model: model,
                    compactStatus: workspaceExpanded || previewActions == nil
                )
                if previewActions == nil && !workspaceExpanded && !isStandardWindow {
                    Button { model.updatePreferences { $0.compact.toggle() } } label: {
                        HStack(spacing: 3) {
                            Text(model.preferences.compact ? "展开" : "收起")
                            chevron(!model.preferences.compact)
                        }
                    }
                    .buttonStyle(MonitorControlStyle())
                    .accessibilityLabel(model.preferences.compact ? "展开面板" : "收起面板")
                }
            }
        }
        .font(.system(size: 9.5))
        .lineLimit(1)
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 5)
        .overlay(alignment: .top) { separator.padding(.horizontal, horizontalInset) }
    }

    private func resetPosition() {
        if let previewActions { previewActions.resetPosition?() } else { model.resetPosition?() }
    }
    private var separator: some View { Rectangle().fill(MonitorColor.line).frame(height: 0.5) }
    private func toggleHistory() {
        if model.historyVisible {
            model.historyVisible = false
        } else {
            showHistory()
        }
    }
    private func showHistory() {
        if model.preferences.compact && previewActions == nil { model.updatePreferences { $0.compact = false } }
        model.historyVisible = true; model.refreshStoredHistory()
    }
    private var storedHistorySection: some View {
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
            StoredHistoryChart(points: model.storedHistory, metric: model.historyMetric, period: model.historyPeriod)
                .frame(height: 100)
            HStack { Text(Date().addingTimeInterval(-model.historyPeriod.duration), style: .time); Spacer(); Text("现在") }
                .font(.system(size: 8.5)).foregroundStyle(MonitorColor.secondary)
            HStack(spacing: 5) {
                if model.loadingHistory { ProgressView().controlSize(.mini) }
                Text(model.historyMessage).font(.system(size: 9)).foregroundStyle(MonitorColor.secondary)
            }
        }.padding(.vertical, 12).overlay(alignment: .bottom) { separator }
    }
    private func chevron(_ expanded: Bool) -> some View { Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 8)) }
    private func sectionTitle(_ title: String, expanded: Bool) -> some View { HStack(spacing: 4) { Text(title).fontWeight(.medium); chevron(expanded) } }
    private func emptyNote(_ text: String) -> some View { Text(text).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).frame(maxWidth: .infinity, alignment: .leading) }
    @ViewBuilder private func moduleNote(_ key: String) -> some View {
        if !demo, let status = model.snapshot?.modules[key], status.availability != .available || status.message?.isEmpty == false {
            emptyNote(model.moduleDescription(key)).help(status.sampledAt.map { "采样于 \($0.formatted())" } ?? "")
        }
    }
    private func module<Content: View>(showSeparator: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content).padding(.vertical, 11).frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) { if showSeparator { separator } }
    }
    private func usageBar(value: Double?) -> some View {
        GeometryReader { proxy in
            Capsule().fill(MonitorColor.line).overlay(alignment: .leading) {
                if let value, value.isFinite { Capsule().fill(MonitorColor.mint).frame(width: proxy.size.width * min(1, max(0, value))) }
            }.overlay(Capsule().stroke(MonitorColor.line, lineWidth: 0.5))
        }.frame(height: 4).accessibilityHidden(true)
    }
    private func resourceRow(_ name: String, percent: String, memory: String, running: Bool?) -> some View {
        HStack(spacing: 7) {
            if let running { Circle().fill(running ? MonitorColor.mint : MonitorColor.secondary).frame(width: 5, height: 5) }
            Text(name).lineLimit(1).truncationMode(.middle); Spacer(minLength: 3)
            Text(percent).monospacedDigit().frame(width: 49, alignment: .trailing)
            Text(memory).monospacedDigit().frame(width: 65, alignment: .trailing).foregroundStyle(MonitorColor.secondary)
        }.font(.system(size: 11)).frame(height: 23).help(name)
    }
    private func compactMetric(_ title: String, value: String, accent: Color = MonitorColor.text) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(MonitorColor.secondary)
            Text(value)
                .font(.system(size: 16.5, weight: .semibold, design: .rounded))
                .foregroundStyle(accent)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .background(MonitorColor.line.opacity(0.45), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }
    private func demoPoints(_ values: [Double]) -> [MetricPoint] {
        HostState.demoSparklinePoints(values, stepSeconds: 3)
    }
}

struct PanelHeaderStatusDot: View {
    var model: HostState
    var terminalExpanded: Bool = false

    static func shouldRunPeriodicTimer(for model: HostState) -> Bool {
        model.isMonitoring && !model.isDemo
    }

    var body: some View {
        if Self.shouldRunPeriodicTimer(for: model) {
            TimelineView(.periodic(from: .now, by: 2.0)) { context in
                dot(at: context.date)
            }
        } else {
            dot(at: nil)
        }
    }

    private func dot(at date: Date?) -> some View {
        let label = model.isDemo ? "演示数据" : model.connectionMessage
        let helpText = terminalExpanded ? "\(cleanLabel(model.title)) · \(label)" : label
        return Circle()
            .fill(statusColor(at: date))
            .frame(width: 6, height: 6)
            .help(helpText)
            .accessibilityLabel(label)
    }

    private func statusColor(at date: Date?) -> Color {
        if model.isDemo { return MonitorColor.copper }
        if model.connecting { return MonitorColor.copper }
        if model.isMonitoring {
            guard let date else { return MonitorColor.mint }
            return model.isStale(at: date) ? MonitorColor.copper : MonitorColor.mint
        }
        return .gray
    }
}

struct PanelFooterTimestamp: View {
    var model: HostState
    var compactStatus: Bool

    static func shouldRunPeriodicTimer(for model: HostState) -> Bool {
        model.isMonitoring && !model.isDemo
    }

    var body: some View {
        if model.isDemo {
            Text("DEMO")
                .foregroundStyle(MonitorColor.copper)
                .help("DEMO · 静态示例数据")
        } else if Self.shouldRunPeriodicTimer(for: model) {
            TimelineView(.periodic(from: .now, by: 2.0)) { context in
                liveLabel(at: context.date)
            }
        } else if model.isWaitingToRetry {
            HStack(spacing: 4) {
                Text(model.connectionMessage)
                    .foregroundStyle(MonitorColor.copper)
                    .truncationMode(.tail)
                    .help(model.connectionMessage)
                Button("重试") { model.connectSelected?() }
                    .buttonStyle(.plain)
                    .underline()
                    .foregroundStyle(MonitorColor.mint)
                    .fixedSize()
                    .help("立即重新连接")
            }
        } else if model.connecting {
            Text("连接中…")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        } else if let sampledAt = model.lastChecked {
            let timeText = sampledAt.formatted(date: .omitted, time: .shortened)
            Text(compactStatus ? "过期 · \(timeText)" : "已过期 · \(timeText) 采样")
                .monospacedDigit()
                .foregroundStyle(MonitorColor.copper)
                .help(model.connectionMessage)
        } else {
            Text("未监控")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        }
    }

    @ViewBuilder
    private func liveLabel(at date: Date) -> some View {
        if let sampledAt = model.lastChecked {
            let seconds = max(0, Int(date.timeIntervalSince(sampledAt)))
            let stale = model.isStale(at: date)
            Text(
                compactStatus
                    ? "\(stale ? "过期 · " : "")\(seconds)s 前"
                    : "\(stale ? "已过期 · " : "")\(seconds) 秒前采样"
            )
            .monospacedDigit()
            .foregroundStyle(stale ? MonitorColor.copper : MonitorColor.secondary)
            .help(model.connectionMessage)
        } else {
            Text("监控中")
                .foregroundStyle(MonitorColor.secondary)
                .help(model.connectionMessage)
        }
    }
}

private struct FooterIconButtonStyle: ButtonStyle {
    var active = false
    @Environment(\.isEnabled) private var enabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false
    @FocusState private var focused: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(width: 22, height: 22)
            .background(
                configuration.isPressed
                    ? (active ? MonitorColor.mint.opacity(0.24) : MonitorColor.secondary.opacity(0.22))
                    : hovered && enabled
                        ? (active ? MonitorColor.mint.opacity(0.20) : MonitorColor.secondary.opacity(0.11))
                        : (active ? MonitorColor.mint.opacity(0.14) : .clear),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(focused ? MonitorColor.mint : .clear, lineWidth: 1.5)
            }
            .focused($focused)
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .opacity(enabled ? 1 : 0.4)
            .onHover { hovered = $0 }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

private struct PanelSampleResource: Identifiable {
    let name: String
    let cpu: Double
    let memory: UInt64
    var running = true
    var id: String { name }
}

struct Sparkline: View {
    let points: [MetricPoint]
    let color: Color
    var ceiling: Double? = nil
    var lineWidth: CGFloat = 1.4
    var showBaseline: Bool = true

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            if showBaseline {
                let baselineY = size.height - (size.height <= 16 ? 1.0 : 1.5)
                var baseline = Path()
                baseline.move(to: CGPoint(x: 0, y: baselineY))
                baseline.addLine(to: CGPoint(x: size.width, y: baselineY))
                context.stroke(baseline, with: .color(MonitorColor.line), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
            }

            let validPoints = points.compactMap { point -> (date: Date, value: Double)? in
                guard let value = point.value, value.isFinite else { return nil }
                return (point.date, value)
            }
            guard let end = validPoints.last?.date else { return }

            // Round variable-rate scales to a stable power of two; CPU uses 100%.
            let observed = max(validPoints.map(\.value).max() ?? 1, 1)
            let maximum = max(ceiling ?? pow(2, ceil(log2(observed * 1.1))), .ulpOfOne)
            let topPad: CGFloat = size.height <= 16 ? 1.5 : 2.0
            let bottomY = size.height - (size.height <= 16 ? 1.2 : 2.0)
            let usableHeight = max(2, bottomY - topPad)

            var segments: [[CGPoint]] = []
            var currentSegment: [CGPoint] = []
            var previousDate: Date?

            for point in points {
                guard let value = point.value, value.isFinite else {
                    if !currentSegment.isEmpty { segments.append(currentSegment); currentSegment = [] }
                    previousDate = nil
                    continue
                }
                let age = end.timeIntervalSince(point.date)
                guard age <= 60 else { continue }
                let position = CGPoint(
                    x: size.width * max(0, 1 - age / 60),
                    y: bottomY - usableHeight * min(1, max(0, value / maximum))
                )
                if let previousDate, point.date.timeIntervalSince(previousDate) <= 6 {
                    currentSegment.append(position)
                } else {
                    if !currentSegment.isEmpty { segments.append(currentSegment) }
                    currentSegment = [position]
                }
                previousDate = point.date
            }
            if !currentSegment.isEmpty { segments.append(currentSegment) }

            let fillGradient = Gradient(colors: [color.opacity(0.22), color.opacity(0.0)])
            let dotRadius = max(1.3, lineWidth * 1.2)
            for segment in segments {
                if segment.count >= 2, let first = segment.first, let last = segment.last {
                    var area = Path()
                    area.move(to: CGPoint(x: first.x, y: bottomY))
                    for pt in segment { area.addLine(to: pt) }
                    area.addLine(to: CGPoint(x: last.x, y: bottomY))
                    area.closeSubpath()
                    context.fill(area, with: .linearGradient(fillGradient, startPoint: CGPoint(x: 0, y: topPad), endPoint: CGPoint(x: 0, y: bottomY)))

                    var line = Path()
                    line.move(to: first)
                    for pt in segment.dropFirst() { line.addLine(to: pt) }
                    context.stroke(line, with: .color(color), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round, lineJoin: .round))
                } else if let single = segment.first {
                    let dotX = min(max(dotRadius, single.x), max(dotRadius, size.width - dotRadius))
                    let dotY = min(max(dotRadius, single.y), max(dotRadius, size.height - dotRadius))
                    let dot = Path(ellipseIn: CGRect(x: dotX - dotRadius, y: dotY - dotRadius, width: dotRadius * 2, height: dotRadius * 2))
                    context.fill(dot, with: .color(color))
                }
            }
        }.accessibilityHidden(true)
    }
}

