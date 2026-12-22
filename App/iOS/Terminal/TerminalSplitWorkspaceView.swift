import SSHMonCore
import SSHMonShared
import SwiftUI
import UIKit

/// Single geometry owner shared by `TerminalStore` (displayed set, broadcast, notifications)
/// and `TerminalSplitWorkspaceView` (pane & divider rendering).
public struct TerminalSplitWorkspaceLayout: Equatable, Sendable {
    public static let dividerThickness: CGFloat = 10
    public static let minimumPaneDimension: CGFloat = 44
    public static let minimumCompanionTerminalWidth: CGFloat = 140

    public struct PaneFrame: Equatable, Sendable { public let sessionID: UUID; public let rect: CGRect }
    public struct DividerFrame: Equatable, Sendable {
        public let splitID: UUID; public let axis: TerminalSplitTree.Axis
        public let ratio: Double; public let availableSpan: CGFloat; public let rect: CGRect
    }

    public let companionRect: CGRect?
    public let companionDividerRect: CGRect?
    public let companionAvailableSpan: CGFloat
    public let terminalAreaRect: CGRect
    public let panes: [PaneFrame]
    public let dividers: [DividerFrame]

    public static let empty = TerminalSplitWorkspaceLayout(
        companionRect: nil, companionDividerRect: nil, companionAvailableSpan: 1,
        terminalAreaRect: .zero, panes: [], dividers: []
    )

    public static func compute(
        viewportSize: CGSize, isPresenting: Bool, isCompactWidth: Bool,
        companionPane: TerminalStore.CompanionPaneKind?, companionFraction: Double,
        splitTree: TerminalSplitTree?, activeSessionID: UUID?, validSessionIDs: Set<UUID>
    ) -> TerminalSplitWorkspaceLayout {
        guard isPresenting, viewportSize.width.isFinite, viewportSize.height.isFinite,
              viewportSize.width >= minimumPaneDimension, viewportSize.height >= minimumPaneDimension else { return .empty }
        let fullRect = CGRect(origin: .zero, size: viewportSize)
        if isCompactWidth {
            guard let activeID = activeSessionID, validSessionIDs.contains(activeID) else { return .empty }
            return TerminalSplitWorkspaceLayout(
                companionRect: nil, companionDividerRect: nil, companionAvailableSpan: 1,
                terminalAreaRect: fullRect, panes: [PaneFrame(sessionID: activeID, rect: fullRect)], dividers: []
            )
        }
        if companionPane != nil {
            guard let activeID = activeSessionID, validSessionIDs.contains(activeID) else { return .empty }
            let available = max(0, viewportSize.width - dividerThickness)
            let desired = floor(available * min(0.72, max(0.28, companionFraction)))
            let maxComp = max(0, available - minimumCompanionTerminalWidth)
            let compW = available >= minimumCompanionTerminalWidth ? min(desired, maxComp) : 0
            let hasComp = compW >= minimumPaneDimension
            let termW = hasComp ? max(0, available - compW) : viewportSize.width
            let termRect = CGRect(x: hasComp ? compW + dividerThickness : 0, y: 0, width: termW, height: viewportSize.height)
            let panes = termW >= minimumPaneDimension ? [PaneFrame(sessionID: activeID, rect: CGRect(origin: .zero, size: termRect.size))] : []
            return TerminalSplitWorkspaceLayout(
                companionRect: hasComp ? CGRect(x: 0, y: 0, width: compW, height: viewportSize.height) : nil,
                companionDividerRect: hasComp ? CGRect(x: compW, y: 0, width: dividerThickness, height: viewportSize.height) : nil,
                companionAvailableSpan: max(1, available), terminalAreaRect: termRect, panes: panes, dividers: []
            )
        }
        guard let root = splitTree?.root else { return .empty }
        var panes: [PaneFrame] = []; var dividers: [DividerFrame] = []
        _ = visit(node: root, in: fullRect, validSessionIDs: validSessionIDs, panes: &panes, dividers: &dividers)
        return TerminalSplitWorkspaceLayout(
            companionRect: nil, companionDividerRect: nil, companionAvailableSpan: 1,
            terminalAreaRect: fullRect, panes: panes, dividers: dividers
        )
    }

