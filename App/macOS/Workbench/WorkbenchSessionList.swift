import SSHMonCore
import SwiftUI

struct WorkbenchSessionList: View {
    let rows: [TerminalSessionRow]
    let loading: Bool
    let offline: Bool
    let error: String?
    let refresh: () -> Void
    let create: () -> Void
    let content: (TerminalSessionRow) -> WorkbenchSessionLine
    @FocusState private var focused: TerminalSessionKey?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if loading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在获取会话…")
                }
            }
            if offline || error != nil {
                Label(offline ? "离线 · 状态未知" : "无法获取会话", systemImage: offline ? "wifi.slash" : "exclamationmark.circle")
                if let error { Text(verbatim: error) }
                Button("重试", action: refresh).frame(minHeight: 28)
            } else if !loading && rows.isEmpty {
                Label("暂无会话", systemImage: "terminal")
                Text("关闭 App 后，可在这里接回托管会话。")
                Button("新建终端", action: create).frame(minHeight: 28)
            }
            ForEach(rows) { row in
                content(row)
                    .focused($focused, equals: row.id)
                    .onKeyPress(.upArrow) { step(-1, from: row.id) }
                    .onKeyPress(.downArrow) { step(1, from: row.id) }
            }
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 4)
    }

    private func step(_ delta: Int, from id: TerminalSessionKey) -> KeyPress.Result {
        guard let index = rows.firstIndex(where: { $0.id == id }),
              rows.indices.contains(index + delta) else { return .ignored }
        focused = rows[index + delta].id
        return .handled
    }
}

struct WorkbenchSessionLine: View {
    let row: TerminalSessionRow
    let name: String
    let subtitle: String?
    let activity: String?
    let selected: Bool
    let busy: Bool
    let commands: [MacSessionCommand]
    let close: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var hovering = false
    @Environment(\.colorSchemeContrast) private var contrast

    private var primary: MacSessionCommand? {
        commands.first { [.attach, .focus, .viewHistory].contains($0.action) }
    }

    private var symbol: String {
        if row.removalFailure != nil { return "exclamationmark.triangle" }
        if row.hostInfo?.opener.kind == .share { return "person.2" }
        switch row.liveness {
        case .live: return "terminal"
        case .ended: return "clock.arrow.circlepath"
        case .unknownOffline: return "wifi.slash"
        }
    }

    @ViewBuilder private var detail: some View {
        if let failure = row.removalFailure {
            Text(failure.hostExitConfirmed ? "进程已结束，本地历史删除失败" : "本地历史删除失败")
        } else {
            switch row.liveness {
            case .unknownOffline:
                Text("离线 · 状态未知")
            case .ended(let code):
                Text(code.map { "已结束 · 退出码 \($0)" } ?? "已结束")
            case .live:
                Text(row.openTab == nil ? "后台运行 · 未开标签" : "已在标签中打开")
                if let info = row.hostInfo {
                    TimelineView(.periodic(from: .now, by: 60)) { context in
                        let minutes = max(0, Int(context.date.timeIntervalSince(info.createdAt) / 60))
                        Text(verbatim: "运行 \(minutes / 60)h \(minutes % 60)m").monospacedDigit()
                    }
                    if info.opener.kind == .share {
                        Text(info.opener.shareExpiresAt.map {
                            "共享访客 · 到期 \($0.formatted(date: .omitted, time: .shortened))"
                        } ?? "共享访客")
                    } else if let controller = info.attachments.first(where: \.isController) {
                        Text(verbatim: "\(controller.deviceName) 正在控制")
                    }
                    let count = info.attachments.filter { !$0.isController }.count
                    if count > 0 { Text("\(count) 台设备旁观") }
                }
            }
            if row.liveness != .live, let archive = row.checkpoint {
                Text(verbatim: "上次画面 · \(archive.savedAt.formatted(date: .abbreviated, time: .shortened))")
            }
            if row.liveness == .live, let activity { Text(verbatim: activity) }
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label {
                Text(verbatim: name).font((textSize.isAccessibilitySize ? Font.title3 : .body).weight(.medium))
            } icon: { Image(systemName: symbol).accessibilityHidden(true) }
            if let subtitle, !subtitle.isEmpty, subtitle != name { Text(verbatim: subtitle) }
            detail
        }
        .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var actions: some View {
        MacSessionMenu(commands: commands)
        if let close {
            Divider()
            Button("关闭标签页", action: close)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 2) {
                if let primary {
                    Button(action: primary.perform) { summary }
                        .buttonStyle(.plain)
                        .accessibilityHint(primary.title)
                        .onKeyPress(.return) { primary.perform(); return .handled }
                } else { summary }
                if !commands.isEmpty {
                    Menu { actions } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 28, height: 28)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("管理会话 \(name)")
                }
            }
            if row.liveness == .live, let info = row.hostInfo {
                RouteBadgeView(route: info.route, state: .observing)
            }
            if let denial = row.lastDenial {
                Label(denial.reason, systemImage: "exclamationmark.circle")
            }
            if busy {
                Text("正在处理…")
            } else if let retry = commands.first(where: { $0.action == .retryRemoval }) {
                Button("重试删除", action: retry.perform).frame(minHeight: 28)
            } else if let primary {
                HStack {
                    Button(primary.title, action: primary.perform).frame(minHeight: 28)
                    Spacer(minLength: 0)
                    if let close, hovering {
                        Button(action: close) { Image(systemName: "xmark").frame(width: 28, height: 28) }
                            .buttonStyle(.plain).accessibilityLabel("关闭标签页 \(name)")
                    }
                }
            }
        }
        .font(textSize.isAccessibilitySize ? .body : .callout)
        .foregroundStyle(.primary)
        .padding(7)
        .background(RoundedRectangle(cornerRadius: 7).fill(selected ? AirTTYPalette.Surface.selectedSidebar :
            (hovering ? AirTTYPalette.Surface.hover : Color.clear)))
        .overlay {
            if selected || contrast == .increased {
                RoundedRectangle(cornerRadius: 7).stroke(selected ? Color.accentColor : .primary)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .onHover { hovering = $0 }
        .contextMenu { actions }
    }
}
