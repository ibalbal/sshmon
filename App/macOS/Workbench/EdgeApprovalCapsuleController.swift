import AppKit
import Observation
import SSHMonCore
import SwiftUI

/// Visual urgency tone for the optional `28×76 pt` edge approval capsule (`N3`).
enum EdgeApprovalCapsuleTone: Equatable, Sendable {
    case calm
    case tierBAmber
    case tierCRed
}

/// Low-noise dual state: calm indicator dot (`pending == 0`) vs compact high-contrast count badge.
enum EdgeApprovalCapsuleDisplayState: Equatable, Sendable {
    case calm
    case pending(count: Int, highestRiskTier: WorkbenchRiskTier)

    var pendingCount: Int {
        switch self {
        case .calm: return 0
        case let .pending(count, _): return count
        }
    }

    var tone: EdgeApprovalCapsuleTone {
        switch self {
        case .calm: return .calm
        case let .pending(_, tier): return tier == .tierC ? .tierCRed : .tierBAmber
        }
    }
}

@MainActor
@Observable
final class EdgeApprovalCapsulePresentation {
    var edge: MonitorDockEdge = .right
    var displayState: EdgeApprovalCapsuleDisplayState = .calm
    var targetApprovalID: String?
}

/// Optional `28×76 pt` edge approval capsule reusing `FloatingMonitorPanel` (`N3`).
///
/// Default **HIDDEN** (`isEnabled == false`). When enabled:
/// - `pendingApprovalCount == 0`: calm dot, auto-hidden unless explicitly pinned (`isPinned`).
/// - `pendingApprovalCount > 0`: compact high-contrast count badge (Tier B amber vs Tier C red,
///   zero scrolling text). Clicking brings `WorkbenchWindow` forward directly to the pending approval.
@MainActor
final class EdgeApprovalCapsuleController: NSObject, NSWindowDelegate {
    static let capsuleSize = CGSize(width: 28, height: 76)
    static let enabledDefaultsKey = "workbench.edge-approval-capsule.enabled.v1"
    static let pinnedDefaultsKey = "workbench.edge-approval-capsule.pinned.v1"

    let panel: FloatingMonitorPanel
    let presentation = EdgeApprovalCapsulePresentation()

    private let defaults: UserDefaults?
    private let screenFrameProvider: @MainActor () -> CGRect
    private let observerBox = CapsuleObserverBox()
    private var isContentInstalled = false

    private(set) var isEnabled: Bool
    private(set) var isPinned: Bool
    private(set) var edge: MonitorDockEdge
    private(set) var isTornDown = false

    var onActivate: (@MainActor (_ approvalID: String?) -> Void)?

    var isVisible: Bool { panel.isVisible }
    var pendingApprovalCount: Int { presentation.displayState.pendingCount }
    var displayState: EdgeApprovalCapsuleDisplayState { presentation.displayState }
    var tone: EdgeApprovalCapsuleTone { presentation.displayState.tone }
    var capsuleFrame: CGRect { panel.frame }
    var hasInstalledContentForTesting: Bool { isContentInstalled }
    private(set) var hostingSizingOptionsForTesting: NSHostingSizingOptions?

    init(
        edge: MonitorDockEdge = .right,
        defaults: UserDefaults? = nil,
        screenFrameProvider: (@MainActor () -> CGRect)? = nil,
        onActivate: (@MainActor (_ approvalID: String?) -> Void)? = nil
    ) {
        self.edge = edge
        self.defaults = defaults
        self.screenFrameProvider = screenFrameProvider ?? {
            NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 875)
        }
        self.isEnabled = defaults?.bool(forKey: Self.enabledDefaultsKey) ?? false
        self.isPinned = defaults?.bool(forKey: Self.pinnedDefaultsKey) ?? false
        self.onActivate = onActivate

        let initialFrame = Self.computeCapsuleFrame(edge: edge, screen: self.screenFrameProvider())
        self.panel = FloatingMonitorPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()

        presentation.edge = edge
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.allowsFloatingDrag = false
        panel.title = "AirTTY 审批胶囊"
        panel.delegate = self
        panel.orderOut(nil)

