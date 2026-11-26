import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

struct MonitorDockView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: MonitorDockSession
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var selection
    @State private var draggedServerID: UUID?
    @State private var staleHostIDs: Set<UUID> = []
    private var cornerRadius: CGFloat { model.dockPreferences.expanded ? 14 : 20 }
    private var selectedID: UUID? { session.previewID ?? session.currentID }
    private var servers: [ServerDefinition] { session.visibleServers }
    private var canDragReorder: Bool { session.query.isEmpty && !session.alertsOnly && servers.count > 1 }
    var body: some View {
        Group {
            if model.dockPreferences.expanded { expanded }
            else { collapsed }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(MonitorColor.text).background(MonitorColor.background)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
            .overlay { RoundedRectangle(cornerRadius: cornerRadius).strokeBorder(MonitorColor.border, lineWidth: 0.75) }
            .preferredColorScheme(model.appAppearance.colorScheme)
            .onHover { session.pointer(dock: $0) }
            .contextMenu { dockMenu }
            .task(id: anyLiveMonitoring) {
                let initial = computeStaleHostIDs()
                if staleHostIDs != initial {
                    staleHostIDs = initial
                    if session.alertsOnly {
                        session.objectWillChange.send()
                    }
                }
                guard anyLiveMonitoring else { return }
                while !Task.isCancelled {
                    do {
                        try await Task.sleep(for: .seconds(3))
                    } catch {
                        break
                    }
                    guard !Task.isCancelled else { break }
                    let next = computeStaleHostIDs()
                    if staleHostIDs != next {
                        staleHostIDs = next
                        if session.alertsOnly {
                            session.objectWillChange.send()
                        }
                    }
                }
            }
    }

    private var anyLiveMonitoring: Bool {
        !model.isDemo && model.servers.contains { model.states[$0.id]?.isMonitoring == true }
    }

    private func computeStaleHostIDs(at date: Date = Date()) -> Set<UUID> {
        MonitorDockAlertEvaluator.staleHostIDs(
            servers: model.servers,
            states: model.states,
            isDemo: model.isDemo,
            at: date
        )
    }

    private var expanded: some View {
        let _ = staleHostIDs
        let evalDate = Date()
        let alertCount = MonitorDockAlertEvaluator.alertCount(
            servers: model.servers,
            states: model.states,
            isDemo: model.isDemo,
            at: evalDate
        )
        return VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("服务器").font(.system(size: 14, weight: .semibold))
                Text("\(model.servers.count) 台").font(.system(size: 11)).foregroundStyle(MonitorColor.secondary)
                if model.isDemo { Text("DEMO").font(.system(size: 7, weight: .medium)).foregroundStyle(MonitorColor.copper) }
                Spacer(minLength: 0)
                if alertCount > 0 || session.alertsOnly {
                    Button { session.alertsOnly.toggle() } label: {
                        Label(session.alertsOnly ? "仅看异常" : "\(alertCount) 台异常", systemImage: session.alertsOnly ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .font(.system(size: 10, weight: .medium)).fixedSize().padding(.horizontal, 7).padding(.vertical, 4)
                            .foregroundStyle(session.alertsOnly ? MonitorColor.background : MonitorColor.copper)
                            .background(session.alertsOnly ? MonitorColor.copper : MonitorColor.copper.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    }.buttonStyle(MonitorControlStyle()).help(session.alertsOnly ? "清除异常筛选，显示全部服务器" : "只看异常服务器")
                        .accessibilityLabel(session.alertsOnly ? "异常筛选已开启，点击清除" : "只看异常服务器")
                }
                DockIconButton(title: "收起并轮播", symbol: "chevron.down", action: session.toggleExpanded)
            }.padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(MonitorColor.secondary)
                TextField("搜索服务器", text: $session.query, prompt: Text("搜索服务器").foregroundStyle(MonitorColor.secondary))
                    .textFieldStyle(.plain).onExitCommand {
                        if session.query.isEmpty { session.dismiss() } else { session.query = "" }
                    }
                if !session.query.isEmpty {
                    Button { session.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(MonitorControlStyle(icon: true)).accessibilityLabel("清除搜索")
                }
            }.font(.system(size: 11)).padding(.horizontal, 10).frame(height: 32)
                .background(MonitorColor.line.opacity(0.5), in: RoundedRectangle(cornerRadius: 7))
                .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(MonitorColor.line) }
                .padding(.horizontal, 14).padding(.bottom, 10)
            if session.alertsOnly {
                HStack {
                    Label("正在仅显示异常服务器", systemImage: "line.3.horizontal.decrease.circle.fill")
                    Spacer(minLength: 0)
                    Button("清除") { session.alertsOnly = false }.buttonStyle(.plain).fontWeight(.medium)
                }.font(.system(size: 10)).foregroundStyle(MonitorColor.copper)
                    .padding(.horizontal, 14).padding(.bottom, 10)
            }
            DockTableHeader(columns: .expanded, showsSelection: true).padding(.bottom, 8)
            Divider().overlay(MonitorColor.line).padding(.horizontal, 14)
            ScrollViewReader { reader in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(spacing: 3) {
                        ForEach(servers) { server in
                            if let state = model.states[server.id] {
                                let row = DockServerRow(state: state, isMarkedStale: staleHostIDs.contains(server.id), selected: selectedID == server.id, selection: selection,
                                              favorite: model.dockPreferences.favorites.contains(server.id),
                                              terminalOpen: model.workspaceTerminalOpenHostIDs.contains(server.id) || session.terminalOpenHostIDs.contains(server.id),
                                              sftpOpen: model.workspaceSFTPOpenHostIDs.contains(server.id) || session.sftpOpenHostIDs.contains(server.id),
                                              open: { session.open(server.id) },
                                              openTerminal: { session.openTerminal(server.id) },
                                              openSFTP: { session.openSFTP(server.id) },
                                              hover: { session.hover(server.id, entered: $0) })
                                    .contextMenu { serverMenu(server, state: state) }
                                    .id(server.id)

                                if canDragReorder {
                                    row
                                        .onDrag {
                                            draggedServerID = server.id
                                            return NSItemProvider(object: server.id.uuidString as NSString)
                                        }
                                        .onDrop(
                                            of: [UTType.text],
                                            delegate: DockReorderDropDelegate(
                                                targetID: server.id,
                                                draggedID: $draggedServerID,
                                                onMove: { fromID, toID in
                                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                                        model.reorderDockServer(fromID: fromID, toID: toID)
                                                    }
                                                }
                                            )
                                        )
                                } else {
                                    row
                                }
                            }
                        }
                        if servers.isEmpty { emptyList }
                    }.padding(.horizontal, 6).padding(.vertical, 7)
                        .animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.38), value: selectedID)
                }.onChange(of: session.currentID) { _, id in
                    if session.query.isEmpty, !session.alertsOnly, let id { reader.scrollTo(id, anchor: .center) }
                }
            }
            Divider().overlay(MonitorColor.line).padding(.horizontal, 12)
            HStack(spacing: 4) {
                Button(action: session.addServer) { Label("添加", systemImage: "plus") }
                    .font(.system(size: 11)).buttonStyle(MonitorControlStyle())
                    .help("添加新服务器")
                Spacer(minLength: 4)
                Button {
                    model.updateDockPreferences { $0.hoverPreview.toggle() }
                } label: {
                    Image(systemName: model.dockPreferences.hoverPreview ? "eye" : "eye.slash")
                        .font(.system(size: 11))
                        .foregroundStyle(model.dockPreferences.hoverPreview ? MonitorColor.mint : MonitorColor.secondary)
                        .frame(width: 22, height: 24)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help(model.dockPreferences.hoverPreview ? "悬停预览已开启（点击关闭）" : "开启鼠标悬停预览详情")
                .accessibilityLabel("切换悬停预览")

                if !model.detachedHostIDs.isEmpty {
                    Button { model.collectPanels() } label: {
                        Image(systemName: "rectangle.stack")
                            .font(.system(size: 11))
                            .frame(width: 22, height: 24)
                    }
                    .buttonStyle(MonitorControlStyle(icon: true))
                    .help("收纳全部独立浮窗 (\(model.detachedHostIDs.count))")
                    .accessibilityLabel("收纳全部独立浮窗")
                }

                Button(action: session.showSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 11))
                        .frame(width: 22, height: 24)
                }
                .buttonStyle(MonitorControlStyle(icon: true))
                .help("管理面板与监控坞设置")
                .accessibilityLabel("打开监控坞设置")

                FloatingDragHandle().frame(width: 16, height: 24).help("按住拖动监控坞")
                Menu { expandedOverflowMenu } label: { Image(systemName: "ellipsis").frame(width: 20, height: 24) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("监控坞更多操作")
            }.padding(.horizontal, 12).frame(height: 40)
        }
    }
    private var collapsed: some View {
        Group {
            if let id = session.currentID, let state = model.states[id] {
                DockMiniCard(model: model, session: session, state: state, staleHostIDs: staleHostIDs).id(id).transition(.opacity)
            } else {
                HStack {
                    FloatingDragHandle().frame(width: 12, height: 25)
                    Button("添加服务器", action: session.addServer).buttonStyle(.plain).font(.system(size: 11))
                    Spacer()
                    DockIconButton(title: "展开全部服务器", symbol: "chevron.up", action: session.toggleExpanded)
                }.padding(10)
            }
        }.animation(.easeInOut(duration: reduceMotion ? 0.12 : 0.32), value: session.currentID)
            .help(model.dockPreferences.carouselEnabled ? "每台 \(Int(model.dockPreferences.carouselInterval)) 秒；鼠标移入暂停轮播；按住手柄拖动" : "轮播已关闭，可从序号菜单手动切换服务器")
    }
    private var emptyList: some View {
        VStack(spacing: 10) {
            Image(systemName: model.servers.isEmpty ? "server.rack" : "magnifyingglass").font(.system(size: 23, weight: .light))
            Text(model.servers.isEmpty ? "添加服务器，开始桌面监控" : (session.alertsOnly ? "当前没有异常服务器" : "没有匹配的服务器"))
                .font(.system(size: 11))
            if !model.servers.isEmpty {
                Button("显示全部") { session.query = ""; session.alertsOnly = false }.buttonStyle(.link).font(.system(size: 11))
            }
        }.foregroundStyle(MonitorColor.secondary).frame(maxWidth: .infinity).padding(.vertical, 28)
    }
    @ViewBuilder private var expandedOverflowMenu: some View {
        Toggle("自动轮播", isOn: Binding(get: { model.dockPreferences.carouselEnabled }, set: { enabled in model.updateDockPreferences { $0.carouselEnabled = enabled } }))
        if model.isDemo {
            Divider()
            Toggle("100% 满载示例", isOn: Binding(get: { model.demoMaximum }, set: { value in model.setDemoMaximum(value) }))
        }
        Divider()
        Button("隐藏监控坞") { model.toggleStrip() }
        Button("复位监控条位置") { session.resetDockPosition?() }
        Button("复位所有窗口位置") { model.resetAllPositions() }
    }
    @ViewBuilder private var dockMenu: some View {
        Button(model.dockPreferences.expanded ? "收起监控坞" : "展开全部服务器", action: session.toggleExpanded)
        Toggle("自动轮播", isOn: Binding(get: { model.dockPreferences.carouselEnabled }, set: { enabled in model.updateDockPreferences { $0.carouselEnabled = enabled } }))
        Toggle("悬停预览详情", isOn: Binding(get: { model.dockPreferences.hoverPreview }, set: { enabled in model.updateDockPreferences { $0.hoverPreview = enabled } }))
        Divider()
        if model.isDemo {
            Toggle("100% 满载示例", isOn: Binding(get: { model.demoMaximum }, set: { value in model.setDemoMaximum(value) }))
            Divider()
        }
        Button("收纳全部独立浮窗") { model.collectPanels() }
        Button("添加服务器…", action: session.addServer)
        Button("监控坞设置…", action: session.showSettings)
        Button("隐藏监控坞") { model.toggleStrip() }
        Button("复位监控条位置") { session.resetDockPosition?() }
        Button("复位所有窗口位置") { model.resetAllPositions() }
    }
    @ViewBuilder private func serverMenu(_ server: ServerDefinition, state: HostState) -> some View {
        Button("固定监控面板") { session.open(server.id) }
        Button("打开 SSH 终端") { session.openTerminal(server.id) }
        Button("在新窗口打开终端") { session.openTerminal(server.id, inNewWindow: true) }
        Button("打开 SFTP 文件管理") { session.openSFTP(server.id) }
        Button("在新窗口打开 SFTP") { session.openSFTP(server.id, inNewWindow: true) }
        Button("独立显示监控浮窗") { session.detach(server.id) }
        Button(model.dockPreferences.favorites.contains(server.id) ? "取消收藏" : "收藏并排在前面") { session.favorite(server.id) }
        Divider()
        Button(state.isMonitoring || state.connecting ? "断开连接" : "开始监控") {
            if state.isMonitoring || state.connecting { model.stop(server.id) } else { model.start(server.id) }
        }.disabled(model.isDemo || model.isUpdatingServers || model.isShuttingDown)
        Button("服务器设置…") { model.selectServer(server.id); model.openSettings?() }
    }
}

