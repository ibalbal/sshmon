import SSHMonShared
import SSHMonCore
import SwiftUI

/// High-clarity human-in-the-loop `DecisionGate` card embedded in `CockpitInboxView`.
/// Signs canonical `"airtty-gate-v1:\n<id>\n<true|false>\n<option>\n<nonce>\n<tsMs>"` via Ed25519.
struct CockpitDecisionGateCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Namespace private var optionNS

    let gate: DecisionGateRecord
    let isSubmitting: Bool
    let isAuthenticated: Bool
    let isHighlighted: Bool
    let onDecide: (_ allow: Bool, _ selectedOption: String) async -> Bool

    @State private var selectedOption: String
    @State private var approveHaptic = 0
    @State private var denyHaptic = 0
    @State private var errorHaptic = 0

    private let outerRadius: CGFloat = 20
    private let cardPadding: CGFloat = 12

    private var innerRadius: CGFloat {
        CGFloat(AirTTYDesignTokens.concentricInnerRadius(outer: outerRadius, padding: cardPadding, minimum: 8))
    }

    private var expiresAt: Date {
        Date(timeIntervalSince1970: TimeInterval(gate.expiresAtUnixMs) / 1000.0)
    }

    private var keyFingerprint: String {
        ApprovalDecisionSigner.currentDeviceKeyFingerprint(allowDemoFallback: !isAuthenticated, stateDirectory: AirTTYDataRoot.process.mobileMeshDirectory)
            ?? (isAuthenticated
                ? String(localized: "未检测到 identity.json")
                : String(localized: "演示密钥自动生成"))
    }

    private var missingAuthNonce: Bool {
        isAuthenticated && gate.nonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(
        gate: DecisionGateRecord,
        isSubmitting: Bool,
        isAuthenticated: Bool,
        isHighlighted: Bool = false,
        onDecide: @escaping (_ allow: Bool, _ selectedOption: String) async -> Bool
    ) {
        self.gate = gate
        self.isSubmitting = isSubmitting
        self.isAuthenticated = isAuthenticated
        self.isHighlighted = isHighlighted
        self.onDecide = onDecide
        _selectedOption = State(initialValue: gate.options.first ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "questionmark.diamond.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MobilePalette.amber)

                Text("决策门 · 人工确认")
                    .font(MobileType.subheadlineStrong)
                    .foregroundStyle(MobilePalette.amber)

                Spacer(minLength: 4)

                if gate.expiresAtUnixMs > 0 {
                    ApprovalCountdownPill(expiresAt: expiresAt)
                }
            }

            HStack(spacing: 6) {
                if let nodeId = gate.nodeId, !nodeId.isEmpty {
                    Text(verbatim: "@\(nodeId)")
                        .font(MobileType.captionStrong)
                        .foregroundStyle(MobilePalette.text)
                }
                Text(verbatim: "· \(gate.runId)")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Text(verbatim: gate.question)
                .font(MobileType.subheadlineStrong)
                .foregroundStyle(MobilePalette.text)
                .fixedSize(horizontal: false, vertical: true)

            if !gate.contextRedacted.isEmpty {
                Text(verbatim: gate.contextRedacted)
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        MobilePalette.elevated,
                        in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    )
            }

            if !gate.options.isEmpty {
                optionsStrip
            }

            HStack(spacing: 5) {
                Image(systemName: "signature")
                    .imageScale(.small)
                    .foregroundStyle(MobilePalette.accentText)
                Text("airtty-gate-v1 · \(keyFingerprint)")
                    .font(MobileType.monoMicro)
                    .monospacedDigit()
                    .foregroundStyle(MobilePalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            if missingAuthNonce {
                Text("正在等待服务端同步决策门凭证（nonce），同步后才可签名。")
                    .font(MobileType.caption)
                    .foregroundStyle(MobilePalette.amber)
            }

            actionButtons
        }
        .padding(cardPadding)
        .serverCard(
            cornerRadius: outerRadius,
            border: isHighlighted ? MobilePalette.accent.opacity(0.65) : MobilePalette.attentionBorder
        )
        .opacity(isSubmitting ? 0.65 : 1.0)
        .disabled(isSubmitting)
        .sensoryFeedback(.selection, trigger: selectedOption)
        .sensoryFeedback(.success, trigger: approveHaptic)
        .sensoryFeedback(.warning, trigger: denyHaptic)
        .sensoryFeedback(.error, trigger: errorHaptic)
        .onChange(of: gate.id) { _, _ in
            selectedOption = gate.options.first ?? ""
        }
    }

    private var optionsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(gate.options, id: \.self) { option in
                    let isSelected = selectedOption == option
                    Button {
                        MobileMotion.withMotionAwareAnimation(MobileMotion.springSnappy, reduceMotion: reduceMotion) {
                            selectedOption = option
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .imageScale(.small)
                            Text(verbatim: option)
                                .lineLimit(1)
                        }
                        .font(MobileType.captionStrong)
                        .foregroundStyle(isSelected ? MobilePalette.ctaForeground : MobilePalette.text)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 34)
                        .background {
                            if isSelected {
                                if reduceMotion {
                                    Capsule().fill(MobilePalette.ctaFill)
                                } else {
                                    Capsule()
                                        .fill(MobilePalette.ctaFill)
                                        .matchedGeometryEffect(id: "gateOptionThumb", in: optionNS)
                                }
                            } else {
                                Capsule()
                                    .fill(MobilePalette.elevated)
                                    .overlay(Capsule().strokeBorder(MobilePalette.line, lineWidth: 0.75))
                            }
                        }
                        .frame(minHeight: MobileMetrics.minTapSize)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 10))
        layout {
            Button(role: .destructive) {
                Task {
                    let ok = await onDecide(false, selectedOption)
                    if ok { denyHaptic += 1 } else { errorHaptic += 1 }
                }
            } label: {
                Text("拒绝")
                    .font(MobileType.footnoteBold)
                    .frame(
                        minWidth: 80,
                        maxWidth: dynamicTypeSize.isAccessibilitySize ? .infinity : nil,
                        minHeight: MobileMetrics.minTapSize
                    )
                    .background(
                        MobilePalette.coral.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    )
                    .foregroundStyle(MobilePalette.coral)
            }
            .buttonStyle(PressableButtonStyle())

            Button {
                Task {
                    let ok = await onDecide(true, selectedOption)
                    if ok { approveHaptic += 1 } else { errorHaptic += 1 }
                }
            } label: {
                HStack(spacing: 6) {
                    if isSubmitting {
                        ProgressView().controlSize(.mini).tint(MobilePalette.ctaForeground)
                    } else {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text("签名放行")
                        .font(MobileType.footnoteBold)
                }
                .frame(maxWidth: .infinity, minHeight: MobileMetrics.minTapSize)
                .background(
                    missingAuthNonce ? MobilePalette.muted.opacity(0.32) : MobilePalette.ctaFill,
                    in: RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                )
                .foregroundStyle(MobilePalette.ctaForeground)
            }
            .buttonStyle(PressableButtonStyle())
            .disabled(missingAuthNonce)
        }
    }
}
