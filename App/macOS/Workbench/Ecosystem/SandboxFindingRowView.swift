import SwiftUI
import SSHMonCore

enum SandboxBackendMeta {
    static func title(_ kind: SandboxBackendKind) -> String {
        switch kind {
        case .docker: return "Docker"
        case .devcontainer: return "Devcontainer"
        case .appleVZ: return "Apple VZ"
        }
    }

    static func symbol(_ kind: SandboxBackendKind) -> String {
        switch kind {
        case .docker: return "shippingbox"
        case .devcontainer: return "cube.transparent"
        case .appleVZ: return "cpu"
        }
    }
}

struct SandboxBackendCardView: View {
    let kind: SandboxBackendKind
    let status: SandboxBackendStatus
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        let statusTint = status.available ? MonitorColor.mint : SettingsPalette.tertiaryText
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: SandboxBackendMeta.symbol(kind))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(isSelected ? MonitorColor.mint : MonitorColor.text)
                    Text(verbatim: status.displayName.isEmpty ? SandboxBackendMeta.title(kind) : status.displayName)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(MonitorColor.text)
                    Spacer(minLength: 4)
                    EcosystemTagPill(
                        text: status.available ? "可用" : "不可用",
                        symbol: status.available ? "checkmark.circle.fill" : "minus.circle",
                        tint: statusTint
                    )
                }
                if !status.version.isEmpty {
                    Text(verbatim: "v\(status.version) · \(status.binaryPath)")
                        .font(.system(size: 10, design: .monospaced)).monospacedDigit()
                        .foregroundStyle(SettingsPalette.tertiaryText).lineLimit(1).truncationMode(.middle)
                }
                Text(verbatim: status.reason.isEmpty ? "就绪" : status.reason)
                    .font(.system(size: 10.5)).foregroundStyle(MonitorColor.secondary)
                    .lineLimit(2).multilineTextAlignment(.leading)
            }
            .padding(11).frame(maxWidth: .infinity, minHeight: 84, alignment: .topLeading)
            .modifier(WorkbenchSolidCard(
                cornerRadius: 12,
                borderColor: isSelected ? MonitorColor.mint.opacity(0.65) : SettingsPalette.cardBorder
            ))
        }
        .buttonStyle(WorkbenchPressableStyle(cornerRadius: 12))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct SandboxInstancesSectionView: View {
    let instances: [SandboxInstanceInfo]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "活跃沙盒实例 (\(instances.count))")
                .font(.system(size: 11, weight: .semibold)).monospacedDigit().foregroundStyle(MonitorColor.secondary)
            ForEach(instances) { inst in
                HStack(spacing: 8) {
                    Image(systemName: SandboxBackendMeta.symbol(inst.backend))
                        .font(.system(size: 11)).foregroundStyle(MonitorColor.mint)
                    Text(verbatim: inst.name.isEmpty ? inst.id : inst.name)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    Text(verbatim: inst.image)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary).lineLimit(1)
                    Spacer()
                    EcosystemTagPill(text: inst.status.isEmpty ? "running" : inst.status, tint: MonitorColor.mint, monospaced: true)
                }
                .padding(.horizontal, 10).padding(.vertical, 8)
                .modifier(WorkbenchSolidCard(cornerRadius: 10))
            }
        }
    }
}

/// Displays the `POST /v1/sandbox/plan` verdict pill, hardened Docker argument chips,
/// `.devcontainer.json` redacted `envKeys` (key names only, zero values!), and guardrail findings.
struct SandboxPlanVerdictCard: View {
    let report: SandboxPlanReport

    private var isAllowed: Bool { report.allowed && !report.hasBlockingFindings }
    private var verdictTint: Color { isAllowed ? MonitorColor.mint : MonitorColor.coral }

    var body: some View {
        let innerRadius = WorkbenchMotion.concentricRadius(outer: 14, padding: 6, minimum: 6)
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Image(systemName: isAllowed ? "checkmark.seal.fill" : "xmark.octagon.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(verbatim: isAllowed ? "allowed · 允许启动" : "已拦截 · 存在阻断风险")
                        .font(.system(size: 11, weight: .bold))
                }
                .foregroundStyle(isAllowed ? SettingsPalette.onAccent : SettingsPalette.onCoral)
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(verdictTint, in: Capsule())

                EcosystemTagPill(text: report.backend.rawValue, symbol: "cube", tint: MonitorColor.secondary, monospaced: true)
                Spacer(minLength: 4)
                Text(verbatim: "\(report.findings.count) 条审计结论")
                    .font(.system(size: 10.5, design: .monospaced)).monospacedDigit()
                    .foregroundStyle(SettingsPalette.tertiaryText)
            }