    private static func visit(
        node: TerminalSplitTree.Node, in rect: CGRect, validSessionIDs: Set<UUID>,
        panes: inout [PaneFrame], dividers: inout [DividerFrame]
    ) -> Bool {
        guard rect.width >= minimumPaneDimension, rect.height >= minimumPaneDimension else { return false }
        switch node {
        case .leaf(let sessionID):
            guard validSessionIDs.contains(sessionID) else { return false }
            panes.append(PaneFrame(sessionID: sessionID, rect: rect)); return true
        case let .split(splitID, axis, first, second, ratio):
            let totalSpan = axis == .horizontal ? rect.width : rect.height
            let avail = max(0, totalSpan - dividerThickness)
            let minSpan = min(120, floor(avail * 0.35))
            let firstSpan = avail > 0 ? min(avail - minSpan, max(minSpan, floor(avail * CGFloat(ratio)))) : 0
            let secondSpan = max(0, avail - firstSpan)
            let (firstRect, dividerRect, secondRect): (CGRect, CGRect, CGRect) = axis == .horizontal
                ? (CGRect(x: rect.minX, y: rect.minY, width: firstSpan, height: rect.height),
                   CGRect(x: rect.minX + firstSpan, y: rect.minY, width: dividerThickness, height: rect.height),
                   CGRect(x: rect.minX + firstSpan + dividerThickness, y: rect.minY, width: secondSpan, height: rect.height))
                : (CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: firstSpan),
                   CGRect(x: rect.minX, y: rect.minY + firstSpan, width: rect.width, height: dividerThickness),
                   CGRect(x: rect.minX, y: rect.minY + firstSpan + dividerThickness, width: rect.width, height: secondSpan))
            let idx = dividers.count
            let hasFirst = visit(node: first, in: firstRect, validSessionIDs: validSessionIDs, panes: &panes, dividers: &dividers)
            let hasSecond = visit(node: second, in: secondRect, validSessionIDs: validSessionIDs, panes: &panes, dividers: &dividers)
            if hasFirst && hasSecond {
                dividers.insert(DividerFrame(splitID: splitID, axis: axis, ratio: ratio, availableSpan: max(1, avail), rect: dividerRect), at: idx)
            }
            return hasFirst || hasSecond
        }
    }
}

/// Regular-width terminal workspace rendering directly from `TerminalStore`'s unified layout.
/// Follows `interaction-motion.md` §4: 1:1 divider tracking, gentle magnetic detents at 1/3 · 1/2 · 2/3,
/// live `"cols × rows"` readout during drag, double-tap single-divider reset, zero pane-resize animation.
struct TerminalSplitWorkspaceView: View {
    @Environment(TerminalStore.self) private var terminalStore
    var previewShowFontHUD: Bool = false
    let presentationState: TerminalWorkspacePresentationState
    let responderCoordinator: TerminalFirstResponderCoordinator

    @State private var isDraggingDivider = false

    var body: some View {
        let resolved = terminalStore.displayedLayout
        VStack(spacing: 0) {
            if terminalStore.canBroadcastInput && terminalStore.isBroadcastInputEnabled {
                broadcastSafetyBanner
            }

            Color.clear
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay(alignment: .topLeading) {
                    ZStack(alignment: .topLeading) {
                        if let companion = terminalStore.companionPane,
                           let activeSession = terminalStore.activeSession,
                           let compRect = resolved.companionRect {
                            companionPaneView(companion: companion, session: activeSession)
                                .frame(width: compRect.width, height: compRect.height).clipped()
                                .offset(x: compRect.minX, y: compRect.minY)
                            if let divRect = resolved.companionDividerRect {
                                SplitDividerHandle(
                                    axis: .horizontal, currentRatio: terminalStore.companionFraction,
                                    availableSpan: resolved.companionAvailableSpan,
                                    onDragActiveChanged: { isDraggingDivider = $0 },
                                    onRatioChanged: { terminalStore.setCompanionFraction($0) },
                                    onDoubleTapReset: { terminalStore.resetCompanionFraction() }
                                )
                                .frame(width: divRect.width, height: divRect.height)
                                .offset(x: divRect.minX, y: divRect.minY)
                            }
                        }
                        terminalTreeCanvas(layout: resolved)
                            .frame(width: resolved.terminalAreaRect.width, height: resolved.terminalAreaRect.height, alignment: .topLeading)
                            .offset(x: resolved.terminalAreaRect.minX, y: resolved.terminalAreaRect.minY)
                    }
                }
                .clipped()
                .overlay(alignment: .top) {
                    if isDraggingDivider, let focused = terminalStore.activeSession {
                        Text(verbatim: "\(focused.currentCols) × \(focused.currentRows)")
                            .font(MobileType.monoCaptionStrong)
                            .monospacedDigit()
                            .foregroundStyle(MobilePalette.text)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(MobilePalette.surface.opacity(0.95), in: Capsule())
                            .overlay(Capsule().strokeBorder(MobilePalette.strongLine, lineWidth: 0.75))
                            .padding(.top, 10)
                            .allowsHitTesting(false)
                    }
                }
                .onGeometryChange(for: CGSize.self) { $0.size } action: { newSize in
                    terminalStore.updateWorkspaceViewport(size: newSize, isCompactWidth: false)
                }
        }
    }