private struct DockTableColumns: Sendable {
    let network: CGFloat = 94
    let resources: CGFloat = 58
    let gap: CGFloat = 6
    static let expanded = Self()
}

private struct DockReorderDropDelegate: DropDelegate {
    let targetID: UUID
    @Binding var draggedID: UUID?
    let onMove: (UUID, UUID) -> Void

    func dropEntered(info: DropInfo) {
        guard let dragged = draggedID, dragged != targetID else { return }
        onMove(dragged, targetID)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggedID = nil
        return true
    }
}

private struct DockTableHeader: View {
    let columns: DockTableColumns
    let showsSelection: Bool
    var body: some View {
        HStack(spacing: columns.gap) {
            Text("服务器").frame(maxWidth: .infinity, alignment: .leading)
            Text("网络").frame(width: columns.network, alignment: .leading)
            Text("资源").frame(width: columns.resources, alignment: .trailing)
        }.font(.system(size: 9, weight: .medium)).foregroundStyle(MonitorColor.secondary)
            .padding(.leading, showsSelection ? 24 : 11).padding(.trailing, 12)
    }
}

private struct DockServerRow: View {
    var state: HostState
    let isMarkedStale: Bool
    let selected: Bool
    let selection: Namespace.ID
    let favorite: Bool
    let terminalOpen: Bool
    var sftpOpen: Bool = false
    let open: () -> Void
    let openTerminal: () -> Void
    var openSFTP: () -> Void = {}
    let hover: (Bool) -> Void
    var columns: DockTableColumns = .expanded
    var showsSelection = true
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let now = Date()
        let _ = isMarkedStale
        let readings = DockReadings(state: state, at: now)
        let statusText = dockStatusText(state, at: now)
        HStack(spacing: 6) {
            if showsSelection {
                ZStack {
                    if selected {
                        if reduceMotion { selectionMarker.transition(.opacity) }
                        else { selectionMarker.matchedGeometryEffect(id: "active-server", in: selection) }
                    }
                }.frame(width: 7).accessibilityHidden(true)
            }
            HStack(alignment: .top, spacing: columns.gap) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Circle().fill(dockStatusColor(state, at: now)).frame(width: 4, height: 4)
                        Text(cleanLabel(state.title)).font(.system(size: 10.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        if favorite { Image(systemName: "star.fill").font(.system(size: 6)).foregroundStyle(MonitorColor.copper) }
                    }
                    HStack(spacing: 4) {
                        Text(state.isDemo ? "示例数据" : statusText)
                            .font(.system(size: 8)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                        if terminalOpen || hovered {
                            Button(action: openTerminal) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(terminalOpen ? MonitorColor.mint : MonitorColor.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        (terminalOpen ? MonitorColor.mint.opacity(0.16) : MonitorColor.line.opacity(0.8)),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(terminalOpen ? "终端已开启，点击直接打开监控与终端" : "打开此服务器的监控与终端")
                            .accessibilityLabel("打开 \(cleanLabel(state.title)) 终端")
                        }
                        if sftpOpen || hovered {
                            Button(action: openSFTP) {
                                Image(systemName: sftpOpen ? "folder.fill" : "folder")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(sftpOpen ? MonitorColor.mint : MonitorColor.secondary)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1.5)
                                    .background(
                                        (sftpOpen ? MonitorColor.mint.opacity(0.16) : MonitorColor.line.opacity(0.8)),
                                        in: RoundedRectangle(cornerRadius: 4)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(sftpOpen ? "SFTP 已开启，点击直接打开" : "打开此服务器的 SFTP 文件管理")
                            .accessibilityLabel("打开 \(cleanLabel(state.title)) SFTP 文件管理")
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        networkRate(readings.upload, symbol: "arrow.up", color: MonitorColor.mint, fresh: readings.fresh)
                        networkRate(readings.download, symbol: "arrow.down", color: MonitorColor.blue, fresh: readings.fresh)
                    }
                    DockDisk(readings: readings)
                }.frame(width: columns.network, alignment: .leading)
                VStack(spacing: 7) {
                    resourceMetric("CPU", value: readings.cpu)
                    resourceMetric("内存", value: readings.memory)
                }.frame(width: columns.resources)
            }
        }
        .monospacedDigit()
        .foregroundStyle(readings.fresh ? MonitorColor.text : MonitorColor.secondary)
        .padding(.leading, 5).padding(.trailing, 6).frame(height: 56)
        .background(selected ? MonitorColor.mint.opacity(0.12) : (hovered ? MonitorColor.line : .clear), in: RoundedRectangle(cornerRadius: 7))
        .contentShape(RoundedRectangle(cornerRadius: 7))
        .onTapGesture {
            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                openTerminal()
            } else {
                open()
            }
        }
        .help("\(state.title) · \(statusText)；单击查看监控，双击直接打开监控与终端")
        .onHover { hovered = $0; hover($0) }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(state.title)，\(statusText)，CPU \(readings.cpu)，内存 \(readings.memory)，下载 \(readings.download)，上传 \(readings.upload)，磁盘 \(readings.disk)")
    }
    private func resourceMetric(_ title: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.system(size: 8)).foregroundStyle(MonitorColor.secondary).fixedSize().frame(width: 18, alignment: .leading)
            Text(value).font(.system(size: 9, weight: .medium)).monospacedDigit().lineLimit(1).frame(width: 36, alignment: .trailing)
        }
    }
    private func networkRate(_ value: String, symbol: String, color: Color, fresh: Bool) -> some View {
        HStack(spacing: 1.5) {
            Image(systemName: symbol).font(.system(size: 7)).frame(width: 5)
            Text(value.replacingOccurrences(of: " ", with: "")).font(.system(size: 8.5)).lineLimit(1).minimumScaleFactor(0.9)
        }.foregroundStyle(fresh ? color : MonitorColor.secondary).frame(width: 44, alignment: .leading)
    }
    private var selectionMarker: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(MonitorColor.mint)
    }
}
@MainActor
struct MonitorDockAlertEvaluator {
    static func isHostAlert(state: HostState, isDemo: Bool = false, at date: Date) -> Bool {
        let stale = !isDemo && !state.isDemo && state.isMonitoring && state.isStale(at: date)
        return !state.alertMessage.isEmpty || stale
    }

