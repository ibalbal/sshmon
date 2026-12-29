import Foundation

public enum TerminalSessionDirectory {
    public static func rows(_ input: TerminalSessionDirectoryInput) -> [TerminalSessionGroup: [TerminalSessionRow]] {
        guard !input.accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [:] }

        var sources: [TerminalSessionKey: Sources] = [:]
        for tab in input.openTabs {
            if tab.isSharedGuestWatch {
                if let current = sources[tab.key]?.watchTab, current.takesPrecedence(over: tab) { continue }
                sources[tab.key, default: Sources()].watchTab = tab
            } else {
                if let current = sources[tab.key]?.tab, current.takesPrecedence(over: tab) { continue }
                sources[tab.key, default: Sources()].tab = tab
            }
        }
        for checkpoint in input.checkpoints {
            if case .direct(let id) = checkpoint.key, id != checkpoint.sessionID { continue }
            if let current = sources[checkpoint.key]?.checkpoint, current.savedAt >= checkpoint.savedAt { continue }
            sources[checkpoint.key, default: Sources()].checkpoint = checkpoint
        }
        for (node, list) in input.hostLists {
            guard case .listed(let role, let sessions, _) = list else { continue }
            for info in sessions where role == .owner || info.opener.kind == .share {
                let id = TerminalSessionKey.hosted(accountID: input.accountID, hostNodeID: node,
                                                   ptySessionID: info.ptySessionID)
                sources[id, default: Sources()].info = info
            }
        }
        for (id, failure) in input.pendingRemovals {
            sources[id, default: Sources()].failure = failure
        }

