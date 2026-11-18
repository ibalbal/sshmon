import SwiftUI
import ServerMonitorShared

enum WatchColor {
    static let mint = WatchPalette.accent
    static let blue = WatchPalette.flow
    static let secondary = WatchPalette.secondary
    static let warning = WatchPalette.warning
}

struct WatchFleetView: View {
    @ObservedObject var model: WatchModel
    @State private var showSettings = false
    @State private var path: [UUID] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if model.isDemo {
                    Label("演示数据 · 不写入组件", systemImage: "play.circle")
                        .font(.footnote).foregroundStyle(WatchPalette.warning)
                    Button("退出演示") { model.endDemo() }
                }
                if !model.configured && !model.isDemo {
                    Section {
                        ResourceMark().frame(width: 28, height: 18).padding(.vertical, 6)
                        Text("把服务器放上表盘").font(.headline)
                        Text("连接一次，即可在表盘或智能叠放查看 CPU、内存、磁盘和网络。")
                            .font(.footnote).foregroundStyle(WatchPalette.secondary)
                        Button("设置连接", systemImage: "link") { showSettings = true }
                        Button("体验演示", systemImage: "play") { model.showDemo() }
                    }
                } else {
                    Section {
                        HStack(spacing: 6) {
                            ResourceMark().frame(width: 13, height: 9)
                            Text(model.isDemo ? "组件预览" : model.source.title)
                            Spacer(minLength: 1)
                            Text("\(model.hosts.count)台").monospacedDigit()
                        }.font(.footnote).foregroundStyle(WatchPalette.secondary)
                        if model.refreshFailed {
                            Label(model.message, systemImage: "wifi.exclamationmark")
                                .font(.footnote).foregroundStyle(WatchPalette.warning)
                        }
                        if model.hosts.isEmpty {
                            Text(model.isLoading ? "正在读取服务器…" : "暂无服务器")
                            Text(model.source == .mac ? "在 Mac 添加服务器并开始监控，再到这里刷新。" : "检查服务器采集服务，再刷新。")
                                .font(.footnote).foregroundStyle(WatchPalette.secondary)
                        }
                        ForEach(model.orderedHosts) { host in
                            NavigationLink(value: host.hostID) {
                                WatchHostRow(host: host, failed: model.refreshFailed)
                            }.listRowBackground(WatchPalette.surface)
                        }
                    }
                    Section {
                        NavigationLink { WatchWidgetGallery(model: model) } label: {
                            Label("管理组件", systemImage: "square.grid.2x2")
                        }
                        if !model.isDemo {
                            Button { Task { await model.refresh() } } label: {
                                Label(model.isLoading ? "刷新中…" : "刷新", systemImage: "arrow.clockwise")
                            }.disabled(model.isLoading)
                            if let received = model.lastReceived {
                                Text("获取于 \(WatchFormat.time(received))").font(.footnote).foregroundStyle(WatchPalette.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("服务器")
            .navigationDestination(for: UUID.self) { id in WatchHostDetail(model: model, hostID: id) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("连接设置", systemImage: "gearshape") { showSettings = true }
                }
            }
            .sheet(isPresented: $showSettings) { WatchSetupView(model: model) }
            .refreshable { await model.refresh() }
            .onOpenURL { url in
                guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parts.scheme == "servermonitor-watch", parts.user == nil, parts.password == nil else { return }
                if parts.host == "settings" { showSettings = true; return }
                guard parts.host == "host", let id = UUID(uuidString: String(parts.path.dropFirst())),
                      let raw = parts.queryItems?.first(where: { $0.name == "source" })?.value,
                      let source = WatchSource(rawValue: raw) else { return }
                model.activate(source)
                Task { await model.refresh(); path = [id] }
            }
        }
    }
}

private struct WatchHostRow: View {
    let host: HostSnapshot
    let failed: Bool
    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            let stale = failed || host.isStale(at: context.date)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 4) {
                    ResourceMark(color: stale ? WatchPalette.secondary : WatchPalette.accent).frame(width: 10, height: 8)
                    Text(host.name).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    Spacer(minLength: 0)
                    ResourceFingerprint(host: host, stale: stale).frame(width: 23, height: 12)
                }
                ResourceTriplet(host: host, compact: true, stale: stale)
                HStack {
                    WatchStatus(host: host, now: context.date, failed: failed)
                    Spacer(minLength: 2)
                    Text(WatchFormat.time(host.sampledAt)).font(.system(size: 9)).foregroundStyle(WatchPalette.secondary)
                }
            }.padding(.vertical, 4)
        }
    }
}

