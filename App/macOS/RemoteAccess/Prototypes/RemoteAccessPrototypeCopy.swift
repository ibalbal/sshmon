import Foundation

/// Canonical zh-Hans / en copy and all 5 frozen privacy disclosures (`ACC-00-interface.md §4.4`).
/// Every user-facing role, count, generation, scope, policy tier, and consequence is formatted here
/// so English and Chinese renders share zero hardcoded foreign strings.
struct RemoteAccessPrototypeCopy: Sendable {
    let locale: RemoteAccessPrototypeLocale

    private var isChinese: Bool { locale == .zhHans }

    func tr(_ zh: String, en: String) -> String {
        isChinese ? zh : en
    }

    // MARK: - Capabilities & Policy Tiers (`ACC-00-interface.md §2.2`)

    func capabilityTitle(_ cap: RemoteAccessPrototypeCapability) -> String {
        switch cap {
        case .metricsLive: tr("实时状态与监控", en: "Live Status & Metrics")
        case .terminalObserve: tr("终端（只看）", en: "Terminal (Observe)")
        case .terminalOperate: tr("终端（可操作）", en: "Terminal (Operate)")
        case .terminalManage: tr("管理会话", en: "Manage Sessions")
        case .filesSFTP: tr("文件传输", en: "File Transfer (SFTP)")
        case .hostSSH: tr("SSH 到本机", en: "SSH to This Mac")
        case .portForward: tr("端口转发", en: "Port Forwarding")
        case .lanAccess: tr("访问本机局域网", en: "Local Network Access")
        case .agentApprove: tr("审批 AI 代理", en: "Approve AI Agents")
        }
    }

    func policyTierTitle(_ tier: RemoteAccessLocalPolicyEntry.Tier) -> String {
        switch tier {
        case .allow: tr("允许", en: "Allow")
        case .ask: tr("每次询问", en: "Ask")
        case .deny: tr("禁止", en: "Deny")
        }
    }

    func auditOutcomeTitle(_ outcome: RemoteAccessAuditLogEntry.Outcome) -> String {
        switch outcome {
        case .allowedOnce: tr("允许一次", en: "Allowed Once")
        case .denied: tr("已拒绝", en: "Denied")
        case .disconnected: tr("已断开", en: "Disconnected")
        }
    }

    func principalDisplayName(_ name: String, role: RemoteAccessPrincipalRole) -> String {
        switch role {
        case .ownAccount: tr("\(name)（我的账号）", en: "\(name) (My Account)")
        case .externalGuest: tr("\(name)（外部共享访客）", en: "\(name) (External Guest)")
        }
    }

    func sessionTargetSummary(_ target: RemoteAccessSessionTarget, singleSession: Bool) -> String {
        if singleSession {
            return tr(
                "单会话 \(target.sessionID)（第 \(target.shellGeneration) 代 · \(target.shellName) · 仅当前屏幕起）",
                en: "Single session \(target.sessionID) (gen \(target.shellGeneration) · \(target.shellName) · visible screen onward)"
            )
        }
        return tr(
            "\(target.sessionID)（第 \(target.shellGeneration) 代 · \(target.shellName)）",
            en: "\(target.sessionID) (gen \(target.shellGeneration) · \(target.shellName))"
        )
    }

    func lanRuleSummary(_ rule: RemoteAccessLANRule) -> String {
        let portList = rule.ports.map(String.init).joined(separator: ", ")
        let exclusion = rule.excludesHostInterfaces
            ? tr("已排除本机接口", en: "excludes host IPs")
            : tr("包含全部地址", en: "all addresses")
        return tr(
            "网段 \(rule.cidr) · 端口 \(portList)（\(exclusion)）",
            en: "CIDR \(rule.cidr) · Ports \(portList) (\(exclusion))"
        )
    }

