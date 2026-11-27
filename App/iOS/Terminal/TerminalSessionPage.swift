import SSHMonCore
import SwiftUI
import UIKit

struct TerminalSessionPage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var session: MobileTerminalSessionController
    let isActive: Bool
    var previewShowFontHUD: Bool = false

    @State private var showingFontSizeHUD = false
    @State private var fontHUDDismissTask: Task<Void, Never>?
    @State private var disconnectWarningTrigger = 0
    @State private var fontBoundaryTrigger = 0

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

    private var multilineAlertPresented: Binding<Bool> {
        Binding(
            get: { isActive && session.pendingMultilinePaste != nil },
            set: { if !$0 { session.pendingMultilinePaste = nil } }
        )
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                if session.isAutoReconnectingAfterBackground && !isDisconnected {
                    HStack(spacing: 8) {
                        ProgressView()
                            .scaleEffect(0.8)
                            .tint(MobilePalette.amber)
                        Text("重新连接中…")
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
        .onChange(of: session.phase) { oldPhase, newPhase in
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
        .alert(
            "确认粘贴多行命令？",
            isPresented: multilineAlertPresented,
            presenting: session.pendingMultilinePaste
        ) { pending in
            Button("取消", role: .cancel) { session.pendingMultilinePaste = nil }
            Button("确认发送 (\(pending.lineCount) 行)", role: .destructive) {
                session.terminalView.confirmPaste(pending.text)
                session.pendingMultilinePaste = nil
            }
        } message: { pending in
            let preview = String(pending.text.prefix(180))
            Text("多行文本包含换行符，粘贴至 Shell 可能立即执行：\n\n\(preview)")
        }
    }
}
