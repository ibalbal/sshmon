import SwiftUI
import SSHMonCore

/// Inline human-in-the-loop `DecisionGate` approval card signed with Ed25519 over the
/// canonical `"airtty-gate-v1:\n..."` payload. Solid content-layer card (`outer 14 / pad 12 / inner 8`).
struct DecisionGateCardView: View {
    let gate: DecisionGateRecord
    let isResolving: Bool
    let onResolve: (_ allow: Bool, _ selectedOption: String, _ reason: String?) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var optionNamespace
    @State private var selectedOption = ""
    @State private var reasonDraft = ""
    @State private var locallyExpired = false

    private var outerRadius: CGFloat { 14 }
    private var innerRadius: CGFloat { WorkbenchMotion.concentricRadius(outer: outerRadius, padding: 6, minimum: 6) }

    private var shouldTickCountdown: Bool {
        gate.status == .pending && gate.expiresAtUnixMs > 0 && !locallyExpired
    }

    var body: some View {
        Group {
            if shouldTickCountdown {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    cardBody(at: context.date)
                }
            } else {
                cardBody(at: Date())
            }
        }
        .onAppear { resetDraftForGate() }
        .onChange(of: gate.id) { _, _ in resetDraftForGate() }
        .onChange(of: gate.expiresAtUnixMs) { _, _ in syncInitialExpiry() }
    }

    private func resetDraftForGate() {
        selectedOption = gate.options.first ?? ""
        reasonDraft = ""
        syncInitialExpiry()
    }

    private func syncInitialExpiry() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        locallyExpired = gate.status == .expired || (gate.expiresAtUnixMs > 0 && nowMs >= gate.expiresAtUnixMs)
    }

    private func cardBody(at now: Date) -> some View {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let remainingSec = gate.expiresAtUnixMs > 0
            ? max(0, Int((gate.expiresAtUnixMs - nowMs + 999) / 1000))
            : 0
        let isExpired = gate.status == .expired || (gate.expiresAtUnixMs > 0 && remainingSec == 0)
        let isActionable = gate.status == .pending && !isExpired && !isResolving

        return VStack(alignment: .leading, spacing: 9) {
            header(remainingSec: remainingSec, isExpired: isExpired)

            Text(verbatim: gate.question)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
                .fixedSize(horizontal: false, vertical: true)

            if !gate.contextRedacted.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 4) {
                        Image(systemName: "eye.slash").font(.system(size: 10))
                        Text(verbatim: "脱敏上下文").font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(SettingsPalette.tertiaryText)

                    Text(verbatim: gate.contextRedacted)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(MonitorColor.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(SettingsPalette.field, in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        .strokeBorder(SettingsPalette.cardBorder, lineWidth: 0.7)
                }
            }

            if !gate.options.isEmpty && gate.status == .pending { optionsRow }

            if gate.status == .pending {
                TextField("审批备注（可选）", text: $reasonDraft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                    .disabled(!isActionable)
            }

            footer(isActionable: isActionable, isExpired: isExpired)
        }
        .padding(12)
        .modifier(WorkbenchSolidCard(
            cornerRadius: outerRadius,
            borderColor: statusTint(isExpired: isExpired).opacity(0.45)
        ))
        .onChange(of: isExpired) { _, expired in
            if expired && !locallyExpired { locallyExpired = true }
        }
    }

    private func header(remainingSec: Int, isExpired: Bool) -> some View {
        let tint = statusTint(isExpired: isExpired)
        return HStack(spacing: 6) {
            Image(systemName: "questionmark.diamond.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
            Text(verbatim: "人工决策门控")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MonitorColor.text)
            Label("Ed25519", systemImage: "lock.shield.fill")
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(MonitorColor.mint)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(MonitorColor.mint.opacity(0.13), in: Capsule())

            Spacer(minLength: 4)

            if gate.status == .pending {
                HStack(spacing: 3) {
                    Image(systemName: "clock")
                        .font(.system(size: 10))
                    Text(verbatim: isExpired ? "已超时 (410)" : formatCountdown(remainingSec))
                        .monospacedDigit()
                }
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(isExpired || remainingSec < 120 ? MonitorColor.coral : MonitorColor.copper)
            } else {
                Text(verbatim: statusText(isExpired: isExpired))
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(tint.opacity(0.14), in: Capsule())
            }
        }
    }

    private var optionsRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(gate.options, id: \.self) { option in
                let active = selectedOption == option
                Button {
                    withAnimation(WorkbenchMotion.animation(.snappy, reduceMotion: reduceMotion)) {
                        selectedOption = option
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: active ? "largecircle.fill.circle" : "circle")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(active ? MonitorColor.mint : SettingsPalette.tertiaryText)
                        Text(verbatim: option)
                            .font(.system(size: 11, weight: active ? .semibold : .regular))
                            .foregroundStyle(MonitorColor.text)
                            .lineLimit(2)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background {
                        if active {
                            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                .fill(MonitorColor.mint.opacity(0.12))
                                .matchedGeometryEffect(id: "gateOption", in: optionNamespace)
                        } else {
                            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                .fill(SettingsPalette.subtleFill)
                        }
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                            .strokeBorder(active ? MonitorColor.mint.opacity(0.55) : SettingsPalette.cardBorder, lineWidth: 0.8)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func footer(isActionable: Bool, isExpired: Bool) -> some View {
        HStack(spacing: 8) {
            if gate.status != .pending {
                if let choice = gate.selectedOption, !choice.isEmpty {
                    Text(verbatim: "已选：\(choice)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MonitorColor.secondary)
                }
                if let sig = gate.decisionSignature, !sig.isEmpty {
                    Text(verbatim: "sig \(sig.prefix(10))…")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(SettingsPalette.tertiaryText)
                }
                Spacer()
            } else {
                Text(verbatim: isExpired ? "超时按默认拒绝处理" : "Nonce \(gate.nonce.prefix(12))")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(SettingsPalette.tertiaryText)
                    .lineLimit(1)

                Spacer()

                Button(role: .destructive) {
                    onResolve(false, selectedOption, reasonDraft.isEmpty ? nil : reasonDraft)
                } label: {
                    Text(verbatim: "拒绝")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!isActionable)

                Button {
                    onResolve(true, selectedOption, reasonDraft.isEmpty ? nil : reasonDraft)
                } label: {
                    HStack(spacing: 4) {
                        if isResolving {
                            ProgressView().controlSize(.mini)
                        } else {
                            Image(systemName: "lock.shield.fill")
                        }
                        Text(verbatim: "签名批准")
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(SettingsPalette.onAccent)
                }
                .buttonStyle(.borderedProminent)
                .tint(MonitorColor.mint)
                .controlSize(.small)
                .disabled(!isActionable)
            }
        }
    }

    private func statusTint(isExpired: Bool) -> Color {
        if isExpired { return MonitorColor.coral }
        switch gate.status {
        case .pending: return MonitorColor.copper
        case .approved: return MonitorColor.mint
        case .rejected, .expired: return MonitorColor.coral
        }
    }

    private func statusText(isExpired: Bool) -> String {
        if isExpired { return "已超时拒绝" }
        switch gate.status {
        case .pending: return "等待拍板"
        case .approved: return "已签名批准"
        case .rejected: return "已拒绝"
        case .expired: return "已过期"
        }
    }

    private func formatCountdown(_ sec: Int) -> String {
        String(format: "%d:%02d", sec / 60, sec % 60)
    }
}