            if !report.image.isEmpty || !report.workspaceMount.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if !report.image.isEmpty { metaLine("镜像", value: report.image) }
                    if !report.workspaceMount.isEmpty { metaLine("挂载", value: report.workspaceMount) }
                }
                .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
            }

            if !report.hardenedArgs.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: "加固启动参数 (Hardened Flags)")
                        .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                    chipWrap(items: report.hardenedArgs, tint: MonitorColor.mint, symbol: "lock.fill")
                }
            }

            if let dc = report.devcontainer {
                devcontainerSection(dc, innerRadius: innerRadius)
            }

            if !report.findings.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: "安全护栏审计 (Guardrail Findings)")
                        .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.secondary)
                    ForEach(report.findings) { SandboxFindingRowView(finding: $0) }
                }
            }
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(cornerRadius: 14, borderColor: verdictTint.opacity(0.45)))
    }

    private func devcontainerSection(_ dc: DevcontainerSummary, innerRadius: CGFloat) -> some View {
        let safeKeys = DevcontainerSummary.sanitizeEnvKeys(dc.envKeys)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(verbatim: ".devcontainer.json 摘要")
                    .font(.system(size: 10.5, weight: .semibold)).foregroundStyle(MonitorColor.text)
                if !dc.name.isEmpty {
                    Text(verbatim: dc.name).font(.system(size: 10, design: .monospaced)).foregroundStyle(MonitorColor.secondary)
                }
                Spacer()
                EcosystemTagPill(text: "envKeys 仅键名 · 零明文值", symbol: "eye.slash", tint: MonitorColor.blue)
            }
            if !dc.remoteUser.isEmpty || !dc.forwardPorts.isEmpty {
                HStack(spacing: 12) {
                    if !dc.remoteUser.isEmpty {
                        Text(verbatim: "remoteUser: \(dc.remoteUser)")
                            .font(.system(size: 10, design: .monospaced)).foregroundStyle(SettingsPalette.tertiaryText)
                    }
                    if !dc.forwardPorts.isEmpty {
                        Text(verbatim: "forwardPorts: [\(dc.forwardPorts.map(String.init).joined(separator: ", "))]")
                            .font(.system(size: 10, design: .monospaced)).monospacedDigit().foregroundStyle(MonitorColor.copper)
                    }
                }
            }
            if safeKeys.isEmpty {
                Text(verbatim: "未声明 envKeys。").font(.system(size: 10.5)).foregroundStyle(SettingsPalette.tertiaryText)
            } else {
                chipWrap(items: safeKeys, tint: MonitorColor.blue, symbol: "key")
            }
        }
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsPalette.subtleFill, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: innerRadius, style: .continuous).strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.65) }
    }

    private func chipWrap(items: [String], tint: Color, symbol: String) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 5, alignment: .leading)], alignment: .leading, spacing: 5) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, flag in
                HStack(spacing: 3.5) {
                    Image(systemName: symbol).font(.system(size: 10))
                    Text(verbatim: StructuredTranscriptSanitizer.sanitize(flag, preserveNewlines: false, maxBytes: 128))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .lineLimit(1).truncationMode(.middle)
                }
                .foregroundStyle(tint).padding(.horizontal, 7).padding(.vertical, 3)
                .background(tint.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
    }

    private func metaLine(_ label: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: label).font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SettingsPalette.tertiaryText).frame(width: 30, alignment: .leading)
            Text(verbatim: StructuredTranscriptSanitizer.sanitize(value, preserveNewlines: false, maxBytes: 256))
                .font(.system(size: 10.5, design: .monospaced)).foregroundStyle(MonitorColor.text)
                .lineLimit(1).truncationMode(.middle)
        }
    }
}

/// Color-coded guardrail finding row (`info` / `warn` / `block`) with SF Symbol and code badge.
struct SandboxFindingRowView: View {
    let finding: SandboxGuardrailFinding

    var body: some View {
        let tint = EcosystemPalette.severityTint(for: finding.severity)
        let safeCode = StructuredTranscriptSanitizer.sanitize(finding.code, preserveNewlines: false, maxBytes: 96)
        let safeMessage = StructuredTranscriptSanitizer.sanitize(finding.message, preserveNewlines: false, maxBytes: 512)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: EcosystemPalette.severitySymbol(for: finding.severity))
                .font(.system(size: 11.5, weight: .semibold)).foregroundStyle(tint).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2.5) {
                HStack(spacing: 6) {
                    EcosystemTagPill(text: EcosystemPalette.severityLabel(for: finding.severity), tint: tint)
                    if !safeCode.isEmpty {
                        Text(verbatim: safeCode).font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MonitorColor.text)
                    }
                }
                Text(verbatim: safeMessage).font(.system(size: 11))
                    .foregroundStyle(MonitorColor.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
        }
        .padding(8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay { RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.28), lineWidth: 0.7) }
    }
}
