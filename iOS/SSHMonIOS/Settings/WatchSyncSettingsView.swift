import SwiftUI
import UIKit
import SSHMonShared

struct WatchSyncSettingsView: View {
    @Environment(AuthStore.self) private var authStore
    @Environment(WatchBridge.self) private var watchBridge
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var watchSync = WatchLink.shared

    @State private var statusMessage = ""
    @State private var isPushing = false
    @State private var pushSucceeded = false
    @State private var isStatusError = false
    @State private var pushSuccessTrigger = 0
    @State private var pushErrorTrigger = 0

    var body: some View {
        List {
            Section("连接状态") {
                HStack(spacing: 10) {
                    syncStatusDot
                    Text("当前状态")
                        .foregroundStyle(MobilePalette.secondary)
                    Spacer()
                    Text(isPushing ? "正在同步…" : watchSync.state.iosSummary)
                        .font(MobileType.subheadlineStrong)
                        .foregroundStyle(statusTint)
                        .contentTransition(.interpolate)
                }

                row("手表端应用", watchSync.isWatchAppInstalled ? "已安装" : (watchSync.isReachable ? "运行中" : "未检测到"))
                row("只读云令牌", watchSync.maskedWatchToken)
                row("表盘复杂功能", watchSync.isComplicationEnabled ? "高优直推通道" : "标准同步")
                row("最近同步", MobileFormat.clockTime(watchSync.lastSyncedAt))
            }

            if !watchSync.lastSyncError.isEmpty || (!statusMessage.isEmpty && isStatusError) {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(MobilePalette.coral)
                            .padding(.top, 2)
                        Text(!statusMessage.isEmpty && isStatusError ? statusMessage : watchSync.lastSyncError)
                            .font(MobileType.footnote)
                            .foregroundStyle(MobilePalette.coral)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            } else if !statusMessage.isEmpty {
                Section {
                    Text(statusMessage)
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.pulse)
                }
            }

            Section("同步操作") {
                Button {
                    Task { await pushSnapshotNow() }
                } label: {
                    HStack(spacing: 8) {
                        Group {
                            if isPushing {
                                ProgressView()
                                    .controlSize(.small)
                            } else if pushSucceeded {
                                if reduceMotion {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(MobilePalette.pulse)
                                } else {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(MobilePalette.pulse)
                                        .symbolEffect(.bounce, value: pushSuccessTrigger)
                                }
                            } else {
                                Image(systemName: "bolt.horizontal.fill")
                                    .foregroundStyle(MobilePalette.pulse)
                            }
                        }
                        .contentTransition(.symbolEffect(.replace))
                        .frame(width: 22)

                        Text(isPushing ? "正在推送至手表…" : (pushSucceeded ? "已推送至手表" : "立即推送至手表"))
                            .font(MobileType.bodyStrong)
                            .foregroundStyle(MobilePalette.text)
                            .contentTransition(.interpolate)
                    }
                    .frame(minHeight: MobileMetrics.minTapSize - 10)
                }
                .disabled(isPushing)

                if authStore.authBundle != nil {
                    Button {
                        Task { await rotateTokenNow() }
                    } label: {
                        Label("轮换只读令牌", systemImage: "key.horizontal")
                            .foregroundStyle(MobilePalette.text)
                    }
                    .disabled(isPushing)
                }
            }

            Section {
                NavigationLink {
                    WatchDiagnosticsView()
                } label: {
                    HStack {
                        Text("高级")
                            .foregroundStyle(MobilePalette.text)
                        Spacer()
                        Text("连接诊断")
                            .font(MobileType.subheadline)
                            .foregroundStyle(MobilePalette.muted)
                    }
                }
            } footer: {
                Text("日常由 iPhone 蓝牙自动推送多机快照；手机不在身边时，手表通过 HTTPS 只读令牌直接拉取最新状态。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.muted)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(MobilePalette.groupedBackground.ignoresSafeArea())
        .navigationTitle("Apple Watch")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.success, trigger: pushSuccessTrigger)
        .sensoryFeedback(.error, trigger: pushErrorTrigger)
        .onAppear {
            watchSync.refreshDiagnostics()
        }
    }

    @ViewBuilder
    private var syncStatusDot: some View {
        let dot = Circle()
            .fill(statusTint)
            .frame(width: MobileMetrics.statusDotSize, height: MobileMetrics.statusDotSize)
        if isPushing && !reduceMotion {
            dot.phaseAnimator([0.35, 1.0]) { view, opacity in
                view.opacity(opacity)
            } animation: { _ in
                .easeInOut(duration: 0.6)
            }
        } else {
            dot
        }
    }

    private var statusTint: Color {
        if isPushing { return MobilePalette.amber }
        switch watchSync.state {
        case .reachable: return MobilePalette.pulse
        case .backgroundOnly: return MobilePalette.cyan
        case .notPaired, .appNotInstalled: return MobilePalette.amber
        case .inactive: return MobilePalette.muted
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(MobilePalette.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
        }
    }

    private func pushSnapshotNow() async {
        guard !isPushing else { return }
        isPushing = true
        pushSucceeded = false
        defer { isPushing = false }

        let outcome = await watchBridge.pushSnapshotNow()
        switch outcome {
        case .deliveredRealtime(let hostCount):
            isStatusError = false
            statusMessage = "已同步至手表（蓝牙直连可达，共 \(hostCount) 台主机）。"
            markPushSuccess()
        case .queuedBackground(let hostCount):
            isStatusError = false
            statusMessage = "已写入最新同步上下文（共 \(hostCount) 台主机）。"
            markPushSuccess()
        case .pendingActivation(let hostCount):
            isStatusError = false
            statusMessage = "等待连接（会话激活后将自动重放 \(hostCount) 台主机）。"
            markPushSuccess()
        case .notConfiguredOnPhone(let reason), .failed(let reason):
            isStatusError = true
            statusMessage = reason
            pushErrorTrigger += 1
        }
    }

    private func rotateTokenNow() async {
        guard !isPushing else { return }
        isPushing = true
        pushSucceeded = false
        defer { isPushing = false }

        do {
            let outcome = try await watchBridge.rotateWatchToken()
            switch outcome {
            case .deliveredRealtime(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌并同步至手表（共 \(hostCount) 台主机）。"
                markPushSuccess()
            case .queuedBackground(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌并写入同步上下文与必达通道（共 \(hostCount) 台主机）。"
                markPushSuccess()
            case .pendingActivation(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌，等待连接（激活后自动重放 \(hostCount) 台主机）。"
                markPushSuccess()
            case .notConfiguredOnPhone(let reason), .failed(let reason):
                isStatusError = true
                statusMessage = "令牌已轮换，但同步手表失败：\(reason)"
                pushErrorTrigger += 1
            }
        } catch {
            isStatusError = true
            statusMessage = MobileAPIError.friendlyMessage(for: error, fallback: "轮换只读令牌失败，请稍后重试。")
            pushErrorTrigger += 1
        }
    }

    private func markPushSuccess() {
        pushSucceeded = true
        pushSuccessTrigger += 1
        Task {
            try? await Task.sleep(for: .milliseconds(1500))
            await MainActor.run { pushSucceeded = false }
        }
    }
}

/// Sheet wrapper preserving backwards compatibility if invoked modally.
struct WatchSyncDetailSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            WatchSyncSettingsView()
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                    }
                }
        }
        .presentationDetents([.medium, .large])
    }
}
