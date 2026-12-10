import Foundation
import SSHMonCore
import SSHMonSSHMac

extension MeshDaemonController {
    // MARK: - In-App Node Approval, Deletion & Trust Management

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
            setBanner("演示模式：已隐藏该历史离线记录。", isError: false, source: .operation)
            return
        }
        if let next = try? await client.approveNode(nodeID: trimmed, approved: false) {
            applyStatus(next)
            setBanner("已隔离并隐藏该历史离线本机记录。", isError: false, source: .operation)
        } else {
            setBanner("已从列表隐藏该历史离线本机记录。", isError: false, source: .operation)
        }
    }

    func approvePeerNode(nodeID: String, approved: Bool) async {
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].node.pendingApproval = !approved
            }
            setBanner(approved ? "演示模式：已批准该设备入网。" : "演示模式：已隔离该设备。", isError: false, source: .operation)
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
            setBanner(approved ? "已批准该设备接入组网。" : "已将该设备移入待审批隔离。", isError: false, source: .operation)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true, source: .operation)
        }
    }

    @discardableResult
    func deletePeerNode(nodeID: String) async -> Bool {
        let trimmed = nodeID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let selfID = status.selfNodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard selfID.isEmpty || trimmed != selfID else {
            setBanner("无法移除当前本机节点。", isError: true, source: .operation)
            return false
        }
        guard !deletingNodeIDs.contains(trimmed) else { return false }
        deletingNodeIDs.insert(trimmed)
        defer { deletingNodeIDs.remove(trimmed) }

        if isDemo {
            status.peers.removeAll { $0.node.id == trimmed }
            hiddenStaleNodeIDs.remove(trimmed)
            onPeerDeleted?(trimmed)
            onPeersUpdatedForSync?()
            setBanner("演示模式：已从账号移除该节点。", isError: false, source: .operation)
            return true
        }

        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return false }
        do {
            let next = try await client.deletePeerNode(nodeID: trimmed, timeout: 15)
            if hiddenStaleNodeIDs.remove(trimmed) != nil {
                defaults.set(Array(hiddenStaleNodeIDs).sorted(), forKey: Self.hiddenStaleNodesDefaultsKey)
            }
            applyStatus(next)
            onPeerDeleted?(trimmed)
            onPeersUpdatedForSync?()
            setBanner("已从账号中永久移除该节点。", isError: false, source: .operation)
            return true
        } catch {
            let detail = cleanLabel(error.localizedDescription)
            setBanner(AppLanguageStore.shared.trFormat("移除节点失败：%@", detail), isError: true, source: .operation)
            return false
        }
    }

    func trustChangedPeerKey(nodeID: String) async {
        do {
            let ok = try await ownerAuthenticator("确认信任对端节点变更后的新 Ed25519 公钥需要验证你的 Mac 身份")
            guard ok else { return }
        } catch {
            setBanner("身份验证已取消，保持锁定阻断该节点。", isError: true, source: .operation)
            return
        }
        if isDemo {
            if let idx = status.peers.firstIndex(where: { $0.node.id == nodeID }) {
                status.peers[idx].keyConflict = false
            }
            setBanner("演示模式：已重新锁定新节点公钥。", isError: false, source: .operation)
            return
        }
        isBusy = true
        defer { isBusy = false }
        guard await ensureDaemonRunningIfNeeded(silent: false) else { return }
        do {
            let next = try await client.trustPeerKey(nodeID: nodeID)
            applyStatus(next)
            setBanner("已更新并重新固定该节点的 Ed25519 公钥指纹。", isError: false, source: .operation)
        } catch {
            setBanner(cleanLabel(error.localizedDescription), isError: true, source: .operation)
        }
    }
}
