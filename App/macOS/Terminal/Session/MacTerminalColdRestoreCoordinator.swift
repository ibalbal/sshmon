import Foundation
import OSLog
import SSHMonCore

private let coldRestoreLogger = Logger(subsystem: "com.airtty.sshmon", category: "MacTerminalColdRestore")

/// Pure, deterministic restoration plan produced by `MacTerminalColdRestoreCoordinator` after
/// verifying identity, loading account-scoped layout + checkpoints, and querying live hosted PTYs.
struct MacColdRestorePlan: Sendable {
    struct LeafPlan: Sendable {
        let sessionID: TerminalPaneID
        let serverID: UUID
        let isLocal: Bool
        let instanceNumber: Int
        let splitPaneSlot: Int
        let localDirectory: String?
        let checkpointRead: AirTTYCheckpointRead?
        let openIntent: AirTTYTerminalOpenIntent
        let restorationMode: TerminalRestorationMode
        let ptySessionID: String?
        let initialControlClaim: InitialControlClaimPolicy
        let isSharedGuestSession: Bool

        init(
            sessionID: TerminalPaneID,
            serverID: UUID,
            isLocal: Bool,
            instanceNumber: Int,
            splitPaneSlot: Int,
            localDirectory: String?,
            checkpointRead: AirTTYCheckpointRead?,
            openIntent: AirTTYTerminalOpenIntent,
            restorationMode: TerminalRestorationMode,
            ptySessionID: String?,
            initialControlClaim: InitialControlClaimPolicy = .never,
            isSharedGuestSession: Bool = false
        ) {
            self.sessionID = sessionID
            self.serverID = serverID
            self.isLocal = isLocal
            self.instanceNumber = instanceNumber
            self.splitPaneSlot = splitPaneSlot
            self.localDirectory = localDirectory
            self.checkpointRead = checkpointRead
            self.openIntent = openIntent
            self.restorationMode = restorationMode
            self.ptySessionID = ptySessionID
            self.initialControlClaim = initialControlClaim
            self.isSharedGuestSession = isSharedGuestSession
        }
    }

    struct TabPlan: Sendable {
        let tabID: TerminalTabID
        /// The host of the first surviving leaf, which hosts the tab after restore.
        let serverID: UUID
        let isLocal: Bool
        let isForeground: Bool
        let splitTree: TerminalSplitTree
        let leaves: [LeafPlan]
    }

    struct WindowPlan: Sendable {
        let windowID: UUID
        let kind: MacWorkspaceLayoutManifest.WindowRecord.Kind
        let frameString: String?
        let selectedTabID: TerminalTabID?
        let selectedNodeID: UUID?
        let tabs: [TabPlan]
    }

    let accountID: String
    let workbenchTabs: [TabPlan]
    let windows: [WindowPlan]

    var isEmpty: Bool { workbenchTabs.isEmpty && windows.isEmpty }
}

/// Orchestrates silent macOS cold restoration (`P2-00` §6.3, §13.9, User Ruling C; `P2-05C.plan.md` §2.2(5)):
/// 1. Verifies account identity BEFORE touching checkpoints or layout.
/// 2. Loads `MacWorkspaceLayoutStore` + `TerminalCheckpointStore.all(for:)` + `ptySessions.list(peerNodeID: nil)`.
/// 3. Foreground active tab leaves restore checkpoint & attach immediately (`.automatic`);
///    background tabs restore checkpoint with `.deferredAttach` (zero `transport.start` until first selection).
/// 4. Ended / missing / `.inProcess` sessions restore as `.historyOnly` (readable, copyable, searchable)
///    with explicit Reconnect — never auto-opening a duplicate shell.
/// 5. Strictly restores ONLY sessions recorded in the verified account's layout manifest and checkpoints —
///    never auto-reattaching unreferenced / detached live PTYs.
@MainActor
final class MacTerminalColdRestoreCoordinator {
    private let identityProvider: MacTrustedIdentityProvider
    private let layoutStore: MacWorkspaceLayoutStore
    private let connectionService: (any ConnectionService)?

    init(
        identityProvider: MacTrustedIdentityProvider,
        layoutStore: MacWorkspaceLayoutStore,
        connectionService: (any ConnectionService)?
    ) {
        self.identityProvider = identityProvider
        self.layoutStore = layoutStore
        self.connectionService = connectionService
    }