    static func staleHostIDs(
        servers: [ServerDefinition],
        states: [UUID: HostState],
        isDemo: Bool,
        at date: Date
    ) -> Set<UUID> {
        guard !isDemo else { return [] }
        var ids = Set<UUID>()
        for server in servers {
            if let state = states[server.id], !state.isDemo, state.isMonitoring, state.isStale(at: date) {
                ids.insert(server.id)
            }
        }
        return ids
    }

    static func alertCount(
        servers: [ServerDefinition],
        states: [UUID: HostState],
        isDemo: Bool,
        at date: Date
    ) -> Int {
        servers.reduce(into: 0) { count, server in
            guard let state = states[server.id] else { return }
            if isHostAlert(state: state, isDemo: isDemo, at: date) {
                count += 1
            }
        }
    }
}

private struct DockMiniCard: View {
    @ObservedObject var model: AppModel
    @ObservedObject var session: MonitorDockSession
    var state: HostState
    let staleHostIDs: Set<UUID>
    var body: some View {
        let _ = staleHostIDs
        cardBody(at: Date())
    }
    private func cardBody(at date: Date) -> some View {
        let readings = DockReadings(state: state, at: date)
        let position = session.ids.firstIndex(of: state.server.id).map { $0 + 1 } ?? 0
        let alerts = model.servers.filter { session.isAlert($0.id, at: date) }.count
        return HStack(spacing: 6) {
            Button { session.open(state.server.id) } label: {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Circle().fill(dockStatusColor(state, at: date)).frame(width: 5, height: 5)
                        Text(cleanLabel(state.title)).font(.system(size: 11, weight: .medium))
                            .lineLimit(1).truncationMode(.middle)
                        if state.isDemo { Text("DEMO").font(.system(size: 5.5, weight: .medium)).foregroundStyle(MonitorColor.copper).fixedSize() }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    capsuleMetric("CPU", value: readings.cpuValue)
                    capsuleMetric("内存", value: readings.memoryValue)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("\(state.title) · CPU \(readings.cpu) · 内存 \(readings.memory)；悬停查看完整监控，点击固定")
            Button(action: session.toggleExpanded) {
                Image(systemName: "chevron.up").font(.system(size: 9, weight: .semibold)).frame(width: 16, height: 24)
            }
            .buttonStyle(MonitorControlStyle(icon: true))
            .help("展开全部服务器")
            .accessibilityLabel("展开全部服务器")
            Menu {
                if alerts > 0 {
                    Button("\(alerts) 台异常，展开筛选", action: session.showAlerts)
                    Divider()
                }
                if !model.orderedDockServers.isEmpty {
                    ForEach(model.orderedDockServers) { server in Button(server.displayName) { session.select(server.id) } }
                    Divider()
                }
                Button("上一台服务器") { session.step(-1) }.disabled(session.ids.count < 2)
                Button("下一台服务器") { session.step(1) }.disabled(session.ids.count < 2)
                Toggle("自动轮播", isOn: Binding(get: { model.dockPreferences.carouselEnabled }, set: { enabled in
                    model.updateDockPreferences { $0.carouselEnabled = enabled }
                }))
                if model.isDemo {
                    Divider()
                    Toggle("100% 满载示例", isOn: Binding(get: { model.demoMaximum }, set: { value in model.setDemoMaximum(value) }))
                }
                Divider()
                Button("监控坞设置…", action: session.showSettings)
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 9, weight: .medium)).frame(width: 14, height: 24)
                    .overlay(alignment: .topTrailing) {
                        if alerts > 0 { Circle().fill(MonitorColor.copper).frame(width: 3, height: 3).padding(.top, 3) }
                    }
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel("服务器切换，当前第 \(position) 台，共 \(session.ids.count) 台")
                .help("第 \(position)/\(session.ids.count) 台 · 切换服务器或更多设置")
        }.padding(.horizontal, 9).frame(maxWidth: .infinity, maxHeight: .infinity).monospacedDigit()
            .onHover { session.hover(state.server.id, entered: $0) }
    }
    private func capsuleMetric(_ title: String, value: Double?) -> some View {
        HStack(spacing: 2) {
            Text(title).font(.system(size: 8)).foregroundStyle(MonitorColor.secondary).fixedSize().frame(width: 17, alignment: .leading)
            Text(value.map { String(format: "%.0f%%", $0) } ?? "—")
                .font(.system(size: 10, weight: .medium)).monospacedDigit().lineLimit(1)
                .fixedSize(horizontal: true, vertical: false).frame(width: 29, alignment: .trailing)
        }.frame(width: 48)
    }
}

