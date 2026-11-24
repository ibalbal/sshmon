import SwiftUI
import UIKit
import SSHMonShared

struct WatchSyncDetailSheet: View {
    @EnvironmentObject private var model: MobileAppModel
    @ObservedObject private var watchSync = WatchLink.shared
    @Environment(\.dismiss) private var dismiss
    @State private var statusMessage = ""
    @State private var isPushing = false
    @State private var isStatusError = false
    @State private var copiedDiagnostics = false

    var body: some View {
        NavigationStack {
            ZStack {
                MobileAmbientCanvas(ambientTint: MobilePalette.pulse)

                ScrollView {
                    VStack(spacing: 14) {
                        MobileGlassCard(cornerRadius: 18, padding: 16) {
                            VStack(alignment: .leading, spacing: 11) {
                                MobileBentoHeader(icon: "applewatch", title: "WATCH 蓝牙与云端双通道")

                                row("配对状态", watchSync.state.iosSummary)
                                row("手表端应用", watchSync.isWatchAppInstalled ? "已安装" : (watchSync.isReachable ? "运行中" : "未检测到"))
                                row("只读云令牌", watchSync.maskedWatchToken)
                                row("表盘复杂功能", watchSync.isComplicationEnabled ? "高优直推通道" : "标准同步")
                                row("最近同步", MobileFormat.clockTime(watchSync.lastSyncedAt))

                                if !watchSync.lastSyncError.isEmpty {
                                    HStack(alignment: .top, spacing: 6) {
                                        Image(systemName: "exclamationmark.triangle.fill")
                                            .font(MobileType.captionStrong)
                                            .foregroundStyle(MobilePalette.coral)
                                            .padding(.top, 1)
                                        Text(watchSync.lastSyncError)
                                            .font(MobileType.footnoteMedium)
                                            .foregroundStyle(MobilePalette.coral)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(10)
                                    .background(MobilePalette.coral.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                }

                                if !statusMessage.isEmpty && (!isStatusError || statusMessage != watchSync.lastSyncError) {
                                    Text(statusMessage)
                                        .font(MobileType.footnoteMedium)
                                        .foregroundStyle(isStatusError ? MobilePalette.coral : MobilePalette.mint)
                                        .fixedSize(horizontal: false, vertical: true)
                                }

                                HStack(spacing: 10) {
                                    Button {
                                        Task { await pushSnapshotNow() }
                                    } label: {
                                        HStack(spacing: 6) {
                                            if isPushing {
                                                ProgressView()
                                                    .scaleEffect(0.8)
                                                    .tint(MobilePalette.ctaForeground)
                                            } else {
                                                Image(systemName: "bolt.horizontal.fill")
                                            }
                                            Text(isPushing ? "正在同步…" : "立即推送至手表")
                                        }
                                        .font(MobileType.footnoteBold)
                                        .frame(maxWidth: .infinity, minHeight: 44)
                                        .background(MobilePalette.ctaFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                        .foregroundStyle(MobilePalette.ctaForeground)
                                        .opacity(isPushing ? 0.72 : 1.0)
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(isPushing)

                                    if model.authBundle != nil {
                                        Button {
                                            Task { await rotateTokenNow() }
                                        } label: {
                                            Text("轮换令牌")
                                                .font(MobileType.footnoteStrong)
                                                .padding(.horizontal, 14)
                                                .frame(minHeight: 44)
                                                .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                                                .foregroundStyle(MobilePalette.text)
                                                .opacity(isPushing ? 0.6 : 1.0)
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(isPushing)
                                    }
                                }
                                .padding(.top, 4)
                            }
                        }

                        diagnosticsCard
                    }
                    .padding(16)
                }
            }
            .navigationTitle("Apple Watch 协同")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .onAppear {
                watchSync.refreshDiagnostics()
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var diagnosticsCard: some View {
        let diag = watchSync.diagnostics
        return MobileGlassCard(cornerRadius: 18, padding: 16) {
            VStack(alignment: .leading, spacing: 9) {
                MobileBentoHeader(icon: "stethoscope", title: "连接诊断")

                row("activationState", diag.activationState.shortLabel)
                row("isPaired", (diag.isPaired == true) ? "是" : "否")
                row("isWatchAppInstalled", (diag.isWatchAppInstalled == true) ? "是" : "否")
                row("isReachable", diag.isReachable ? "是" : "否")
                row("isComplicationEnabled", (diag.isComplicationEnabled == true) ? "是" : "否")
                row("本端 Bundle ID", diag.bundleID.isEmpty ? "—" : diag.bundleID)
                row("待发队列 (UserInfo)", "\(diag.outstandingUserInfoTransfers)")
                row("Context 发送 / 接收", "\(MobileFormat.clockTime(diag.lastContextSentAt)) / \(MobileFormat.clockTime(diag.lastContextReceivedAt))")
                row("UserInfo 发送 / 接收", "\(MobileFormat.clockTime(diag.lastUserInfoSentAt)) / \(MobileFormat.clockTime(diag.lastUserInfoReceivedAt))")
                row("表盘直推发送", MobileFormat.clockTime(diag.lastComplicationSentAt))
                row("Message 发送 / 接收", "\(MobileFormat.clockTime(diag.lastMessageSentAt)) / \(MobileFormat.clockTime(diag.lastMessageReceivedAt))")

                VStack(alignment: .leading, spacing: 3) {
                    Text("最近 WCError")
                        .font(MobileType.footnote)
                        .foregroundStyle(MobilePalette.secondary)
                    Text(diag.lastError.map { "\($0.summary) (\(MobileFormat.clockTime($0.recordedAt)))" } ?? "无")
                        .font(MobileType.monoCaption)
                        .foregroundStyle(diag.lastError == nil ? MobilePalette.text : MobilePalette.coral)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Button {
                    watchSync.refreshDiagnostics()
                    UIPasteboard.general.string = watchSync.diagnostics.formattedReport()
                    copiedDiagnostics = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: copiedDiagnostics ? "checkmark.circle.fill" : "doc.on.doc")
                        Text(copiedDiagnostics ? "已复制全部诊断文本" : "复制全部诊断文本")
                    }
                    .font(MobileType.footnoteStrong)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(MobilePalette.elevated, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .foregroundStyle(copiedDiagnostics ? MobilePalette.mint : MobilePalette.text)
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
    }

    private func pushSnapshotNow() async {
        guard !isPushing else { return }
        isPushing = true
        defer { isPushing = false }

        let outcome = await model.pushWatchSnapshotNow()
        switch outcome {
        case .deliveredRealtime(let hostCount):
            isStatusError = false
            statusMessage = "已同步至手表（蓝牙直连可达，共 \(hostCount) 台主机）。"
        case .queuedBackground(let hostCount):
            isStatusError = false
            statusMessage = "已写入最新同步上下文（共 \(hostCount) 台主机）。"
        case .pendingActivation(let hostCount):
            isStatusError = false
            statusMessage = "等待连接（会话激活后将自动重放 \(hostCount) 台主机）。"
        case .notConfiguredOnPhone(let reason):
            isStatusError = true
            statusMessage = reason
        case .failed(let reason):
            isStatusError = true
            statusMessage = reason
        }
    }

    private func rotateTokenNow() async {
        guard !isPushing else { return }
        isPushing = true
        defer { isPushing = false }

        do {
            let outcome = try await model.rotateWatchToken()
            switch outcome {
            case .deliveredRealtime(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌并同步至手表（共 \(hostCount) 台主机）。"
            case .queuedBackground(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌并写入同步上下文与必达通道（共 \(hostCount) 台主机）。"
            case .pendingActivation(let hostCount):
                isStatusError = false
                statusMessage = "已轮换只读令牌，等待连接（激活后自动重放 \(hostCount) 台主机）。"
            case .notConfiguredOnPhone(let reason), .failed(let reason):
                isStatusError = true
                statusMessage = "令牌已轮换，但同步手表失败：\(reason)"
            }
        } catch {
            isStatusError = true
            statusMessage = "轮换令牌失败：\(error.localizedDescription)"
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(MobilePalette.secondary)
            Spacer()
            Text(value)
                .font(MobileType.monoFootnote)
                .monospacedDigit()
                .foregroundStyle(MobilePalette.text)
        }
        .font(MobileType.footnote)
    }
}