struct WatchStatus: View {
    let host: HostSnapshot
    let now: Date
    var failed = false
    private var stale: Bool { host.isStale(at: now) }
    private var high: Bool { [host.cpuPercent, host.memoryPercent, host.diskPercent].contains { ($0 ?? 0) >= 90 } }
    private var label: String {
        if failed { return "连接中断 · 旧快照" }
        switch host.status {
        case .connecting: return "正在连接"
        case .disconnected: return "已断开"
        case .error: return "采集失败"
        case .connected: return stale ? "数据过期" : (high ? "资源高占用" : "正常")
        }
    }
    var body: some View {
        Label(label, systemImage: failed || stale || high ? "exclamationmark.circle" : "checkmark.circle")
            .font(.system(size: 10)).foregroundStyle(failed || stale || high ? WatchPalette.warning : WatchPalette.secondary)
    }
}

struct WatchHostDetail: View {
    @ObservedObject var model: WatchModel
    let hostID: UUID
    var body: some View {
        if let host = model.hosts.first(where: { $0.hostID == hostID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if model.isDemo { Text("演示数据").font(.footnote).foregroundStyle(WatchPalette.warning) }
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        VStack(alignment: .leading, spacing: 6) {
                            WatchStatus(host: host, now: context.date, failed: model.refreshFailed)
                            InstrumentWidget(style: .resources, host: host, now: context.date, failed: model.refreshFailed, maximumAge: 30)
                                .frame(height: 116).background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 13))
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("资源轨迹").font(.headline)
                            Spacer()
                            Text("近60秒").font(.footnote).foregroundStyle(WatchPalette.secondary)
                        }
                        ResourceCurve(cpu: host.cpuHistory, memory: host.memoryHistory, stale: model.refreshFailed || host.isStale()).frame(height: 52)
                            .accessibilityLabel("CPU 与内存最近60秒趋势，缺失采样保留中断")
                        HStack(spacing: 12) {
                            Label("CPU", systemImage: "circle.fill").foregroundStyle(WatchPalette.accent)
                            Label("内存", systemImage: "circle.fill").foregroundStyle(WatchPalette.memory)
                        }.font(.system(size: 10))
                    }
                    Divider()
                    detailLine("下载", value: WatchFormat.rate(host.receiveBytesPerSecond), icon: "arrow.down")
                    detailLine("上传", value: WatchFormat.rate(host.sendBytesPerSecond), icon: "arrow.up")
                    detailLine("温度", value: host.temperatureCelsius.map { String(format: "%.0f°C", $0) } ?? "不可用", icon: "thermometer.medium")
                    Divider()
                    if !model.isDemo {
                        Button { model.selectWidgetHost(hostID) } label: {
                            Label(model.isWidgetHost(hostID) ? "组件默认主机" : "设为组件默认主机", systemImage: model.isWidgetHost(hostID) ? "star.fill" : "star")
                        }
                    }
                    NavigationLink { WatchWidgetGallery(model: model) } label: {
                        Label("选择组件样式", systemImage: "square.grid.2x2")
                    }
                    if !model.isDemo {
                        Button { Task { await model.refresh() } } label: {
                            Label(model.isLoading ? "刷新中…" : "刷新", systemImage: "arrow.clockwise")
                        }.disabled(model.isLoading).frame(maxWidth: .infinity)
                    }
                }.padding(.horizontal, 2).padding(.bottom, 12)
            }.navigationTitle(host.name)
        } else { Text("该服务器暂不可用").foregroundStyle(WatchPalette.secondary) }
    }
    private func detailLine(_ label: String, value: String, icon: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Label(label, systemImage: icon).foregroundStyle(WatchPalette.flow)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }.font(.footnote).accessibilityElement(children: .combine)
    }
}

