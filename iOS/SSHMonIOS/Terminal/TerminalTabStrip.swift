import SwiftUI

struct TerminalTopStrip: View {
    let sessions: [MobileTerminalSessionController]
    @ObservedObject var activeSession: MobileTerminalSessionController
    let onDismissCover: () -> Void
    let onSelectSession: (UUID) -> Void
    let onNewSession: () -> Void
    let onCloseSession: (UUID) -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onDismissCover) {
                Image(systemName: "xmark")
                    .font(MobileType.captionBold)
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 30, height: 30)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭终端并返回")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(sessions) { sess in
                        SessionPillTab(
                            session: sess,
                            isSelected: sess.id == activeSession.id,
                            onSelect: { onSelectSession(sess.id) },
                            onClose: { onCloseSession(sess.id) }
                        )
                    }
                }
                .padding(.horizontal, 2)
            }

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(MobileType.captionBold)
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 30, height: 30)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("新建终端会话")

            Menu {
                Section("\(activeSession.subtitle) · \(activeSession.currentCols)×\(activeSession.currentRows) · \(Int(activeSession.fontSize))pt") {
                    Button {
                        activeSession.terminalView.stepFontSize(delta: 1.5)
                    } label: {
                        Label("放大字号", systemImage: "textformat.size.larger")
                    }
                    Button {
                        activeSession.terminalView.stepFontSize(delta: -1.5)
                    } label: {
                        Label("缩小字号", systemImage: "textformat.size.smaller")
                    }
                    Button {
                        activeSession.terminalView.setFontSize(MobileTerminalFontStore.defaultSize)
                    } label: {
                        Label("恢复默认字号", systemImage: "textformat.size")
                    }
                    Button {
                        activeSession.terminalView.isScrollbackLocked.toggle()
                    } label: {
                        Label(activeSession.isScrollLocked ? "解除滚屏锁定" : "锁定历史滚屏",
                              systemImage: activeSession.isScrollLocked ? "lock.open" : "lock")
                    }
                }

                Section {
                    Button {
                        _ = activeSession.terminalView.copySelectionOrScreen()
                    } label: {
                        Label("复制选区或当前屏显", systemImage: "doc.on.doc")
                    }
                    Button {
                        activeSession.terminalView.requestPasteFromClipboard()
                    } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                    Button {
                        let tv = activeSession.terminalView
                        if tv.isFirstResponder { tv.resignFirstResponder() } else { _ = tv.becomeFirstResponder() }
                    } label: {
                        Label("显示 / 收起软键盘", systemImage: "keyboard")
                    }
                }

                Section {
                    Button {
                        activeSession.reconnect()
                    } label: {
                        Label("重新连接当前会话", systemImage: "arrow.clockwise")
                    }
                    Button(role: .destructive) {
                        onCloseSession(activeSession.id)
                    } label: {
                        Label("断开并关闭标签", systemImage: "xmark.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(MobileType.captionBold)
                    .foregroundStyle(MobilePalette.secondary)
                    .frame(width: 30, height: 30)
                    .background(MobilePalette.surface, in: Circle())
                    .overlay(Circle().strokeBorder(MobilePalette.line, lineWidth: 1))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多终端操作")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(MobilePalette.background)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
    }
}

struct SessionPillTab: View {
    @ObservedObject var session: MobileTerminalSessionController
    let isSelected: Bool
    let onSelect: () -> Void
    let onClose: () -> Void

    private var dotColor: SwiftUI.Color {
        switch session.phase {
        case .connected: return MobilePalette.mint
        case .connecting, .awaitingHostTrust: return MobilePalette.amber
        case .exited: return MobilePalette.muted
        case .failed: return MobilePalette.coral
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 5.5) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6, height: 6)
                    Text(session.title)
                        .font(isSelected ? MobileType.captionStrong : MobileType.captionMedium)
                        .foregroundStyle(isSelected ? MobilePalette.text : MobilePalette.secondary)
                        .lineLimit(1)
                }
                .padding(.leading, 10)
                .padding(.trailing, isSelected ? 4 : 10)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isSelected {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(MobileType.micro)
                        .foregroundStyle(MobilePalette.muted)
                        .padding(.trailing, 8)
                        .frame(minWidth: 28, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭此会话")
            }
        }
        .background(
            Capsule()
                .fill(isSelected ? MobilePalette.elevated : MobilePalette.surface)
                .padding(.vertical, 6)
        )
        .overlay(
            Capsule()
                .strokeBorder(isSelected ? MobilePalette.strongLine : MobilePalette.line, lineWidth: 1)
                .padding(.vertical, 6)
        )
    }
}
