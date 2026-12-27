import SwiftUI

/// Shared scope/target inspection card, unified capability-derived disclosure stack,
/// and iPhone client single-request pending sheet backing Surface 1 (`ACC-00-interface.md §2.2, §2.4, §2.7`).
struct RemoteAccessConfirmationScopeCard: View {
    let request: RemoteAccessConfirmationRequest
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var iconColumnWidth: CGFloat {
        RemoteAccessTypographySpec.iconColumnWidth(
            for: .subheadline,
            platform: platform,
            dynamicTypeSize: dynamicTypeSize
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: copy.requestedScopeTitle)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))

            VStack(alignment: .leading, spacing: 6) {
                ForEach(request.capabilities) { cap in
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 8) {
                            capabilityLabel(cap)
                            Spacer(minLength: 8)
                            Text(verbatim: cap.rawValue)
                                .remoteAccessFont(.caption2, design: .monospaced, platform: platform)
                                .foregroundStyle(RemoteAccessPalette.tertiaryInk(scheme))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            capabilityLabel(cap)
                            Text(verbatim: cap.rawValue)
                                .remoteAccessFont(.caption2, design: .monospaced, platform: platform)
                                .foregroundStyle(RemoteAccessPalette.tertiaryInk(scheme))
                                .padding(.leading, iconColumnWidth + 8)
                        }
                    }
                }
            }

            Divider().overlay(RemoteAccessPalette.divider(scheme, contrast: contrast))
            structuredTargetsList(request.resourceScope)
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func structuredTargetsList(_ scope: RemoteAccessResourceScope) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            switch scope {
            case .singleSession(let session):
                normalizedTargetRow(
                    label: copy.tr("会话目标", en: "Session"),
                    value: copy.sessionTargetSummary(session, singleSession: true)
                )
            case .hostAccess(let session, let forwardedPorts, let lanRules):
                if let session {
                    normalizedTargetRow(
                        label: copy.tr("会话目标", en: "Session"),
                        value: copy.sessionTargetSummary(session, singleSession: false)
                    )
                }
                if !forwardedPorts.isEmpty {
                    let ports = forwardedPorts.map(String.init).joined(separator: ", ")
                    normalizedTargetRow(label: copy.tr("转发端口", en: "Ports"), value: ports)
                }
                ForEach(Array(lanRules.enumerated()), id: \.offset) { _, rule in
                    normalizedTargetRow(
                        label: copy.tr("局域网规则", en: "LAN Rule"),
                        value: copy.lanRuleSummary(rule)
                    )
                }
            }
        }
    }

    private func capabilityLabel(_ cap: RemoteAccessPrototypeCapability) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: cap.symbolName)
                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                .foregroundStyle(
                    cap == .terminalOperate
                        ? RemoteAccessPalette.destructiveCoral(scheme)
                        : RemoteAccessPalette.actionText(scheme)
                )
                .frame(width: iconColumnWidth, alignment: .center)
                .modifier(OptionalAnchorReporter(anchor: cap == .terminalOperate ? .capabilityIconTerminal : nil))
                .accessibilityHidden(true)
            Text(verbatim: copy.capabilityTitle(cap))
                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .modifier(OptionalAnchorReporter(anchor: cap == .terminalOperate ? .capabilityTitleTerminal : nil))
        }
    }

    private func normalizedTargetRow(label: String, value: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(verbatim: label)
                    .remoteAccessFont(.caption, weight: .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                    .frame(minWidth: 66, alignment: .leading)
                Text(verbatim: value)
                    .remoteAccessFont(.caption, weight: .medium, design: .monospaced, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: label)
                    .remoteAccessFont(.caption, weight: .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                Text(verbatim: value)
                    .remoteAccessFont(.caption, weight: .medium, design: .monospaced, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// Unified disclosure stack derived strictly from `request.requiredPrivacyDisclosures`
/// so macOS host modal and iPhone client pending sheet stay 100% consistent with §4.4 & D10/D17.
struct RemoteAccessConfirmationDisclosuresStack: View {
    let request: RemoteAccessConfirmationRequest
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ForEach(request.requiredPrivacyDisclosures) { disclosure in
            switch disclosure {
            case .fullOSShell:
                RemoteAccessCalloutBox(
                    icon: "exclamationmark.shield.fill",
                    title: copy.fullShellRiskTitle,
                    message: copy.privacyDisclosure(.fullOSShell, localUser: request.localOSUser),
                    tint: RemoteAccessPalette.destructiveCoral(scheme),
                    platform: platform
                )
            case .relayAddressHiding:
                let message = request.resourceScope.isSingleSession
                    ? "\(copy.singleSessionVisibleOnlyNote) \(copy.privacyDisclosure(.relayAddressHiding))"
                    : copy.privacyDisclosure(.relayAddressHiding)
                RemoteAccessCalloutBox(
                    icon: "lock.shield.fill",
                    title: copy.relayOnlyBadge,
                    message: message,
                    tint: RemoteAccessPalette.privacyIndigo(scheme),
                    platform: platform
                )
            default:
                RemoteAccessCalloutBox(
                    icon: "info.circle.fill",
                    title: nil,
                    message: copy.privacyDisclosure(disclosure, localUser: request.localOSUser),
                    tint: RemoteAccessPalette.secondaryInk(scheme),
                    platform: platform
                )
            }
        }
    }
}

/// iPhone client single-request pending sheet (`ACCESS_REQUEST` `status: "pending"` / `action: "cancel"`).
/// Observes ONLY its own `requestID` and terminal outcome; never accesses or mutates any host queue.
struct RemoteAccessClientPendingConfirmationView: View {
    @Bindable var state: RemoteAccessClientPendingRequestState
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            if state.outcome == .waiting {
                RemoteAccessBadgePill(
                    icon: "clock.badge.questionmark",
                    label: copy.countdownText(state.remainingSeconds),
                    tint: RemoteAccessPalette.needsYou(scheme),
                    platform: platform
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: copy.clientWaitingTitle)
                        .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                    Text(verbatim: copy.clientWaitingSubtitle)
                        .remoteAccessFont(.subheadline, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }

                RemoteAccessCountdownProgressBar(fraction: state.countdownFraction)
                RemoteAccessConfirmationScopeCard(request: state.request, platform: platform, copy: copy)
                RemoteAccessConfirmationDisclosuresStack(request: state.request, platform: platform, copy: copy)

                if !state.request.isCrossAccountRelayOnly {
                    RemoteAccessCalloutBox(
                        icon: "checkmark.shield",
                        title: copy.tr("连接范围确认", en: "Requested Access"),
                        message: copy.allowOnceFootnote,
                        tint: RemoteAccessPalette.actionText(scheme),
                        platform: platform
                    )
                }

                Button(role: .cancel) {
                    _ = state.cancel()
                } label: {
                    Text(verbatim: copy.cancelRequestButton)
                        .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: platform.minControlTarget)
                        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                        }
                        .reportRemoteAccessFrame(.clientCancelButton)
                }
                .buttonStyle(.plain)
            } else {
                RemoteAccessConfirmationResolvedView(
                    resolution: state.resolution,
                    isClient: true,
                    platform: platform,
                    copy: copy
                )
            }
        }
        .padding(platform.pagePadding)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
        .onChange(of: state.clock.now) { _, _ in
            state.syncClock()
        }
    }
}