    func disconnectConsequence(_ ownership: RemoteAccessWorkOwnership, scope: RemoteAccessResourceScope) -> String {
        switch ownership {
        case .localHostExisting:
            if scope.isSingleSession {
                return tr("单会话共享：断开仅摘除访客附着，原宿主会话继续运行。", en: "Single-session share: disconnecting detaches the guest only; the host session keeps running.")
            }
            return tr("断开后本机终端与工作保留。", en: "Local terminals and work stay running after disconnect.")
        case .ownDeviceRemoteCreated:
            return tr("自有设备创建的独立本机工作在断开后继续运行。", en: "Independent local work created by your own device keeps running after disconnect.")
        case .guestCreatedHostedShell:
            return tr("外部访客创建的托管终端将在断开或撤权后立即终止。", en: "Guest-created hosted shell terminates immediately on disconnect or revocation.")
        }
    }

    // MARK: - 5 Frozen Privacy Disclosures (`ACC-00-interface.md §4.4`)

    func privacyDisclosure(_ id: RemoteAccessPrivacyDisclosureID, localUser: String = "y") -> String {
        switch id {
        case .relayAddressHiding:
            tr(
                "仅中继（Relay-Only）或跨账号共享下，对端看不到本机局域网 / 公网候选地址与未授权主机指纹。",
                en: "Under Relay-Only or cross-account sharing, the peer cannot see your LAN/WAN candidate addresses or unauthorized host fingerprints."
            )
        case .serverSourceIP:
            tr(
                "中继服务器与协调服务器仍可见连接的来源 IP。",
                en: "Relay and coordination servers can still see the connection source IP."
            )
        case .persistentDeviceLinkability:
            tr(
                "持久设备身份意味着同账号内的设备记录可被关联；仅移除设备会销毁本地身份与密钥。",
                en: "Persistent device identity means devices within the same account remain linkable; only removing the device destroys its local identity and keys."
            )
        case .fullOSShell:
            tr(
                "授予已有交互 shell 可操作权限（terminal.operate）等同于提供当前系统用户（\(localUser)）的完整权限，不承诺关闭文件传输即实现系统用户内的文件隔离。",
                en: "Granting interactive terminal control (terminal.operate) provides full permissions of local OS user (\(localUser)); disabling file transfer does not isolate files within the shell."
            )
        case .irreversibleExecutionAndHostTrust:
            tr(
                "已送达对端或已执行的命令无法追溯擦除；在这台主机上登录账号即信任该主机持有账号令牌。",
                en: "Commands already delivered or executed cannot be retroactively erased; signing in on a host trusts that host to hold account tokens."
            )
        }
    }

    var allFiveFrozenPrivacyDisclosures: [String] {
        RemoteAccessPrivacyDisclosureID.allCases.map { privacyDisclosure($0) }
    }

    // MARK: - Surface 1: 60s Confirmation Modal

    var needsYourConfirmationBadge: String { tr("需要你确认", en: "Confirmation Needed") }
    var confirmationModalTitle: String { tr("远程访问请求", en: "Remote Access Request") }
    var authoritativeIdentityLabel: String { tr("目录认证主体", en: "Verified Directory Principal") }
    var deviceHintPrefix: String { tr("设备自报名称（仅供参考）：", en: "Device-reported name (hint only): ") }
    var requestedScopeTitle: String { tr("请求的权限与目标范围", en: "Requested Capabilities & Targets") }
    var fullShellRiskTitle: String { tr("完整系统用户权限提示", en: "Full OS User Permission") }
    var singleSessionVisibleOnlyNote: String {
        tr(
            "单会话共享仅可见当前屏幕与共享开始后的输出，不含历史回滚；断开仅摘除访客附着，原宿主会话继续运行。",
            en: "Single-session sharing exposes only the current screen and subsequent output without scrollback; disconnecting detaches the guest only while the host session keeps running."
        )
    }
    var allowOnceButton: String { tr("允许一次", en: "Allow Once") }
    var alwaysAllowDeviceButton: String { tr("始终允许此设备", en: "Always Allow This Device") }
    var denyButton: String { tr("拒绝", en: "Deny") }
    var allowOnceFootnote: String { tr("本次上线访问有效，下线或撤权即失效。", en: "Valid for this online access; ends on sign-out or revocation.") }
    var alwaysAllowFootnote: String { tr("仅绑定此已批准自有设备及上述精确范围。", en: "Bound strictly to this approved own device and exact scope.") }
    var guestNoAlwaysAllowNote: String { tr("外部共享与强制确认不支持「始终允许」。", en: "External shares and per-connection prompts cannot use Always Allow.") }
    var clientWaitingTitle: String { tr("等待对方 Mac 确认", en: "Waiting for Host Mac") }
    var clientWaitingSubtitle: String { tr("对方需要在 60 秒内于本机确认窗口处理，超时将自动拒绝。", en: "The host must respond within 60 seconds; unanswered requests auto-deny.") }
    var cancelRequestButton: String { tr("取消请求", en: "Cancel Request") }

