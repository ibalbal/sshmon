import SwiftUI
import SSHMonCore

struct PanelView: View {
    enum SearchField: Hashable { case containers, processes }

    @Bindable var model: HostState
    var previewActions: PanelPreviewActions?
    var isStandardWindow: Bool
    var showsTrafficLightInset: Bool
    var embeddedInInspector: Bool
    var terminalExpanded: Bool
    var sftpExpanded: Bool
    var terminalCompression: CGFloat
    var visibleColumns: [WorkspaceColumn]
    var swapVisibleColumns: () -> Void
    var setColumnPreset: ([WorkspaceColumn]) -> Void
    var onToggleTerminal: (() -> Void)?
    var onToggleSFTP: (() -> Void)?

    @State var cpuExpanded = false
    @State var networkExpanded = false
    @State var containersExpanded = false
    @State var processesExpanded = false
    @State var processQuery = ""
    @State var containerQuery = ""
    @State var processSort: ResourceSort = .cpu
    @State var containerSort: ResourceSort = .cpu
    @State var runningOnly = false
    @FocusState var searchFocus: SearchField?

    init(
        model: HostState,
        previewActions: PanelPreviewActions? = nil,
        isStandardWindow: Bool = false,
        showsTrafficLightInset: Bool = false,
        embeddedInInspector: Bool = false,
        terminalExpanded: Bool = false,
        sftpExpanded: Bool = false,
        terminalCompression: CGFloat = 0,
        visibleColumns: [WorkspaceColumn] = [.monitor],
        swapVisibleColumns: @escaping () -> Void = {},
        setColumnPreset: @escaping ([WorkspaceColumn]) -> Void = { _ in },
        onToggleTerminal: (() -> Void)? = nil,
        onToggleSFTP: (() -> Void)? = nil
    ) {
        self.model = model; self.previewActions = previewActions
        self.isStandardWindow = isStandardWindow; self.showsTrafficLightInset = showsTrafficLightInset
        self.embeddedInInspector = embeddedInInspector
        self.terminalExpanded = terminalExpanded; self.sftpExpanded = sftpExpanded
        self.terminalCompression = terminalCompression; self.visibleColumns = visibleColumns
        self.swapVisibleColumns = swapVisibleColumns; self.setColumnPreset = setColumnPreset
        self.onToggleTerminal = onToggleTerminal; self.onToggleSFTP = onToggleSFTP
    }

    var workspaceExpanded: Bool { terminalExpanded || sftpExpanded }
    var horizontalInset: CGFloat { 15 - 3 * terminalCompression }
    var demo: Bool { model.isDemo }
    var demoCPU: String { model.demoMaximum ? "100.0%" : "24.6%" }
    var demoMemory: String { model.demoMaximum ? "100.0%" : "38.2%" }
    var demoUpload: String { model.demoMaximum ? "999 MB/s" : "1.2 MB/s" }
    var demoDownload: String { model.demoMaximum ? "999 MB/s" : "8.6 MB/s" }
    var visibleGroups: [[PanelModule]] {
        PanelModuleGrouping.groups(order: model.preferences.moduleOrder, hidden: model.preferences.hiddenModules)
    }
    var memory: LinuxMemoryUsage? { model.snapshot?.memory.flatMap { $0.totalBytes > 0 ? $0 : nil } }

