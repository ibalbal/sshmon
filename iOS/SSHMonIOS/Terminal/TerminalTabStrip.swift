import SwiftUI
import UIKit

struct TerminalTopStrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var underlineNamespace

    let sessions: [MobileTerminalSessionController]
    var activeSession: MobileTerminalSessionController
    let onDismissCover: () -> Void
    let onSelectSession: (UUID) -> Void
    let onNewSession: () -> Void
    let onCloseSession: (UUID) -> Void

    @State private var renamingSession: MobileTerminalSessionController?
    @State private var renameDraft: String = ""

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onDismissCover) {
                Image(systemName: "xmark")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("关闭终端并返回")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(sessions) { sess in
                            SessionTabItem(
                                session: sess,
                                isSelected: sess.id == activeSession.id,
                                underlineNamespace: underlineNamespace,
                                onSelect: { onSelectSession(sess.id) },
                                onRename: {
                                    renameDraft = sess.title
                                    renamingSession = sess
                                },
                                onCopyAddress: {
                                    UIPasteboard.general.string = sess.subtitle
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                },
                                onClose: { onCloseSession(sess.id) }
                            )
                            .id(sess.id)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .onChange(of: activeSession.id) { _, newID in
                    let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: activeSession.id)

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("新建终端会话")

            Menu {
                Section("\(activeSession.subtitle) · \(activeSession.currentCols)×\(activeSession.currentRows) · \(Int(activeSession.fontSize.rounded()))pt") {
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
                        Label(
                            activeSession.isScrollLocked ? "解除滚屏锁定" : "锁定历史滚屏",
                            systemImage: activeSession.isScrollLocked ? "lock.open" : "lock"
                        )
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
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多终端操作")
        }
        .padding(.horizontal, 6)
        .background(.ultraThinMaterial)
        .overlay(alignment: .bottom) {
            Rectangle().fill(MobilePalette.line).frame(height: 0.5)
        }
        .alert(
            "重命名终端标签",
            isPresented: Binding(
                get: { renamingSession != nil },
                set: { if !$0 { renamingSession = nil } }
            ),
            presenting: renamingSession
        ) { target in
            TextField("标签名称", text: $renameDraft)
            Button("取消", role: .cancel) { renamingSession = nil }
            Button("保存") {
                let trimmed = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    target.title = trimmed
                }
                renamingSession = nil
            }
        }
    }
}

private struct SessionTabItem: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var session: MobileTerminalSessionController
    let isSelected: Bool
    let underlineNamespace: Namespace.ID
    let onSelect: () -> Void
    let onRename: () -> Void
    let onCopyAddress: () -> Void
    let onClose: () -> Void

    private var isConnecting: Bool {
        switch session.phase {
        case .connecting, .awaitingHostTrust: return true
        default: return false
        }
    }

    private var dotColor: Color {
        switch session.phase {
        case .connected: return MobilePalette.pulse
        case .connecting, .awaitingHostTrust: return MobilePalette.amber
        case .exited, .failed: return MobilePalette.coral
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                sessionDot
                Text(session.title)
                    .font(isSelected ? MobileType.subheadlineStrong : MobileType.subheadline)
                    .foregroundStyle(isSelected ? MobilePalette.text : MobilePalette.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: MobileMetrics.minTapSize)
            .overlay(alignment: .bottom) {
                if isSelected {
                    Rectangle()
                        .fill(MobilePalette.pulse)
                        .frame(height: 2)
                        .matchedGeometryEffect(id: "tabUnderline", in: underlineNamespace)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .motionAware(MobileMotion.select, value: isSelected)
        .contextMenu {
            Button(action: onRename) {
                Label("重命名", systemImage: "pencil")
            }
            Button(action: onCopyAddress) {
                Label("复制主机地址", systemImage: "doc.on.doc")
            }
            Divider()
            Button(role: .destructive, action: onClose) {
                Label("断开", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var sessionDot: some View {
        if isConnecting && !reduceMotion {
            Circle()
                .fill(dotColor)
                .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                .phaseAnimator([0.35, 1.0]) { content, opacity in
                    content.opacity(opacity)
                } animation: { _ in
                    .easeInOut(duration: 0.6)
                }
        } else {
            Circle()
                .fill(dotColor)
                .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                .motionAware(MobileMotion.value, value: dotColor)
        }
    }
}