        let observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reposition() }
        }
        observerBox.install(observer)
        syncVisibility()
    }

    deinit { observerBox.removeAll() }

    /// Wires clicks to bring `WorkbenchWindow` forward straight to the prioritized pending approval.
    func bindActivation(to model: AppModel) {
        onActivate = { [weak model] approvalID in
            guard let model else { return }
            NSApp.activate(ignoringOtherApps: true)
            model.workbenchState.inboxExpanded = true
            if let approvalID,
               let match = model.allWorkbenchPendingApprovals.first(where: { $0.id == approvalID }) {
                model.focusWorkbenchApproval(match)
            } else {
                _ = model.openPrimaryWorkbenchWindow(focus: true)
            }
        }
    }

    func setEnabled(_ enabled: Bool) {
        guard !isTornDown else { return }
        isEnabled = enabled
        defaults?.set(enabled, forKey: Self.enabledDefaultsKey)
        syncVisibility()
    }

    func setPinned(_ pinned: Bool) {
        guard !isTornDown else { return }
        isPinned = pinned
        defaults?.set(pinned, forKey: Self.pinnedDefaultsKey)
        syncVisibility()
    }

    func setEdge(_ nextEdge: MonitorDockEdge) {
        guard !isTornDown else { return }
        edge = nextEdge
        presentation.edge = nextEdge
        reposition()
    }

    func updateApprovals(_ approvals: [WorkbenchPendingApproval]) {
        guard !isTornDown else { return }
        guard !approvals.isEmpty else {
            update(pendingCount: 0, highestRiskTier: .tierA, targetApprovalID: nil)
            return
        }
        let highest: WorkbenchRiskTier = approvals.contains { $0.riskTier == .tierC }
            ? .tierC
            : (approvals.contains { $0.riskTier == .tierB } ? .tierB : .tierA)
        let prioritized = approvals.first { $0.riskTier == highest } ?? approvals[0]
        update(pendingCount: approvals.count, highestRiskTier: highest, targetApprovalID: prioritized.id)
    }

    func update(pendingCount: Int, highestRiskTier: WorkbenchRiskTier, targetApprovalID: String? = nil) {
        guard !isTornDown else { return }
        let clamped = max(0, pendingCount)
        presentation.displayState = clamped == 0 ? .calm : .pending(count: clamped, highestRiskTier: highestRiskTier)
        presentation.targetApprovalID = clamped == 0 ? nil : targetApprovalID
        syncVisibility()
    }

    func activateCapsule() {
        guard !isTornDown else { return }
        onActivate?(presentation.targetApprovalID)
    }

    func reposition() {
        guard !isTornDown else { return }
        let target = Self.computeCapsuleFrame(edge: edge, screen: screenFrameProvider())
        if panel.frame != target { panel.setFrame(target, display: panel.isVisible) }
    }

    func teardown() {
        guard !isTornDown else { return }
        isTornDown = true
        isEnabled = false
        isPinned = false
        onActivate = nil
        observerBox.removeAll()
        panel.orderOut(nil)
        panel.onFloatingDrag = nil
        panel.onInputFocusChanged = nil
        panel.delegate = nil
        let previousView = panel.contentViewController?.view ?? panel.contentView
        panel.contentViewController = nil
        panel.contentView = nil
        previousView?.subviews.forEach { $0.removeFromSuperview() }
        isContentInstalled = false
        hostingSizingOptionsForTesting = nil
    }

    static func computeCapsuleFrame(edge: MonitorDockEdge, screen: CGRect) -> CGRect {
        let base = MonitorDockEdgeLayout(edge: edge, screen: screen).handle
        let x = edge == .right ? screen.maxX - capsuleSize.width : screen.minX
        return CGRect(x: x, y: base.midY - capsuleSize.height / 2, width: capsuleSize.width, height: capsuleSize.height)
    }

    private func syncVisibility() {
        if !isTornDown, isEnabled, pendingApprovalCount > 0 || isPinned {
            installContentIfNeeded()
            reposition()
            panel.orderFrontRegardless()
        } else {
            panel.orderOut(nil)
        }
    }

    private func installContentIfNeeded() {
        guard !isContentInstalled, !isTornDown else { return }
        isContentInstalled = true
        let root = EdgeApprovalCapsuleView(presentation: presentation) { [weak self] in
            self?.activateCapsule()
        }
        let hosting = floatingHostingView(rootView: root)
        hosting.safeAreaRegions = []
        hosting.sizingOptions = []
        hostingSizingOptionsForTesting = hosting.sizingOptions
        hosting.frame = NSRect(origin: .zero, size: Self.capsuleSize)
        hosting.autoresizingMask = [.width, .height]
        let container = NSView(frame: NSRect(origin: .zero, size: Self.capsuleSize))
        container.autoresizesSubviews = true
        container.addSubview(hosting)
        panel.contentView = container
    }
}

private struct EdgeApprovalCapsuleView: View {
    let presentation: EdgeApprovalCapsulePresentation
    let onTap: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    private var shape: UnevenRoundedRectangle {
        let r: CGFloat = 11
        let right = presentation.edge == .right
        return UnevenRoundedRectangle(
            topLeadingRadius: right ? r : 0, bottomLeadingRadius: right ? r : 0,
            bottomTrailingRadius: right ? 0 : r, topTrailingRadius: right ? 0 : r
        )
    }

    private var accent: Color {
        switch presentation.displayState.tone {
        case .calm: return hovered ? MonitorColor.mint : SettingsPalette.tertiaryText
        case .tierBAmber: return MonitorColor.copper
        case .tierCRed: return MonitorColor.coral
        }
    }

    var body: some View {
        let pending = presentation.displayState.pendingCount > 0
        Button(action: onTap) {
            VStack(spacing: 6) {
                switch presentation.displayState {
                case .calm:
                    Circle().fill(accent).frame(width: 7, height: 7)
                case let .pending(count, tier):
                    Image(systemName: tier == .tierC ? "exclamationmark.shield.fill" : "hand.raised.fill")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(accent)
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .modifier(WorkbenchShapeGlassSurface(
                shape: shape,
                tint: pending ? accent.opacity(0.24) : (hovered ? MonitorColor.mint.opacity(0.10) : nil),
                borderColor: accent.opacity(pending ? 0.72 : (hovered ? 0.55 : 0.35))
            ))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: hovered)
        .accessibilityLabel(pending ? "待审批 \(presentation.displayState.pendingCount) 项" : "审批胶囊空闲")
    }
}

private final class CapsuleObserverBox: @unchecked Sendable {
    private let lock = NSLock()
    private var observer: NSObjectProtocol?

    func install(_ next: NSObjectProtocol) {
        let previous: NSObjectProtocol? = lock.withLock { defer { observer = next }; return observer }
        if let previous { NotificationCenter.default.removeObserver(previous) }
    }

    func removeAll() {
        let existing: NSObjectProtocol? = lock.withLock { defer { observer = nil }; return observer }
        if let existing { NotificationCenter.default.removeObserver(existing) }
    }
}
