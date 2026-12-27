import SwiftUI

/// Surface 1A: macOS Host 60s Remote Access Confirmation Modal (single-modal FIFO queue).
/// Driven strictly by `RemoteAccessConfirmationQueueState` and its live/fixed `clock`.
struct RemoteAccessConfirmationModalView: View {
    @Bindable var queue: RemoteAccessConfirmationQueueState
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            if let request = queue.activeRequest {
                headerWithCountdown(request)
                identityCard(request)
                RemoteAccessConfirmationScopeCard(request: request, platform: platform, copy: copy)
                RemoteAccessConfirmationDisclosuresStack(request: request, platform: platform, copy: copy)

                if let resolution = queue.lastResolution {
                    resolutionCallout(resolution)
                }

                actionButtonsBar(request)

                if queue.showsQueueFooter {
                    queueFooterStrip
                }
            } else {
                RemoteAccessConfirmationResolvedView(
                    resolution: queue.lastResolution,
                    isClient: false,
                    platform: platform,
                    copy: copy
                )
            }
        }
        .padding(platform.pagePadding)
        .frame(maxWidth: 580, alignment: .leading)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.42 : 0.14), radius: 22, y: 10)
        .onChange(of: queue.clock.now) { _, _ in
            queue.syncClock()
        }
    }

    private func headerWithCountdown(_ request: RemoteAccessConfirmationRequest) -> some View {
        let remaining = request.remainingSeconds(at: queue.now)
        return VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    needsYouBadge
                    Spacer(minLength: 8)
                    countdownLabel(remaining)
                }
                VStack(alignment: .leading, spacing: 6) {
                    needsYouBadge
                    countdownLabel(remaining)
                }
            }

            Text(verbatim: copy.confirmationModalTitle)
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            RemoteAccessCountdownProgressBar(fraction: request.countdownFraction(at: queue.now))
        }
    }

    private var needsYouBadge: some View {
        RemoteAccessBadgePill(
            icon: "hand.raised.fill",
            label: copy.needsYourConfirmationBadge,
            tint: RemoteAccessPalette.needsYou(scheme),
            platform: platform
        )
    }

    private func countdownLabel(_ remainingSeconds: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "timer")
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .accessibilityHidden(true)
            Text(verbatim: copy.countdownText(remainingSeconds))
                .remoteAccessFont(.caption, weight: .semibold, design: .monospaced, platform: platform)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(RemoteAccessPalette.needsYou(scheme))
    }

    private func identityCard(_ request: RemoteAccessConfirmationRequest) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: copy.authoritativeIdentityLabel)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))

            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    authoritativePrincipalBlock(request)
                    Spacer(minLength: 8)
                    trustRolePill(request)
                }
                VStack(alignment: .leading, spacing: 6) {
                    authoritativePrincipalBlock(request)
                    trustRolePill(request)
                }
            }

            Divider().overlay(RemoteAccessPalette.divider(scheme, contrast: contrast))

            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "info.circle")
                    .remoteAccessFont(.caption, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.tertiaryInk(scheme))
                    .accessibilityHidden(true)
                Text(verbatim: "\(copy.deviceHintPrefix)\(request.displayHintDeviceName)")
                    .remoteAccessFont(.footnote, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private func authoritativePrincipalBlock(_ request: RemoteAccessConfirmationRequest) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: copy.principalDisplayName(request.authoritativePrincipalName, role: request.principalRole))
                .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(request.authoritativeAccountHandle) · \(request.peerNodeIDShort)")
                .remoteAccessFont(.caption, design: .monospaced, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func trustRolePill(_ request: RemoteAccessConfirmationRequest) -> some View {
        RemoteAccessBadgePill(
            icon: request.isOwnApprovedDevice ? "checkmark.seal.fill" : "person.2.fill",
            label: request.isOwnApprovedDevice
                ? copy.tr("已批准自有设备", en: "Approved Own Device")
                : copy.tr("外部共享 · 仅中继", en: "Guest · Relay-Only"),
            tint: request.isOwnApprovedDevice
                ? RemoteAccessPalette.safeMint(scheme)
                : RemoteAccessPalette.privacyIndigo(scheme),
            platform: platform
        )
    }

    private func actionButtonsBar(_ request: RemoteAccessConfirmationRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    denyButton(request, fullWidth: false)
                    Spacer(minLength: 8)
                    if request.allowsAlwaysAllow {
                        alwaysAllowButton(request, fullWidth: false)
                    }
                    allowOnceButton(request, fullWidth: false)
                }
                VStack(spacing: 8) {
                    allowOnceButton(request, fullWidth: true)
                    if request.allowsAlwaysAllow {
                        alwaysAllowButton(request, fullWidth: true)
                    }
                    denyButton(request, fullWidth: true)
                }
            }

            Text(verbatim: request.allowsAlwaysAllow ? copy.alwaysAllowFootnote : copy.guestNoAlwaysAllowNote)
                .remoteAccessFont(.caption, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func allowOnceButton(_ request: RemoteAccessConfirmationRequest, fullWidth: Bool) -> some View {
        Button {
            _ = queue.submitDecision(.allowOnce, for: request.requestID)
        } label: {
            Text(verbatim: copy.allowOnceButton)
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.actionFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.return, modifiers: .command)
    }

    private func alwaysAllowButton(_ request: RemoteAccessConfirmationRequest, fullWidth: Bool) -> some View {
        Button {
            _ = queue.submitDecision(.alwaysAllow, for: request.requestID)
        } label: {
            Text(verbatim: copy.alwaysAllowDeviceButton)
                .remoteAccessFont(.callout, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private func denyButton(_ request: RemoteAccessConfirmationRequest, fullWidth: Bool) -> some View {
        Button(role: .cancel) {
            _ = queue.submitDecision(.deny, for: request.requestID)
        } label: {
            Text(verbatim: copy.denyButton)
                .remoteAccessFont(.callout, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
    }

    private var queueFooterStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.2.fill")
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.needsYou(scheme))
                .accessibilityHidden(true)
            Text(verbatim: copy.queuedRequestsText(queue.queuedCount))
                .remoteAccessFont(.caption, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RemoteAccessPalette.softFill(RemoteAccessPalette.needsYou(scheme), scheme: scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func resolutionCallout(_ resolution: RemoteAccessConfirmationResolution) -> some View {
        let isPositive: Bool = switch resolution {
        case .allowedOnce, .alwaysAllowed: true
        case .denied, .expired, .canceledByClient: false
        }
        return RemoteAccessCalloutBox(
            icon: isPositive ? "checkmark.circle.fill" : "xmark.circle.fill",
            title: nil,
            message: copy.resolutionSummary(resolution),
            tint: isPositive ? RemoteAccessPalette.safeMint(scheme) : RemoteAccessPalette.warningAmber(scheme),
            platform: platform
        )
    }
}