        var groups: [TerminalSessionGroup: [TerminalSessionRow]] = [:]
        for (id, source) in sources {
            let host: TerminalHostListResult?
            switch id {
            case .direct: host = nil
            case .hosted(let account, let node, let pty):
                guard account == input.accountID, !node.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                      !pty.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                host = input.hostLists[node]
                if host == nil {
                    // Local deletion remains authorized independently of peer discovery.
                    // Never expose a tab, archive, or other actions for an unverified host.
                    guard let failure = source.failure else { continue }
                    let group: TerminalSessionGroup = failure.hostExitConfirmed ? .lastScreen : .active
                    groups[group, default: []].append(TerminalSessionRow(
                        id: id, callerRole: .owner, hostInfo: nil, serverID: nil, checkpoint: nil, openTab: nil,
                        liveness: failure.hostExitConfirmed ? .ended(exitCode: nil) : .unknownOffline,
                        lastDenial: nil, removalFailure: failure, actions: [.retryRemoval]))
                    continue
                }
            }
            // Host owners can watch a shared visitor PTY in an ephemeral watch tab (`isSharedGuestWatch`),
            // while owner panes, checkpoints, and removal permits stay strictly isolated even if keys collide.
            // A still-open watch tab also remains visitor-scoped after the host list drops an exited guest PTY.
            let isVisitorHost = host?.role == .owner && source.info?.opener.kind == .share
            let isOrphanWatch = host?.role == .owner && source.info == nil && source.watchTab != nil
            let visitor = isVisitorHost || isOrphanWatch
            let visible: Sources
            if visitor {
                visible = Sources(tab: source.watchTab, checkpoint: nil, info: isVisitorHost ? source.info : nil, failure: nil)
            } else {
                visible = Sources(tab: source.tab, checkpoint: source.checkpoint, info: source.info, failure: source.failure)
            }
            let life = visible.liveness(host)
            let role = host?.role ?? .owner
            let hosting = id.hosting(localNodeID: input.localNodeID)
            let actions = visitor ? visible.visitorActions(life, hosting: hosting) : visible.ownActions(life, role: role, hosting: hosting)
            let row = TerminalSessionRow(id: id, callerRole: role, hostInfo: visible.info,
                serverID: visible.info?.serverID ?? visible.tab?.serverID ?? visible.checkpoint?.serverID,
                checkpoint: visible.checkpoint, openTab: visible.tab?.ref, liveness: life,
                lastDenial: input.denials[id], removalFailure: visible.failure, actions: actions)
            let group: TerminalSessionGroup = if case .ended = row.liveness { .lastScreen } else { .active }
            groups[group, default: []].append(row)
        }
        for group in groups.keys { groups[group]?.sort(by: precedes) }
        return groups
    }

    private static func precedes(_ lhs: TerminalSessionRow, _ rhs: TerminalSessionRow) -> Bool {
        let left = lhs.hostInfo?.lastActivityAt ?? lhs.checkpoint?.savedAt ?? .distantPast
        let right = rhs.hostInfo?.lastActivityAt ?? rhs.checkpoint?.savedAt ?? .distantPast
        if left != right { return left > right }
        switch (lhs.id, rhs.id) {
        case let (.hosted(_, a, p), .hosted(_, b, q)): return (a, p) < (b, q)
        case let (.direct(a), .direct(b)): return a.uuidString < b.uuidString
        case (.hosted, .direct): return true
        case (.direct, .hosted): return false
        }
    }

    private struct Sources {
        var tab: TerminalOpenTab?
        var watchTab: TerminalOpenTab?
        var checkpoint: TerminalCheckpointRef?
        var info: AirTTYPTYSessionInfo?
        var failure: TerminalRemovalFailure?

        func liveness(_ host: TerminalHostListResult?) -> TerminalSessionLiveness {
            if case .exited(let code) = tab?.state { return .ended(exitCode: code ?? info?.exitCode) }
            if info?.exited == true { return .ended(exitCode: info?.exitCode) }
            // A failed local removal may retain the exit event after its tab has closed.
            if failure?.hostExitConfirmed == true { return .ended(exitCode: nil) }
            if info != nil { return .live }
            switch host {
            case .listed(.owner, _, let requestedAt):
                // The response can arrive after attach even if the request preceded it.
                if tab?.state == .attached {
                    guard let attachedAt = tab?.attachedAt, requestedAt > attachedAt else { return .live }
                }
                return .ended(exitCode: nil)
            case .listed(.guest, _, _): return tab?.state == .attached ? .live : .unknownOffline
            case .unreachable: return .unknownOffline
            case nil:
                switch tab?.state {
                case .attached: return .live
                case .failed: return .unknownOffline
                default: return .ended(exitCode: nil)
                }
            }
        }

        func visitorActions(_ life: TerminalSessionLiveness, hosting: TerminalHosting) -> Set<TerminalSessionAction> {
            var actions: Set<TerminalSessionAction> = []
            if tab != nil {
                actions.insert(.focus)
                actions.insert(.closeDisplay)
            }
            if life == .live, info?.exited == false {
                if tab == nil || tab?.state == .disconnected || tab?.state == .failed {
                    actions.insert(.attach)
                }
                actions.insert(.terminate)
            }
            if hosting == .localDaemon, let share = info?.opener.shareID,
               !share.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                actions.insert(.revokeShare)
            }
            return actions
        }

        func ownActions(_ life: TerminalSessionLiveness, role: TerminalSessionCallerRole,
                        hosting: TerminalHosting) -> Set<TerminalSessionAction> {
            if failure != nil { return [.retryRemoval] }
            var actions: Set<TerminalSessionAction> = []
            if tab != nil { actions.insert(.focus) }
            if case .ended = life {
                if tab != nil { actions.insert(.closeDisplay) }
                else if checkpoint != nil { actions.insert(.viewHistory) }
                if tab != nil || checkpoint != nil { actions.insert(.forgetHistory) }
                let launchTargetKnown = hosting != .inProcess || (tab?.serverID ?? checkpoint?.serverID) != nil
                if tab?.state != .failed && launchTargetKnown { actions.insert(.reconnectNew) }
                return actions
            }
            if hosting == .inProcess { return [.focus, .closeDisplay] }
            if let tab {
                actions.insert(tab.state == .history ? .closeDisplay : .detach)
            }
            if tab != nil || checkpoint != nil { actions.insert(.forgetHistory) }
            // Remote mutations need a host generation to bind the confirmation to.
            if life == .live, info != nil {
                if tab?.state != .attached { actions.insert(.attach) }
                if role == .owner { actions.insert(.rename) }
                actions.insert(.terminate)
            } else if tab == nil, checkpoint != nil {
                actions.insert(.viewHistory)
            }
            return actions
        }
    }
}

private extension TerminalOpenTab {
    // An owner list must postdate the most recent attachment across all open panes.
    func takesPrecedence(over other: Self) -> Bool {
        if state == .attached, other.state == .attached, attachedAt != other.attachedAt {
            guard let attachedAt else { return false }
            guard let otherTime = other.attachedAt else { return true }
            return attachedAt > otherTime
        }
        return directoryOrder >= other.directoryOrder
    }

    /// Exit is conclusive even when the host snapshot still shows a live PTY.
    /// Keep state and focus target together, breaking equal ranks by stable pane identity.
    var directoryOrder: (Int, String, String, String, Int32, String) {
        let rank: Int
        var exitCode: Int32 = 0
        switch state {
        case .exited(let code):
            rank = code == nil ? 4 : 5
            exitCode = code ?? 0
        case .attached: rank = 3
        case .disconnected: rank = 2
        case .failed: rank = 1
        case .history: rank = 0
        }
        return (rank, ref.windowID ?? "", ref.tabID.uuidString, ref.paneID?.uuidString ?? "", exitCode, serverID ?? "")
    }
}