    func countdownText(_ seconds: Int) -> String {
        tr("剩余 \(seconds) 秒 · 超时自动拒绝", en: "\(seconds)s left · Auto-denies on timeout")
    }

    func queuedRequestsText(_ count: Int) -> String {
        tr("队列中还有 \(count) 个待确认请求（一次仅展示 1 个）", en: "\(count) more request\(count == 1 ? "" : "s") queued (one modal at a time)")
    }

    func resolutionSummary(_ resolution: RemoteAccessConfirmationResolution) -> String {
        switch resolution {
        case .allowedOnce(let id):
            tr("已允许一次（\(id)）：仅本次上线访问有效。", en: "Allowed once (\(id)): valid for this online session only.")
        case .alwaysAllowed(let id):
            tr("已保存「始终允许此设备」（\(id)）：绑定该设备公钥与精确范围。", en: "Saved Always Allow (\(id)): bound to this device key and exact scope.")
        case .denied(let id):
            tr("已拒绝本次请求（\(id) · accessDenied），对方不会自动重试。", en: "Denied (\(id) · accessDenied); peer will not auto-retry.")
        case .expired(let id):
            tr("60 秒无人确认，已自动拒绝（\(id) · confirmationExpired）。", en: "Timed out after 60s and auto-denied (\(id) · confirmationExpired).")
        case .canceledByClient(let id):
            tr("已取消本次访问申请（\(id)）。", en: "Access request canceled (\(id)).")
        }
    }

    // MARK: - Surface 2: Interaction-Unavailable Rejection & Devices List

    var interactionUnavailableTitle: String { tr("无法在对方 Mac 上确认", en: "Cannot Confirm on Host Mac") }
    var interactionUnavailableBadge: String { tr("已立即拒绝 · 未等待 60 秒", en: "Declined Immediately · No 60s Wait") }
    func interactionUnavailableBody(deviceName: String) -> String {
        tr(
            "「\(deviceName)」当前处于锁屏、睡眠或未运行 AirTTY 界面状态，无法弹出当面确认窗口。基于安全策略，本次访问请求已立即拒绝，且不会自动重试。",
            en: "“\(deviceName)” is locked, asleep, or not running the AirTTY desktop UI, so it cannot show a confirmation prompt. Access was declined immediately without automatic retries."
        )
    }
    var interactionUnavailableGuideTitle: String { tr("让自己的设备免确认连接", en: "Connect Own Devices Without Prompting") }
    func interactionUnavailableGuideStep1(deviceName: String) -> String {
        tr("1. 在「\(deviceName)」解锁并打开 AirTTY 后重新发起连接。", en: "1. Unlock “\(deviceName)”, open AirTTY, and request access again.")
    }
    var interactionUnavailableGuideStep2: String {
        tr("2. 在确认弹窗点击「始终允许此设备」，或在该 Mac 本机「设置 → 远程访问」为常用能力设置信任。", en: "2. Choose “Always Allow This Device” in the prompt, or adjust trusted capabilities locally on that Mac in Settings → Remote Access.")
    }
    var interactionUnavailableGuestNote: String {
        tr("远程访问权限仅可在目标 Mac 本机修改；若为他人共享，请等待对方解锁 Mac 后再次申请。", en: "Host capabilities can only be changed locally on the Mac; for external shares, ask the owner to unlock their Mac.")
    }
    var retryAfterUnlockButton: String { tr("解锁后重试", en: "Try Again") }
    var retryingButton: String { tr("正在重新申请…", en: "Requesting Again…") }
    var backToDevicesButton: String { tr("返回设备列表", en: "Back to Devices") }