private struct DockDisk: View {
    let readings: DockReadings
    var body: some View {
        HStack(spacing: 4) {
            Text("磁盘").font(.system(size: 8)).fixedSize()
            GeometryReader { geometry in
                RoundedRectangle(cornerRadius: 3).fill(MonitorColor.line)
                    .overlay(alignment: .leading) {
                        if let value = readings.diskPercent {
                            RoundedRectangle(cornerRadius: 3)
                                .fill((value >= 90 ? MonitorColor.copper : MonitorColor.mint).opacity(0.25))
                                .frame(width: geometry.size.width * min(1, max(0, value / 100)))
                        }
                    }
                    .overlay {
                        Text(readings.disk).font(.system(size: 7.5, weight: .medium))
                            .foregroundStyle(MonitorColor.text).monospacedDigit()
                    }
            }.frame(height: 12)
        }.foregroundStyle(MonitorColor.secondary)
            .help("磁盘 \(readings.mount)：容量占用 \(readings.disk)")
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("磁盘容量占用 \(readings.disk)")
    }
}
@MainActor private struct DockReadings {
    let fresh: Bool
    let cpu: String
    let memory: String
    let cpuValue: Double?
    let memoryValue: Double?
    let download: String
    let upload: String
    let disk: String
    let diskPercent: Double?
    let interface: String
    let mount: String
    init(state: HostState, at date: Date) {
        let current = state.isDemo || (state.isMonitoring && !state.isStale(at: date))
        fresh = current
        func available(_ module: String, age: TimeInterval = 6) -> Bool {
            guard current, let status = state.snapshot?.modules[module], status.availability == .available,
                  let sampledAt = status.sampledAt else { return false }
            return date.timeIntervalSince(sampledAt) <= age
        }
        let cpuReading = state.isDemo ? (state.demoMaximum ? 100.0 : 24.6) : (available("cpu") ? state.snapshot?.cpu?.overallPercent : nil)
        let memoryReading = state.isDemo ? (state.demoMaximum ? 100.0 : 38.2) : (available("memory") ? state.snapshot?.memory?.usedPercent : nil)
        cpuValue = cpuReading; memoryValue = memoryReading
        cpu = MetricFormat.percent(cpuReading); memory = MetricFormat.percent(memoryReading)
        download = state.isDemo ? (state.demoMaximum ? "999 MB/s" : "8.6 MB/s") : MetricFormat.rate(available("network") ? state.selectedNetwork?.receiveBytesPerSecond : nil)
        upload = state.isDemo ? (state.demoMaximum ? "999 MB/s" : "1.2 MB/s") : MetricFormat.rate(available("network") ? state.selectedNetwork?.transmitBytesPerSecond : nil)
        diskPercent = state.isDemo ? (state.demoMaximum ? 100 : 62) : (available("volumes", age: 90) ? state.selectedVolume?.capacityPercent : nil)
        disk = diskPercent.map { String(format: "%.0f%%", $0) } ?? "—"
        interface = state.isDemo ? "eth0" : (state.selectedNetwork?.name ?? "未选择")
        mount = state.isDemo ? "/" : (state.selectedVolume?.mountPoint ?? "—")
    }
}
private struct DockIconButton: View {
    let title: String
    let symbol: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
        }.buttonStyle(MonitorControlStyle(icon: true)).help(title).accessibilityLabel(title)
    }
}
@MainActor private func dockStatusColor(_ state: HostState, at date: Date) -> Color {
    if state.isDemo { return MonitorColor.copper }
    if !state.alertMessage.isEmpty || state.connecting { return MonitorColor.copper }
    if state.isMonitoring { return state.isStale(at: date) ? MonitorColor.copper : MonitorColor.mint }
    return MonitorColor.secondary
}
@MainActor private func dockStatusText(_ state: HostState, at date: Date) -> String {
    if state.isDemo { return "DEMO · 示例数据" }
    if state.connecting { return "连接中" }
    if state.isMonitoring { return state.isStale(at: date) ? "数据过期" : (state.alertMessage.isEmpty ? "监控中" : "指标异常") }
    return state.lastChecked == nil ? state.connectionMessage : "未连接 · 保留最后采样"
}
