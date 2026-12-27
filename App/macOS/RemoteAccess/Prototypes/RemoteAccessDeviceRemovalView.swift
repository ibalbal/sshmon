import SwiftUI

/// Surface 4: Device Removal Immutable Impact Confirmation (`ACC-00-interface.md §1.5, §2.8 #5, §3.5 #15`).
/// Driven by `RemoteAccessDeviceRemovalState` + `RemoteAccessPrototypeResponder`: uses phase-driven
/// titles & tense, formats `target.retainedLocalWorkNote`, enforces `acknowledgeUnknownRealtime`,
/// and completes the real `preflight -> 409 impactChanged -> refresh -> removed` lifecycle.
struct RemoteAccessDeviceRemovalView: View {
    @Bindable var state: RemoteAccessDeviceRemovalState
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    private var isRemoved: Bool {
        if case .removed = state.phase { return true }
        return false
    }

    private var isCanceled: Bool {
        if case .canceled = state.phase { return true }
        return false
    }

    private var isSubmitting: Bool {
        if case .submitting = state.phase { return true }
        return false
    }

    var body: some View {
        VStack(alignment: .leading, spacing: platform.sectionSpacing) {
            headerSection
            deviceIdentityCard

            switch state.phase {
            case .impactChanged(let staleVersion):
                impactChangedBanner(stalePlanVersion: staleVersion)
            case .removed(let retiredVersion):
                RemoteAccessCalloutBox(
                    icon: "checkmark.shield.fill",
                    title: copy.tr("设备已永久退役", en: "Device Permanently Retired"),
                    message: copy.tr(
                        "服务器已永久退役该设备（快照 \(retiredVersion)）；目标设备下次上线时将自动擦除本地联网身份与密钥。",
                        en: "The server permanently retired this device (plan \(retiredVersion)); it will erase its local mesh identity the next time it comes online."
                    ),
                    tint: RemoteAccessPalette.safeMint(scheme),
                    platform: platform
                )
            case .canceled(let afterImpactChange):
                RemoteAccessCalloutBox(
                    icon: "info.circle.fill",
                    title: copy.tr("已取消移除", en: "Removal Canceled"),
                    message: copy.deviceRemovalCanceledBody(afterImpactChange: afterImpactChange),
                    tint: RemoteAccessPalette.secondaryInk(scheme),
                    platform: platform
                )
            case .preflight, .submitting:
                EmptyView()
            }

            if !isCanceled {
                impactSummaryCard
            }

            let privacyFootnotes = RemoteAccessPrototypeScene.deviceRemoval.displayedPrivacyDisclosures
                .map { copy.privacyDisclosure($0) }
                .joined(separator: " ")

            RemoteAccessCalloutBox(
                icon: "laptopcomputer.and.iphone",
                title: copy.deviceRemovalLocalRetainedTitle,
                message: "\(copy.retainedLocalWorkNote(state.target.retainedLocalWorkNote)) \(privacyFootnotes)",
                tint: RemoteAccessPalette.safeMint(scheme),
                platform: platform
            )

            if state.target.unknownRealtimeFlag, state.phase == .preflight || state.isImpactChanged {
                offlineUnknownCheckboxSection
            }

            if state.phase == .preflight || state.isImpactChanged || isSubmitting {
                footerActions
            }
        }
        .padding(platform.pagePadding)
        .frame(maxWidth: platform == .macOS ? 580 : .infinity, alignment: .leading)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
        .shadow(color: .black.opacity(scheme == .dark ? 0.40 : 0.12), radius: 18, y: 8)
    }

