import SwiftUI
import SSHMonShared

enum WatchColor {
    static let mint = WatchPalette.accent
    static let blue = WatchPalette.flow
    static let secondary = WatchPalette.secondary
    static let warning = WatchPalette.warning
}

@MainActor
private final class WatchFleetUIState: ObservableObject {
    @Published var showSettings = false
    @Published var path: [UUID] = []
}

struct WatchFleetView: View {
    @ObservedObject var model: WatchModel
    @ObservedObject private var link = WatchLink.shared
    @StateObject private var ui = WatchFleetUIState()

    private var companionInstalled: Bool {
        link.isCompanionAppInstalled
    }

    private var phoneReachable: Bool {
        link.isReachable
    }

    var body: some View {
        NavigationStack(path: $ui.path) {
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
                        Text("在 iPhone 打开 SSH Mon 登录账号，手表将通过蓝牙自动完成配对并同步全部服务器")
                            .font(.footnote).foregroundStyle(WatchPalette.secondary)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(
                                    !companionInstalled
                                        ? WatchPalette.warning
                                        : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary.opacity(0.6))
                                )
                                .frame(width: 6, height: 6)
                            Text(
                                !companionInstalled
                                    ? "等待安装手机端 SSH Mon"
                                    : (phoneReachable ? "iPhone 蓝牙可达" : "等待连接 iPhone")
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(
                                !companionInstalled
                                    ? WatchPalette.warning
                                    : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary)
                            )
                        }
                        if !model.message.isEmpty {
                            Label(model.message, systemImage: "exclamationmark.circle")
                                .font(.footnote).foregroundStyle(WatchPalette.warning)
                        }
                        Button {
                            Task { await model.syncNow() }
                        } label: {
                            Label(
                                model.isSyncingManually ? "同步中…" : "立即从 iPhone 同步",
                                systemImage: "iphone.radiowaves.left.and.right"
                            )
                        }
                        .disabled(model.isSyncingManually)
                        Button("体验演示", systemImage: "play") { model.showDemo() }
                    }
                } else {
                    Section {
                        HStack(spacing: 6) {
                            ResourceMark().frame(width: 13, height: 9)
                            Text(model.isDemo ? "组件预览" : model.activeChannel.summaryLabel)
                            Spacer(minLength: 1)
                            Text("\(model.hosts.count)台").monospacedDigit()
                        }.font(.footnote).foregroundStyle(WatchPalette.secondary)
                        if !model.message.isEmpty && !model.isDemo {
                            Label(
                                model.message,
                                systemImage: model.refreshFailed ? "wifi.exclamationmark" : "exclamationmark.circle"
                            )
                            .font(.footnote).foregroundStyle(WatchPalette.warning)
                        }
                        if model.hosts.isEmpty {
                            Text(model.isLoading ? "正在同步服务器…" : "暂无服务器")
                            Text("在 iPhone 或 Mac 添加服务器并开启云端同步后，手表将自动更新。")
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
                            Button { Task { await model.syncNow() } } label: {
                                Label(model.isSyncingManually ? "同步中…" : "立即同步", systemImage: "arrow.clockwise")
                            }.disabled(model.isSyncingManually)
                            if let received = model.lastReceived {
                                Text("同步于 \(WatchFormat.time(received)) · \(model.activeChannel.badgeTitle)")
                                    .font(.footnote).foregroundStyle(WatchPalette.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("服务器")
            .navigationDestination(for: UUID.self) { id in WatchHostDetail(model: model, hostID: id) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("跨端同步状态", systemImage: "dot.radiowaves.left.and.right") { ui.showSettings = true }
                }
            }
            .sheet(isPresented: $ui.showSettings) { WatchSetupView(model: model) }
            .refreshable { await model.syncNow() }
            .onOpenURL { url in
                guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
                      parts.scheme == "sshmon-watch", parts.user == nil, parts.password == nil else { return }
                if parts.host == "settings" { ui.showSettings = true; return }
                guard parts.host == "host",
                      let id = UUID(uuidString: String(parts.path.dropFirst())) else { return }
                if model.hosts.contains(where: { $0.hostID == id }) {
                    ui.path = [id]
                }
                Task {
                    await model.refresh()
                    if model.hosts.contains(where: { $0.hostID == id }) {
                        ui.path = [id]
                    }
                }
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
                        Button { Task { await model.syncNow() } } label: {
                            Label(model.isSyncingManually ? "同步中…" : "立即同步", systemImage: "arrow.clockwise")
                        }.disabled(model.isSyncingManually).frame(maxWidth: .infinity)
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

private struct WatchChannelBadge: View {
    let channel: WatchDataChannel

    private var color: Color {
        switch channel {
        case .iphoneBluetooth: WatchPalette.accent
        case .cloudServer: WatchPalette.flow
        case .cached: WatchPalette.secondary
        }
    }

    private var icon: String {
        switch channel {
        case .iphoneBluetooth: "iphone.radiowaves.left.and.right"
        case .cloudServer: "cloud.fill"
        case .cached: "clock"
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
            Text(channel.badgeTitle)
                .font(.system(size: 10, weight: .semibold, design: .rounded))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color.opacity(0.16), in: Capsule())
    }
}

@MainActor
private final class WatchSetupSheetState: ObservableObject {
    @Published var error = ""
    @Published var confirmDisconnect = false
}

struct WatchSetupView: View {
    @ObservedObject var model: WatchModel
    @ObservedObject private var link = WatchLink.shared
    @Environment(\.dismiss) private var dismiss
    @StateObject private var sheet = WatchSetupSheetState()

    private var companionInstalled: Bool {
        link.isCompanionAppInstalled
    }

    private var phoneReachable: Bool {
        link.isReachable
    }

    var body: some View {
        NavigationStack {
            List {
                if model.configured {
                    Section("当前数据通道") {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                WatchChannelBadge(channel: model.activeChannel)
                                Spacer(minLength: 4)
                                Text("\(model.hosts.count) 台").font(.footnote).monospacedDigit()
                                    .foregroundStyle(WatchPalette.secondary)
                            }
                            Text(model.activeChannel.title)
                                .font(.system(size: 12, weight: .medium))
                            if let received = model.lastReceived {
                                Text("最近更新 \(WatchFormat.time(received))")
                                    .font(.system(size: 10)).foregroundStyle(WatchPalette.secondary)
                            }
                        }.padding(.vertical, 2)
                    }

                    Section("同步链路状态") {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(
                                        !companionInstalled
                                            ? WatchPalette.warning
                                            : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary.opacity(0.6))
                                    )
                                    .frame(width: 6, height: 6)
                                Text("iPhone 蓝牙")
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer(minLength: 2)
                                Text(link.state.watchSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(
                                    !companionInstalled
                                        ? WatchPalette.warning
                                        : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary)
                                )
                            }
                            Text(
                                !companionInstalled
                                    ? "请在配对的 iPhone 上安装相同签名的 SSH Mon"
                                    : (model.lastPhonePushAt.map { "上次蓝牙同步 \(WatchFormat.time($0))" }
                                        ?? (phoneReachable ? "WCSession 通道就绪" : "靠近手机时自动直推"))
                            )
                            .font(.system(size: 10)).foregroundStyle(WatchPalette.secondary)
                        }.padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(model.hasCloudCredential && !model.cloudEndpointHost.isEmpty
                                          ? WatchPalette.flow : WatchPalette.secondary.opacity(0.6))
                                    .frame(width: 6, height: 6)
                                Text("云端聚合")
                                    .font(.system(size: 12, weight: .semibold))
                                Spacer(minLength: 2)
                                Text(model.hasCloudCredential && !model.cloudEndpointHost.isEmpty ? "已就绪" : "未启用")
                                    .font(.system(size: 11))
                                    .foregroundStyle(model.hasCloudCredential && !model.cloudEndpointHost.isEmpty
                                                     ? WatchPalette.flow : WatchPalette.secondary)
                            }
                            Text(
                                !model.cloudEndpointHost.isEmpty
                                ? model.cloudEndpointHost
                                : "在 iPhone 登录云端后自动配置回退地址"
                            )
                            .font(.system(size: 10)).foregroundStyle(WatchPalette.secondary).lineLimit(1)
                        }.padding(.vertical, 2)
                    }

                    if !sheet.error.isEmpty || (!model.message.isEmpty && !model.isDemo) {
                        Section {
                            Label(!sheet.error.isEmpty ? sheet.error : model.message, systemImage: "exclamationmark.circle")
                                .font(.footnote).foregroundStyle(WatchColor.warning)
                        }
                    }

                    Section {
                        Button {
                            sheet.error = ""
                            Task { await model.syncNow() }
                        } label: {
                            Label(model.isSyncingManually ? "同步中…" : "立即同步", systemImage: "arrow.triangle.2.circlepath")
                        }
                        .disabled(model.isSyncingManually)

                        Button {
                            if model.isDemo { model.endDemo() } else { model.showDemo() }
                            dismiss()
                        } label: {
                            Label(model.isDemo ? "退出演示" : "体验演示", systemImage: model.isDemo ? "stop.circle" : "play")
                        }

                        Button("断开并清除手表缓存", role: .destructive) {
                            sheet.confirmDisconnect = true
                        }
                    }

                    Section {
                        Text("日常由 iPhone 蓝牙自动推送多机快照；手机不在身边时自动通过云端只读令牌拉取，表盘复杂功能保持无缝切换。")
                            .font(.footnote).foregroundStyle(WatchColor.secondary)
                    }
                } else {
                    Section("蓝牙零输入配对") {
                        Text("在 iPhone 打开 SSH Mon 登录账号，手表将通过蓝牙自动完成配对并同步全部服务器")
                            .font(.footnote).foregroundStyle(WatchColor.secondary)
                        HStack(spacing: 5) {
                            Circle()
                                .fill(
                                    !companionInstalled
                                        ? WatchPalette.warning
                                        : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary.opacity(0.6))
                                )
                                .frame(width: 6, height: 6)
                            Text(
                                !companionInstalled
                                    ? "等待安装手机端 SSH Mon"
                                    : (phoneReachable ? "iPhone 蓝牙可达" : "等待 iPhone 连接")
                            )
                            .font(.system(size: 11))
                            .foregroundStyle(
                                !companionInstalled
                                    ? WatchPalette.warning
                                    : (phoneReachable ? WatchPalette.accent : WatchPalette.secondary)
                            )
                        }
                    }

                    if !sheet.error.isEmpty || !model.message.isEmpty {
                        Section {
                            Label(!sheet.error.isEmpty ? sheet.error : model.message, systemImage: "exclamationmark.circle")
                                .font(.footnote).foregroundStyle(WatchColor.warning)
                        }
                    }

                    Section {
                        Button {
                            sheet.error = ""
                            Task { await model.syncNow() }
                        } label: {
                            Label(
                                model.isSyncingManually ? "同步中…" : "立即从 iPhone 同步",
                                systemImage: "iphone.radiowaves.left.and.right"
                            )
                        }
                        .disabled(model.isSyncingManually)

                        Button {
                            if model.isDemo { model.endDemo() } else { model.showDemo() }
                            dismiss()
                        } label: {
                            Label(model.isDemo ? "退出演示" : "体验演示", systemImage: model.isDemo ? "stop.circle" : "play")
                        }
                    }
                }

                diagnosticsSection
            }
            .navigationTitle("跨端同步状态")
            .onAppear {
                link.refreshDiagnostics()
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .confirmationDialog("断开并清除手表缓存？", isPresented: $sheet.confirmDisconnect) {
                Button("断开并清除手表缓存", role: .destructive) {
                    do {
                        try model.disconnect()
                        dismiss()
                    } catch {
                        sheet.error = error.localizedDescription
                    }
                }
            }
        }
    }

    private var diagnosticsSection: some View {
        let diag = link.diagnostics
        return Section("连接诊断") {
            diagRow("链路状态", link.state.rawValue)
            diagRow("激活状态", diag.activationState.shortLabel)
            diagRow("手机应用已装", diag.isCompanionAppInstalled.map { $0 ? "是" : "否" } ?? "—")
            diagRow("实时可达", diag.isReachable ? "是" : "否")
            diagRow("待发队列", "\(diag.outstandingUserInfoTransfers)")
            diagStack("本端包名", diag.bundleID.isEmpty ? "—" : diag.bundleID)
            diagStack("配对包名", (diag.companionBundleID?.isEmpty == false) ? diag.companionBundleID! : "—")
            diagRow("Context 收", WatchFormat.time(diag.lastContextReceivedAt))
            diagRow("UserInfo 收", WatchFormat.time(diag.lastUserInfoReceivedAt))
            diagRow("Msg 发/收", "\(WatchFormat.time(diag.lastMessageSentAt))/\(WatchFormat.time(diag.lastMessageReceivedAt))")
            diagStack("最近错误", diag.lastError?.summary ?? "无", warning: diag.lastError != nil)
        }
    }

    private func diagRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(WatchPalette.secondary)
            Spacer(minLength: 4)
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11))
    }

    private func diagStack(_ label: String, _ value: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(WatchPalette.secondary)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(warning ? WatchPalette.warning : WatchPalette.text)
        }
    }
}
