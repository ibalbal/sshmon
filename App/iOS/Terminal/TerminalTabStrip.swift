import SwiftUI
import UIKit

/// Floating Liquid Glass terminal session pill bar with live Direct/Relay link badges,
/// AI CLI approval indicators, SFTP / Port-Forward / Snapshot quick actions, and iPad 2-up Split controls.
struct TerminalTopStrip: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var activePillNamespace

    let sessions: [MobileTerminalSessionController]
    var activeSession: MobileTerminalSessionController
    let onDismissCover: () -> Void
    let onSelectSession: (UUID) -> Void
    let onNewSession: () -> Void
    let onCloseSession: (UUID) -> Void

    @State private var renamingSession: MobileTerminalSessionController?
    @State private var renameDraft: String = ""

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onDismissCover) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 36, height: 36)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                        in: Circle()
                    )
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
                                pillNamespace: activePillNamespace,
                                onSelect: { onSelectSession(sess.id) },
                                onRename: {
                                    renameDraft = sess.title
                                    renamingSession = sess
                                },
                                onCopyAddress: {
                                    UIPasteboard.general.string = sess.subtitle
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                },
                                onOpenInRightSplit: isRegularWidth ? {
                                    terminalStore.secondarySessionID = sess.id
                                    terminalStore.splitMode = .sideBySideTerminals
                                    terminalStore.focusedSplitPane = .secondary
                                } : nil,
                                onClose: { onCloseSession(sess.id) }
                            )
                            .id(sess.id)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .onChange(of: activeSession.id) { _, newID in
                    let anim = MobileMotion.resolved(MobileMotion.springSnappy, reduceMotion: reduceMotion)
                    withAnimation(anim) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
            .sensoryFeedback(.selection, trigger: activeSession.id)

            // Read-Only Structured Transcript button (D4)
            TerminalTranscriptToolbarButton(session: activeSession)

            // 1-Tap Freeze / Text Snapshot button
            Button {
                activeSession.isShowingSnapshotSheet = true
            } label: {
                Image(systemName: "text.viewfinder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 34, height: 34)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("文本快照选择复制")

            // 1-Tap SFTP Drawer button
            Button {
                activeSession.requestedSFTPInitialPath = nil
                activeSession.isShowingSFTPSheet = true
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 34, height: 34)
                    .frame(minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("SFTP 文件浏览与传输")

            // iPad Regular-Width 2-Up Split Switcher
            if isRegularWidth {
                Menu {
                    ForEach(TerminalStore.SplitWorkspaceMode.allCases, id: \.self) { mode in
                        Button {
                            if mode == .sideBySideTerminals && sessions.count < 2 {
                                terminalStore.duplicateSessionIntoSplit(activeSession)
                            } else {
                                terminalStore.splitMode = mode
                            }
                        } label: {
                            Label(mode.title, systemImage: terminalStore.splitMode == mode ? "checkmark" : mode.iconName)
                        }
                    }
                    if terminalStore.splitMode == .sideBySideTerminals {
                        Divider()
                        Button {
                            terminalStore.isBroadcastInputEnabled.toggle()
                        } label: {
                            Label(
                                terminalStore.isBroadcastInputEnabled ? "关闭广播输入" : "开启双屏广播输入",
                                systemImage: "dot.radiowaves.left.and.right"
                            )
                        }
                    }
                } label: {
                    Image(systemName: terminalStore.splitMode.iconName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(terminalStore.splitMode == .single ? MobilePalette.text : MobilePalette.accentText)
                        .frame(width: 34, height: 34)
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("iPad 分屏工作区模式")
            }

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 34, height: 34)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("新建终端会话")

            Menu {
                Section(sessionInfoHeader) {
                    Button {
                        activeSession.isSearchBarVisible.toggle()
                        if !activeSession.isSearchBarVisible {
                            activeSession.terminalView.clearSearch()
                        }
                    } label: {
                        Label(activeSession.isSearchBarVisible ? "关闭搜索栏 (⌘F)" : "搜索历史滚屏 (⌘F)", systemImage: "magnifyingglass")
                    }
                    Button {
                        activeSession.isShowingSnapshotSheet = true
                    } label: {
                        Label("冻结文本快照复制", systemImage: "text.viewfinder")
                    }
                    Button {
                        activeSession.requestedSFTPInitialPath = nil
                        activeSession.isShowingSFTPSheet = true
                    } label: {
                        Label("SFTP 文件管理", systemImage: "folder")
                    }
                    Button {
                        activeSession.requestedPortForwardPort = activeSession.detectedLocalhostPort
                        activeSession.isShowingPortForwardSheet = true
                    } label: {
                        Label("端口转发与本地 Web 预览", systemImage: "globe")
                    }
                    Button {
                        activeSession.pendingParameterSnippet = nil
                        activeSession.isShowingSnippetsSheet = true
                    } label: {
                        Label("快捷指令与变量模板", systemImage: "bolt")
                    }
                }

                Section {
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
                        if tv.isFirstResponder { _ = tv.resignFirstResponder() } else { _ = tv.becomeFirstResponder() }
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
                    .disabled(!activeSession.canReconnect)
                    Button(role: .destructive) {
                        onCloseSession(activeSession.id)
                    } label: {
                        Label("断开并关闭标签", systemImage: "xmark.circle")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 34, height: 34)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("更多终端操作")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 24, style: .continuous), interactive: false)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 6)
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

    private var sessionInfoHeader: String {
        var parts = [
            activeSession.subtitle,
            "\(activeSession.currentCols)×\(activeSession.currentRows)",
            "\(Int(activeSession.fontSize.rounded()))pt"
        ]
        if let link = activeSession.linkDisplayBadge {
            parts.append(link)
        }
        if activeSession.isResumedPersistentPTY {
            parts.append("12h 续接")
        }
        return parts.joined(separator: " · ")
    }
}

private struct SessionTabItem: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var session: MobileTerminalSessionController
    let isSelected: Bool
    let pillNamespace: Namespace.ID
    let onSelect: () -> Void
    let onRename: () -> Void
    let onCopyAddress: () -> Void
    var onOpenInRightSplit: (() -> Void)?
    let onClose: () -> Void

    private var isPulsingStatus: Bool {
        if session.aiActivityState.isWaitingApproval { return true }
        switch session.phase {
        case .connecting, .reconnecting, .daemonRestarting: return true
        default: return false
        }
    }

    private var dotColor: Color {
        if session.aiActivityState.isWaitingApproval {
            return MobilePalette.amber
        }
        switch session.phase {
        case .connected: return MobilePalette.pulse
        case .connecting, .reconnecting, .daemonRestarting: return MobilePalette.amber
        case .exited, .failed: return MobilePalette.coral
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                sessionDot
                Text(session.title)
                    .font(isSelected ? MobileType.footnoteStrong : MobileType.footnoteMedium)
                    .foregroundStyle(isSelected ? MobilePalette.text : MobilePalette.secondary)
                    .lineLimit(1)

                if session.aiActivityState.isWaitingApproval {
                    Text("待拍板")
                        .font(MobileType.monoMicro)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(MobilePalette.amber.opacity(0.22), in: Capsule())
                        .foregroundStyle(MobilePalette.amber)
                } else if let linkBadge = session.linkDisplayBadge, isSelected {
                    Text(linkBadge)
                        .font(MobileType.monoMicro)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(
                            (session.activeLinkType == "direct" ? MobilePalette.pulse : MobilePalette.amber).opacity(0.18),
                            in: Capsule()
                        )
                        .foregroundStyle(session.activeLinkType == "direct" ? MobilePalette.pulse : MobilePalette.amber)
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background {
                if isSelected {
                    Capsule()
                        .fill(colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.08))
                        .overlay(
                            Capsule().strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.06),
                                lineWidth: 0.5
                            )
                        )
                        .matchedGeometryEffect(id: "terminalActivePill", in: pillNamespace)
                }
            }
            .frame(minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .motionAware(MobileMotion.springSnappy, value: isSelected)
        .contextMenu {
            Button(action: onRename) {
                Label("重命名", systemImage: "pencil")
            }
            Button(action: onCopyAddress) {
                Label("复制主机地址", systemImage: "doc.on.doc")
            }
            if let onOpenInRightSplit {
                Button(action: onOpenInRightSplit) {
                    Label("置于右侧分屏", systemImage: "rectangle.split.2x1")
                }
            }
            Divider()
            Button(role: .destructive, action: onClose) {
                Label("断开", systemImage: "xmark.circle")
            }
        }
    }

    @ViewBuilder
    private var sessionDot: some View {
        if isPulsingStatus && !reduceMotion {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .phaseAnimator([0.35, 1.0]) { content, opacity in
                    content.opacity(opacity)
                } animation: { _ in
                    .easeInOut(duration: 0.6)
                }
        } else {
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
                .motionAware(MobileMotion.value, value: dotColor)
        }
    }
}
