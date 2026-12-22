import Foundation
import SSHMonCore

// MARK: - Lifecycle Confirmation Dialog Model (Prototype Defect 1 Guard)

struct TerminalLifecycleConfirmationSpec: Identifiable, Equatable, Sendable {
    enum ActionKind: Equatable, Sendable {
        case confirmCloseAndTerminate
        case forgetHistoryOnly
        case forgetAndTerminate
        case forgetEndedHistory
        case confirmTerminateRemote
        case confirmRevokeShare
        case cancel
    }

    struct Action: Identifiable, Equatable, Sendable {
        let id: String
        let kind: ActionKind
        let title: String
        let isDestructive: Bool
        let isDefault: Bool
        let isCancel: Bool
    }

    let id: String
    let title: String
    let message: String
    let actions: [Action]

    var defaultAction: Action? {
        actions.first(where: \.isDefault)
    }

    static func closeActive(title: String, canDetach: Bool = true) -> TerminalLifecycleConfirmationSpec {
        let message = canDetach
            ? "正在运行的进程将被结束且无法恢复。若要保留进程在后台运行，请改用菜单中的「分离」。"
            : "正在运行的连接将被结束且无法恢复。"
        return TerminalLifecycleConfirmationSpec(
            id: "close-active-\(title)",
            title: "关闭「\(title)」并结束进程？",
            message: message,
            actions: [
                Action(id: "close", kind: .confirmCloseAndTerminate, title: "结束进程并关闭", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }

    /// Prototype Defect 1 fixed: default button is strictly the non-destructive "仅删除历史（进程继续运行）".
    static func forgetRunning(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "forget-running-\(title)",
            title: "忘记会话「\(title)」？",
            message: "本地保存的历史画面将被删除且无法恢复。默认保留后台进程继续运行。",
            actions: [
                Action(id: "history-only", kind: .forgetHistoryOnly, title: "仅删除历史（进程继续运行）", isDestructive: false, isDefault: true, isCancel: false),
                Action(id: "terminate-and-delete", kind: .forgetAndTerminate, title: "结束进程并删除", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }

    static func forgetHistoryOnly(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "forget-history-only-\(title)",
            title: "仅删除「\(title)」的本地历史？",
            message: "仅删除本机保存的历史画面且无法恢复，不会结束远端进程。",
            actions: [
                Action(id: "delete-history-only", kind: .forgetHistoryOnly, title: "仅删除历史", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }

    static func forgetHistory(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "forget-history-\(title)",
            title: "忘记「\(title)」的历史画面？",
            message: "本地保存的终端历史将被删除且无法恢复。",
            actions: [
                Action(id: "delete-history", kind: .forgetEndedHistory, title: "删除历史", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }

    static func terminateRemote(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "terminate-remote-\(title)",
            title: "结束会话「\(title)」？",
            message: "将终止宿主上正在运行的进程，所有已连接的设备都会断开。",
            actions: [
                Action(id: "terminate", kind: .confirmTerminateRemote, title: "结束会话", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }

    static func revokeShare(title: String) -> TerminalLifecycleConfirmationSpec {
        TerminalLifecycleConfirmationSpec(
            id: "revoke-share-\(title)",
            title: "撤销「\(title)」的共享访问？",
            message: "访客将立即断开并无法继续访问此会话。",
            actions: [
                Action(id: "revoke", kind: .confirmRevokeShare, title: "撤销共享", isDestructive: true, isDefault: false, isCancel: false),
                Action(id: "cancel", kind: .cancel, title: "取消", isDestructive: false, isDefault: false, isCancel: true),
            ]
        )
    }
}

// MARK: - Hosting Capability Matrix & Two-Group Recovery Deduplication (§13.9.1 / §13.9.3)

struct TerminalRecoveryRowCapabilities: Equatable, Sendable {
    let canAttachOrFocus: Bool
    let canViewLastScreen: Bool
    let canDetach: Bool
    let canTerminate: Bool
    let canForgetHistoryOnly: Bool
    let canForgetRunning: Bool
    let canForgetHistory: Bool
    let canRevokeShare: Bool
    let canReconnectAsNew: Bool

    static func resolve(for entry: MobileTerminalActiveEntry) -> TerminalRecoveryRowCapabilities {
        if entry.isShareGuest {
            return TerminalRecoveryRowCapabilities(
                canAttachOrFocus: false,
                canViewLastScreen: false,
                canDetach: false,
                canTerminate: false,
                canForgetHistoryOnly: false,
                canForgetRunning: false,
                canForgetHistory: false,
                canRevokeShare: !entry.isPeerOffline,
                canReconnectAsNew: false
            )
        }
        let isManaged: Bool = switch entry.hosting {
        case .localDaemon, .peerDaemon: true
        case .inProcess, .unknown: false
        }
        let isOpen = entry.openSessionID != nil
        let canAttachOrFocus = isOpen || (isManaged && !entry.isPeerOffline)
        let canViewLastScreen = !isOpen && entry.isPeerOffline && entry.hasLocalCheckpoint && entry.hosting != .unknown
        let canTerminate = isManaged && !entry.isPeerOffline
        let canForgetHistoryOnly = entry.hasLocalCheckpoint || isOpen
        let canForgetRunning = !entry.isPeerOffline && (isOpen || (canTerminate && entry.hasLocalCheckpoint))
        return TerminalRecoveryRowCapabilities(
            canAttachOrFocus: canAttachOrFocus,
            canViewLastScreen: canViewLastScreen,
            canDetach: isOpen && isManaged,
            canTerminate: canTerminate,
            canForgetHistoryOnly: canForgetHistoryOnly,
            canForgetRunning: canForgetRunning,
            canForgetHistory: false,
            canRevokeShare: false,
            canReconnectAsNew: false
        )
    }

    static func resolve(for entry: MobileTerminalHistoryEntry) -> TerminalRecoveryRowCapabilities {
        switch entry.hosting {
        case .unknown:
            return TerminalRecoveryRowCapabilities(
                canAttachOrFocus: false, canViewLastScreen: false, canDetach: false,
                canTerminate: false, canForgetHistoryOnly: false, canForgetRunning: false,
                canForgetHistory: false, canRevokeShare: false, canReconnectAsNew: false
            )
        case .localDaemon, .peerDaemon, .inProcess:
            return TerminalRecoveryRowCapabilities(
                canAttachOrFocus: false, canViewLastScreen: true, canDetach: false,
                canTerminate: false, canForgetHistoryOnly: false, canForgetRunning: false,
                canForgetHistory: true, canRevokeShare: false, canReconnectAsNew: entry.canReconnectAsNew
            )
        }
    }
}

enum TerminalRecoveryGrouping {
    enum ActiveRowOpenAction: Equatable, Sendable {
        case attachActive(MobileTerminalActiveEntry)
        case openHistory(MobileTerminalHistoryEntry)
        case none
    }

    private struct HostedKey: Hashable {
        let hostNodeID: String
        let ptySessionID: String
    }

    /// Deduplicates `MobileTerminalRecoverySnapshot` by `(hostNodeID, ptySessionID)` so a live managed PTY
    /// appears strictly once in 「正在进行」 (preferring open sessions) and never duplicates in 「上次画面」.
    /// Never swallows a verified local history entry unless the surviving active row itself can be opened
    /// (live attach/focus or read-only last-screen preview when the peer is offline).
    static func deduplicated(_ snapshot: MobileTerminalRecoverySnapshot) -> MobileTerminalRecoverySnapshot {
        var activeByKey: [HostedKey: Int] = [:]
        var dedupActive: [MobileTerminalActiveEntry] = []

        for entry in snapshot.activeEntries {
            if let host = resolvedHostNodeID(for: entry),
               let pty = entry.ptySessionID, !pty.isEmpty {
                let key = HostedKey(hostNodeID: host, ptySessionID: pty)
                if let existingIdx = activeByKey[key] {
                    let existing = dedupActive[existingIdx]
                    if existing.openSessionID == nil && entry.openSessionID != nil {
                        dedupActive[existingIdx] = mergedActive(primary: entry, fallback: existing)
                    } else if existing.checkpointSessionID == nil && entry.checkpointSessionID != nil {
                        dedupActive[existingIdx] = mergedActive(primary: existing, fallback: entry)
                    }
                    continue
                }
                activeByKey[key] = dedupActive.count
            }
            dedupActive.append(entry)
        }

        // Enrich active rows missing `checkpointSessionID` from verified matching history entries so
        // offline unopened rows expose read-only history directly instead of losing their only entry.
        var historyByKey: [HostedKey: MobileTerminalHistoryEntry] = [:]
        for item in snapshot.historyEntries where item.hosting != .unknown {
            if let pty = item.ptySessionID, !pty.isEmpty, !item.hostNodeID.isEmpty {
                let key = HostedKey(hostNodeID: item.hostNodeID, ptySessionID: pty)
                if historyByKey[key] == nil { historyByKey[key] = item }
            }
        }
        for idx in dedupActive.indices {
            let entry = dedupActive[idx]
            guard !entry.isShareGuest, entry.hosting != .unknown, entry.checkpointSessionID == nil,
                  let host = resolvedHostNodeID(for: entry),
                  let pty = entry.ptySessionID, !pty.isEmpty,
                  let matched = historyByKey[HostedKey(hostNodeID: host, ptySessionID: pty)] else {
                continue
            }
            dedupActive[idx] = withCheckpointSessionID(matched.id, on: entry)
        }

        // Only active rows that resolve to a real open action may suppress the matching history row.
        var openableCheckpointIDs = Set<UUID>()
        var openableKeys = Set<HostedKey>()
        for entry in dedupActive {
            guard openAction(for: entry, in: snapshot) != .none else { continue }
            if let cp = entry.checkpointSessionID { openableCheckpointIDs.insert(cp) }
            if let openID = entry.openSessionID { openableCheckpointIDs.insert(openID) }
            if let host = resolvedHostNodeID(for: entry),
               let pty = entry.ptySessionID, !pty.isEmpty {
                openableKeys.insert(HostedKey(hostNodeID: host, ptySessionID: pty))
            }
        }

        var seenHistoryIDs = Set<UUID>()
        let dedupHistory = snapshot.historyEntries.filter { item in
            guard item.hosting != .unknown else { return false }
            guard !openableCheckpointIDs.contains(item.id) else { return false }
            if let pty = item.ptySessionID, !pty.isEmpty {
                let key = HostedKey(hostNodeID: item.hostNodeID, ptySessionID: pty)
                if openableKeys.contains(key) { return false }
            }
            return seenHistoryIDs.insert(item.id).inserted
        }

        return MobileTerminalRecoverySnapshot(
            activeEntries: dedupActive,
            historyEntries: dedupHistory,
            isLoadingRemoteSessions: snapshot.isLoadingRemoteSessions,
            offlinePeerNodeIDs: snapshot.offlinePeerNodeIDs,
            lastErrorMessage: snapshot.lastErrorMessage
        )
    }

    static func openAction(
        for active: MobileTerminalActiveEntry,
        in rawSnapshot: MobileTerminalRecoverySnapshot
    ) -> ActiveRowOpenAction {
        let caps = TerminalRecoveryRowCapabilities.resolve(for: active)
        if caps.canAttachOrFocus {
            return .attachActive(active)
        }
        if caps.canViewLastScreen, let history = readOnlyHistoryEntry(for: active, in: rawSnapshot) {
            return .openHistory(history)
        }
        return .none
    }

    static func readOnlyHistoryEntry(
        for active: MobileTerminalActiveEntry,
        in rawSnapshot: MobileTerminalRecoverySnapshot
    ) -> MobileTerminalHistoryEntry? {
        guard TerminalRecoveryRowCapabilities.resolve(for: active).canViewLastScreen,
              let checkpointID = active.checkpointSessionID else {
            return nil
        }
        if let exact = rawSnapshot.historyEntries.first(where: { $0.id == checkpointID }) {
            return exact
        }
        if let host = resolvedHostNodeID(for: active),
           let pty = active.ptySessionID, !pty.isEmpty,
           let matched = rawSnapshot.historyEntries.first(where: { $0.hostNodeID == host && $0.ptySessionID == pty }) {
            return matched
        }
        guard let host = resolvedHostNodeID(for: active) else { return nil }
        return MobileTerminalHistoryEntry(
            id: checkpointID,
            hostNodeID: host,
            ptySessionID: active.ptySessionID,
            title: active.title,
            subtitle: active.subtitle,
            savedAt: active.startedAt ?? Date(),
            hosting: active.hosting,
            isHostExitConfirmed: false,
            canReconnectAsNew: false
        )
    }

    static func resolvedHostNodeID(for entry: MobileTerminalActiveEntry) -> String? {
        if let host = entry.hostNodeID, !host.isEmpty { return host }
        if case .peerDaemon(let nodeID) = entry.hosting, !nodeID.isEmpty { return nodeID }
        return nil
    }

    private static func withCheckpointSessionID(
        _ checkpointSessionID: UUID,
        on entry: MobileTerminalActiveEntry
    ) -> MobileTerminalActiveEntry {
        MobileTerminalActiveEntry(
            id: entry.id,
            openSessionID: entry.openSessionID,
            checkpointSessionID: checkpointSessionID,
            hostNodeID: entry.hostNodeID,
            ptySessionID: entry.ptySessionID,
            title: entry.title,
            terminalTitle: entry.terminalTitle,
            subtitle: entry.subtitle,
            hosting: entry.hosting,
            routeSource: entry.routeSource,
            controlRole: entry.controlRole,
            canWrite: entry.canWrite,
            isShareGuest: entry.isShareGuest,
            shareExpiresAt: entry.shareExpiresAt,
            isPeerOffline: entry.isPeerOffline,
            startedAt: entry.startedAt,
            activity: entry.activity
        )
    }

    private static func mergedActive(
        primary: MobileTerminalActiveEntry,
        fallback: MobileTerminalActiveEntry
    ) -> MobileTerminalActiveEntry {
        MobileTerminalActiveEntry(
            id: primary.id,
            openSessionID: primary.openSessionID ?? fallback.openSessionID,
            checkpointSessionID: primary.checkpointSessionID ?? fallback.checkpointSessionID,
            hostNodeID: primary.hostNodeID ?? fallback.hostNodeID,
            ptySessionID: primary.ptySessionID ?? fallback.ptySessionID,
            title: primary.title.isEmpty ? fallback.title : primary.title,
            terminalTitle: primary.terminalTitle ?? fallback.terminalTitle,
            subtitle: primary.subtitle.isEmpty ? fallback.subtitle : primary.subtitle,
            hosting: primary.hosting,
            routeSource: primary.routeSource,
            controlRole: primary.controlRole ?? fallback.controlRole,
            canWrite: primary.canWrite,
            isShareGuest: primary.isShareGuest,
            shareExpiresAt: primary.shareExpiresAt ?? fallback.shareExpiresAt,
            isPeerOffline: primary.isPeerOffline,
            startedAt: primary.startedAt ?? fallback.startedAt,
            activity: primary.activity
        )
    }
}
