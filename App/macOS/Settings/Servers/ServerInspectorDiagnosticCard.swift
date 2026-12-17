import AppKit
import SwiftUI
import SSHMonCore

struct ServerInspectorDiagnosticCard: View {
    @Environment(\.serverEditorBinding) private var editor
    var model: AppModel
    let draft: ServerDefinition
    let password: String

    @State private var isTesting = false
    @State private var report: AirTTYProbeReport?
    @State private var errorMessage: String?
    @State private var copiedFingerprint = false
    @State private var probeTask: Task<Void, Never>?

    private var badgeText: String? {
        if isTesting { return "诊断中…" }
        guard let report else { return nil }
        return report.ok ? "通过 · \(report.totalMs) ms" : "异常 · \(report.totalMs) ms"
    }

    var body: some View {
        SettingsInspectorGroup("连接测试与阶段诊断", badge: badgeText) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("全链路 SSH 握手探针")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                    Text("分阶段检测 TCP、跳板、SSH 握手、主机指纹、认证与远端环境")
                        .font(.system(size: 11))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if isTesting {
                    Button {
                        probeTask?.cancel()
                        isTesting = false
                    } label: {
                        HStack(spacing: 5) {
                            ProgressView().controlSize(.mini)
                            Text("取消")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                } else {
                    Button {
                        runProbe()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.system(size: 11, weight: .semibold))
                            Text(report == nil ? "测试连接与阶段诊断" : "重新诊断")
                        }
                    }
                    .buttonStyle(SettingsNeutralButtonStyle(compact: true))
                    .fixedSize()
                    .disabled(model.isShuttingDown)
                }
            }

            if let errorMessage {
                SettingsCallout(
                    text: errorMessage,
                    icon: "exclamationmark.triangle.fill",
                    tint: MonitorColor.coral
                )
                .padding(.top, 2)
            }

            if let report {
                SettingsCardDivider()
                stageList(for: report)
                metadataSummary(for: report)
                if !report.ok, !report.error.isEmpty {
                    SettingsCallout(
                        text: cleanLabel(report.error),
                        icon: "xmark.octagon.fill",
                        tint: MonitorColor.coral
                    )
                    .padding(.top, 2)
                }
            }
        }
        .onChange(of: draft.id) { _, _ in
            probeTask?.cancel()
            isTesting = false
            report = nil
            errorMessage = nil
        }
        .onDisappear {
            probeTask?.cancel()
            isTesting = false
        }
    }

    private func stageList(for report: AirTTYProbeReport) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(report.stages.enumerated()), id: \.offset) { _, stage in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: stageIcon(for: stage.status))
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(stageColor(for: stage.status))
                        .frame(width: 14)

                    Text(stageDisplayLabel(stage))
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(MonitorColor.text)
                        .frame(width: 64, alignment: .leading)
                        .lineLimit(1)

                    Text(cleanLabel(stage.detail).isEmpty ? stageStatusFallback(stage.status) : cleanLabel(stage.detail))
                        .font(.system(size: 11))
                        .foregroundStyle(stage.status == "failed" ? MonitorColor.coral : MonitorColor.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if stage.status != "skipped" {
                        Text("\(max(0, stage.durationMs)) ms")
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .fixedSize()
                    }
                }
                .padding(.vertical, 1.5)
            }
        }
    }

    @ViewBuilder
    private func metadataSummary(for report: AirTTYProbeReport) -> some View {
        let hasBanner = !report.serverVersion.isEmpty
        let hasFingerprint = !report.hostKeyFingerprint.isEmpty
        let hasAuthMethods = !report.availableAuthMethods.isEmpty
        let hasRemoteOS = !report.remoteSystemSummary.isEmpty

        if hasBanner || hasFingerprint || hasAuthMethods || hasRemoteOS {
            VStack(alignment: .leading, spacing: 6) {
                if hasBanner {
                    metaRow(label: "服务端版本", value: cleanLabel(report.serverVersion), monospaced: true)
                }
                if hasFingerprint {
                    HStack(alignment: .center, spacing: 6) {
                        let algoPrefix = report.hostKeyAlgorithm.isEmpty ? "" : "\(cleanLabel(report.hostKeyAlgorithm)) "
                        metaRow(label: "主机指纹", value: algoPrefix + cleanLabel(report.hostKeyFingerprint), monospaced: true)
                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(report.hostKeyFingerprint, forType: .string)
                            copiedFingerprint = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.8))
                                copiedFingerprint = false
                            }
                        } label: {
                            Image(systemName: copiedFingerprint ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(copiedFingerprint ? MonitorColor.mint : MonitorColor.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("复制 SHA256 主机指纹")
                    }
                }
                if hasAuthMethods {
                    HStack(alignment: .center, spacing: 6) {
                        Text("可用认证")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(SettingsPalette.tertiaryText)
                            .frame(width: 60, alignment: .leading)
                        HStack(spacing: 4) {
                            ForEach(report.availableAuthMethods, id: \.self) { method in
                                SettingsTagPill(text: cleanLabel(method), tint: MonitorColor.blue)
                            }
                        }
                    }
                }
                if hasRemoteOS {
                    metaRow(label: "远端环境", value: cleanLabel(report.remoteSystemSummary), monospaced: true)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(SettingsPalette.cardBorder, lineWidth: 1)
            }
            .padding(.top, 2)
        }
    }

    private func metaRow(label: String, value: String, monospaced: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(SettingsPalette.tertiaryText)
                .frame(width: 60, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: monospaced ? .monospaced : .default))
                .foregroundStyle(MonitorColor.text.opacity(0.92))
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func runProbe() {
        probeTask?.cancel()
        isTesting = true
        errorMessage = nil
        let targetDraft = draft
        let currentPassword = password.isEmpty ? nil : password
        probeTask = Task {
            do {
                let result = try await model.testServerConnection(draft: targetDraft, password: currentPassword, editor: editor)
                guard !Task.isCancelled else { return }
                report = result
                isTesting = false
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = SSHOutputSanitizer.clean(error.localizedDescription)
                isTesting = false
            }
        }
    }

    private func stageDisplayLabel(_ stage: AirTTYProbeStage) -> String {
        switch stage.name {
        case "tcp": return "TCP"
        case "jump": return "跳板"
        case "handshake": return "SSH 握手"
        case "hostKey": return "主机指纹"
        case "auth": return "身份认证"
        case "probe": return "远端环境"
        default: return stage.label.isEmpty ? stage.name : cleanLabel(stage.label)
        }
    }

    private func stageIcon(for status: String) -> String {
        switch status {
        case "ok": return "checkmark.circle.fill"
        case "failed": return "xmark.circle.fill"
        case "skipped": return "minus.circle"
        default: return "circle.dashed"
        }
    }

    private func stageColor(for status: String) -> Color {
        switch status {
        case "ok": return MonitorColor.mint
        case "failed": return MonitorColor.coral
        case "skipped": return SettingsPalette.tertiaryText
        default: return MonitorColor.secondary
        }
    }

    private func stageStatusFallback(_ status: String) -> String {
        switch status {
        case "ok": return "通过"
        case "failed": return "失败"
        case "skipped": return "已跳过"
        default: return status
        }
    }
}
