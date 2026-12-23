import Foundation
import OSLog
import SSHMonCore

private let coldRestoreLogger = Logger(subsystem: "com.airtty.sshmon", category: "MacTerminalColdRestore")

/// Pure, deterministic restoration plan produced by `MacTerminalColdRestoreCoordinator` after
/// verifying identity, loading account-scoped layout + checkpoints, and querying live hosted PTYs.
struct MacColdRestorePlan: Sendable {
    struct LeafPlan: Sendable {
        let sessionID: UUID
        let serverID: UUID
        let isLocal: Bool
        let instanceNumber: Int
        let splitPaneSlot: Int
        let localDirectory: String?
        let checkpointRead: AirTTYCheckpointRead?
        let openIntent: AirTTYTerminalOpenIntent
        let restorationMode: TerminalRestorationMode
        let ptySessionID: String?
    }

    struct TabPlan: Sendable {
        let tabID: UUID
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
        let selectedTabID: UUID?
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

        var claimedSessionIDs = Set<UUID>()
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
                    let resolvedSelectedTabID: UUID? = win.selectedTabID.flatMap { id in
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
                            listSucceeded: listSucceeded,
                            claimedSessionIDs: &claimedSessionIDs
                        ) {
                            tabPlans.append(tabPlan)
                        }
                    }
                    guard !tabPlans.isEmpty else { continue }
                    let resolvedSelectedTabID: UUID? = win.selectedTabID.flatMap { id in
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
        listSucceeded: Bool,
        claimedSessionIDs: inout Set<UUID>
    ) -> MacColdRestorePlan.TabPlan? {
        guard tab.isLocal || knownServerIDs.contains(tab.serverID) else { return nil }
        var leafPlans: [MacColdRestorePlan.LeafPlan] = []
        let orderedLeaves = tab.leaves.isEmpty
            ? [MacWorkspaceLayoutManifest.LeafRecord(sessionID: tab.tabID, serverID: tab.serverID, isLocal: tab.isLocal)]
            : tab.leaves

        for leaf in orderedLeaves {
            guard leaf.isLocal || knownServerIDs.contains(leaf.serverID) else { continue }
            guard claimedSessionIDs.insert(leaf.sessionID).inserted else { continue }
            let expectedHostNodeID = peerNodeIDByServerID[leaf.serverID] ?? identityProvider.selfNodeID
            let candidateRead = readsBySessionID[leaf.sessionID]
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
            let resolvedPTYID: String? = (cp != nil) ? cp?.ptySessionID : leaf.ptySessionID
            let isPeerLeaf = (peerNodeIDByServerID[leaf.serverID] != nil)
            let (intent, mode) = Self.resolveLeafIntentAndMode(
                checkpoint: cp,
                fallbackPTYID: leaf.ptySessionID,
                isForeground: isForeground,
                isPeerLeaf: isPeerLeaf,
                livePTYSessions: livePTYSessions,
                listSucceeded: listSucceeded
            )
            if read == nil && mode == .historyOnly {
                continue
            }
            leafPlans.append(MacColdRestorePlan.LeafPlan(
                sessionID: leaf.sessionID,
                serverID: leaf.serverID,
                isLocal: leaf.isLocal,
                instanceNumber: leaf.instanceNumber,
                splitPaneSlot: leaf.splitPaneSlot,
                localDirectory: leaf.localDirectory ?? cp?.workingDirectory,
                checkpointRead: read,
                openIntent: intent,
                restorationMode: mode,
                ptySessionID: resolvedPTYID
            ))
        }
        guard !leafPlans.isEmpty else { return nil }
        let validLeafIDs = Set(leafPlans.map(\.sessionID))
        var splitTree = tab.splitTree
        for id in splitTree.leaves where !validLeafIDs.contains(id) {
            splitTree.remove(id)
        }
        if splitTree.leaves.isEmpty, let firstLeaf = leafPlans.first {
            splitTree = TerminalSplitTree(leaf: firstLeaf.sessionID)
        }
        // A local tab has its own identity. A remote tab is identified by its primary
        // pane, so when that pane is gone the first surviving pane identifies it.
        let tabID = tab.isLocal || leafPlans.contains(where: { $0.sessionID == tab.tabID }) ? tab.tabID : leafPlans[0].sessionID
        return MacColdRestorePlan.TabPlan(
            tabID: tabID,
            serverID: tab.serverID,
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
    ) -> (AirTTYTerminalOpenIntent, TerminalRestorationMode) {
        let ptyID: String? = (checkpoint != nil) ? checkpoint?.ptySessionID : fallbackPTYID
        let offset = checkpoint?.streamOffset ?? 0

        // `.inProcess` checkpoints have `ptySessionID == nil` — always history-only (no duplicate shell).
        guard let ptyID, !ptyID.isEmpty else {
            return (.new, .historyOnly)
        }

        // For local daemon PTYs, verify liveness against `ptySessions.list(peerNodeID: nil)` when available.
        if !isPeerLeaf, listSucceeded {
            guard let live = livePTYSessions[ptyID], !live.exited else {
                return (.new, .historyOnly)
            }
        }

        let resume = AirTTYPTYResume(
            ptySessionID: ptyID,
            resumeOffset: offset,
            attachIntent: .observe,
            controlLease: nil
        )
        return (.restore(resume), isForeground ? .automatic : .deferredAttach)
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
        if mode == .historyOnly, let cp = read?.checkpoint, let pty = cp.ptySessionID, !pty.isEmpty {
            self.intent = .restore(.init(ptySessionID: pty, resumeOffset: cp.streamOffset,
                                         attachIntent: .observe, controlLease: nil))
            self.mode = .deferredAttach
            self.trigger = .request
        } else {
            self.intent = intent
            self.mode = mode
            self.trigger = trigger
        }
    }
}
