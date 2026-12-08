import CoreGraphics
import Foundation

/// Resolved non-overflowing horizontal widths for the 3-column `WorkbenchWindow` split layout.
struct ResolvedWorkbenchColumns: Equatable, Sendable {
    let showSidebar: Bool
    let showInspector: Bool
    let sidebarWidth: CGFloat
    let inspectorWidth: CGFloat
    let terminalWidth: CGFloat

    var dividerCount: Int {
        (showSidebar ? 1 : 0) + (showInspector ? 1 : 0)
    }

    var totalWidth: CGFloat {
        sidebarWidth + inspectorWidth + terminalWidth + CGFloat(dividerCount) * WorkbenchLayoutMetrics.dividerWidth
    }
}

/// Canonical geometry constants, `UserDefaults` persistence keys, and narrow-window safety math
/// for the unified `Sidebar | MainStage | Inspector` macOS Workbench shell.
enum WorkbenchLayoutMetrics {
    static let topBarHeight: CGFloat = 38
    static let footerBarHeight: CGFloat = 26
    static let sidebarFooterHeight: CGFloat = 44
    static let botHeaderHeight: CGFloat = 32
    static let botInstructionBarHeight: CGFloat = 36
    static let dividerWidth: CGFloat = 1
    static let trafficLightLeadingInset: CGFloat = 68

    static let minimumWindowWidth: CGFloat = 760
    static let minimumWindowHeight: CGFloat = 480
    static let minimumTerminalWidth: CGFloat = 420
    static let narrowMutexThreshold: CGFloat = 960

    static let sidebarDefaultWidth: CGFloat = 256
    static let sidebarMinWidth: CGFloat = 210
    static let sidebarMaxWidth: CGFloat = 360

    static let inspectorDefaultWidth: CGFloat = 300
    static let inspectorDiffDefaultWidth: CGFloat = 480
    static let inspectorMinWidth: CGFloat = 260
    static let inspectorMaxWidth: CGFloat = 680

    static let sidebarWidthDefaultsKey = "workbench.sidebarWidth.v3"
    static let inspectorWidthDefaultsKey = "workbench.inspectorWidth.v2"
    static let inspectorDiffWidthDefaultsKey = "workbench.inspectorDiffWidth.v2"
    static let sessionSortModeDefaultsKey = "workbench.sessionSortMode.v1"
    static let pinTerminalAIBarDefaultsKey = "workbench.pinTerminalAIBar.v1"

    static func clampSidebarWidth(_ width: CGFloat) -> CGFloat {
        min(sidebarMaxWidth, max(sidebarMinWidth, width.rounded()))
    }

    static func clampInspectorWidth(_ width: CGFloat) -> CGFloat {
        min(inspectorMaxWidth, max(inspectorMinWidth, width.rounded()))
    }

    static func defaultInspectorWidth(for tab: WorkbenchCompanionTab) -> CGFloat {
        tab == .diff ? inspectorDiffDefaultWidth : inspectorDefaultWidth
    }

    /// Resolves non-overlapping 3-column widths while strictly enforcing:
    /// 1. At `windowWidth < 960pt`, sidebar and inspector are mutually exclusive (inspector yields first).
    /// 2. Live terminal stage keeps `>= 420pt` whenever `windowWidth >= 420pt` (zero overflow).
    static func resolveColumns(
        windowWidth: CGFloat,
        sidebarVisible: Bool,
        inspectorVisible: Bool,
        preferredSidebar: CGFloat,
        preferredInspector: CGFloat
    ) -> ResolvedWorkbenchColumns {
        let total = max(0, floor(windowWidth))
        var wantSidebar = sidebarVisible
        var wantInspector = inspectorVisible

        if total < narrowMutexThreshold, wantSidebar && wantInspector {
            wantInspector = false
        }

        if wantSidebar && wantInspector {
            let minNeeded = sidebarMinWidth + inspectorMinWidth + minimumTerminalWidth + 2 * dividerWidth
            if total < minNeeded {
                wantInspector = false
            }
        }

        if wantInspector && !wantSidebar {
            let minNeeded = inspectorMinWidth + minimumTerminalWidth + dividerWidth
            if total < minNeeded {
                wantInspector = false
            }
        }

        if wantSidebar && !wantInspector {
            let minNeeded = sidebarMinWidth + minimumTerminalWidth + dividerWidth
            if total < minNeeded {
                wantSidebar = false
            }
        }

        switch (wantSidebar, wantInspector) {
        case (false, false):
            return ResolvedWorkbenchColumns(
                showSidebar: false,
                showInspector: false,
                sidebarWidth: 0,
                inspectorWidth: 0,
                terminalWidth: total
            )
        case (true, false):
            let maxSide = max(sidebarMinWidth, min(sidebarMaxWidth, total - minimumTerminalWidth - dividerWidth))
            let side = min(maxSide, max(sidebarMinWidth, floor(preferredSidebar)))
            let term = max(0, total - side - dividerWidth)
            return ResolvedWorkbenchColumns(
                showSidebar: true,
                showInspector: false,
                sidebarWidth: side,
                inspectorWidth: 0,
                terminalWidth: term
            )
        case (false, true):
            let maxInsp = max(inspectorMinWidth, min(inspectorMaxWidth, total - minimumTerminalWidth - dividerWidth))
            let insp = min(maxInsp, max(inspectorMinWidth, floor(preferredInspector)))
            let term = max(0, total - insp - dividerWidth)
            return ResolvedWorkbenchColumns(
                showSidebar: false,
                showInspector: true,
                sidebarWidth: 0,
                inspectorWidth: insp,
                terminalWidth: term
            )
        case (true, true):
            let available = total - 2 * dividerWidth
            var side = clampSidebarWidth(preferredSidebar)
            var insp = clampInspectorWidth(preferredInspector)
            let budget = available - minimumTerminalWidth
            if side + insp > budget {
                let inspReduced = max(inspectorMinWidth, budget - side)
                insp = min(insp, inspReduced)
                if side + insp > budget {
                    side = max(sidebarMinWidth, budget - insp)
                }
            }
            let term = max(0, available - side - insp)
            return ResolvedWorkbenchColumns(
                showSidebar: true,
                showInspector: true,
                sidebarWidth: side,
                inspectorWidth: insp,
                terminalWidth: term
            )
        }
    }

    /// Caps Autopilot overlay height so the terminal canvas always retains at least 62% of stage height.
    static func autopilotMaxHeight(forStageHeight stageHeight: CGFloat) -> CGFloat {
        guard stageHeight.isFinite, stageHeight > 0 else { return 200 }
        return max(88, min(260, floor(stageHeight * 0.38)))
    }
}