    func deviceAvailabilityBadge(_ availability: RemoteAccessDeviceRosterEntry.Availability) -> String {
        switch availability {
        case .lockedAskRequired: tr("已锁屏 · 需当面确认", en: "Locked · Ask Required")
        case .readyAlwaysAllow: tr("已信任 · 始终允许", en: "Trusted · Always Allow")
        case .readyLanDirect(let rtt): tr("局域网直连 · \(rtt) ms", en: "LAN Direct · \(rtt) ms")
        }
    }

    var connectedStatusBadge: String { tr("已建立远程访问", en: "Remote Access Connected") }

    func connectedToHostTitle(deviceName: String) -> String {
        tr("已连入「\(deviceName)」", en: "Connected to \(deviceName)")
    }

    func connectedToHostDetail(_ path: RemoteAccessInteractionUnavailableState.ConnectionPath) -> String {
        switch path {
        case .afterManualRetry(let name):
            tr(
                "「\(name)」已解锁并放行本次手动连接，可在终端或监控页继续操作。",
                en: "“\(name)” was unlocked and accepted this manual access request. Continue in your terminal or live metrics view."
            )
        case .directFromDevicesList(let name, let availability):
            switch availability {
            case .readyAlwaysAllow:
                tr(
                    "已按「始终允许」规则免确认连入「\(name)」，可在终端或监控页继续操作。",
                    en: "Connected to “\(name)” automatically via your Always Allow rule."
                )
            case .readyLanDirect(let rtt):
                tr(
                    "已通过局域网直连（\(rtt) ms）连入「\(name)」，可在终端或监控页继续操作。",
                    en: "Connected to “\(name)” over LAN Direct (\(rtt) ms)."
                )
            case .lockedAskRequired:
                tr("已连入「\(name)」。", en: "Connected to “\(name)”.")
            }
        }
    }

    // MARK: - Surface 3: Share Revocation Two-State Feedback

    var shareRevocationTitle: String { tr("共享管理与撤销状态", en: "Share Access & Revocation") }
    var relayOnlyBadge: String { tr("跨账号共享 · 仅中继（Relay-Only）", en: "Cross-Account · Relay-Only") }
    var revocationPendingTitle: String { tr("撤销已提交，等待设备确认", en: "Revocation Submitted — Awaiting Device Confirmation") }
    var revocationConfirmedTitle: String { tr("设备已确认断开", en: "Device Confirmed Disconnected") }

    func shareItemTitle(_ item: RemoteAccessShareRevocationItem) -> String {
        let kindLabel = item.shareKind == .singleSession
            ? tr("单会话共享", en: "Single-Session Share")
            : tr("整机共享", en: "Host-Wide Share")
        return "\(item.shareCodeName) · \(kindLabel)"
    }

    func revocationScopeBadge(_ scope: RemoteAccessRevocationScope) -> String {
        switch scope {
        case .singleRecipient: tr("单人撤销 · 主人可恢复", en: "Recipient Revoked · Owner Can Reinstate")
        case .wholeShare: tr("整份撤销 · 不可恢复", en: "Share Revoked · Irreversible")
        }
    }

