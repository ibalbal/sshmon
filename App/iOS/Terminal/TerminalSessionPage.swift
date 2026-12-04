import SSHMonCore
import SwiftUI
import UIKit

struct TerminalSessionPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var session: MobileTerminalSessionController
    let isActive: Bool
    var previewShowFontHUD: Bool = false
    var onFocusRequested: (() -> Void)?

    @State private var showingFontSizeHUD = false
    @State private var fontHUDDismissTask: Task<Void, Never>?
    @State private var disconnectWarningTrigger = 0
    @State private var fontBoundaryTrigger = 0

    // Local search state synced to `session.terminalView`
    @State private var searchQuery: String = ""
    @State private var searchCaseSensitive: Bool = false
    @State private var searchRegex: Bool = false
    @State private var searchCurrentMatch: Int = 0
    @State private var searchTotalMatches: Int = 0
    @State private var dismissedPortBannerPort: Int?

    private var isDisconnected: Bool {
        switch session.phase {
        case .failed, .exited: return true
        default: return false
        }
    }

    private enum SessionAuthModal: Identifiable {
        case hostTrust(MobilePromptEvent)
        case interactive(MobileSSHPromptItem)

        var id: String {
            switch self {
            case .hostTrust(let p): return "host:\(p.id)"
            case .interactive(let item): return "ssh:\(item.promptId)"
            }
        }
    }

    private var activeModal: Binding<SessionAuthModal?> {
        Binding(
            get: {
                guard isActive else { return nil }
                switch session.phase {
                case .awaitingHostTrust(let p): return .hostTrust(p)
                case .awaitingInteractivePrompt(let item): return .interactive(item)
                default: return nil
                }
            },
            set: { newVal in
                guard newVal == nil else { return }
                switch session.phase {
                case .awaitingHostTrust:
                    session.respondHostTrust(approved: false)
                case .awaitingInteractivePrompt:
                    session.respondInteractivePrompt(accepted: false)
                default:
                    break
                }
            }
        )
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if session.isSearchBarVisible {
                    TerminalSearchBar(
                        query: $searchQuery,
                        caseSensitive: $searchCaseSensitive,
                        useRegex: $searchRegex,
                        currentMatch: searchCurrentMatch,
                        totalMatches: searchTotalMatches,
                        onPrevious: {
                            let res = session.terminalView.findPreviousSearchMatch()
                            searchCurrentMatch = res.current
                            searchTotalMatches = res.total
                        },
                        onNext: {
                            let res = session.terminalView.findNextSearchMatch()
                            searchCurrentMatch = res.current
                            searchTotalMatches = res.total
                        },
                        onClose: {
                            session.isSearchBarVisible = false
                            searchQuery = ""
                            searchCurrentMatch = 0
                            searchTotalMatches = 0
                            session.terminalView.clearSearch()
                            _ = session.terminalView.becomeFirstResponder()
                        }
                    )
                }

                if let pending = session.pendingMultilinePaste {
                    TerminalMultilinePasteBar(
                        item: pending,
                        onConfirm: {
                            session.terminalView.confirmPaste(pending.text)
                            session.pendingMultilinePaste = nil
                        },
                        onCancel: {
                            session.pendingMultilinePaste = nil
                        }
                    )
                }

                if let port = session.detectedLocalhostPort,
                   port != dismissedPortBannerPort,
                   !isDisconnected {
                    HStack(spacing: 8) {
                        Image(systemName: "globe")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MobilePalette.accentText)
                        Text("检测到远端服务 :\(port)")
                            .font(MobileType.captionStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Button {
                            session.requestedPortForwardPort = port
                            session.isShowingPortForwardSheet = true
                        } label: {
                            Text("一键转发预览")
                                .font(MobileType.captionStrong)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                                .background(MobilePalette.ctaFill, in: Capsule())
                                .foregroundStyle(MobilePalette.ctaForeground)
                        }
                        .buttonStyle(.plain)

                        Button {
                            dismissedPortBannerPort = port
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(MobilePalette.muted)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(MobilePalette.surface)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MobilePalette.line).frame(height: 0.5)
                    }
                }

                if session.isAutoReconnectingAfterBackground && !isDisconnected {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.8)
                            .tint(MobilePalette.amber)
                        Text(session.transport == .meshPeer ? "正在重连 12h 持久会话…" : "重新连接中…")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(MobilePalette.attentionFill)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MobilePalette.line).frame(height: 0.5)
                    }
                    .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
                } else if isDisconnected {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(MobilePalette.coral)
                            .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
                        Text("连接已断开")
                            .font(MobileType.footnoteStrong)
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Button {
                            session.reconnect()
                        } label: {
                            Text("重新连接")
                                .font(MobileType.footnoteStrong)
                                .foregroundStyle(MobilePalette.pulse)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 32)
                        }
                        .buttonStyle(PressableButtonStyle())
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(MobilePalette.coral.opacity(0.14))
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(MobilePalette.coral.opacity(0.3)).frame(height: 0.5)
                    }
                    .motionAwareTransition(.move(edge: .top).combined(with: .opacity))
                }

                ZStack(alignment: .bottomTrailing) {
                    MobileTerminalRepresentable(session: session, isFocusedSession: isActive)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                onFocusRequested?()
                            }
                        )

                    if session.scrolledLinesFromBottom > 0 || session.isScrollLocked {
                        Button {
                            session.terminalView.scrollToBottom()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.down.to.line.compact")
                                Text(session.scrolledLinesFromBottom > 0 ? "回到底部 (-\(session.scrolledLinesFromBottom))" : "解除锁屏")
                            }
                            .font(MobileType.captionStrong)
                            .monospacedDigit()
                            .padding(.horizontal, 12)
                            .frame(minHeight: MobileMetrics.minTapSize)
                            .background(MobilePalette.surface.opacity(0.95), in: Capsule())
                            .foregroundStyle(MobilePalette.amber)
                            .overlay(Capsule().strokeBorder(MobilePalette.amber.opacity(0.45), lineWidth: 1))
                        }
                        .buttonStyle(PressableButtonStyle())
                        .padding(12)
                    }
                }
            }
            .motionAware(MobileMotion.content, value: isDisconnected)
            .motionAware(MobileMotion.content, value: session.isAutoReconnectingAfterBackground)

            if showingFontSizeHUD || previewShowFontHUD {
                Text("\(Int(session.fontSize.rounded())) pt")
                    .font(MobileType.tileMetric)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.text)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(MobilePalette.line, lineWidth: 0.5)
                    )
                    .motionAwareTransition(.opacity.combined(with: .scale(scale: 0.9)))
                    .allowsHitTesting(false)
            }
        }
        .onChange(of: searchQuery) { _, _ in recomputeSearch() }
        .onChange(of: searchCaseSensitive) { _, _ in recomputeSearch() }
        .onChange(of: searchRegex) { _, _ in recomputeSearch() }
        .onChange(of: session.phase) { oldPhase, _ in
            let wasDisconnected: Bool
            switch oldPhase {
            case .failed, .exited: wasDisconnected = true
            default: wasDisconnected = false
            }
            if !wasDisconnected && isDisconnected && isActive {
                disconnectWarningTrigger += 1
            }
        }
        .onChange(of: session.fontSize) { oldSize, newSize in
            guard abs(oldSize - newSize) >= 0.25 else { return }
            let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
            withAnimation(anim) { showingFontSizeHUD = true }
            if newSize <= session.terminalView.minFontSize || newSize >= session.terminalView.maxFontSize {
                fontBoundaryTrigger += 1
            }
            fontHUDDismissTask?.cancel()
            fontHUDDismissTask = Task {
                try? await Task.sleep(for: .milliseconds(800))
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    withAnimation(MobileMotion.animation(for: .select, reduceMotion: reduceMotion)) {
                        showingFontSizeHUD = false
                    }
                }
            }
        }
        .sensoryFeedback(.warning, trigger: disconnectWarningTrigger)
        .sensoryFeedback(.impact(flexibility: .rigid), trigger: fontBoundaryTrigger)
        .sheet(item: activeModal) { modal in
            switch modal {
            case .hostTrust(let prompt):
                HostKeyVerificationModal(prompt: prompt) { approved in
                    session.respondHostTrust(approved: approved)
                }
            case .interactive(let item):
                if item.isHostKeyPrompt {
                    HostKeyVerificationModal(prompt: item.asMobilePromptEvent) { approved in
                        session.respondInteractivePrompt(accepted: approved, remember: approved)
                    }
                } else {
                    TwoFactorPromptModal(
                        prompt: item,
                        onSubmit: { secret in
                            session.respondInteractivePrompt(accepted: true, secret: secret)
                        },
                        onCancel: {
                            session.respondInteractivePrompt(accepted: false)
                        }
                    )
                }
            }
        }
        .sheet(isPresented: Bindable(session).isShowingSnapshotSheet) {
            TerminalTextSnapshotSheet(
                title: session.title,
                visibleText: session.terminalView.visibleScreenText(),
                scrollbackText: session.terminalView.scrollbackSnapshotText(maxLines: 400),
                onOpenPathInSFTP: { remotePath in
                    session.requestedSFTPInitialPath = remotePath
                    session.isShowingSFTPSheet = true
                },
                onOpenLocalhostPort: { port in
                    session.requestedPortForwardPort = port
                    session.isShowingPortForwardSheet = true
                }
            )
        }
        .sheet(isPresented: Bindable(session).isShowingSnippetsSheet, onDismiss: {
            session.syncToolbarSnippets()
        }) {
            TerminalSnippetsSheet(
                initialParameterEntry: session.pendingParameterSnippet
            ) { command, autoExec in
                session.sendCommandText(command, executeImmediately: autoExec)
            }
        }
        .sheet(isPresented: Bindable(session).isShowingSFTPSheet) {
            MobileSFTPBrowserSheet(
                title: session.title,
                transport: session.transport,
                sshConfig: session.sshConfig,
                peerNodeID: session.peerNodeID,
                initialPath: session.requestedSFTPInitialPath
            )
        }
        .sheet(isPresented: Bindable(session).isShowingPortForwardSheet) {
            MobilePortForwardSheet(
                title: session.title,
                transport: session.transport,
                sshConfig: session.sshConfig,
                peerNodeID: session.peerNodeID,
                suggestedRemotePort: session.requestedPortForwardPort ?? session.detectedLocalhostPort
            )
        }
    }

    private func recomputeSearch() {
        let res = session.terminalView.updateSearch(
            query: searchQuery,
            caseSensitive: searchCaseSensitive,
            regex: searchRegex
        )
        searchCurrentMatch = res.current
        searchTotalMatches = res.total
    }
}
