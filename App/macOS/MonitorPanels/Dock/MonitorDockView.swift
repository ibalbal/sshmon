import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SSHMonCore

struct MonitorDockView: View {
    var model: AppModel
    @Bindable var session: MonitorDockSession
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
                        session.staleRefreshToken &+= 1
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
                            session.staleRefreshToken &+= 1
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
                AIApprovalActionBadge(serverID: nil, compact: true)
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
