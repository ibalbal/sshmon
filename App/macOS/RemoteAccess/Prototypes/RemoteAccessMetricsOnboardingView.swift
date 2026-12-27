import SwiftUI

/// Surface 5: First-Login Metrics Onboarding on Mac (D3 / D15 / PLAN §5.2 #5)
/// and the corresponding iPhone companion state when a host Mac keeps `metrics.live` off.
/// Settling a decision hides the conflicting button so the state can never contradict itself.
struct RemoteAccessMetricsOnboardingView: View {
    @Bindable var onboardingState: RemoteAccessMetricsOnboardingState
    let hostDeviceName: String
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(
        state: RemoteAccessMetricsOnboardingState = RemoteAccessMetricsOnboardingState(),
        hostDeviceName: String = "Studio MacBook Pro",
        platform: RemoteAccessPlatformStyle,
        copy: RemoteAccessPrototypeCopy
    ) {
        self.onboardingState = state
        self.hostDeviceName = hostDeviceName
        self.platform = platform
        self.copy = copy
    }

    var body: some View {
        switch platform {
        case .macOS:
            macOnboardingCard
        case .iPhone:
            iPhoneCompanionOffCard
        }
    }

    private var macOnboardingCard: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "waveform.path.ecg.rectangle")
                    .remoteAccessFont(.title3, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.safeMint(scheme))
                    .padding(10)
                    .frame(minWidth: 40, minHeight: 40)
                    .background(
                        RemoteAccessPalette.softFill(RemoteAccessPalette.safeMint(scheme), scheme: scheme),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: copy.tr("首次登录引导 · 仅询问一次", en: "First-Login Setup · Asked Once"))
                        .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.safeMint(scheme))
                    Text(verbatim: copy.metricsOnboardingTitle)
                        .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                }
            }

            // Card 1: Live P2P/Relay companion monitoring (D3: off by default, one-click opt-in)
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Text(verbatim: copy.metricsLiveCardTitle)
                            .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        Spacer(minLength: 8)
                        liveMetricsStatusPill
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: copy.metricsLiveCardTitle)
                            .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        liveMetricsStatusPill
                    }
                }

                Text(verbatim: copy.metricsLiveDescription)
                    .remoteAccessFont(.subheadline, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(platform.cardPadding)
            .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
            }

            // Card 2: Strictly separate Cloud Snapshot Upload (D15: off by default)
            VStack(alignment: .leading, spacing: 8) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Label {
                            Text(verbatim: copy.cloudUploadCardTitle)
                                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        } icon: {
                            Image(systemName: "icloud.slash")
                                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                        }
                        Spacer(minLength: 8)
                        RemoteAccessBadgePill(
                            icon: "lock.fill",
                            label: copy.cloudUploadAlwaysOffBadge,
                            tint: RemoteAccessPalette.secondaryInk(scheme),
                            platform: platform
                        )
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: copy.cloudUploadCardTitle)
                            .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        RemoteAccessBadgePill(
                            icon: "lock.fill",
                            label: copy.cloudUploadAlwaysOffBadge,
                            tint: RemoteAccessPalette.secondaryInk(scheme),
                            platform: platform
                        )
                    }
                }

                Text(verbatim: copy.cloudUploadDescription)
                    .remoteAccessFont(.footnote, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(platform.cardPadding)
            .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        RemoteAccessPalette.border(scheme, contrast: contrast),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            }

            decisionFooter
        }
        .padding(platform.pagePadding)
        .frame(maxWidth: 560, alignment: .leading)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    @ViewBuilder
    private var decisionFooter: some View {
        switch onboardingState.decision {
        case .undecided:
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    keepOffButton(fullWidth: false)
                    Spacer(minLength: 8)
                    enableLiveButton(fullWidth: false)
                }
                VStack(spacing: 8) {
                    enableLiveButton(fullWidth: true)
                    keepOffButton(fullWidth: true)
                }
            }
        case .enabledLiveOnly:
            RemoteAccessCalloutBox(
                icon: "checkmark.circle.fill",
                title: copy.tr("已完成设置", en: "Setup Complete"),
                message: copy.tr("已为本账号开启实时状态查看；云端快照上传保持关闭。随时可在「设置 → 远程访问」修改。", en: "Live status viewing is enabled; cloud snapshot upload stays off. Change anytime in Settings → Remote Access."),
                tint: RemoteAccessPalette.safeMint(scheme),
                platform: platform
            )
        case .keptOff:
            RemoteAccessCalloutBox(
                icon: "minus.circle.fill",
                title: copy.tr("保持默认关闭", en: "Kept Off by Default"),
                message: copy.tr("实时状态查看与云端快照上传均保持关闭；随时可在「设置 → 远程访问」开启。", en: "Both live status viewing and cloud snapshot upload stay off; enable anytime in Settings → Remote Access."),
                tint: RemoteAccessPalette.secondaryInk(scheme),
                platform: platform
            )
        }
    }

    private var liveMetricsStatusPill: some View {
        RemoteAccessBadgePill(
            icon: onboardingState.liveMetricsEnabled ? "checkmark.circle.fill" : "minus.circle",
            label: onboardingState.liveMetricsEnabled ? copy.metricsLiveEnabledBadge : copy.metricsLiveDefaultOffBadge,
            tint: onboardingState.liveMetricsEnabled ? RemoteAccessPalette.safeMint(scheme) : RemoteAccessPalette.secondaryInk(scheme),
            platform: platform
        )
    }

    private func enableLiveButton(fullWidth: Bool) -> some View {
        Button {
            _ = onboardingState.enableQuietCompanionMonitoring()
        } label: {
            Text(verbatim: copy.enableLiveMetricsButton)
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.actionFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func keepOffButton(fullWidth: Bool) -> some View {
        Button {
            _ = onboardingState.keepOffForNow()
        } label: {
            Text(verbatim: copy.keepMetricsOffButton)
                .remoteAccessFont(.callout, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private var iPhoneCompanionOffCard: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            RemoteAccessBadgePill(
                icon: "gauge.with.dots.needle.0percent",
                label: copy.metricsLiveDefaultOffBadge,
                tint: RemoteAccessPalette.secondaryInk(scheme),
                platform: platform
            )

            Text(verbatim: copy.phoneMetricsOffTitle)
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: copy.phoneMetricsOffBody(deviceName: hostDeviceName))
                .remoteAccessFont(.body, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            RemoteAccessCalloutBox(
                icon: "icloud.slash",
                title: copy.cloudUploadCardTitle,
                message: copy.phoneCloudUploadDescription,
                tint: RemoteAccessPalette.secondaryInk(scheme),
                platform: platform
            )
        }
        .padding(platform.pagePadding)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }
}