    func buildRestorePlan(
        knownServerIDs: Set<UUID>,
        peerNodeIDByServerID: [UUID: String]
    ) async -> MacColdRestorePlan? {
        guard let login = identityProvider.activeLogin,
              let accountID = identityProvider.activeAccountID else {
            return nil
        }

        let manifest = layoutStore.load(forAccountID: accountID)
        let reads: [AirTTYCheckpointRead]
        do {
            reads = try await identityProvider.checkpointStore.all(for: login)
        } catch {
            coldRestoreLogger.error("Cold restore checkpoint scan failed: \(error.localizedDescription, privacy: .public)")
            reads = []
        }

        // Verify the same login is still active after async I/O (zero stale account leakage).
        guard identityProvider.activeAccountID == accountID else { return nil }

        let livePTYSessions: [String: AirTTYPTYSessionInfo]
        let listSucceeded: Bool
        var livePeerPTYSessions: [String: [String: AirTTYPTYSessionInfo]] = [:]
        if let connectionService {
            do {
                let listed = try await connectionService.ptySessions.list(peerNodeID: nil)
                livePTYSessions = Dictionary(
                    listed.map { ($0.ptySessionID, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                listSucceeded = true
            } catch {
                coldRestoreLogger.warning("Cold restore ptySessions.list unavailable: \(error.localizedDescription, privacy: .public)")
                livePTYSessions = [:]
                listSucceeded = false
            }
            if let manifest {
                let allLeaves = manifest.workbenchTabs.flatMap(\.leaves)
                    + manifest.windows.flatMap { $0.tabs ?? [] }.flatMap(\.leaves)
                let referencedPeers = Set(allLeaves.compactMap { peerNodeIDByServerID[$0.serverID] })
                for peerID in referencedPeers {
                    do {
                        let listed = try await connectionService.ptySessions.list(peerNodeID: peerID)
                        livePeerPTYSessions[peerID] = Dictionary(
                            listed.map { ($0.ptySessionID, $0) },
                            uniquingKeysWith: { first, _ in first }
                        )
                    } catch {
                        coldRestoreLogger.warning("Cold restore peer ptySessions.list unavailable for \(peerID, privacy: .public): \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        } else {
            livePTYSessions = [:]
            listSucceeded = false
        }

        guard identityProvider.activeAccountID == accountID else { return nil }

        var readsBySessionID: [UUID: AirTTYCheckpointRead] = [:]
        for read in reads {
            if let cp = read.checkpoint {
                readsBySessionID[cp.sessionID] = read
            }
        }

        var claimedSessionIDs = Set<TerminalPaneID>()
        var workbenchTabPlans: [MacColdRestorePlan.TabPlan] = []
        var windowPlans: [MacColdRestorePlan.WindowPlan] = []

        if let manifest {
            // 1. Restore App-level shared Workbench tab list first.
            let foregroundWorkbenchTabIDs = Set(
                manifest.windows
                    .filter { $0.kind == .workbench }
                    .compactMap(\.selectedTabID)
            )
            for tab in manifest.workbenchTabs {
                if let tabPlan = buildTabPlan(
                    from: tab,
                    isForeground: foregroundWorkbenchTabIDs.contains(tab.tabID),
                    knownServerIDs: knownServerIDs,
                    peerNodeIDByServerID: peerNodeIDByServerID,
                    readsBySessionID: readsBySessionID,
                    livePTYSessions: livePTYSessions,
                    livePeerPTYSessions: livePeerPTYSessions,
                    listSucceeded: listSucceeded,
                    claimedSessionIDs: &claimedSessionIDs
                ) {
                    workbenchTabPlans.append(tabPlan)
                }
            }
            let restoredWorkbenchTabIDs = Set(workbenchTabPlans.map(\.tabID))

            // 2. Rebuild each window record: Workbench windows store only frame & selection (keeping nil if missing);
            //    Workspace windows own and restore their own `tabs`.
            for win in manifest.windows {
                switch win.kind {
                case .workbench:
                    let resolvedSelectedTabID: TerminalTabID? = win.selectedTabID.flatMap { id in
                        restoredWorkbenchTabIDs.contains(id) ? id : nil
                    }
                    windowPlans.append(MacColdRestorePlan.WindowPlan(
                        windowID: win.windowID,
                        kind: .workbench,
                        frameString: win.frameString,
                        selectedTabID: resolvedSelectedTabID,
                        selectedNodeID: win.selectedNodeID,
                        tabs: []
                    ))

                case .workspace:
                    let ownedTabs = win.tabs ?? []
                    let foregroundTabID = win.selectedTabID ?? ownedTabs.first?.tabID
                    var tabPlans: [MacColdRestorePlan.TabPlan] = []
                    for tab in ownedTabs {
                        if let tabPlan = buildTabPlan(
                            from: tab,
                            isForeground: tab.tabID == foregroundTabID,
                            knownServerIDs: knownServerIDs,
                            peerNodeIDByServerID: peerNodeIDByServerID,
                            readsBySessionID: readsBySessionID,
                            livePTYSessions: livePTYSessions,
                            livePeerPTYSessions: livePeerPTYSessions,
                            listSucceeded: listSucceeded,
                            claimedSessionIDs: &claimedSessionIDs
                        ) {
                            tabPlans.append(tabPlan)
                        }
                    }
                    guard !tabPlans.isEmpty else { continue }
                    let resolvedSelectedTabID: TerminalTabID? = win.selectedTabID.flatMap { id in
                        tabPlans.contains(where: { $0.tabID == id }) ? id : nil
                    }
                    windowPlans.append(MacColdRestorePlan.WindowPlan(
                        windowID: win.windowID,
                        kind: .workspace,
                        frameString: win.frameString,
                        selectedTabID: resolvedSelectedTabID,
                        selectedNodeID: win.selectedNodeID,
                        tabs: tabPlans
                    ))
                }
            }
        }

        return MacColdRestorePlan(accountID: accountID, workbenchTabs: workbenchTabPlans, windows: windowPlans)
    }

    private func buildTabPlan(
        from tab: MacWorkspaceLayoutManifest.TabRecord,
        isForeground: Bool,
        knownServerIDs: Set<UUID>,
        peerNodeIDByServerID: [UUID: String],
        readsBySessionID: [UUID: AirTTYCheckpointRead],
        livePTYSessions: [String: AirTTYPTYSessionInfo],
        livePeerPTYSessions: [String: [String: AirTTYPTYSessionInfo]],
        listSucceeded: Bool,
        claimedSessionIDs: inout Set<TerminalPaneID>
    ) -> MacColdRestorePlan.TabPlan? {
        // Each leaf stands on its own host: the tab survives while any leaf does.
        var leafPlans: [MacColdRestorePlan.LeafPlan] = []
        for leaf in tab.leaves {
            guard leaf.isLocal || knownServerIDs.contains(leaf.serverID) else { continue }
            guard claimedSessionIDs.insert(leaf.sessionID).inserted else { continue }
            let peerNodeID = peerNodeIDByServerID[leaf.serverID]
            let expectedHostNodeID = peerNodeID ?? identityProvider.selfNodeID
            // A pane's checkpoint carries the pane's UUID.
            let candidateRead = readsBySessionID[leaf.sessionID.rawValue]
            let read: AirTTYCheckpointRead?
            if let candidateRead,
               let expectedHostNodeID, !expectedHostNodeID.isEmpty,
               candidateRead.checkpoint?.hostNodeID == expectedHostNodeID {
                read = candidateRead
            } else {
                if let mismatchedNode = candidateRead?.checkpoint?.hostNodeID {
                    coldRestoreLogger.warning("Rejected checkpoint \(leaf.sessionID.uuidString, privacy: .public): hostNodeID mismatch (\(mismatchedNode, privacy: .public) != \(expectedHostNodeID ?? "<nil>", privacy: .public))")
                }
                read = nil
            }
            let cp = read?.checkpoint
            let isPeerLeaf = (peerNodeID != nil)
            // Determine shared-guest ownership BEFORE consuming any checkpoint or control lease.
            let candidateTarget = AirTTYPTYControlState.coldRestoreTarget(archive: cp, layoutPTY: leaf.ptySessionID)
            let liveInfo: AirTTYPTYSessionInfo? = candidateTarget.flatMap { target in
                if let peerNodeID {
                    return livePeerPTYSessions[peerNodeID]?[target]
                }
                return listSucceeded ? livePTYSessions[target] : nil
            }
            if let target = candidateTarget, let live = liveInfo, live.opener.kind == .share {
                guard !live.exited else { continue }
                let observeDecision = AirTTYPTYControlState.resume(
                    ptySessionID: target, resumeOffset: 0, archive: nil, confirmed: nil
                )
                leafPlans.append(MacColdRestorePlan.LeafPlan(
                    sessionID: leaf.sessionID,
                    serverID: leaf.serverID,
                    isLocal: leaf.isLocal,
                    instanceNumber: leaf.instanceNumber,
                    splitPaneSlot: leaf.splitPaneSlot,
                    localDirectory: nil,
                    checkpointRead: nil,
                    openIntent: .restore(observeDecision.resume),
                    restorationMode: isForeground ? .automatic : .deferredAttach,
                    ptySessionID: target,
                    initialControlClaim: .never,
                    isSharedGuestSession: true
                ))
                continue
            }
            let resolved = Self.resolveLeafIntentAndMode(
                checkpoint: cp,
                fallbackPTYID: leaf.ptySessionID,
                isForeground: isForeground,
                isPeerLeaf: isPeerLeaf,
                livePTYSessions: livePTYSessions,
                listSucceeded: listSucceeded
            )
            if read == nil && resolved.mode == .historyOnly {
                continue
            }
            let initialControlClaim: InitialControlClaimPolicy
            if leaf.isLocal, resolved.mode != .historyOnly, let live = liveInfo, !live.exited {
                initialControlClaim = .ifUncontrolled
            } else {
                initialControlClaim = .never
            }
            leafPlans.append(MacColdRestorePlan.LeafPlan(
                sessionID: leaf.sessionID,
                serverID: leaf.serverID,
                isLocal: leaf.isLocal,
                instanceNumber: leaf.instanceNumber,
                splitPaneSlot: leaf.splitPaneSlot,
                localDirectory: leaf.localDirectory ?? cp?.workingDirectory,
                checkpointRead: resolved.restoreScreen ? read : nil,
                openIntent: resolved.intent,
                restorationMode: resolved.mode,
                ptySessionID: resolved.ptySessionID,
                initialControlClaim: initialControlClaim,
                isSharedGuestSession: false
            ))
        }
        guard let host = leafPlans.first else { return nil }
        let validLeafIDs = Set(leafPlans.map(\.sessionID))
        var splitTree = tab.splitTree
        for id in splitTree.leaves where !validLeafIDs.contains(id) {
            splitTree.remove(id)
        }
        if splitTree.leaves.isEmpty {
            splitTree = TerminalSplitTree(leaf: host.sessionID)
        }
        // Every tab, local or remote, keeps its persisted identity whichever leaves survive,
        // and its first surviving leaf hosts it, as `removeTerminalHost` does at run time.
        return MacColdRestorePlan.TabPlan(
            tabID: tab.tabID,
            serverID: host.serverID,
            isLocal: tab.isLocal,
            isForeground: isForeground,
            splitTree: splitTree,
            leaves: leafPlans
        )
    }

    private static func resolveLeafIntentAndMode(
        checkpoint: TerminalCheckpoint?,
        fallbackPTYID: String?,
        isForeground: Bool,
        isPeerLeaf: Bool,
        livePTYSessions: [String: AirTTYPTYSessionInfo],
        listSucceeded: Bool
    ) -> (intent: AirTTYTerminalOpenIntent, mode: TerminalRestorationMode, restoreScreen: Bool, ptySessionID: String?) {
        // Archive PTY wins over the layout PTY. An in-process archive has no target and stays history.
        let target = AirTTYPTYControlState.coldRestoreTarget(archive: checkpoint, layoutPTY: fallbackPTYID)
        guard let target else {
            return (.new, .historyOnly, checkpoint != nil, nil)
        }

        // For local daemon PTYs, verify liveness against `ptySessions.list(peerNodeID: nil)` when available.
        if !isPeerLeaf, listSucceeded {
            guard let live = livePTYSessions[target], !live.exited else {
                return (.new, .historyOnly, checkpoint != nil, target)
            }
        }

        let decision = AirTTYPTYControlState.resume(
            ptySessionID: target, resumeOffset: 0, archive: checkpoint, confirmed: nil
        )
        return (.restore(decision.resume), isForeground ? .automatic : .deferredAttach, decision.screen != nil, target)
    }
}

/// A hosted archive can become live after the initial list. Stage its original
/// observe intent before constructing the Core, but only launch on explicit request.
struct MacPaneRestore {
    let intent: AirTTYTerminalOpenIntent
    let mode: TerminalRestorationMode
    let trigger: MacAttachmentTrigger

    init(read: AirTTYCheckpointRead?, intent: AirTTYTerminalOpenIntent,
         mode: TerminalRestorationMode, trigger: MacAttachmentTrigger) {
        if mode == .historyOnly,
           let target = AirTTYPTYControlState.coldRestoreTarget(archive: read?.checkpoint, layoutPTY: nil) {
            let decision = AirTTYPTYControlState.resume(
                ptySessionID: target, resumeOffset: 0, archive: read?.checkpoint, confirmed: nil
            )
            self.intent = .restore(decision.resume)
            self.mode = .deferredAttach
            self.trigger = .request
        } else {
            self.intent = intent
            self.mode = mode
            self.trigger = trigger
        }
    }
}
