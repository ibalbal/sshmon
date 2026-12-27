import SwiftUI

/// Surface 2: Interaction-Unavailable Rejection View (D6 / `ACC-00-interface.md §2.7, §3.5 #12`).
/// Driven by `RemoteAccessInteractionUnavailableState` + `RemoteAccessPrototypeResponder` so manual
/// retries resolve deterministically and Back to Devices navigates to a real interactive device list.
struct RemoteAccessInteractionUnavailableView: View {
    @Bindable var state: RemoteAccessInteractionUnavailableState
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            switch state.phase {
            case .rejected(let attempt):
                rejectionContent(attempt: attempt, isRetrying: false)
            case .retrying(let attempt, _):
                rejectionContent(attempt: attempt, isRetrying: true)
            case .connected(let path):
                connectedCard(path)
            case .devicesList:
                devicesListCard
            }
        }
        .padding(platform.pagePadding)
        .frame(maxWidth: platform == .macOS ? 540 : .infinity, alignment: .leading)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    @ViewBuilder
    private func rejectionContent(attempt: Int, isRetrying: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    lockIconBox
                    statusHeaderStack
                }
                VStack(alignment: .leading, spacing: 8) {
                    lockIconBox
                    statusHeaderStack
                }
            }

            Text(verbatim: copy.interactionUnavailableTitle)
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: copy.interactionUnavailableBody(deviceName: state.targetDeviceName))
                .remoteAccessFont(.body, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.safeMint(scheme))
                    .accessibilityHidden(true)
                Text(verbatim: copy.interactionUnavailableGuideTitle)
                    .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(verbatim: copy.interactionUnavailableGuideStep1(deviceName: state.targetDeviceName))
                .remoteAccessFont(.subheadline, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            Text(verbatim: copy.interactionUnavailableGuideStep2)
                .remoteAccessFont(.subheadline, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            Divider().overlay(RemoteAccessPalette.divider(scheme, contrast: contrast))

            Text(verbatim: copy.interactionUnavailableGuestNote)
                .remoteAccessFont(.footnote, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }

        if isRetrying {
            RemoteAccessCalloutBox(
                icon: "arrow.triangle.2.circlepath",
                title: copy.retryingButton,
                message: copy.tr("正在向「\(state.targetDeviceName)」发送第 \(attempt) 次手动访问申请…", en: "Sending manual access request #\(attempt) to “\(state.targetDeviceName)”…"),
                tint: RemoteAccessPalette.actionText(scheme),
                platform: platform
            )
        } else if attempt > 1 {
            RemoteAccessCalloutBox(
                icon: "exclamationmark.triangle.fill",
                title: copy.tr("第 \(attempt) 次手动重试仍被拒绝", en: "Manual Attempt #\(attempt) Declined"),
                message: copy.tr("「\(state.targetDeviceName)」仍处于锁屏或未运行界面状态，请解锁后再次点击重试。", en: "“\(state.targetDeviceName)” is still locked or without an active AirTTY UI. Unlock it and try again."),
                tint: RemoteAccessPalette.warningAmber(scheme),
                platform: platform
            )
        }

        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                secondaryBackButton(fullWidth: platform == .iPhone)
                primaryRetryButton(fullWidth: platform == .iPhone, isRetrying: isRetrying)
            }
            VStack(spacing: 10) {
                primaryRetryButton(fullWidth: true, isRetrying: isRetrying)
                secondaryBackButton(fullWidth: true)
            }
        }
    }

    private var lockIconBox: some View {
        Image(systemName: "lock.desktopcomputer")
            .remoteAccessFont(.title3, weight: .semibold, platform: platform)
            .foregroundStyle(RemoteAccessPalette.warningAmber(scheme))
            .padding(11)
            .frame(minWidth: 44, minHeight: 44)
            .background(
                RemoteAccessPalette.softFill(RemoteAccessPalette.warningAmber(scheme), scheme: scheme),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .accessibilityHidden(true)
    }

    private var statusHeaderStack: some View {
        VStack(alignment: .leading, spacing: 4) {
            RemoteAccessBadgePill(
                icon: "bolt.slash.fill",
                label: copy.interactionUnavailableBadge,
                tint: RemoteAccessPalette.warningAmber(scheme),
                platform: platform
            )
            Text(verbatim: "errorCode: interactionUnavailable")
                .remoteAccessFont(.caption2, design: .monospaced, platform: platform)
                .foregroundStyle(RemoteAccessPalette.tertiaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func connectedCard(_ path: RemoteAccessInteractionUnavailableState.ConnectionPath) -> some View {
        let deviceName: String = switch path {
        case .afterManualRetry(let name), .directFromDevicesList(let name, _): name
        }

        return VStack(alignment: .leading, spacing: 12) {
            RemoteAccessBadgePill(
                icon: "checkmark.shield.fill",
                label: copy.connectedStatusBadge,
                tint: RemoteAccessPalette.safeMint(scheme),
                platform: platform
            )
            Text(verbatim: copy.connectedToHostTitle(deviceName: deviceName))
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: copy.connectedToHostDetail(path))
                .remoteAccessFont(.subheadline, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
            secondaryBackButton(fullWidth: platform == .iPhone)
        }
    }

    private var devicesListCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: copy.tr("我的设备", en: "My Devices"))
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .accessibilityAddTraits(.isHeader)

            Text(verbatim: copy.tr("选择一台在线设备发起连接；锁屏且未设为「始终允许」的 Mac 会立即拒绝。", en: "Choose an online device to connect; locked Macs without Always Allow decline immediately."))
                .remoteAccessFont(.footnote, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 8) {
                ForEach(state.devices) { device in
                    deviceRow(device)
                }
            }
        }
    }

    private func deviceRow(_ device: RemoteAccessDeviceRosterEntry) -> some View {
        let isLocked = device.availability == .lockedAskRequired
        let tint = isLocked ? RemoteAccessPalette.warningAmber(scheme) : RemoteAccessPalette.safeMint(scheme)
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                deviceRowMeta(device, tint: tint)
                Spacer(minLength: 8)
                connectDeviceButton(device, fullWidth: false)
            }
            VStack(alignment: .leading, spacing: 8) {
                deviceRowMeta(device, tint: tint)
                connectDeviceButton(device, fullWidth: true)
            }
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private func deviceRowMeta(_ device: RemoteAccessDeviceRosterEntry, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: device.name)
                .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
            RemoteAccessBadgePill(
                icon: device.availability == .lockedAskRequired ? "lock.fill" : "checkmark.circle.fill",
                label: copy.deviceAvailabilityBadge(device.availability),
                tint: tint,
                platform: platform
            )
        }
    }

    private func connectDeviceButton(_ device: RemoteAccessDeviceRosterEntry, fullWidth: Bool) -> some View {
        Button {
            state.selectDevice(device)
        } label: {
            Text(verbatim: copy.tr("连接", en: "Connect"))
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.actionFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func primaryRetryButton(fullWidth: Bool, isRetrying: Bool) -> some View {
        Button {
            _ = state.tapManualRetry()
        } label: {
            Text(verbatim: isRetrying ? copy.retryingButton : copy.retryAfterUnlockButton)
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.actionFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isRetrying)
    }

    private func secondaryBackButton(fullWidth: Bool) -> some View {
        Button {
            state.navigateBackToDevices()
        } label: {
            Text(verbatim: copy.backToDevicesButton)
                .remoteAccessFont(.callout, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }
}

/// Surface 3: Share Revocation Two-State Feedback & D17 Cross-Account Relay-Only Disclosure
/// (`ACC-00-interface.md §2.8 #1/#4, §4.1, §4.4 #1/#2/#5`).
/// Observes `clock.now` against immutable `leaseExpiresAt` so the 120s lease ticks down accurately.
struct RemoteAccessShareRevocationView: View {
    let items: [RemoteAccessShareRevocationItem]
    @Bindable var clock: RemoteAccessPrototypeClockSource
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: copy.shareRevocationTitle)
                    .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)

                RemoteAccessBadgePill(
                    icon: "lock.shield.fill",
                    label: copy.relayOnlyBadge,
                    tint: RemoteAccessPalette.privacyIndigo(scheme),
                    platform: platform
                )
            }

            VStack(alignment: .leading, spacing: 12) {
                ForEach(items) { item in
                    revocationCard(for: item)
                }
            }

            let disclosures = RemoteAccessPrototypeScene.shareRevocation.displayedPrivacyDisclosures
                .map { copy.privacyDisclosure($0) }
                .joined(separator: " ")

            RemoteAccessCalloutBox(
                icon: "eye.slash.fill",
                title: copy.tr("跨账号共享隐私边界", en: "Cross-Account Privacy Boundary"),
                message: disclosures,
                tint: RemoteAccessPalette.privacyIndigo(scheme),
                platform: platform
            )
        }
        .padding(platform.pagePadding)
        .frame(maxWidth: platform == .macOS ? 660 : .infinity, alignment: .leading)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private func revocationCard(for item: RemoteAccessShareRevocationItem) -> some View {
        let stateTint: Color
        let stateIcon: String
        let stateTitle: String

        switch item.receipt {
        case .submittedAwaitingDevice:
            stateTint = RemoteAccessPalette.warningAmber(scheme)
            stateIcon = "clock.arrow.trianglehead.counterclockwise.rotate.90"
            stateTitle = copy.revocationPendingTitle
        case .confirmedDisconnected:
            stateTint = RemoteAccessPalette.safeMint(scheme)
            stateIcon = "checkmark.shield.fill"
            stateTitle = copy.revocationConfirmedTitle
        }

        let stateDetail = copy.revocationReceiptDetail(scope: item.scope, receipt: item.receipt, now: clock.now)

        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    shareIdentity(item)
                    Spacer(minLength: 8)
                    if item.crossAccountRelayOnly {
                        RemoteAccessBadgePill(
                            icon: "arrow.triangle.branch",
                            label: copy.tr("仅中继", en: "Relay-Only"),
                            tint: RemoteAccessPalette.privacyIndigo(scheme),
                            platform: platform
                        )
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    shareIdentity(item)
                    if item.crossAccountRelayOnly {
                        RemoteAccessBadgePill(
                            icon: "arrow.triangle.branch",
                            label: copy.tr("仅中继", en: "Relay-Only"),
                            tint: RemoteAccessPalette.privacyIndigo(scheme),
                            platform: platform
                        )
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                RemoteAccessBadgePill(
                    icon: item.scope.canOwnerReinstate ? "person.crop.circle.badge.xmark" : "nosign",
                    label: copy.revocationScopeBadge(item.scope),
                    tint: item.scope.canOwnerReinstate
                        ? RemoteAccessPalette.secondaryInk(scheme)
                        : RemoteAccessPalette.destructiveCoral(scheme),
                    platform: platform
                )

                Text(verbatim: item.capabilities.map { copy.capabilityTitle($0) }.joined(separator: " · "))
                    .remoteAccessFont(.caption, weight: .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            RemoteAccessCalloutBox(
                icon: stateIcon,
                title: stateTitle,
                message: stateDetail,
                tint: stateTint,
                platform: platform
            )
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private func shareIdentity(_ item: RemoteAccessShareRevocationItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: copy.shareItemTitle(item))
                .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: "\(item.granteePrincipalName) · \(item.granteeHandle)")
                .remoteAccessFont(.caption, design: .monospaced, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