    @ViewBuilder
    private func companionPaneView(companion: TerminalStore.CompanionPaneKind, session: MobileTerminalSessionController) -> some View {
        switch companion {
        case .telemetry:
            if let hostID = session.serverID { TerminalSplitHostTelemetryPane(hostID: hostID) }
            else { emptyTelemetryFallback }
        case .diff: TerminalSplitDiffCompanionPane(session: session)
        case .sftp: TerminalSplitSFTPCompanionPane(session: session)
        }
    }

    @ViewBuilder
    private func terminalTreeCanvas(layout: TerminalSplitWorkspaceLayout) -> some View {
        let isMultiPane = layout.panes.count > 1
        ZStack(alignment: .topLeading) {
            ForEach(layout.panes, id: \.sessionID) { pane in
                if let session = terminalStore.session(for: pane.sessionID) {
                    let isFocused = terminalStore.selectedSessionID == pane.sessionID
                    let borderColor: Color = if isMultiPane && isFocused {
                        terminalStore.isBroadcastInputEnabled ? MobilePalette.amber.opacity(0.75) : MobilePalette.accentText.opacity(0.65)
                    } else { .clear }
                    TerminalSessionPage(
                        session: session,
                        isActive: isFocused,
                        isVisible: true,
                        compactPane: isMultiPane,
                        previewShowFontHUD: previewShowFontHUD && isFocused,
                        presentationState: presentationState,
                        onFocusRequested: {
                            if isMultiPane { _ = terminalStore.focusSession(id: session.id) }
                            responderCoordinator.activate(session)
                        },
                        onRequestDetach: { _ = await terminalStore.detachSession(id: session.id) },
                        onRequestForget: { mode in
                            await terminalStore.forgetSession(id: session.id, mode: mode)
                        },
                        onRequestReconnectAsNew: {
                            await terminalStore.reconnectAsNewSession(from: session.id)
                        }
                    ) {
                        MobileTerminalRepresentable(
                            session: session,
                            responderCoordinator: responderCoordinator
                        )
                    }
                    .frame(width: pane.rect.width, height: pane.rect.height).clipped()
                    .overlay(Rectangle().strokeBorder(borderColor, lineWidth: 1.5).allowsHitTesting(false))
                    .offset(x: pane.rect.minX, y: pane.rect.minY)
                }
            }
            ForEach(layout.dividers, id: \.splitID) { divider in
                SplitDividerHandle(
                    axis: divider.axis, currentRatio: divider.ratio, availableSpan: divider.availableSpan,
                    onDragActiveChanged: { isDraggingDivider = $0 },
                    onRatioChanged: { terminalStore.setSplitRatio($0, splitID: divider.splitID) },
                    onDoubleTapReset: { terminalStore.resetSplitRatio(splitID: divider.splitID) }
                )
                .frame(width: divider.rect.width, height: divider.rect.height)
                .offset(x: divider.rect.minX, y: divider.rect.minY)
            }
        }
    }

    private var broadcastSafetyBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "dot.radiowaves.left.and.right")
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.amber)
                .accessibilityHidden(true)
            Text("广播输入已开启 · 键入内容将同步发送至当前 \(terminalStore.visibleTerminalSessions.count) 个分屏终端")
                .font(MobileType.captionStrong)
                .foregroundStyle(MobilePalette.text)
                .lineLimit(1)
            Spacer(minLength: 4)
            Button {
                terminalStore.setBroadcastInputEnabled(false)
            } label: {
                Text("关闭广播")
                    .font(MobileType.captionStrong)
                    .foregroundStyle(MobilePalette.amber)
                    .padding(.horizontal, 8)
                    .frame(minWidth: MobileMetrics.minTapSize, minHeight: MobileMetrics.minTapSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .background(MobilePalette.amber.opacity(0.14))
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.amber.opacity(0.35)).frame(height: 0.5) }
    }

    private var emptyTelemetryFallback: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg")
                .font(.title2)
                .foregroundStyle(MobilePalette.secondary)
                .accessibilityHidden(true)
            Text("自定义会话暂无主机监控卡片")
                .font(MobileType.footnoteMedium)
                .foregroundStyle(MobilePalette.secondary)
            Button("切换为双终端分屏") { terminalStore.setWorkspaceMode(.sideBySideTerminals) }
                .font(MobileType.footnoteStrong)
                .foregroundStyle(MobilePalette.accentText)
                .frame(minHeight: MobileMetrics.minTapSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MobilePalette.background)
    }
}