struct RemoteAccessCountdownProgressBar: View {
    let fraction: Double
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(RemoteAccessPalette.insetWell(scheme))
                Capsule()
                    .fill(RemoteAccessPalette.needsYou(scheme))
                    .frame(width: max(8, geo.size.width * fraction))
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }
}

struct RemoteAccessConfirmationResolvedView: View {
    let resolution: RemoteAccessConfirmationResolution?
    let isClient: Bool
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: isClient
                ? copy.tr("本次访问申请已结束", en: "Access Request Ended")
                : copy.tr("确认队列已处理完毕", en: "Confirmation Queue Clear")
            )
            .remoteAccessFont(.title3, weight: .semibold, platform: platform)
            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
            .accessibilityAddTraits(.isHeader)

            if let resolution {
                let isPositive: Bool = switch resolution {
                case .allowedOnce, .alwaysAllowed: true
                case .denied, .expired, .canceledByClient: false
                }
                RemoteAccessCalloutBox(
                    icon: isPositive ? "checkmark.circle.fill" : "xmark.circle.fill",
                    title: nil,
                    message: copy.resolutionSummary(resolution),
                    tint: isPositive ? RemoteAccessPalette.safeMint(scheme) : RemoteAccessPalette.warningAmber(scheme),
                    platform: platform
                )
            }
        }
    }
}

private struct OptionalAnchorReporter: ViewModifier {
    let anchor: RemoteAccessLayoutAnchor?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let anchor {
            content.reportRemoteAccessFrame(anchor)
        } else {
            content
        }
    }
}
