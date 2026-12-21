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

extension TerminalSplitTree {
    /// Replaces `oldID` with `newID` using only public tree operations while preserving exact topology and ratios.
    mutating func replaceLeaf(_ oldID: UUID, with newID: UUID) -> Bool {
        guard oldID != newID, leaves.contains(oldID), !leaves.contains(newID) else { return false }
        if leaves.count <= 1 { self = TerminalSplitTree(leaf: newID); return true }
        if leaves.count < TerminalSplitTree.maxLeaves {
            let count = leaves.count
            split(oldID, axis: .horizontal, inserting: newID)
            guard leaves.count == count + 1, leaves.contains(newID) else { return false }
            remove(oldID)
            return leaves.count == count && focused == newID
        }
        guard let root else { return false }
        func mapped(_ id: UUID) -> UUID { id == oldID ? newID : id }
        func firstLeaf(_ n: Node) -> UUID {
            switch n { case .leaf(let id): mapped(id); case .split(_, _, let f, _, _): firstLeaf(f) }
        }
        func splitID(holding lhs: UUID, and rhs: UUID, in n: Node) -> UUID? {
            guard case let .split(id, _, first, second, _) = n else { return nil }
            if case .leaf(lhs) = first, case .leaf(rhs) = second { return id }
            return splitID(holding: lhs, and: rhs, in: first) ?? splitID(holding: lhs, and: rhs, in: second)
        }
        var rebuilt = TerminalSplitTree(leaf: firstLeaf(root))
        func expand(_ n: Node) {
            guard case let .split(_, axis, first, second, ratio) = n else { return }
            let anchor = firstLeaf(first), sibling = firstLeaf(second)
            rebuilt.split(anchor, axis: axis, inserting: sibling, before: false)
            if let r = rebuilt.root, let createdID = splitID(holding: anchor, and: sibling, in: r) {
                rebuilt.setRatio(ratio, split: createdID)
            }
            expand(first); expand(second)
        }
        expand(root); rebuilt.focus(newID); self = rebuilt
        return leaves.contains(newID) && focused == newID
    }
}

/// Regular-width terminal workspace rendering directly from `TerminalStore`'s unified layout.
struct TerminalSplitWorkspaceView: View {
    @Environment(TerminalStore.self) private var terminalStore
    var previewShowFontHUD: Bool = false
    let responderCoordinator: TerminalFirstResponderCoordinator

    var body: some View {
        VStack(spacing: 0) {
            if terminalStore.canBroadcastInput && terminalStore.isBroadcastInputEnabled { broadcastSafetyBanner }

            GeometryReader { geo in
                let resolved = terminalStore.resolvedWorkspaceLayout(for: geo.size)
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
                .onAppear { terminalStore.updateWorkspaceViewport(size: geo.size, isCompactWidth: false) }
                .onChange(of: geo.size) { _, newSize in terminalStore.updateWorkspaceViewport(size: newSize, isCompactWidth: false) }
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
                        session: session, isActive: isFocused,
                        previewShowFontHUD: previewShowFontHUD && isFocused,
                        onFocusRequested: isMultiPane ? { _ = terminalStore.focusSession(id: session.id) } : nil
                    )
                    .background(TerminalPaneResponderMountObserver(sessionID: session.id, coordinator: responderCoordinator))
                    .frame(width: pane.rect.width, height: pane.rect.height).clipped()
                    .overlay(Rectangle().strokeBorder(borderColor, lineWidth: 1.5).allowsHitTesting(false))
                    .offset(x: pane.rect.minX, y: pane.rect.minY)
                }
            }
            ForEach(layout.dividers, id: \.splitID) { divider in
                SplitDividerHandle(
                    axis: divider.axis, currentRatio: divider.ratio, availableSpan: divider.availableSpan,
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
            Image(systemName: "dot.radiowaves.left.and.right").font(.system(size: 13, weight: .bold)).foregroundStyle(MobilePalette.amber)
            Text("广播输入已开启 · 键入内容将同步发送至当前 \(terminalStore.visibleTerminalSessions.count) 个分屏终端")
                .font(MobileType.captionStrong).foregroundStyle(MobilePalette.text).lineLimit(1)
            Spacer()
            Button("关闭广播") { terminalStore.setBroadcastInputEnabled(false) }
                .font(MobileType.captionStrong).foregroundStyle(MobilePalette.amber)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .background(MobilePalette.amber.opacity(0.14))
        .overlay(alignment: .bottom) { Rectangle().fill(MobilePalette.amber.opacity(0.35)).frame(height: 0.5) }
    }

    private var emptyTelemetryFallback: some View {
        VStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg").font(.system(size: 26)).foregroundStyle(MobilePalette.secondary)
            Text("自定义会话暂无主机监控卡片").font(MobileType.footnoteMedium).foregroundStyle(MobilePalette.secondary)
            Button("切换为双终端分屏") { terminalStore.setWorkspaceMode(.sideBySideTerminals) }
                .font(MobileType.footnoteStrong).foregroundStyle(MobilePalette.accentText)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(MobilePalette.background)
    }
}

private struct SplitDividerHandle: View {
    let axis: TerminalSplitTree.Axis
    let currentRatio: Double
    let availableSpan: CGFloat
    let onRatioChanged: (Double) -> Void
    let onDoubleTapReset: () -> Void
    @State private var dragBaseRatio: Double?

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
                        UISelectionFeedbackGenerator().selectionChanged()
                    }
                    let delta = axis == .horizontal ? value.translation.width : value.translation.height
                    onRatioChanged((dragBaseRatio ?? currentRatio) + Double(delta / max(1, availableSpan)))
                }
                .onEnded { _ in dragBaseRatio = nil }
        )
        .onTapGesture(count: 2) {
            dragBaseRatio = nil; onDoubleTapReset()
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        }
        .accessibilityLabel(axis == .horizontal ? "拖动调整分屏宽度（双击恢复等宽）" : "拖动调整分屏高度（双击恢复等高）")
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