    func revocationReceiptDetail(scope: RemoteAccessRevocationScope, receipt: RemoteAccessRevocationReceipt, now: Date) -> String {
        let scopeNote = scope.canOwnerReinstate
            ? tr("服务器已封禁该账号再次使用原共享码（仅你可手动恢复）。", en: "The server blocked this account from reclaiming the link (only you can reinstate).")
            : tr("整份共享已永久撤销（shareRevoked），不可恢复或重新领取。", en: "This share is permanently revoked (shareRevoked) and cannot be reinstated or reclaimed.")

        switch receipt {
        case .submittedAwaitingDevice:
            let remaining = receipt.leaseRemainingSeconds(at: now) ?? 0
            if remaining == 0 {
                return "\(scopeNote) " + tr(
                    "120 秒授权租约已到期（尚未收到设备回执，不能标记为设备已确认）。",
                    en: "The 120s authorization lease has elapsed (awaiting host receipt; not yet confirmed by device)."
                )
            }
            return "\(scopeNote) " + tr(
                "若目标主机断联，其 120 秒授权租约将在 \(remaining) 秒内到期并自动关闸。",
                en: "If unreachable, the host closes access before its 120s lease expires (\(remaining)s left)."
            )
        case .confirmedDisconnected(let time, let closedAccesses, let terminatedGuestShells):
            let sessionNote = terminatedGuestShells > 0
                ? tr("已断开 \(closedAccesses) 条活跃访问并终止 \(terminatedGuestShells) 个访客托管会话。", en: "Closed \(closedAccesses) active access and terminated \(terminatedGuestShells) guest-created hosted shell.")
                : tr("已断开 \(closedAccesses) 条活跃访问，原宿主会话保持运行。", en: "Closed \(closedAccesses) active access; the original host session stayed running.")
            return tr("确认时间 \(time) · ", en: "Confirmed at \(time) · ") + "\(sessionNote) \(scopeNote)"
        }
    }

    // MARK: - Surface 4: Device Removal Confirmation (Phase-Driven Titles & Tense)

    func deviceRemovalHeaderTitle(for phase: RemoteAccessDeviceRemovalState.Phase) -> String {
        switch phase {
        case .preflight, .submitting, .impactChanged:
            tr("永久移除设备？", en: "Remove Device Permanently?")
        case .removed:
            tr("设备已永久移除", en: "Device Permanently Removed")
        case .canceled:
            tr("已取消移除设备", en: "Device Removal Canceled")
        }
    }

    var deviceRemovalSnapshotLabel: String { tr("不可变影响快照", en: "Immutable Impact Snapshot") }
    var deviceRemovalKeyLabel: String { tr("设备公钥指纹", en: "Public Key Fingerprint") }
    var deviceRemovalLocalRetainedTitle: String { tr("本机工作不受影响", en: "Local Work Is Retained") }

    func retainedLocalWorkNote(_ note: RemoteAccessRetainedLocalWorkNote) -> String {
        switch note {
        case .standardLocalWorkPreserved:
            tr(
                "该设备上的本机终端、直连 SSH、本机审批与本地存档全部保留；移除后仅永久注销此设备的联网身份与密钥（不可逆，无法复用旧身份重注册）。",
                en: "Local terminals, direct SSH connections, local approvals, and local archives stay untouched. Removing the device only retires its mesh identity and keys permanently."
            )
        case .localSessionsExplicitlyPreserved(let count):
            tr(
                "该设备上的 \(count) 个本机会话、直连 SSH、本机审批与本地存档全部保留；移除后仅永久注销此设备的联网身份与密钥（不可逆）。",
                en: "All \(count) local sessions, direct SSH connections, local approvals, and local archives on this device stay untouched; only its mesh identity and keys are retired permanently."
            )
        }
    }