struct WatchWidgetGallery: View {
    @ObservedObject var model: WatchModel
    private var hosts: [HostSnapshot] { WatchDisplayPolicy.fleet(model.hosts) }
    private var selected: HostSnapshot? {
        model.hosts.first(where: { model.isWidgetHost($0.hostID) }) ?? model.orderedHosts.first
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("长按表盘或智能叠放，添加以下组件。长按组件可更换服务器。")
                    .font(.footnote).foregroundStyle(WatchPalette.secondary)
                if model.isDemo { Text("演示预览 · 不改变真实组件").font(.footnote).foregroundStyle(WatchPalette.warning) }
                ForEach(WatchWidgetStyle.allCases) { style in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(style.title).font(.headline)
                        InstrumentWidget(style: style,
                            host: style == .attention ? WatchDisplayPolicy.attentionHost(model.hosts, at: Date()) : selected,
                            hosts: hosts, failed: model.refreshFailed)
                            .frame(height: 86).background(WatchPalette.surface, in: RoundedRectangle(cornerRadius: 13))
                        Text(style.subtitle).font(.system(size: 11)).foregroundStyle(WatchPalette.secondary)
                    }
                }
            }.padding(.horizontal, 2).padding(.bottom, 16)
        }.navigationTitle("组件")
    }
}

struct WatchSetupView: View {
    @ObservedObject var model: WatchModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var token = ""
    @State private var error = ""
    @State private var confirmDisconnect = false
    @State private var source: WatchSource = .mac

    var body: some View {
        NavigationStack {
            Form {
                Section("数据来源") {
                    Picker("连接方式", selection: $source) {
                        ForEach(WatchSource.allCases) { Text($0.title).tag($0) }
                    }.onChange(of: source) { _, value in
                        address = value.savedAddress; token = WatchCredential.read(value); error = ""
                    }
                    TextField(source == .mac ? "http://Mac名称.local:18765" : "https://monitor.example.com", text: $address)
                        .textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityLabel("监控服务地址")
                    SecureField("访问令牌", text: $token).accessibilityLabel("监控服务访问令牌")
                    Text(source == .mac
                         ? "在 Mac 设置 → Apple Watch 中查看地址和令牌。HTTP 仅用于可信局域网。"
                         : "在服务器部署 watch-agent，使用受信任的 HTTPS 证书。手表直接获取指标，无需 Mac 在线。")
                        .font(.footnote).foregroundStyle(WatchColor.secondary)
                }
                if !error.isEmpty { Text(error).font(.footnote).foregroundStyle(WatchColor.warning) }
                Button("保存并连接") {
                    do {
                        try model.configure(source: source, address: address, token: token)
                        token = ""; dismiss()
                        Task { await model.refresh() }
                    } catch { self.error = error.localizedDescription }
                }
                Button(model.isDemo ? "退出演示" : "体验演示") {
                    if model.isDemo { model.endDemo() } else { model.showDemo() }
                    dismiss()
                }
                if model.configured && source == model.source {
                    Button("移除连接", role: .destructive) { confirmDisconnect = true }
                }
                Section {
                    Text("两种连接分别保存。前台每 15 秒读取一次；无法连接时保留最后快照，不承诺后台实时刷新。")
                        .font(.footnote).foregroundStyle(WatchColor.secondary)
                }
            }.navigationTitle("连接设置")
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("完成") { dismiss() } } }
                .onAppear { source = model.source; address = model.address; token = WatchCredential.read(model.source) }
                .confirmationDialog("移除连接和本地快照？", isPresented: $confirmDisconnect) {
                    Button("移除连接", role: .destructive) {
                        do { try model.disconnect(); dismiss() } catch { self.error = error.localizedDescription }
                    }
                }
        }
    }
}

