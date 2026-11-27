import Foundation
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - Self Policy, Peers & Shares

    func updateSelfPolicy(_ nextPolicy: MeshNodeSelfPolicy) async {
        let enablingPTY = nextPolicy.allowHostPTY && !status.selfPolicy.allowHostPTY
        let enablingConnector = nextPolicy.actAsConnector && !status.selfPolicy.actAsConnector
        if enablingPTY || enablingConnector {
            let authReason = enablingPTY
                ? "开启本机直连终端授信需要验证你的 Mac 管理员/登录身份"
                : "开启本机作为局域网穿透入口需要验证你的 Mac 管理员/登录身份"
            do {
                let approved = try await ownerAuthenticator(authReason)
                guard approved else {
                    setBanner(enablingPTY ? "未通过身份验证，本机直连终端授信保持关闭。" : "未通过身份验证，内网穿透入口保持关闭。", isError: true)
                    policyRefreshToken &+= 1
                    return
                }
            } catch {
                setBanner(enablingPTY ? "身份验证已取消或失败，本机直连终端授信保持关闭。" : "身份验证已取消或失败，内网穿透入口保持关闭。", isError: true)
                policyRefreshToken &+= 1
                return
            }
        }

        if isDemo {
            status.selfPolicy = nextPolicy
            updateSleepAssertion()
            setBanner("演示模式：已更新本机授信与内网入口策略。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else {
            policyRefreshToken &+= 1
            return
        }
        do {
            let next = try await client.updateSelfPolicy(nextPolicy)
            applyStatus(next)
            setBanner("本机授信与内网入口策略已更新并实时同步。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
            policyRefreshToken &+= 1
        }
    }

    func pingPeer(nodeID: String) async {
        guard !pingingNodeIDs.contains(nodeID) else { return }
        pingingNodeIDs.insert(nodeID)
        defer { pingingNodeIDs.remove(nodeID) }

        if isDemo {
            try? await Task.sleep(for: .milliseconds(180))
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index].rttMillis = status.peers[index].linkType == .direct ? 4 : 26
            }
            return
        }

        do {
            let updatedPeer = try await client.pingPeer(nodeID: nodeID)
            if let index = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[index] = updatedPeer
            } else {
                await refreshStatusSilently()
            }
        } catch {
            setBanner("节点测速失败：\(cleanLabel(error.localizedDescription))", isError: true)
        }
    }

    @discardableResult
    func performDirectUpgrade(nodeID: String) async -> (isDirect: Bool, rttMillis: Int?, message: String?) {
        let trimmedID = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return (false, nil, nil) }
        if upgradingNodeIDs.contains(trimmedID) {
            let existing = peer(for: trimmedID)
            let existingRTT = existing.flatMap { $0.rttMillis > 0 ? Int($0.rttMillis) : nil }
            return (existing?.linkType == .direct, existingRTT, nil)
        }

        upgradingNodeIDs.insert(trimmedID)
        defer { upgradingNodeIDs.remove(trimmedID) }

        if isDemo {
            try? await Task.sleep(for: .milliseconds(220))
            if let index = status.peers.firstIndex(where: { $0.node.id == trimmedID }) {
                status.peers[index].linkType = .direct
                status.peers[index].rttMillis = 6
            }
            let message = "演示模式：已切换至点对点直连 · 6 ms"
            setBanner(message, isError: false)
            return (true, 6, message)
        }

        do {
            let updatedPeer = try await client.upgradePeerDirect(nodeID: trimmedID)
            if let index = status.peers.firstIndex(where: { $0.node.id == trimmedID }) {
                status.peers[index] = updatedPeer
            } else {
                await refreshStatusSilently()
            }
            let rtt = updatedPeer.rttMillis > 0 ? Int(updatedPeer.rttMillis) : nil
            if updatedPeer.linkType == .direct {
                let rttSuffix = rtt.map { " · \($0) ms" } ?? ""
                let message = "已切换至点对点直连\(rttSuffix)"
                setBanner(message, isError: false)
                return (true, rtt, message)
            } else {
                let message = "当前网络暂不支持直连，已保持稳定中继"
                setBanner(message, isError: false)
                return (false, rtt, message)
            }
        } catch {
            let fallback = "暂无法升级直连，已继续保持当前连接"
            let detail = cleanLabel(error.localizedDescription)
            setBanner(detail.isEmpty ? fallback : "\(fallback)（\(detail)）", isError: false)
            return (false, nil, fallback)
        }
    }

    func upgradePeerDirect(nodeID: String) async {
        _ = await performDirectUpgrade(nodeID: nodeID)
    }

    func hideStaleLocalNode(nodeID: String) {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hiddenStaleNodeIDs.insert(trimmed)
        if !isDemo {
            defaults.set(Array(hiddenStaleNodeIDs).sorted(), forKey: Self.hiddenStaleNodesDefaultsKey)
        }
    }

    func quarantineAndHideStaleLocalNode(nodeID: String) async {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hideStaleLocalNode(nodeID: trimmed)
        guard !isDemo else {
            setBanner("演示模式：已隐藏该历史离线记录。", isError: false)
            return
        }
        if let next = try? await client.approveNode(nodeID: trimmed, approved: false) {
            applyStatus(next)
            setBanner("已隔离并隐藏该历史离线本机记录。", isError: false)
        } else {
            setBanner("已从列表隐藏该历史离线本机记录。", isError: false)
        }
    }

    func updateNetPreferences(_ nextPrefs: MeshNetPreferences) async {
        if isDemo {
            status.netPrefs = nextPrefs
            status.portMapStatus = nextPrefs.enablePortMap ? "upnp: 203.0.113.8:51820" : "disabled"
            setBanner("演示模式：已更新直连与穿透策略。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else {
            policyRefreshToken &+= 1
            return
        }
        do {
            let next = try await client.updateNetPreferences(nextPrefs)
            applyStatus(next)
            setBanner("点对点直连与加速策略已生效。", isError: false)
        } catch {
            setBanner("更新网络策略失败：\(cleanLabel(error.localizedDescription))", isError: true)
            policyRefreshToken &+= 1
        }
    }

    func notifyNetworkChanged() async {
        guard !isDemo, !isShuttingDown, status.running else { return }
        try? await client.notifyNetworkChanged(timeout: 3)
    }

    func refreshPeers() async {
        if isDemo {
            setBanner("演示节点状态已刷新。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        markServerSyncStarted()
        do {
            let next = try await client.refreshPeers()
            applyStatus(next)
            onPeersUpdatedForSync?()
            if onPeersUpdatedForSync == nil, case .syncing = serverSyncState {
                resetServerSyncState()
            }
            setBanner("已同步最新组网设备与授权列表。", isError: false)
        } catch {
            resetServerSyncState()
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func approvePeerNode(nodeID: String, approved: Bool) async {
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].node.pendingApproval = !approved
            }
            setBanner(approved ? "演示模式：已批准该设备入网。" : "演示模式：已隔离该设备。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.approveNode(nodeID: nodeID, approved: approved)
            applyStatus(next)
            if approved {
                onPeersUpdatedForSync?()
            }
            setBanner(approved ? "已批准该设备接入组网。" : "已将该设备移入待审批隔离。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func trustChangedPeerKey(nodeID: String) async {
        do {
            let ok = try await ownerAuthenticator("确认信任对端节点变更后的新 Ed25519 公钥需要验证你的 Mac 身份")
            guard ok else { return }
        } catch {
            setBanner("身份验证已取消，保持锁定阻断该节点。", isError: true)
            return
        }
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].keyConflict = false
            }
            setBanner("演示模式：已重新锁定新节点公钥。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.trustPeerKey(nodeID: nodeID)
            applyStatus(next)
            setBanner("已更新并重新固定该节点的 Ed25519 公钥指纹。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func createShare(note: String,
                     allowHostMetrics: Bool,
                     allowHostPTY: Bool,
                     subnetPolicy: MeshSubnetPolicy,
                     maxUses: Int,
                     expiresInSeconds: Int64) async {
        guard allowHostMetrics || allowHostPTY || subnetPolicy.mode != .none else {
            setBanner("请至少勾选一项共享权限（本机监控、本机终端或内网访问范围）。", isError: true)
            return
        }

        if isDemo {
            let code = "SM-DEMO-2026"
            let share = MeshShareCodeInfo(
                id: UUID().uuidString,
                code: code,
                shareUrl: "sshmon://share/\(code)?server=\(status.serverUrl)",
                nodeId: status.selfNodeId,
                nodeName: "本机 Mac Studio",
                ownerUserId: status.user?.id ?? "u-demo",
                ownerUsername: status.user?.username ?? "ops-lead",
                note: note,
                allowHostMetrics: allowHostMetrics,
                allowHostPTY: allowHostPTY,
                subnetPolicy: subnetPolicy,
                maxUses: maxUses,
                usedCount: 0,
                maxSessions: 0,
                expiresAt: expiresInSeconds > 0 ? Date().addingTimeInterval(TimeInterval(expiresInSeconds)) : nil
            )
            latestCreatedShare = share
            status.myShares.insert(share, at: 0)
            setBanner("演示共享码 \(code) 已生成。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        let req = MeshCreateShareRequest(
            nodeId: status.selfNodeId,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines),
            allowHostMetrics: allowHostMetrics,
            allowHostPTY: allowHostPTY,
            subnetPolicy: subnetPolicy,
            maxUses: maxUses,
            maxSessions: 0,
            expiresInSeconds: expiresInSeconds
        )
        do {
            let created = try await client.createShare(req)
            latestCreatedShare = created
            await refreshStatusSilently()
            setBanner("共享码 \(created.code) 已创建，可复制给受邀成员兑换。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func revokeShare(_ shareID: String) async {
        if isDemo {
            status.myShares.removeAll { $0.id == shareID }
            if latestCreatedShare?.id == shareID { latestCreatedShare = nil }
            setBanner("演示模式：共享码已作废。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.revokeShare(shareID: shareID)
            if latestCreatedShare?.id == shareID { latestCreatedShare = nil }
            await refreshStatusSilently()
            setBanner("共享码已作废，关联外部授权已同步吊销。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func revokeGrant(_ grantID: String) async {
        if isDemo {
            status.receivedGrants.removeAll { $0.id == grantID }
            status.peers.removeAll { $0.node.grantId == grantID }
            setBanner("演示模式：已移除共享节点授权。", isError: false)
            return
        }
        isBusy = true
        defer { isBusy = false }
        do {
            try await client.revokeGrant(grantID: grantID)
            await refreshStatusSilently()
            setBanner("已移除该跨账号授权节点。", isError: false)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func redeemShareInput(_ rawInput: String? = nil) async {
        let candidate = (rawInput ?? redeemCodeInput).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = MeshShareLinkParser.parse(candidate) else {
            setBanner("共享码或链接格式无效，请输入如 SM-8K2P-9X4A 或 sshmon://share/... 链接。", isError: true)
            return
        }
        let targetServer = parsed.serverURL ?? (status.serverUrl.isEmpty ? serverURLInput : status.serverUrl)
        guard let validServer = MeshShareLinkParser.validateServerURL(targetServer) else {
            setBanner("请先配置或登录有效的组网协调服务器后再兑换共享码。", isError: true)
            return
        }

        if isDemo {
            let newGrant = MeshShareGrantInfo(
                id: UUID().uuidString,
                code: parsed.code,
                nodeId: "peer-redeemed-\(parsed.code.lowercased())",
                nodeName: "受邀共享节点 (\(parsed.code))",
                ownerUsername: "team-admin",
                granteeUsername: status.user?.username ?? "ops-lead",
                allowHostMetrics: true,
                allowHostPTY: false,
                subnetPolicy: MeshSubnetPolicy(mode: .lanAuto)
            )
            status.receivedGrants.insert(newGrant, at: 0)
            redeemCodeInput = ""
            setBanner("演示模式：已成功接入共享节点「\(newGrant.nodeName)」。", isError: false)
            return
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        markServerSyncStarted()
        do {
            let grant = try await client.redeemShare(serverURL: validServer, code: parsed.code)
            redeemCodeInput = ""
            if let refreshed = try? await client.refreshPeers() {
                applyStatus(refreshed)
            } else {
                await refreshStatusSilently()
            }
            onPeersUpdatedForSync?()
            if onPeersUpdatedForSync == nil, case .syncing = serverSyncState {
                resetServerSyncState()
            }
            setBanner("接入成功！已获得来自 @\(cleanLabel(grant.ownerUsername)) 的节点「\(cleanLabel(grant.nodeName))」访问权限。", isError: false)
        } catch {
            resetServerSyncState()
            setBanner(cleanLabel(error.localizedDescription), isError: true)
        }
    }

    func receiveShareLink(_ link: MeshParsedShareLink) {
        redeemCodeInput = link.code
        if let server = link.serverURL, !status.loggedIn {
            serverURLInput = server
        }
        if status.loggedIn {
            Task { [weak self] in
                await self?.redeemShareInput(link.serverURL != nil ? "sshmon://share/\(link.code)?server=\(link.serverURL!)" : link.code)
            }
        } else {
            setBanner("已暂存共享码 \(link.code)，请先登录账号以完成自动接入。", isError: false)
            presentAccountSheet(registerMode: false)
        }
    }
}
