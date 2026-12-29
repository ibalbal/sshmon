import SwiftUI

/// Surface 6: Menu-Bar Active Remote Access Indicator & Online Roster Popover.
/// Driven by `RemoteAccessMenuBarRosterState` + `RemoteAccessPrototypeResponder`:
/// hides menu-bar indicator when empty, toggles popover from the menu-bar button,
/// performs non-optimistic disconnect with failure retention, renders real structured
/// Audit Log and Local Policy drawers, and stays strictly orthogonal to `NetdNoticeCallout`.
struct RemoteAccessMenuBarRosterView: View {
    @Bindable var state: RemoteAccessMenuBarRosterState
    let platform: RemoteAccessPlatformStyle
    let copy: RemoteAccessPrototypeCopy

    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        switch platform {
        case .macOS:
            macDesktopWithMenuBarAndOrthogonalNetdStrip
        case .iPhone:
            rosterCardContent
        }
    }

    private var macDesktopWithMenuBarAndOrthogonalNetdStrip: some View {
        VStack(spacing: 0) {
            simulatedMacMenuBar
            HStack(alignment: .top, spacing: 16) {
                workbenchContextWithOrthogonalNetdStrip
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                if state.isPopoverOpen {
                    rosterCardContent
                        .frame(width: 450)
                        .shadow(color: .black.opacity(scheme == .dark ? 0.50 : 0.18), radius: 20, y: 8)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .background(RemoteAccessPalette.windowCanvas(scheme))
    }

    private var simulatedMacMenuBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "apple.logo").accessibilityHidden(true)
                Text(verbatim: "AirTTY").fontWeight(.semibold)
                Text(verbatim: copy.tr("远程访问", en: "Remote Access"))
                Text(verbatim: copy.tr("窗口", en: "Window"))
            }
            .remoteAccessFont(.subheadline, platform: platform)
            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
            .accessibilityHidden(true)

            Spacer(minLength: 8)

            // Persistent indicator appears ONLY while activeAccessCount > 0 (never shows green 0).
            if state.showsMenuBarIndicator {
                Button {
                    state.togglePopover()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "person.wave.2.fill")
                            .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                        Text(verbatim: "\(state.entries.count)")
                            .remoteAccessFont(.caption, weight: .bold, design: .monospaced, platform: platform)
                            .monospacedDigit()
                    }
                    .foregroundStyle(Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(RemoteAccessPalette.safeMintFill, in: Capsule())
                    .frame(minHeight: platform.minControlTarget)
                    .contentShape(Rectangle())
                    .reportRemoteAccessFrame(.menuBarActivePill)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: copy.menuBarActiveAccessibilityLabel(state.entries.count)))
                .accessibilityValue(Text(verbatim: state.isPopoverOpen ? copy.tr("已展开", en: "Expanded") : copy.tr("已收起", en: "Collapsed")))
            }

            Text(verbatim: "10:18")
                .remoteAccessFont(.caption, weight: .medium, design: .monospaced, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 30)
        .background(RemoteAccessPalette.menuBar(scheme))
        .overlay(alignment: .bottom) {
            RemoteAccessPalette.divider(scheme, contrast: contrast).frame(height: 1)
        }
    }

    /// Non-interactive desktop backdrop illustrating orthogonal `NetdNoticeCallout` daemon-health strip.
    private var workbenchContextWithOrthogonalNetdStrip: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.warningAmber(scheme))
                    .accessibilityHidden(true)
                Text(verbatim: copy.netdNoticeOrthogonalStrip)
                    .remoteAccessFont(.caption, weight: .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: copy.netdNoticeRestartNowAction)
                    .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
                    }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RemoteAccessPalette.softFill(RemoteAccessPalette.warningAmber(scheme), scheme: scheme))
            .overlay(alignment: .bottom) {
                RemoteAccessPalette.softBorder(RemoteAccessPalette.warningAmber(scheme), scheme: scheme, contrast: contrast)
                    .frame(height: 1)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: "y@studio-mac ~/airtty $ go test -race ./remoteaccess/...")
                    .foregroundStyle(RemoteAccessPalette.safeMint(scheme))
                Text(verbatim: "ok   airtty/mesh/remoteaccess   0.412s")
                    .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                Text(verbatim: "y@studio-mac ~/airtty $ ")
                    .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                Spacer(minLength: 100)
                Text(verbatim: copy.tr("示意背景：后台进程健康条（NetdNoticeCallout）与右上角远程访问名单互不混用", en: "Static backdrop: daemon-health strip (NetdNoticeCallout) stays orthogonal to remote access"))
                    .remoteAccessFont(.caption, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.tertiaryInk(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
            .remoteAccessFont(.footnote, design: .monospaced, platform: platform)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RemoteAccessPalette.terminalCanvas(scheme))
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
        .accessibilityHidden(true)
    }

    private var rosterCardContent: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 8) {
                    rosterHeaderTitle
                    Spacer(minLength: 8)
                    if state.entries.count > 1 { disconnectAllButton }
                }
                VStack(alignment: .leading, spacing: 6) {
                    rosterHeaderTitle
                    if state.entries.count > 1 { disconnectAllButton }
                }
            }

            if state.entries.isEmpty {
                RemoteAccessCalloutBox(
                    icon: "checkmark.shield",
                    title: copy.tr("当前无活跃远程访问", en: "No Active Remote Access"),
                    message: copy.tr("有设备连入这台 Mac 时，菜单栏会出现常驻提示并在此列出。", en: "When a device connects, the menu-bar indicator appears and lists it here."),
                    tint: RemoteAccessPalette.safeMint(scheme),
                    platform: platform
                )
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(state.entries) { entry in activeEntryRow(entry) }
                }
            }

            if state.entries.contains(where: { $0.method == .relayOnlyCrossAccount }) {
                RemoteAccessCalloutBox(
                    icon: "lock.shield.fill",
                    title: copy.relayOnlyBadge,
                    message: copy.privacyDisclosure(.relayAddressHiding),
                    tint: RemoteAccessPalette.privacyIndigo(scheme),
                    platform: platform
                )
            }

            if let drawer = state.activeDrawer {
                structuredDrawerView(drawer)
            }

            Divider().overlay(RemoteAccessPalette.divider(scheme, contrast: contrast))

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    RemoteAccessBadgePill(
                        icon: "switch.2",
                        label: copy.masterSwitchOnBadge,
                        tint: RemoteAccessPalette.safeMint(scheme),
                        platform: platform
                    )
                    Spacer(minLength: 8)
                    footerDrawerButtons
                }
                VStack(alignment: .leading, spacing: 6) {
                    RemoteAccessBadgePill(
                        icon: "switch.2",
                        label: copy.masterSwitchOnBadge,
                        tint: RemoteAccessPalette.safeMint(scheme),
                        platform: platform
                    )
                    footerDrawerButtons
                }
            }
        }
        .padding(platform.cardPadding)
        .background(RemoteAccessPalette.card(scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private var footerDrawerButtons: some View {
        HStack(spacing: 10) {
            Button { state.toggleDrawer(.auditLog) } label: {
                Text(verbatim: copy.auditLogAction)
                    .remoteAccessFont(.caption, weight: state.activeDrawer == .auditLog ? .bold : .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.actionText(scheme))
                    .frame(minHeight: platform.minControlTarget)
            }
            .buttonStyle(.plain)

            Button { state.toggleDrawer(.remoteAccessSettings) } label: {
                Text(verbatim: copy.remoteAccessSettingsAction)
                    .remoteAccessFont(.caption, weight: state.activeDrawer == .remoteAccessSettings ? .bold : .medium, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.actionText(scheme))
                    .frame(minHeight: platform.minControlTarget)
            }
            .buttonStyle(.plain)
        }
    }

    private func structuredDrawerView(_ drawer: RemoteAccessMenuBarRosterState.PrototypeDrawer) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(verbatim: drawer == .auditLog
                    ? copy.tr("本机远程访问记录", en: "Local Remote Access Log")
                    : copy.tr("本机远程访问策略（仅本机生效）", en: "Local Policy (This Mac Only)")
                )
                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                Spacer(minLength: 8)
                Button { state.toggleDrawer(drawer) } label: {
                    Text(verbatim: copy.tr("收起", en: "Close"))
                        .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                        .foregroundStyle(RemoteAccessPalette.actionText(scheme))
                        .frame(minHeight: platform.minControlTarget)
                }
                .buttonStyle(.plain)
            }

            if drawer == .auditLog {
                ForEach(state.auditLogEntries) { log in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: log.timestamp)
                            .remoteAccessFont(.caption2, design: .monospaced, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                        Text(verbatim: "\(log.principalName) · \(copy.capabilityTitle(log.capability))")
                            .remoteAccessFont(.caption, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Text(verbatim: copy.auditOutcomeTitle(log.outcome))
                            .remoteAccessFont(.caption2, weight: .semibold, platform: platform)
                            .foregroundStyle(log.outcome == .allowedOnce ? RemoteAccessPalette.safeMint(scheme) : RemoteAccessPalette.warningAmber(scheme))
                    }
                }
            } else {
                ForEach(state.localPolicyEntries) { policy in
                    HStack(alignment: .center, spacing: 8) {
                        Text(verbatim: copy.capabilityTitle(policy.id))
                            .remoteAccessFont(.caption, weight: .medium, platform: platform)
                            .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 8)
                        RemoteAccessBadgePill(
                            icon: policy.tier == .allow ? "checkmark.circle" : (policy.tier == .ask ? "hand.raised" : "nosign"),
                            label: copy.policyTierTitle(policy.tier),
                            tint: policy.tier == .allow
                                ? RemoteAccessPalette.safeMint(scheme)
                                : (policy.tier == .ask ? RemoteAccessPalette.warningAmber(scheme) : RemoteAccessPalette.secondaryInk(scheme)),
                            platform: platform
                        )
                    }
                }
            }
        }
        .padding(11)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private var rosterHeaderTitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: copy.rosterHeaderTitle)
                .remoteAccessFont(.headline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            Text(verbatim: copy.connectedCountSubtitle(state.entries.count))
                .remoteAccessFont(.caption, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
        }
    }

    private var disconnectAllButton: some View {
        let isBusy = !state.disconnectingIDs.isEmpty
        return Button(role: .destructive) {
            _ = state.tapDisconnectAll()
        } label: {
            Text(verbatim: isBusy ? copy.disconnectingButton : copy.disconnectAllButton)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.destructiveCoral(scheme))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.softFill(RemoteAccessPalette.destructiveCoral(scheme), scheme: scheme), in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    private func activeEntryRow(_ entry: RemoteAccessActiveEntry) -> some View {
        let isDisconnecting = state.disconnectingIDs.contains(entry.id)
        let didFail = state.failedDisconnectIDs.contains(entry.id)
        let capList = entry.capabilities.map { copy.capabilityTitle($0) }.joined(separator: " · ")
        let consequence = copy.disconnectConsequence(entry.workOwnership, scope: entry.resourceScope)

        return VStack(alignment: .leading, spacing: 7) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    entryHeaderInfo(entry)
                    Spacer(minLength: 8)
                    disconnectButton(for: entry, isDisconnecting: isDisconnecting)
                }
                VStack(alignment: .leading, spacing: 8) {
                    entryHeaderInfo(entry)
                    disconnectButton(for: entry, isDisconnecting: isDisconnecting)
                }
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) { methodBadge(entry); durationBadge(entry) }
                VStack(alignment: .leading, spacing: 4) { methodBadge(entry); durationBadge(entry) }
            }

            Text(verbatim: "\(capList) — \(consequence)")
                .remoteAccessFont(.caption, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)

            if didFail {
                Text(verbatim: copy.disconnectFailedNotice)
                    .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                    .foregroundStyle(RemoteAccessPalette.destructiveCoral(scheme))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(11)
        .background(RemoteAccessPalette.insetWell(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(RemoteAccessPalette.border(scheme, contrast: contrast), lineWidth: 1)
        }
    }

    private func entryHeaderInfo(_ entry: RemoteAccessActiveEntry) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: copy.principalDisplayName(entry.principalName, role: entry.principalRole))
                .remoteAccessFont(.subheadline, weight: .semibold, platform: platform)
                .foregroundStyle(RemoteAccessPalette.primaryInk(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: entry.deviceName)
                .remoteAccessFont(.caption, platform: platform)
                .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
        }
    }

    private func methodBadge(_ entry: RemoteAccessActiveEntry) -> some View {
        let isRelay = entry.method == .relayOnlyCrossAccount
        return RemoteAccessBadgePill(
            icon: isRelay ? "lock.shield.fill" : "bolt.horizontal.fill",
            label: copy.transportBadge(entry.method),
            tint: isRelay ? RemoteAccessPalette.privacyIndigo(scheme) : RemoteAccessPalette.safeMint(scheme),
            platform: platform
        )
    }

    private func durationBadge(_ entry: RemoteAccessActiveEntry) -> some View {
        Text(verbatim: copy.connectedDuration(entry.elapsedText(at: state.now)))
            .remoteAccessFont(.caption, design: .monospaced, platform: platform)
            .monospacedDigit()
            .foregroundStyle(RemoteAccessPalette.secondaryInk(scheme))
    }

    private func disconnectButton(for entry: RemoteAccessActiveEntry, isDisconnecting: Bool) -> some View {
        let principalLabel = copy.principalDisplayName(entry.principalName, role: entry.principalRole)
        return Button(role: .destructive) {
            _ = state.tapDisconnect(accessID: entry.id)
        } label: {
            Text(verbatim: isDisconnecting ? copy.disconnectingButton : copy.disconnectButton)
                .remoteAccessFont(.caption, weight: .semibold, platform: platform)
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .frame(minHeight: platform.minControlTarget)
                .background(RemoteAccessPalette.destructiveFill(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisconnecting)
        .accessibilityLabel(Text(verbatim: "\(copy.disconnectButton) \(principalLabel)"))
    }
}