    var deviceRemovalOfflineWarningTitle: String { tr("目标设备当前离线，实时访问人数未知", en: "Device Is Offline — Live Access Count Unknown") }
    var deviceRemovalOfflineWarningBody: String {
        tr(
            "确认移除后，服务器将立即永久退役该设备；目标设备下次上线时将自动擦除本地联网身份与密钥，并关闭全部远端访问。",
            en: "Once confirmed, the server will immediately retire this device; it will erase its local mesh identity and close all remote access the next time it comes online."
        )
    }
    var deviceRemovalAcknowledgeCheckbox: String {
        tr("我已知晓设备离线且实时访问人数未知，确认永久移除", en: "I understand this device is offline with unknown live sessions and want to remove it")
    }
    var deviceRemovalImpactChangedTitle: String { tr("移除影响已变化，未执行移除", en: "Removal Impact Changed — Not Removed") }
    func deviceRemovalImpactChangedBody(stalePlanVersion: String) -> String {
        tr(
            "打开确认框后，目标设备的受影响会话发生了变化（快照 \(stalePlanVersion) 已过期，服务端返回 impactChanged）。请刷新最新影响清单并重新核对。",
            en: "Affected sessions changed after this dialog opened (plan \(stalePlanVersion) expired with impactChanged). Refresh the latest impact plan before confirming."
        )
    }
    func deviceRemovalCanceledBody(afterImpactChange: Bool) -> String {
        if afterImpactChange {
            return tr(
                "先前提交因影响变化（409 impactChanged）已被服务端拒绝；你已取消后续移除，设备身份与共享均未变更。",
                en: "The earlier submission was rejected due to impactChanged (409); you canceled further removal and the device remains unchanged."
            )
        }
        return tr(
            "未提交移除请求，设备身份与共享均未变更。",
            en: "No removal request was submitted; device identity and shares remain unchanged."
        )
    }
    func deviceRemovalSharesHeader(shareCount: Int, recipientCount: Int, completed: Bool) -> String {
        if completed {
            return tr("已失效的共享（\(shareCount) 份 · \(recipientCount) 位接收人）", en: "Invalidated Shares (\(shareCount) · \(recipientCount) recipients)")
        }
        return tr("将失效的共享（\(shareCount) 份 · \(recipientCount) 位接收人）", en: "Shares to Be Invalidated (\(shareCount) · \(recipientCount) recipients)")
    }
    func deviceRemovalShareRow(_ share: RemoteAccessInvalidatedShare) -> String {
        let kind = share.scopeKind == .singleSession ? tr("单会话", en: "Single Session") : tr("整机", en: "Host-Wide")
        return tr(
            "\(share.name)（\(kind) · \(share.recipientCount) 位接收人）",
            en: "\(share.name) (\(kind) · \(share.recipientCount) recipient\(share.recipientCount == 1 ? "" : "s"))"
        )
    }
    func deviceRemovalSessionsHeader(accessCount: Int, sessionCount: Int, completed: Bool) -> String {
        if completed {
            return tr("已断开的活跃访问与会话（\(accessCount) 条访问 · \(sessionCount) 个会话）", en: "Disconnected Access & Sessions (\(accessCount) access · \(sessionCount) sessions)")
        }
        return tr("受影响的活跃访问与会话（\(accessCount) 条访问 · \(sessionCount) 个会话）", en: "Affected Active Access & Sessions (\(accessCount) access · \(sessionCount) sessions)")
    }
    func deviceRemovalSessionRow(_ session: RemoteAccessAffectedSession) -> String {
        let kindLabel = session.kind == .remotePTYAttach ? tr("远端附着", en: "Remote Attach") : "SFTP"
        let suffix = session.isNewlyAdded ? tr(" · 新附着", en: " · New") : ""
        return "\(session.id) · \(session.detail) (\(kindLabel)\(suffix))"
    }
    var refreshImpactButton: String { tr("刷新影响清单", en: "Refresh Impact Plan") }
    var confirmRemoveDeviceButton: String { tr("永久移除设备", en: "Remove Device Permanently") }
    var cancelButton: String { tr("取消", en: "Cancel") }

    // MARK: - Surface 5: First-Login Metrics Onboarding

