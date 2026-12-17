import SSHMonCore
import SSHMonShared
import SwiftUI
import UIKit

struct ServerConnectionTestSection: View {
    let makeTarget: () throws -> (target: AirTTYConnectionTarget, credentialSource: any AirTTYCredentialSource)

    private var isTesting: Bool { testTask != nil }
    @Environment(\.airttyConnectionPromptOwner) private var connectionPromptOwner
    @State private var report: AirTTYProbeReport?
    @State private var inlineError: String = ""
    @State private var testTask: Task<Void, Never>?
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
            VStack(alignment: .leading, spacing: 4) {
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
                    .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                }
                .disabled(isTesting)

                if isTesting {
                    Button("取消", role: .cancel) {
                        cancelTest()
                    }
                    .font(MobileType.footnoteStrong)
                    .frame(minHeight: MobileMetrics.minTapSize)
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
            Text("使用当前填写的地址和凭据测试。")
        }
        .onDisappear {
            cancelTest()
        }
    }

    @ViewBuilder
    private func probeSummaryView(_ report: AirTTYProbeReport) -> some View {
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
                    ForEach(Array(report.stages.enumerated()), id: \.offset) { _, stage in
                        stageRow(stage)
                    }
                }
            }

            if !report.serverVersion.isEmpty || !report.hostKeyFingerprint.isEmpty ||
                !report.availableAuthMethods.isEmpty || !report.remoteSystemSummary.isEmpty || report.engine != nil ||
                !report.engineReasons.isEmpty || report.route != nil {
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

    private func stageRow(_ stage: AirTTYProbeStage) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: stageIcon(stage.status))
                .font(MobileType.footnoteStrong)
                .foregroundStyle(stageColor(stage.status))
                .frame(width: 16, alignment: .center)
                .padding(.top, 1)
                .accessibilityLabel(statusLabel(stage.status))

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
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func diagnosticMetadataView(_ report: AirTTYProbeReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if let engine = report.engine {
                metadataRow(label: String(localized: "SSH 连接引擎"), value: engine.displayName, mono: false)
            }
            if !report.engineReasons.isEmpty {
                metadataRow(
                    label: String(localized: "引擎选择原因"),
                    value: report.engineReasons.map { $0.localizedDescription() }.joined(separator: L10n.tr("、")),
                    mono: false
                )
            }
            if let route = report.route {
                metadataRow(label: String(localized: "连接路径"), value: route.displayName(), mono: false)
            }
            if !report.serverVersion.isEmpty {
                metadataRow(label: "服务端标识", value: report.serverVersion, mono: true)
            }
            if !report.hostKeyFingerprint.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(report.hostKeyAlgorithm.isEmpty ? "主机指纹" : "主机指纹 · \(report.hostKeyAlgorithm)")
                            .font(MobileType.caption)
                            .foregroundStyle(MobilePalette.secondary)
                        Text(report.hostKeyFingerprint)
                            .font(MobileType.monoCaption)
                            .foregroundStyle(MobilePalette.text)
                            .textSelection(.enabled)
                    }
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
                    .frame(minHeight: MobileMetrics.minTapSize)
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

    private func failureHeadline(for report: AirTTYProbeReport) -> String {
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

    private func statusLabel(_ status: String) -> Text {
        switch status {
        case "ok": Text("通过")
        case "failed": Text("失败")
        default: Text("跳过")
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
        inlineError = ""
        report = nil

        testTask = Task {
            defer { if !Task.isCancelled { testTask = nil } }
            do {
                let (target, credentialSource) = try makeTarget()
                let result: AirTTYProbeReport
                do {
                    result = try await MobileBridgeClient.connectionClient().maintenance.test(
                        target, timeoutSeconds: target.timeoutSeconds,
                        credentialSource: credentialSource,
                        requestContext: .init(source: .foreground, owner: connectionPromptOwner)
                    )
                } catch let error as AirTTYConnError {
                    AirTTYConnectionPresentation.shared.reportOpenFailure(
                        error, host: target.host, username: target.username, owner: connectionPromptOwner
                    )
                    throw error
                }
                try Task.checkCancellation()
                report = result
                UINotificationFeedbackGenerator().notificationOccurred(result.ok ? .success : .error)
            } catch {
                guard !Task.isCancelled else { return }
                inlineError = error.localizedDescription
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    private func cancelTest() {
        testTask?.cancel()
        testTask = nil
    }
}