    var body: some View {
        VStack(spacing: 0) {
            if embeddedInInspector { embeddedInspectorHeader } else { header }
            if let denial = model.streamDenial {
                AirTTYConnectionStatusView(
                    state: .streamDenied(denial.reason ?? .notPermitted, .fleet),
                    host: model.server.displayName, denialDetail: denial.detail
                )
                .padding(.horizontal, horizontalInset)
                .padding(.vertical, 8)
            }
            if !embeddedInInspector && model.preferences.compact && previewActions == nil && !workspaceExpanded { compactContent }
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
            if !embeddedInInspector { footer }
        }
        .font(.system(size: 11.5))
        .foregroundStyle(MonitorColor.text)
        .background(embeddedInInspector ? AirTTYPalette.Surface.inspector : MonitorColor.background)
        .clipShape(RoundedRectangle(cornerRadius: (workspaceExpanded || isStandardWindow || embeddedInInspector) ? 0 : 15, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 15, style: .continuous).stroke((workspaceExpanded || isStandardWindow || embeddedInInspector) ? .clear : MonitorColor.border, lineWidth: 0.75))
        .preferredColorScheme(embeddedInInspector ? nil : model.preferences.appearance.colorScheme)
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
                    if !isStandardWindow, let previewActions {
                        Button {
                            previewActions.detach()
                        } label: {
                            Image(systemName: "macwindow")
                                .frame(width: 18, height: 22)
                                .foregroundStyle(MonitorColor.secondary)
                        }.help("在主工作台中打开")
                            .accessibilityLabel("在主工作台中打开")
                    }
                    Menu {
                        if visibleColumns.count >= 2 {
                            Menu("工作台排列顺序") {
                                let normalizedOrder = WorkspaceColumn.normalizedOrder(model.preferences.workspaceColumnOrder)
                                if visibleColumns.count == 2 {
                                    Button { swapVisibleColumns() } label: {
                                        Label("左右互换当前两栏", systemImage: "arrow.left.arrow.right")
                                    }
                                    Divider()
                                }
                                ForEach(Array(WorkspaceColumn.presets.enumerated()), id: \.offset) { _, preset in
                                    let isDefault = preset == WorkspaceColumn.defaultOrder
                                    let title = WorkspaceColumn.presetTitle(preset) + (isDefault ? "（默认）" : "")
                                    Button { setColumnPreset(preset) } label: {
                                        HStack {
                                            Text(title)
                                            if normalizedOrder == preset { Image(systemName: "checkmark") }
                                        }
                                    }
                                }
                            }
                            Divider()
                        }
                        Button("服务器设置…") { model.showSettings?() }
                        if !isStandardWindow, previewActions != nil {
                            Button("复位预览位置") { resetPosition() }
                        }
                    } label: { Image(systemName: "ellipsis").frame(width: 16, height: 22) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                        .help("更多窗口选项").accessibilityLabel("更多窗口选项")
                    if !isStandardWindow, let previewActions {
                        Button { previewActions.dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 10)).frame(width: 20, height: 22)
                        }.help("关闭悬停面板")
                            .accessibilityLabel("关闭悬停面板")
                    }
                }
            }
            HStack(spacing: 5) {
                Text(hostSummary).lineLimit(1).help(hostSummary)
                Spacer(minLength: 2)
                AIApprovalActionBadge(serverID: model.server.id, compact: true)
                if demo {
                    Text(model.demoMaximum ? "DEMO 100%" : "DEMO").font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MonitorColor.copper).fixedSize()
                }
            }.font(.system(size: 10)).foregroundStyle(MonitorColor.secondary)
        }.padding(.horizontal, horizontalInset).padding(.top, showsTrafficLightInset ? 32 : 14).padding(.bottom, 12).buttonStyle(MonitorControlStyle(icon: true))
    }

    var hostSummary: String {
        if demo { return "Ubuntu · 8 核 · 32 GB" }
        guard let host = model.snapshot?.host else { return "SSH · 等待系统信息" }
        return "\(cleanLabel(host.operatingSystem)) · \(host.coreCount) 核" + (memory.map { " · \(MetricFormat.bytes($0.totalBytes))" } ?? "")
    }

    private var footer: some View {
        HStack(spacing: 4) {
            HStack(spacing: 2) {
                if !demo {
                    Button {
                        if model.isMonitoring { model.disconnect() } else { model.connectSelected?() }
                    } label: {
                        Image(systemName: model.isMonitoring ? "stop.fill" : "play.fill")
                            .font(.system(size: 10))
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
        .font(.system(size: 10))
        .lineLimit(1)
        .padding(.horizontal, horizontalInset)
        .padding(.vertical, 5)
        .overlay(alignment: .top) { separator.padding(.horizontal, horizontalInset) }
    }

    private func resetPosition() {
        if let previewActions { previewActions.resetPosition?() } else { model.resetPosition?() }
    }

    var separator: some View { Rectangle().fill(MonitorColor.line).frame(height: 0.5) }
    func chevron(_ expanded: Bool) -> some View { Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.system(size: 10)) }
    func sectionTitle(_ title: String, expanded: Bool) -> some View { HStack(spacing: 4) { Text(title).fontWeight(.medium); chevron(expanded) } }
    func emptyNote(_ text: String) -> some View { Text(text).font(.system(size: 10)).foregroundStyle(MonitorColor.secondary).frame(maxWidth: .infinity, alignment: .leading) }
    @ViewBuilder func moduleNote(_ key: String) -> some View {
        if !demo, let status = model.snapshot?.modules[key], status.availability != .available || status.message?.isEmpty == false {
            emptyNote(model.moduleDescription(key)).help(status.sampledAt.map { "采样于 \($0.formatted())" } ?? "")
        }
    }
    func module<Content: View>(showSeparator: Bool = true, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7, content: content).padding(.vertical, 11).frame(maxWidth: .infinity)
            .overlay(alignment: .bottom) { if showSeparator { separator } }
    }
}
