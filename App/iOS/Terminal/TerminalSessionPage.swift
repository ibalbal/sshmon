import SSHMonCore
import SwiftUI
import UIKit

struct TerminalSessionPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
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

                switch session.phase {
                case .daemonRestarting, .reconnecting:
                    // The existing recovery banner includes elapsed time, the input queue and Reconnect Now.
                    EmptyView()
                default:
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { sessionHeading }
                        VStack(alignment: .leading, spacing: 0) { sessionHeading }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .background(MobilePalette.surface)
                }
                AirTTYWaitingForAuthentication(owner: session.id)
                if session.canReconnect { connectionFeedback }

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

                if let denial = session.streamDenial {
                    AirTTYConnectionStatusView(
                        state: .streamDenied(denial.reason ?? .notPermitted, .terminal),
                        host: session.title, denialDetail: denial.detail
                    )
                    .padding(8)
                }
                if session.discardedInput != nil {
                    AirTTYConnectionStatusView(state: .inputDiscarded, host: session.title)
                        .padding(8)
                }
            }
            .motionAware(MobileMotion.content, value: isDisconnected)

            if showingFontSizeHUD || previewShowFontHUD {
                VStack(spacing: 2) {
                    Text("\(MobileTerminalAppearancePolicy.formattedFontSize(session.fontSize)) pt")
                        .font(MobileType.tileMetric)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.text)
                    if abs(session.temporaryFontSizeOffset) >= 0.25 {
                        let sign = session.temporaryFontSizeOffset > 0 ? "+" : "-"
                        let offsetText = MobileTerminalAppearancePolicy.formattedFontSize(abs(session.temporaryFontSizeOffset))
                        Text("临时缩放 \(sign)\(offsetText) pt")
                            .font(MobileType.captionStrong)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                    }
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(MobilePalette.line, lineWidth: 0.5)
                )
                .padding(.horizontal, 16)
                .motionAwareTransition(.opacity.combined(with: .scale(scale: 0.9)))
                .allowsHitTesting(false)
                .accessibilityElement(children: .combine)
            }
        }
        .onAppear {
            session.syncPresentation(isDark: colorScheme == .dark, dynamicTypeSize: dynamicTypeSize)
        }
        .onChange(of: colorScheme) { _, nextScheme in
            session.syncPresentation(isDark: nextScheme == .dark, dynamicTypeSize: dynamicTypeSize)
        }
        .onChange(of: dynamicTypeSize) { _, nextSize in
            session.syncPresentation(isDark: colorScheme == .dark, dynamicTypeSize: nextSize)
        }
        .onChange(of: session.id) { _, _ in
            session.syncPresentation(isDark: colorScheme == .dark, dynamicTypeSize: dynamicTypeSize)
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
        .onChange(of: session.fontHUDRevision) { _, _ in
            let anim = MobileMotion.animation(for: .select, reduceMotion: reduceMotion)
            withAnimation(anim) { showingFontSizeHUD = true }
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
        .onChange(of: session.fontBoundaryHitCount) { _, _ in
            fontBoundaryTrigger += 1
        }
        .sensoryFeedback(.warning, trigger: disconnectWarningTrigger)
        .sensoryFeedback(.impact(flexibility: .rigid), trigger: fontBoundaryTrigger)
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
                target: session.target,
                credentialSource: session.credentialSource,
                initialPath: session.requestedSFTPInitialPath
            )
        }
        .sheet(isPresented: Bindable(session).isShowingPortForwardSheet) {
            MobilePortForwardSheet(
                title: session.title,
                target: session.target,
                credentialSource: session.credentialSource,
                suggestedRemotePort: session.requestedPortForwardPort ?? session.detectedLocalhostPort
            )
        }
    }

    @ViewBuilder
    private var sessionHeading: some View {
        Text(session.title)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
        RouteBadgeView(source: session.routeSource, destination: session.title)
    }

    @ViewBuilder
    private var connectionFeedback: some View {
        switch session.phase {
        case .reconnecting(let startedAt):
            TimelineView(.periodic(from: startedAt, by: 1)) { context in
                reconnectBanner(.reconnecting(
                    queuedBytes: session.queuedInputBytes, queueFull: queueFull,
                    elapsedSeconds: max(0, Int(context.date.timeIntervalSince(startedAt)))
                ))
            }
        case .daemonRestarting:
            reconnectBanner(.serviceRestarting(queuedBytes: session.queuedInputBytes, queueFull: queueFull))
        case .failed(let message):
            disconnectedBanner(message)
        case .exited(let code):
            disconnectedBanner(code.map { String(localized: "会话已结束（退出码 \($0)）") }
                ?? String(localized: "会话已结束（退出码未知）"))
        case .connecting, .connected:
            EmptyView()
        }
        if let message = session.connectionNotice {
            connectionMessage(message)
        }
        if let message = session.persistenceError {
            connectionMessage(message)
        }
    }

    private var queueFull: Bool {
        if case .queueFull = session.inputNotice { return true }
        return false
    }

    private func reconnectBanner(_ state: AirTTYConnectionStatus) -> some View {
        AirTTYConnectionStatusView(state: state, host: session.title) { action in
            if action == .reconnectNow { session.reconnect() }
        }
        .padding(8)
    }

    private func disconnectedBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(message, systemImage: "exclamationmark.circle")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobilePalette.text)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 10)
            reconnectButton(String(localized: "重新连接"))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .background(MobilePalette.coral.opacity(0.14))
    }

    private func reconnectButton(_ title: String) -> some View {
        Button(action: session.reconnect) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MobilePalette.accentText)
                .frame(minHeight: MobileMetrics.minTapSize)
        }
        .buttonStyle(.plain)
    }

    private func connectionMessage(_ message: String) -> some View {
        Text(message)
            .font(.footnote)
            .foregroundStyle(MobilePalette.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(MobilePalette.surface)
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