    var metricsOnboardingTitle: String { tr("在手机上安静查看这台 Mac 的状态？", en: "View This Mac’s Status Quietly from Your Devices?") }
    var metricsLiveCardTitle: String { tr("实时状态与监控（metrics.live）", en: "Live Status & Metrics (metrics.live)") }
    var metricsLiveDefaultOffBadge: String { tr("默认关闭", en: "Off by Default") }
    var metricsLiveEnabledBadge: String { tr("已开启", en: "Enabled") }
    var metricsLiveDescription: String {
        tr(
            "允许你账号下已批准的 iPhone 与 Mac 安静查看 CPU、内存、磁盘与在线状态。仅在设备间实时传输，无需每次弹窗确认，不打扰终端工作。",
            en: "Lets your own approved iPhone and Mac quietly check CPU, memory, disk, and online status directly between devices—no repeated prompts, never interrupting your terminal."
        )
    }
    var cloudUploadCardTitle: String { tr("上传监控快照到服务器（独立开关）", en: "Upload Metrics Snapshots to Server (Separate)") }
    var cloudUploadAlwaysOffBadge: String { tr("独立默认关闭", en: "Separate · Off by Default") }
    var cloudUploadDescription: String {
        tr(
            "开启上方实时查看不会把任何监控数据上传到服务器。云端快照与离线告警需单独开启；外部共享默认不可读取快照，「允许一次」也不会开启持续上报。",
            en: "Enabling live status above never uploads metrics to the server. Cloud snapshots and offline alerts are a separate opt-in (off by default); shares cannot read snapshots by default, and Allow Once never enables continuous upload."
        )
    }
    var phoneCloudUploadDescription: String {
        tr(
            "在 Mac 开启实时查看后，监控数据仅在设备间实时传输，不会上传到服务器。云端快照与离线告警需在 Mac 本机单独开启（默认关闭）；外部共享默认不可读取快照，「允许一次」也不会开启持续上报。",
            en: "Even when live status is enabled on your Mac, metrics stream directly between devices without uploading to the server. Cloud snapshots and offline alerts are a separate local opt-in (off by default); shares cannot read snapshots by default, and Allow Once never enables continuous upload."
        )
    }
    var enableLiveMetricsButton: String { tr("开启实时状态查看", en: "Enable Live Status Viewing") }
    var keepMetricsOffButton: String { tr("暂不开启", en: "Keep Off for Now") }
    var phoneMetricsOffTitle: String { tr("这台 Mac 尚未开启实时状态查看", en: "Live Status Is Off on This Mac") }
    func phoneMetricsOffBody(deviceName: String) -> String {
        tr(
            "「\(deviceName)」遵循默认关闭策略（metrics.live = 禁止）。请在 Mac 本机首次登录引导或「设置 → 远程访问」中开启；云端快照上传同样默认关闭。",
            en: "“\(deviceName)” keeps live monitoring off by default (metrics.live = deny). Enable it locally on that Mac via first-login onboarding or Settings → Remote Access; cloud snapshot upload also stays off by default."
        )
    }

    // MARK: - Surface 6: Menu-Bar Indicator & Online Roster

    var rosterHeaderTitle: String { tr("正在远程访问这台 Mac", en: "Active Remote Access") }
    var disconnectButton: String { tr("断开", en: "Disconnect") }
    var disconnectingButton: String { tr("正在断开…", en: "Disconnecting…") }
    var disconnectFailedNotice: String { tr("断开未获确认，连接仍在名单中，请重试。", en: "Disconnect failed; connection remains active. Try again.") }
    var disconnectAllButton: String { tr("全部断开", en: "Disconnect All") }
    var masterSwitchOnBadge: String { tr("总闸：允许远程访问", en: "Master Switch: On") }
    var auditLogAction: String { tr("访问记录…", en: "Access Log…") }
    var remoteAccessSettingsAction: String { tr("远程访问设置…", en: "Remote Access Settings…") }
    var netdNoticeOrthogonalStrip: String {
        tr(
            "AirTTY 后台服务已更新，将在 2 个本机会话结束后自动重启。",
            en: "AirTTY background service was updated and will restart after 2 local sessions end."
        )
    }
    var netdNoticeRestartNowAction: String { tr("立即重启…", en: "Restart Now…") }

    func connectedCountSubtitle(_ count: Int) -> String {
        tr("\(count) 台设备已连接", en: "\(count) device\(count == 1 ? "" : "s") connected")
    }

    func menuBarActiveAccessibilityLabel(_ count: Int) -> String {
        tr("正在远程访问：\(count) 台设备", en: "Active remote access: \(count) device\(count == 1 ? "" : "s")")
    }

    func connectedDuration(_ elapsed: String) -> String {
        tr("已连接 \(elapsed)", en: "Connected \(elapsed)")
    }

    func transportBadge(_ method: RemoteAccessActiveEntry.TransportMethod) -> String {
        switch method {
        case .lanDirect(let rttMs): tr("局域网直连 · \(rttMs) ms", en: "LAN Direct · \(rttMs) ms")
        case .relayOnlyCrossAccount: tr("仅中继 · Relay-Only", en: "Relay-Only")
        }
    }
}
