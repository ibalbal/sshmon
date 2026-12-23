import SSHMonCore
import SwiftUI
import UIKit

/// Floating Liquid Glass top chrome bar for active terminal sessions.
/// Programs strictly against `MobileTerminalSessionDriving` (zero live `Terminal` reads,
/// zero high-frequency tab-switch spring animations, zero infinite pulsing dots).
struct TerminalTopStrip<Session: MobileTerminalSessionDriving>: View {
    @Environment(TerminalStore.self) private var terminalStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.locale) private var locale

    let sessions: [Session]
    let activeSession: Session
    let presentationState: TerminalWorkspacePresentationState
    let responderCoordinator: TerminalFirstResponderCoordinator
    let onDismissCover: () -> Void
    let onSelectSession: (UUID) -> Void
    let onRenameSession: (UUID, String) -> Void
    let onNewSession: () -> Void
    let onReconnectAsNewSession: (UUID) -> Void
    let onDetachSession: (UUID) -> Void
    let onRequestCloseSession: (UUID) -> Void
    let onRequestForgetSession: (UUID) -> Void

    @State private var showingSplitPopover = false
    @State private var renamingSessionID: UUID?
    @State private var renameDraft: String = ""

    private var isRegularWidth: Bool {
        horizontalSizeClass == .regular
    }

    private var activePresentation: TerminalSessionHeaderPresentation {
        TerminalSessionHeaderPresentation.make(from: activeSession)
    }

    private var activeSearchVisible: Bool {
        presentationState.isSearchVisible(for: activeSession.id)
    }

    private var splitPaneItems: [TerminalSplitPaneItem] {
        terminalStore.splitLeafIDs.compactMap { leafID in
            guard let session = sessions.first(where: { $0.id == leafID }) else { return nil }
            return TerminalSplitPaneItem(
                id: session.id,
                title: session.title,
                subtitle: session.subtitle,
                isFocused: session.id == activeSession.id
            )
        }
    }

    private var currentCompanionChoice: TerminalSplitCompanionChoice {
        switch terminalStore.companionPane {
        case nil: return .none
        case .diff: return .diff
        case .telemetry: return .telemetry
        case .sftp: return .sftp
        }
    }

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onDismissCover) {
                Image(systemName: "xmark")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(width: 34, height: 34)
                    .background(
                        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06),
                        in: Circle()
                    )
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("返回终端列表")

            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(sessions, id: \.id) { sess in
                            let sessPresentation = TerminalSessionHeaderPresentation.make(from: sess)
                            TerminalSessionTabItem(
                                session: sess,
                                isSelected: sess.id == activeSession.id,
                                presentation: sessPresentation,
                                onSelect: { onSelectSession(sess.id) },
                                onRename: {
                                    renameDraft = sess.title
                                    renamingSessionID = sess.id
                                },
                                onCopyAddress: {
                                    UIPasteboard.general.string = sess.subtitle
                                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                                },
                                onOpenInRightSplit: isRegularWidth && terminalStore.canOpenInRightSplit(sess.id) ? {
                                    _ = terminalStore.openSessionInRightSplit(sess.id)
                                } : nil,
                                onDetach: sessPresentation.canDetach ? { onDetachSession(sess.id) } : nil,
                                onClose: { onRequestCloseSession(sess.id) },
                                onForget: { onRequestForgetSession(sess.id) }
                            )
                            .id(sess.id)
                        }
                    }
                    .padding(.horizontal, 2)
                }
                .onChange(of: activeSession.id) { _, newID in
                    // High-frequency tab switch stays instant (`interaction-motion.md` §0).
                    proxy.scrollTo(newID, anchor: .center)
                }
            }

            TerminalTranscriptToolbarButton(session: activeSession)

            Button {
                presentationState.dispatch(.openTextSnapshot, to: activeSession.id)
            } label: {
                Image(systemName: "text.viewfinder")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("文本快照选择复制")

            if !activeSession.state.isHistoryOnly {
                Button {
                    presentationState.dispatch(.openSFTP(initialPath: nil), to: activeSession.id)
                } label: {
                    Image(systemName: "folder")
                        .font(MobileType.footnoteStrong)
                        .foregroundStyle(MobilePalette.text)
                        .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(PressableButtonStyle())
                .accessibilityLabel("SFTP 文件管理")
            }

            if isRegularWidth {
                splitPopoverButton
            }

            Button(action: onNewSession) {
                Image(systemName: "plus")
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.text)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PressableButtonStyle())
            .accessibilityLabel("新建终端会话")

            overflowActionsMenu
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .liquidGlassChrome(in: RoundedRectangle(cornerRadius: 24, style: .continuous), interactive: false)
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 6)
        .alert(
            "重命名会话",
            isPresented: Binding(get: { renamingSessionID != nil }, set: { if !$0 { renamingSessionID = nil } }),
            presenting: renamingSessionID
        ) { targetID in
            TextField("会话名称（最多 64 个字符）", text: $renameDraft)
            Button("取消", role: .cancel) { renamingSessionID = nil }
            Button("保存") {
                if let trimmed = TerminalTabRenamePolicy.normalizedTitle(renameDraft) {
                    onRenameSession(targetID, trimmed)
                }
                renamingSessionID = nil
            }
            .disabled(TerminalTabRenamePolicy.normalizedTitle(renameDraft) == nil)
            .keyboardShortcut(.defaultAction)
        }
    }

    private var splitPopoverButton: some View {
        let count = max(1, splitPaneItems.count)
        let activeSplit = count > 1 || terminalStore.companionPane != nil
        return Button {
            showingSplitPopover.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.grid.2x2")
                    .font(MobileType.captionStrong)
                    .accessibilityHidden(true)
                Text(verbatim: "\(count)/\(terminalStore.maxTerminalLeaves)")
                    .font(MobileType.monoCaptionStrong)
                    .monospacedDigit()
            }
            .foregroundStyle(activeSplit ? MobilePalette.accentText : MobilePalette.text)
            .padding(.horizontal, 8)
            .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableButtonStyle())
        .accessibilityLabel("窗格布局，当前 \(count) / \(terminalStore.maxTerminalLeaves)")
        .popover(isPresented: $showingSplitPopover) {
            TerminalSplitControlsPopover(
                panes: splitPaneItems,
                maxLeaves: terminalStore.maxTerminalLeaves,
                companionPane: currentCompanionChoice,
                canBroadcastInput: terminalStore.canBroadcastInput,
                isBroadcastInputEnabled: terminalStore.isBroadcastInputEnabled,
                onSplitRight: {
                    showingSplitPopover = false
                    if let active = terminalStore.activeSession {
                        _ = terminalStore.duplicateSessionIntoSplit(active, axis: .horizontal)
                    }
                },
                onSplitDown: {
                    showingSplitPopover = false
                    if let active = terminalStore.activeSession {
                        _ = terminalStore.duplicateSessionIntoSplit(active, axis: .vertical)
                    }
                },
                onEqualize: {
                    showingSplitPopover = false
                    terminalStore.equalizeSplits()
                },
                onCloseFocused: {
                    showingSplitPopover = false
                    onRequestCloseSession(activeSession.id)
                },
                onFocusPane: { paneID in
                    showingSplitPopover = false
                    _ = terminalStore.focusSession(id: paneID)
                },
                onSelectCompanion: { choice in
                    showingSplitPopover = false
                    switch choice {
                    case .none: terminalStore.setCompanionPane(nil)
                    case .diff: terminalStore.setCompanionPane(.diff)
                    case .telemetry: terminalStore.setCompanionPane(.telemetry)
                    case .sftp: terminalStore.setCompanionPane(.sftp)
                    }
                },
                onToggleBroadcast: {
                    showingSplitPopover = false
                    terminalStore.toggleBroadcastInput()
                }
            )
            .frame(width: 340, height: 480)
        }
    }

    private var overflowActionsMenu: some View {
        Menu {
            Section(sessionInfoHeader) {
                Button {
                    if activeSearchVisible {
                        presentationState.setSearchVisible(false, for: activeSession.id)
                        Task { _ = await activeSession.search(nil) }
                    } else {
                        presentationState.setSearchVisible(true, for: activeSession.id)
                    }
                } label: {
                    Label(activeSearchVisible ? "关闭搜索栏 (⌘F)" : "搜索历史输出 (⌘F)", systemImage: "magnifyingglass")
                }
                Button {
                    presentationState.dispatch(.openTextSnapshot, to: activeSession.id)
                } label: {
                    Label("文本快照与复制", systemImage: "text.viewfinder")
                }
                if !activeSession.state.isHistoryOnly {
                    Button {
                        presentationState.dispatch(.openSFTP(initialPath: nil), to: activeSession.id)
                    } label: {
                        Label("SFTP 文件管理", systemImage: "folder")
                    }
                    Button {
                        presentationState.dispatch(.openPortForward(port: activeSession.state.detectedLocalhostPort), to: activeSession.id)
                    } label: {
                        Label("端口转发与本地预览", systemImage: "globe")
                    }
                    Button {
                        presentationState.dispatch(.openSnippets(parameterSnippet: nil), to: activeSession.id)
                    } label: {
                        Label("快捷指令与变量模板", systemImage: "bolt")
                    }
                }
            }

            Section {
                Button { activeSession.adjustFontSize(by: 1.5) } label: {
                    Label("放大字号", systemImage: "textformat.size.larger")
                }
                Button { activeSession.adjustFontSize(by: -1.5) } label: {
                    Label("缩小字号", systemImage: "textformat.size.smaller")
                }
                Button { activeSession.resetFontSize() } label: {
                    Label("恢复默认字号", systemImage: "textformat.size")
                }
                if activeSession.canLockScrollback || activeSession.state.scroll.isUserScrolling {
                    Button {
                        activeSession.toggleScrollbackLock()
                    } label: {
                        Label(
                            activeSession.state.scroll.isUserScrolling ? "回到最新输出" : "锁定历史滚屏",
                            systemImage: activeSession.state.scroll.isUserScrolling ? "arrow.down.to.line.compact" : "lock"
                        )
                    }
                }
            }

            Section {
                Button {
                    Task { @MainActor in
                        if let text = await TerminalSessionClipboardAction.resolveCopyPayload(from: activeSession) {
                            UIPasteboard.general.string = text
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                        } else {
                            presentationState.dispatch(.openTextSnapshot, to: activeSession.id)
                        }
                    }
                } label: {
                    Label("复制选区或当前屏显", systemImage: "doc.on.doc")
                }
                if !activeSession.state.isHistoryOnly {
                    Button { activeSession.requestPasteFromClipboard() } label: {
                        Label("粘贴剪贴板", systemImage: "doc.on.clipboard")
                    }
                    Button { responderCoordinator.toggleKeyboard() } label: {
                        Label("显示 / 收起软键盘", systemImage: "keyboard")
                    }
                    Button { activeSession.clearScrollback() } label: {
                        Label("清空历史滚屏", systemImage: "eraser")
                    }
                    Button { activeSession.resetTerminalModes() } label: {
                        Label("重置终端模式", systemImage: "arrow.counterclockwise")
                    }
                }
            }

            Section {
                if activePresentation.isReconnectingLink {
                    Button { activeSession.reconnectNow() } label: {
                        Label("立即重连", systemImage: "arrow.clockwise")
                    }
                } else if !activeSession.state.isHistoryOnly, case .attached = activeSession.state.link {
                    Button { activeSession.reconnectNow() } label: {
                        Label("重新连接当前会话", systemImage: "arrow.clockwise")
                    }
                } else if activePresentation.primaryAction == .reconnectAsNew {
                    Button { onReconnectAsNewSession(activeSession.id) } label: {
                        Label("重新连接（新开会话）", systemImage: "arrow.clockwise")
                    }
                }
                if activePresentation.canDetach {
                    Button { onDetachSession(activeSession.id) } label: {
                        Label("分离（保留后台运行）", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                }
                Button(role: activePresentation.requiresCloseConfirmation ? .destructive : nil) {
                    onRequestCloseSession(activeSession.id)
                } label: {
                    Label(activePresentation.closeMenuTitle, systemImage: "xmark.circle")
                }
                if activePresentation.canForget {
                    Button(role: .destructive) { onRequestForgetSession(activeSession.id) } label: {
                        Label(activePresentation.forgetMenuTitle, systemImage: "trash")
                    }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.text)
                .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多终端操作")
    }

    private var sessionInfoHeader: String {
        var parts = [
            activeSession.subtitle,
            "\(activeSession.currentCols)×\(activeSession.currentRows)",
            "\(Int(activeSession.effectiveFontSize.rounded()))pt"
        ]
        if let route = activeSession.routeSource.summary(languageCode: locale.identifier),
           !activeSession.state.isHistoryOnly {
            parts.append(route)
        }
        return parts.joined(separator: " · ")
    }
}
