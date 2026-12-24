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
        VStack(alignment: .leading, spacing: 1) {
            if loading {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在获取会话…").foregroundStyle(.secondary)
                }
                .padding(.horizontal, 6)
            }
            if offline || error != nil {
                VStack(alignment: .leading, spacing: 5) {
                    Label(offline ? "离线 · 状态未知" : "无法获取会话", systemImage: offline ? "wifi.slash" : "exclamationmark.circle")
                    if let error { Text(verbatim: error).foregroundStyle(.secondary) }
                    Button("重试", action: refresh).frame(minHeight: 28)
                }
                .padding(.horizontal, 6)
            } else if !loading && rows.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Label("暂无会话", systemImage: "terminal")
                    Text("关闭 App 后，可在这里接回托管会话。").foregroundStyle(.secondary)
                    Button("新建终端", action: create).frame(minHeight: 28)
                }
                .padding(.horizontal, 6)
            }
            ForEach(rows) { row in
                let line = content(row)
                line
                    .focusable()
                    .focusEffectDisabled()
                    .focused($focused, equals: row.id)
                    .onKeyPress(.upArrow) { step(-1, from: row.id) }
                    .onKeyPress(.downArrow) { step(1, from: row.id) }
                    .onKeyPress(.return) {
                        guard line.primary != nil else { return .ignored }
                        line.activate()
                        return .handled
                    }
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