    private var headerSection: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 8) {
                titleLabel
                Spacer(minLength: 8)
                planVersionPill
            }
            VStack(alignment: .leading, spacing: 6) {
                titleLabel
                planVersionPill
            }
        }
    }

    private var titleLabel: some View {
        let icon: String
        let iconTint: Color
        switch state.phase {
        case .removed:
            icon = "checkmark.shield.fill"
            iconTint = RemoteAccessPalette.safeMint(scheme)
        case .canceled:
            icon = "xmark.circle.fill"
            iconTint = RemoteAccessPalette.secondaryInk(scheme)
        case .preflight, .submitting, .impactChanged:
            icon = "exclamationmark.triangle.fill"
            iconTint = RemoteAccessPalette.destructiveCoral(scheme)
        }

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .remoteAccessFont(.title3, weight: .semibold, platform: platform)
                .foregroundStyle(iconTint)
                .accessibilityHidden(true)
            Text(verbatim: copy.deviceRemovalHeaderTitle(for: state.phase))
                .remoteAccessFont(.title2, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
        }
    }

    private var planVersionPill: some View {
        RemoteAccessBadgePill(
            icon: state.isImpactChanged ? "arrow.triangle.2.circlepath.circle.fill" : "doc.text.magnifyingglass",
            label: "\(copy.deviceRemovalSnapshotLabel) \(state.target.planVersion)",
            tint: state.isImpactChanged ? RemoteAccessPalette.warningAmber(scheme) : RemoteAccessPalette.secondaryInk(scheme),
            platform: platform
        )
    }

    private var deviceIdentityCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text(verbatim: state.target.deviceName)
                        .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    Spacer(minLength: 8)
                    deviceOnlineStatusBadge
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: state.target.deviceName)
                        .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    deviceOnlineStatusBadge
                }
            }

            Text(verbatim: "nodeId: \(state.target.nodeID)")
                .remoteAccessFont(.caption, design: .monospaced, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: copy.deviceRemovalKeyLabel)
                    .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                Text(verbatim: state.target.publicKeyFingerprint)
                    .remoteAccessFont(.caption2, weight: .medium, design: .monospaced, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private var deviceOnlineStatusBadge: some View {
        RemoteAccessBadgePill(
            icon: state.target.unknownRealtimeFlag ? "wifi.slash" : "circle.fill",
            label: state.target.unknownRealtimeFlag
                ? copy.tr("设备离线 · 实时未知", en: "Offline · Live Unknown")
                : copy.tr("设备在线 · 已核验", en: "Online · Verified"),
            tint: state.target.unknownRealtimeFlag
                ? RemoteAccessPalette.warningAmber(scheme)
                : RemoteAccessPalette.safeMint(scheme),
            platform: platform
        )
    }

    private func impactChangedBanner(stalePlanVersion: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            RemoteAccessCalloutBox(
                icon: "arrow.clockwise.circle.fill",
                title: copy.deviceRemovalImpactChangedTitle,
                message: copy.deviceRemovalImpactChangedBody(stalePlanVersion: stalePlanVersion),
                tint: RemoteAccessPalette.warningAmber(scheme),
                platform: platform
            )

            Button {
                state.tapRefreshPlan()
            } label: {
                Label {
                    Text(verbatim: copy.refreshImpactButton)
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.actionFill, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("r", modifiers: .command)
        }
    }

    private var impactSummaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "person.2.slash")
                        .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.destructiveCoral(scheme))
                        .accessibilityHidden(true)
                    Text(verbatim: copy.deviceRemovalSharesHeader(
                        shareCount: state.target.invalidatedShares.count,
                        recipientCount: state.target.activeRecipientCount,
                        completed: isRemoved
                    ))
                    .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(state.target.invalidatedShares) { share in
                    Text(verbatim: "• \(copy.deviceRemovalShareRow(share))")
                        .remoteAccessFont(.footnote, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Divider().overlay(RemoteAccessPalette.divider(scheme, contrast: contrast))

            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "bolt.horizontal.circle")
                        .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.warningAmber(scheme))
                        .accessibilityHidden(true)
                    Text(verbatim: copy.deviceRemovalSessionsHeader(
                        accessCount: state.target.activeAccessCount,
                        sessionCount: state.target.affectedActiveSessions.count,
                        completed: isRemoved
                    ))
                    .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                }
                ForEach(state.target.affectedActiveSessions) { session in
                    Text(verbatim: "• \(copy.deviceRemovalSessionRow(session))")
                        .remoteAccessFont(.footnote, design: .monospaced, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private var offlineUnknownCheckboxSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            RemoteAccessCalloutBox(
                icon: "exclamationmark.octagon.fill",
                title: copy.deviceRemovalOfflineWarningTitle,
                message: copy.deviceRemovalOfflineWarningBody,
                tint: RemoteAccessPalette.warningAmber(scheme),
                platform: platform
            )

            Button {
                state.acknowledgedUnknownRealtime.toggle()
            } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: state.acknowledgedUnknownRealtime ? "checkmark.square.fill" : "square")
                        .remoteAccessFont(.title3, weight: .semibold, platform: platform)
                        .foregroundStyle(
                            state.acknowledgedUnknownRealtime
                                ? RemoteAccessPalette.actionText(scheme)
                                : RemoteAccessPalette.secondaryInk(scheme)
                        )
                        .accessibilityHidden(true)

                    Text(verbatim: copy.deviceRemovalAcknowledgeCheckbox)
                        .remoteAccessFont(.subheadline, weight: .medium, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: platform.minControlTarget, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(state.isImpactChanged || isSubmitting)
            .accessibilityLabel(Text(verbatim: copy.deviceRemovalAcknowledgeCheckbox))
            .accessibilityValue(Text(verbatim: state.acknowledgedUnknownRealtime ? copy.tr("已勾选", en: "Checked") : copy.tr("未勾选", en: "Unchecked")))
            .accessibilityAddTraits(.isToggle)
        }
    }

    private var footerActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                cancelButton(fullWidth: false)
                Spacer(minLength: 8)
                removeDeviceButton(fullWidth: false)
            }
            VStack(spacing: 8) {
                removeDeviceButton(fullWidth: true)
                cancelButton(fullWidth: true)
            }
        }
    }

    private func cancelButton(fullWidth: Bool) -> some View {
        Button(role: .cancel) {
            state.tapCancel()
        } label: {
            Text(verbatim: copy.cancelButton)
                .remoteAccessFont(.callout, weight: .medium, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
    }

    private func removeDeviceButton(fullWidth: Bool) -> some View {
        let enabled = state.canConfirmRemoval
        return Button(role: .destructive) {
            _ = state.tapSubmitRemoval()
        } label: {
            Text(verbatim: copy.confirmRemoveDeviceButton)
                .remoteAccessFont(.callout, weight: .semibold, platform: platform)
                .foregroundStyle(enabled ? Color.white : RemoteAccessPalette.tertiaryInk(scheme))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .frame(maxWidth: fullWidth ? .infinity : nil, minHeight: platform.minControlTarget)
                .background(
                    enabled
                        ? RemoteAccessPalette.destructiveFill(scheme)
                        : RemoteAccessPalette.insetWell(scheme),
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay {
                    if !enabled {
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                    }
                }
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
    }
}
