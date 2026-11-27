import SSHMonCore
import SwiftUI
import UIKit

struct ServerConnectionTestSection: View {
    let makeConnection: () -> Result<MobileNativeSSHConnectionPayload, MobileBridgeError>

    @State private var isTesting = false
    @State private var report: SSHConnectionProbeReport?
    @State private var inlineError: String = ""
    @State private var activePrompt: MobileSSHPromptItem?
    @State private var lastPromptDismissedAt: Date?
    @State private var testTask: Task<Void, Never>?
    @State private var promptPollTask: Task<Void, Never>?
    @State private var copiedFingerprint = false

    private static let stageDisplayNames: [String: String] = [
        "tcp": "TCP",
        "jump": "跳板",
        "handshake": "SSH 握手",
        "hostKey": "主机指纹",
        "auth": "身份认证",
        "probe": "远端环境",
    ]

    var body: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    startConnectionTest()
                } label: {
                    HStack(spacing: 8) {
                        if isTesting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "stethoscope")
                                .font(MobileType.subheadlineStrong)
                        }
                        Text(isTesting ? "正在诊断连接阶段…" : "测试连接与阶段诊断")
                            .font(MobileType.subheadlineStrong)
                    }
                    .frame(maxWidth: .infinity, minHeight: 36)
                }
                .disabled(isTesting)

                if isTesting {
                    Button("取消", role: .cancel) {
                        cancelTest()
                    }
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(MobilePalette.coral)
                }
            }

            if !inlineError.isEmpty {
                Label(inlineError, systemImage: "exclamationmark.triangle.fill")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.coral)
            }

            if let report {
                probeSummaryView(report)
            }
        } header: {
            Text("连接诊断")
        } footer: {
            Text("按当前草稿逐阶段校验 TCP、跳板、SSH 握手、主机指纹、身份认证与远端系统环境，不修改已保存配置。")
        }
        .onDisappear {
            cancelTest()
        }
        .sheet(item: $activePrompt) { item in
            if item.isHostKeyPrompt {
                HostKeyVerificationModal(prompt: item.asMobilePromptEvent) { approved in
                    respondToPrompt(item, accepted: approved, secret: "", remember: approved)
                }
            } else {
                TwoFactorPromptModal(
                    prompt: item,
                    onSubmit: { secret in
                        respondToPrompt(item, accepted: true, secret: secret, remember: false)
                    },
                    onCancel: {
                        respondToPrompt(item, accepted: false, secret: "", remember: false)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func probeSummaryView(_ report: SSHConnectionProbeReport) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: report.ok ? "checkmark.seal.fill" : "xmark.octagon.fill")
                    .foregroundStyle(report.ok ? MobilePalette.pulse : MobilePalette.coral)
                Text(report.ok ? "连接诊断全部通过" : failureHeadline(for: report))
                    .font(MobileType.footnoteStrong)
                    .foregroundStyle(report.ok ? MobilePalette.pulse : MobilePalette.coral)
                Spacer()
                if report.totalMs > 0 {
                    Text("\(report.totalMs) ms")
                        .font(MobileType.monoCaptionStrong)
                        .monospacedDigit()
                        .foregroundStyle(MobilePalette.secondary)
                }
            }

            if !report.stages.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(report.stages) { stage in
                        stageRow(stage)
                    }
                }
            }

            if !report.serverVersion.isEmpty || !report.hostKeyFingerprint.isEmpty ||
                !report.availableAuthMethods.isEmpty || !report.remoteSystemSummary.isEmpty {
                Divider()
                diagnosticMetadataView(report)
            }

            if !report.ok && !report.error.isEmpty {
                Text(report.error)
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.coral)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 4)
    }

    private func stageRow(_ stage: SSHConnectionProbeStage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: stageIcon(stage.status))
                .font(MobileType.footnoteStrong)
                .foregroundStyle(stageColor(stage.status))
                .frame(width: 16, alignment: .center)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(Self.stageDisplayNames[stage.name] ?? stage.label)
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.text)
                    Spacer()
                    if stage.status != "skipped" {
                        Text("\(stage.durationMs) ms")
                            .font(MobileType.monoMicro)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.secondary)
                    }
                }
                if !stage.detail.isEmpty {
                    Text(stage.detail)
                        .font(MobileType.caption)
                        .foregroundStyle(stage.status == "failed" ? MobilePalette.coral : MobilePalette.secondary)
                        .lineLimit(3)
                }
            }
        }
    }

    @ViewBuilder
    private func diagnosticMetadataView(_ report: SSHConnectionProbeReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !report.serverVersion.isEmpty {
                metadataRow(label: "服务端标识", value: report.serverVersion, mono: true)
            }
            if !report.hostKeyFingerprint.isEmpty {
                HStack(alignment: .top, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.hostKeyAlgorithm.isEmpty ? "主机指纹" : "主机指纹 · \(report.hostKeyAlgorithm)")
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                        Text(report.hostKeyFingerprint)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.text)
                            .textSelection(.enabled)
                    }
                    Spacer(minLength: 6)
                    Button(copiedFingerprint ? "已复制" : "复制") {
                        UIPasteboard.general.string = report.hostKeyFingerprint
                        copiedFingerprint = true
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        Task {
                            try? await Task.sleep(for: .seconds(1.5))
                            copiedFingerprint = false
                        }
                    }
                    .font(MobileType.captionStrong)
                }
            }
            if !report.availableAuthMethods.isEmpty {
                metadataRow(label: "认证方式", value: report.availableAuthMethods.joined(separator: ", "), mono: true)
            }
            if !report.remoteSystemSummary.isEmpty {
                metadataRow(label: "远端环境", value: report.remoteSystemSummary, mono: true)
            }
        }
    }

    private func metadataRow(label: String, value: String, mono: Bool) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(MobileType.caption)
                .foregroundStyle(MobilePalette.secondary)
            Text(value)
                .font(mono ? MobileType.monoCaption : MobileType.caption)
                .foregroundStyle(MobilePalette.text)
                .textSelection(.enabled)
        }
    }

    private func failureHeadline(for report: SSHConnectionProbeReport) -> String {
        if !report.failedStage.isEmpty {
            let stageName = Self.stageDisplayNames[report.failedStage] ?? report.failedStage
            return "在「\(stageName)」阶段失败"
        }
        return "连接诊断未通过"
    }

    private func stageIcon(_ status: String) -> String {
        switch status {
        case "ok": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        default: return "minus.circle"
        }
    }

    private func stageColor(_ status: String) -> Color {
        switch status {
        case "ok": return MobilePalette.pulse
        case "failed": return MobilePalette.coral
        default: return MobilePalette.muted
        }
    }

    private func startConnectionTest() {
        cancelTest()
        inlineError = ""
        report = nil

        let conn: MobileNativeSSHConnectionPayload
        switch makeConnection() {
        case .success(let built): conn = built
        case .failure(let err):
            inlineError = err.localizedDescription
            return
        }

        let sessionID = "ios-probe-\(UUID().uuidString.lowercased())"
        isTesting = true

        promptPollTask = MobileBridgeClient.shared.makeSSHPromptPollingTask(
            sessionID: sessionID,
            lastDismissedAt: { lastPromptDismissedAt },
            onPrompt: { activePrompt = $0 }
        )

        testTask = Task {
            defer {
                promptPollTask?.cancel()
                promptPollTask = nil
                activePrompt = nil
                isTesting = false
            }
            do {
                let result = try await MobileBridgeClient.shared.testSSHConnection(
                    conn, promptSessionID: sessionID, timeoutSeconds: conn.timeoutSeconds
                )
                guard !Task.isCancelled else { return }
                report = result
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            } catch {
                guard !Task.isCancelled else { return }
                inlineError = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func respondToPrompt(_ item: MobileSSHPromptItem, accepted: Bool, secret: String, remember: Bool) {
        if activePrompt?.id == item.id {
            lastPromptDismissedAt = Date()
            activePrompt = nil
        }
        Task {
            try? await MobileBridgeClient.shared.respondSSHPrompt(
                promptID: item.promptId, accepted: accepted, secret: secret, remember: remember
            )
        }
    }

    private func cancelTest() {
        if let pending = activePrompt {
            activePrompt = nil
            Task { try? await MobileBridgeClient.shared.respondSSHPrompt(promptID: pending.promptId, accepted: false) }
        }
        promptPollTask?.cancel(); promptPollTask = nil
        testTask?.cancel(); testTask = nil
        isTesting = false
    }
}
