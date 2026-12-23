import SwiftUI
import SSHMonCore

/// Compact collapsible Autopilot strip docked above the terminal stage.
/// Strictly bounded by `maxHeight` (`min(260, stageHeight * 0.38)`) inside a vertical `ScrollView`
/// so the live terminal canvas always keeps at least 62% of available vertical height.
struct WorkbenchAutopilotOverlayStrip: View {
    @Bindable var store: AutopilotPanelState
    let model: AppModel
    let state: WorkbenchState
    let nodes: [WorkbenchNodeItem]
    var maxHeight: CGFloat = 240

    private var hasExpandedCard: Bool {
        store.planDraft != nil || store.acceptanceReport != nil
    }

    var body: some View {
        Group {
            if hasExpandedCard {
                ScrollView(.vertical, showsIndicators: true) {
                    stripContent
                }
                .frame(maxHeight: maxHeight)
            } else {
                stripContent
            }
        }
        .background(AirTTYPalette.Surface.toolbar)
        .overlay(alignment: .bottom) {
            AirTTYPalette.Border.divider.frame(height: 1)
        }
    }

    private var stripContent: some View {
        WorkbenchGlassGroup(spacing: 8) {
            VStack(alignment: .leading, spacing: 8) {
                AutopilotGoalBarView(store: store, nodes: nodes)
                if let plan = store.planDraft, store.acceptanceReport == nil {
                    AutopilotPlanCardView(store: store, plan: plan)
                }
                if let report = store.acceptanceReport {
                    AutopilotAcceptanceCardView(
                        report: report,
                        isMergingOrOpeningPR: store.isMergingOrOpeningPR,
                        onOpenDiff: {
                            store.openDiff { _ in
                                guard let owner = model.workbenchWindow(for: state) else { return }
                                model.openWorkbenchCompanionTab(.diff, in: owner)
                            }
                        },
                        onDrillTerminal: {
                            store.drillTerminal { sessionID in
                                guard let owner = model.workbenchWindow(for: state) else { return }
                                if let sessionID {
                                    model.selectWorkbenchSession(nodeID: state.selectedNodeID, sessionID: sessionID, in: owner)
                                }
                                state.autopilotVisible = false
                            }
                        },
                        onMergeOrPR: {
                            Task { @MainActor in
                                await store.mergeOrCreatePR { _ in
                                    guard let owner = model.workbenchWindow(for: state) else { throw CancellationError() }
                                    model.openWorkbenchCompanionTab(.sourceControl, in: owner)
                                    model.sourceControlPanel(for: state).presentPRSheet()
                                }
                            }
                        },
                        onDismiss: { store.acceptanceReport = nil }
                    )
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}
