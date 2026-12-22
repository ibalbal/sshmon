import SwiftUI
import SSHMonCore

/// Sheet attachments extracted from `WorkbenchRootView` so each view file stays well under 350 lines.
struct WorkbenchRootSheetsModifier: ViewModifier {
    var model: AppModel
    @Bindable var state: WorkbenchState
    let nodes: [WorkbenchNodeItem]
    let activeRepoRoot: String
    let ownerWindow: WorkbenchWindowController?

    private var ecosystemAccountKey: String {
        let s = model.meshController.status
        return "\(s.loggedIn ? "1" : "0")|\(s.serverUrl)|\(s.user?.id ?? "")"
    }

    private var activeMeshShareIDs: [String] {
        model.meshController.status.myShares.filter { $0.revokedAt == nil }.map(\.id)
    }

    func body(content: Content) -> some View {
        let shared = model.workbenchState
        let orchStore = model.orchestrationStore(for: state)
        let ecoStore = model.workbenchEcosystemStore

        content
            .sheet(isPresented: $state.accountSheetPresented, onDismiss: {
                if model.meshController.isAccountSheetPresented {
                    model.meshController.dismissAccountSheet()
                }
            }) {
                SidebarAccountModalSheet(
                    model: model,
                    mesh: model.meshController,
                    onClose: {
                        model.meshController.dismissAccountSheet()
                        state.accountSheetPresented = false
                    }
                )
                .frame(width: 440)
                .fixedSize(horizontal: true, vertical: true)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .presentationBackground(.clear)
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: $state.createBotSheetPresented) {
                let store = model.workbenchBotStore
                CreateBotSheet(
                    nodes: nodes,
                    initialNodeID: state.createBotInitialNodeID,
                    initialDirectory: state.createBotInitialDirectory,
                    globalDefaults: store.globalDefaults,
                    usedSprites: store.activeBots.map(\.spriteID),
                    detectedCLIsForNode: { store.detectedCLIs(for: $0) },
                    isProbingNode: { store.probingNodeIDs.contains($0) },
                    onProbeNode: { nodeID in
                        Task { @MainActor in await store.refreshDiscovery(for: nodeID) }
                    },
                    onCancel: { state.createBotSheetPresented = false },
                    onCreate: { draft in
                        state.createBotSheetPresented = false
                        _ = model.createAndSelectWorkbenchBot(
                            name: draft.name,
                            targetNodeID: draft.primaryNodeID,
                            workingDirectory: draft.workingDirectory,
                            engine: draft.engine,
                            spriteID: draft.spriteID,
                            approvalMode: draft.approvalMode,
                            quotaStrategy: draft.quotaStrategy,
                            goal: draft.initialPrompt,
                            in: ownerWindow
                        )
                    }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: Binding(
                get: { state.botDirectoryEditTargetID != nil },
                set: { if !$0 { state.botDirectoryEditTargetID = nil } }
            )) {
                if let targetID = state.botDirectoryEditTargetID,
                   let bot = model.workbenchBotStore.bot(id: targetID) {
                    WorkbenchBotDirectorySheet(
                        nodeName: model.nodeName(for: bot.primaryNodeID),
                        isLocalNode: bot.primaryNodeID == WorkbenchNodeItem.localMacNodeID,
                        initialDirectory: bot.workingDirectory,
                        onCancel: { state.botDirectoryEditTargetID = nil },
                        onSave: { newDir in
                            model.workbenchBotStore.updateWorkingDirectory(newDir, for: targetID)
                            state.botDirectoryEditTargetID = nil
                        }
                    )
                    .withAppLanguageEnvironment()
                }
            }
            .sheet(isPresented: Binding(
                get: { state.botRenameTargetID != nil },
                set: { if !$0 { state.botRenameTargetID = nil } }
            )) {
                if let targetID = state.botRenameTargetID,
                   let bot = model.workbenchBotStore.bot(id: targetID) {
                    WorkbenchBotRenameSheet(
                        initialName: bot.name,
                        onCancel: { state.botRenameTargetID = nil },
                        onSave: { newName in
                            model.workbenchBotStore.renameBot(targetID, name: newName)
                            state.botRenameTargetID = nil
                        }
                    )
                    .withAppLanguageEnvironment()
                }
            }
            .sheet(isPresented: $state.quickLauncherPresented) {
                WorkbenchQuickLauncherSheet(
                    nodes: nodes,
                    initialNodeID: state.quickLauncherNodeID,
                    onCancel: { state.quickLauncherPresented = false },
                    onLaunch: { request in
                        state.quickLauncherPresented = false
                        model.launchWorkbenchSession(request, in: ownerWindow)
                    }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: $state.auditSheetPresented) {
                WorkbenchAuditSheet(
                    entries: shared.auditEntries,
                    autoApprovedCount: shared.autoApprovedCount,
                    isConnected: shared.brokerConnected,
                    isDemo: model.isDemo,
                    isLoading: shared.brokerCoordinator?.isLoadingAudit ?? false,
                    errorMessage: shared.brokerLastError,
                    onRefresh: {
                        Task { @MainActor in
                            await model.workbenchBrokerCoordinator.refreshAudit()
                        }
                    },
                    onClose: { state.auditSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: $state.worktreeSheetPresented) {
                WorktreeManagerSheet(
                    store: model.workbenchWorktreeStore,
                    nodes: nodes,
                    onCloseSheet: { state.worktreeSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(item: $state.pendingTrustConfigDraft) { draft in
                WorktreeTrustConfigSheet(
                    draft: draft,
                    onTrustAndSave: { accepted in
                        _ = model.workbenchWorktreeStore.trustAndSave(accepted)
                        state.pendingTrustConfigDraft = nil
                    },
                    onOpenReadOnly: { rejected in
                        model.workbenchWorktreeStore.openReadOnly(rejected)
                        state.pendingTrustConfigDraft = nil
                    }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: Binding(
                get: { orchStore.workspaceSheetPresented },
                set: { orchStore.workspaceSheetPresented = $0 }
            )) {
                OrchestrationWorkspaceSheet(
                    store: orchStore,
                    defaultRepoRoot: activeRepoRoot,
                    onClose: { orchStore.workspaceSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: Binding(
                get: { orchStore.handoffSheetPresented },
                set: { orchStore.handoffSheetPresented = $0 }
            )) {
                HandoffSheetView(
                    store: orchStore,
                    defaultRepoRoot: activeRepoRoot,
                    onClose: { orchStore.handoffSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: Binding(
                get: { ecoStore.sandboxSheetPresented },
                set: { ecoStore.sandboxSheetPresented = $0 }
            )) {
                SandboxPlannerSheetView(
                    store: ecoStore,
                    onClose: { ecoStore.sandboxSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .sheet(isPresented: Binding(
                get: { ecoStore.governanceSheetPresented },
                set: { ecoStore.governanceSheetPresented = $0 }
            )) {
                TeamGovernanceSheetView(
                    store: ecoStore,
                    onClose: { ecoStore.governanceSheetPresented = false }
                )
                .withAppLanguageEnvironment()
            }
            .onAppear {
                if !model.isDemo {
                    orchStore.allowReadOnlyTriageAgent = model.meshController.status.selfPolicy.allowReadOnlyTriageAgent
                    ecoStore.syncAccountContext(accountKey: ecosystemAccountKey, shareIds: activeMeshShareIDs)
                }
            }
            .onChange(of: ecosystemAccountKey) { _, key in
                if !model.isDemo {
                    ecoStore.syncAccountContext(accountKey: key, shareIds: activeMeshShareIDs)
                }
            }
            .onChange(of: activeMeshShareIDs) { _, ids in
                if !model.isDemo {
                    ecoStore.syncAccountContext(accountKey: ecosystemAccountKey, shareIds: ids)
                }
            }
            .onChange(of: model.meshController.status.selfPolicy.allowReadOnlyTriageAgent) { _, allowed in
                if !model.isDemo {
                    orchStore.allowReadOnlyTriageAgent = allowed
                }
            }
    }
}
