import AppKit
import SwiftUI
import SSHMonCore

struct DockServerRow: View {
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
    let onHoverChanged: (Bool) -> Void
    var columns: DockTableColumns = .expanded
    var showsSelection = true
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        state: HostState,
        isMarkedStale: Bool,
        selected: Bool,
        selection: Namespace.ID,
        favorite: Bool,
        terminalOpen: Bool,
        sftpOpen: Bool = false,
        open: @escaping () -> Void,
        openTerminal: @escaping () -> Void,
        openSFTP: @escaping () -> Void = {},
        onHoverChanged: @escaping (Bool) -> Void,
        columns: DockTableColumns = .expanded,
        showsSelection: Bool = true
    ) {
        self.state = state
        self.isMarkedStale = isMarkedStale
        self.selected = selected
        self.selection = selection
        self.favorite = favorite
        self.terminalOpen = terminalOpen
        self.sftpOpen = sftpOpen
        self.open = open
        self.openTerminal = openTerminal
        self.openSFTP = openSFTP
        self.onHoverChanged = onHoverChanged
        self.columns = columns
        self.showsSelection = showsSelection
    }

    var body: some View {
        let now = Date()
        let _ = isMarkedStale
        let readings = DockReadings(state: state, at: now)
        let statusText = DockReadings.statusText(state, at: now)
        HStack(spacing: 6) {
            if showsSelection {
                ZStack {
                    if selected {
                        if reduceMotion { selectionMarker.transition(.opacity) }
                        else { selectionMarker.matchedGeometryEffect(id: "active-server", in: selection) }
                    }
                }.frame(width: 7).accessibilityHidden(true)
            }
            HStack(spacing: columns.gap) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        Circle().fill(DockReadings.statusColor(state, at: now)).frame(width: 4, height: 4)
                        Text(cleanLabel(state.title)).font(.system(size: 10.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                        if favorite { Image(systemName: "star.fill").font(.system(size: 6)).foregroundStyle(MonitorColor.copper) }
                    }
                    HStack(spacing: 4) {
                        Text(state.isDemo ? "示例数据" : statusText)
                            .font(.system(size: 8)).foregroundStyle(MonitorColor.secondary).lineLimit(1)
                        AIApprovalActionBadge(serverID: state.server.id, compact: true)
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
                VStack(alignment: .leading, spacing: 2) {
                    networkRate(readings.upload, symbol: "arrow.up", color: MonitorColor.mint, fresh: readings.fresh)
                    networkRate(readings.download, symbol: "arrow.down", color: MonitorColor.blue, fresh: readings.fresh)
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
        .help("\(state.title) · \(statusText)；悬停预览监控，单击固定详情，双击打开终端")
        .onHover { inside in
            hovered = inside
            onHoverChanged(inside)
        }
        .onDisappear { if hovered { onHoverChanged(false) } }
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
        }.foregroundStyle(fresh ? color : MonitorColor.secondary).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var selectionMarker: some View {
        Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(MonitorColor.mint)
    }
}