private struct SplitDividerHandle: View {
    private static let snapDetents: [Double] = [1.0 / 3.0, 0.5, 2.0 / 3.0]
    private static let snapThreshold: Double = 0.022

    let axis: TerminalSplitTree.Axis
    let currentRatio: Double
    let availableSpan: CGFloat
    let onDragActiveChanged: (Bool) -> Void
    let onRatioChanged: (Double) -> Void
    let onDoubleTapReset: () -> Void

    @State private var dragBaseRatio: Double?
    @State private var activeDetentIndex: Int?

    var body: some View {
        ZStack {
            MobilePalette.surface.opacity(0.85)
            if axis == .horizontal {
                Rectangle().fill(MobilePalette.line).frame(width: 0.5)
                Capsule().fill(MobilePalette.muted).frame(width: 3.5, height: 36)
            } else {
                Rectangle().fill(MobilePalette.line).frame(height: 0.5)
                Capsule().fill(MobilePalette.muted).frame(width: 36, height: 3.5)
            }
        }
        .frame(width: axis == .horizontal ? 10 : nil, height: axis == .vertical ? 10 : nil)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 2)
                .onChanged { value in
                    if dragBaseRatio == nil {
                        dragBaseRatio = currentRatio
                        onDragActiveChanged(true)
                    }
                    let delta = axis == .horizontal ? value.translation.width : value.translation.height
                    let rawRatio = (dragBaseRatio ?? currentRatio) + Double(delta / max(1, availableSpan))
                    let (snapped, detentIndex) = applyMagneticDetents(to: rawRatio)
                    if detentIndex != activeDetentIndex {
                        activeDetentIndex = detentIndex
                        if detentIndex != nil {
                            UISelectionFeedbackGenerator().selectionChanged()
                        }
                    }
                    onRatioChanged(snapped)
                }
                .onEnded { _ in
                    dragBaseRatio = nil
                    activeDetentIndex = nil
                    onDragActiveChanged(false)
                }
        )
        .onTapGesture(count: 2) {
            dragBaseRatio = nil
            activeDetentIndex = nil
            onDragActiveChanged(false)
            onDoubleTapReset()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        .accessibilityLabel(axis == .horizontal ? "拖动调整分屏宽度，双击恢复等宽" : "拖动调整分屏高度，双击恢复等高")
    }

    private func applyMagneticDetents(to raw: Double) -> (Double, Int?) {
        for (index, detent) in Self.snapDetents.enumerated() where abs(raw - detent) <= Self.snapThreshold {
            return (detent, index)
        }
        return (raw, nil)
    }
}

/// Isolated `FleetStore` observer for iPad's Telemetry + Terminal 2-up mode.
private struct TerminalSplitHostTelemetryPane: View {
    @Environment(FleetStore.self) private var fleetStore
    let hostID: UUID

    private var host: HostSnapshot {
        fleetStore.mergedHosts.first(where: { $0.hostID == hostID })
            ?? HostSnapshot(hostID: hostID, name: "监控主机", status: .disconnected, sampledAt: nil)
    }
    private var health: HostHealth { fleetStore.hostHealth(host) }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Circle().fill(health == .offline ? MobilePalette.coral : MobilePalette.pulse).frame(width: 8, height: 8)
                    Text(host.name).font(MobileType.headline).foregroundStyle(MobilePalette.text).lineLimit(1)
                    Spacer()
                    Text("实时遥测伴侣").font(MobileType.monoMicro).foregroundStyle(MobilePalette.secondary)
                }
                HostDetailEnvironmentStrip(host: host, health: health, liveMetrics: nil)
                HostDetailHardwareSpecGrid(host: host, liveMetrics: nil, isOffline: health == .offline)
                if !host.cpuHistory.isEmpty || !host.memoryHistory.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("近 1 小时负载曲线").font(MobileType.captionStrong).foregroundStyle(MobilePalette.secondary)
                        MobileDualSparkline(cpuPoints: host.cpuHistory, memoryPoints: host.memoryHistory).frame(height: 88)
                    }
                    .padding(12).serverCard()
                }
            }
            .padding(14)
        }
        .background(MobilePalette.background)
    }
}
