import Foundation
import SwiftUI
import SSHMonCore

struct TerminalSplitTreeView: View {
    let node: TerminalSplitTree.Node
    let splitContainer: TerminalSplitContainer
    let isDark: Bool
    let primaryText: Color
    let secondary: Color
    let mint: Color
    let pillBackground: Color
    let lineSeparator: Color
    let reduceMotion: Bool
    let connectPane: (SSHTerminalSession) -> Void

    @State private var dragStartRatio: Double?

    private func beginInteractiveSplitResize(initialRatio: Double) {
        dragStartRatio = initialRatio
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = true
        }
    }

    private func endInteractiveSplitResize() {
        dragStartRatio = nil
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = false
            pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            pane.refreshDimensions()
        }
    }

    private func resetSplitRatio(splitID: UUID) {
        dragStartRatio = nil
        for pane in splitContainer.panes {
            pane.terminal.isInteractiveDividerResizing = false
        }
        splitContainer.resetRatio(splitID: splitID)
        for pane in splitContainer.panes {
            pane.terminal.recomputeLayoutAndCommitIfNeeded(force: true)
            pane.refreshDimensions()
        }
    }

    var body: some View {
        switch node {
        case .leaf(let sessionID):
            if let paneSession = splitContainer.session(for: sessionID) {
                leafView(for: paneSession)
            }

        case .split(let splitID, let axis, let first, let second, let ratio):
            GeometryReader { geo in
                let availableSpan = max(0, (axis == .horizontal ? geo.size.width : geo.size.height) - 1)
                let dragSpan = max(1, availableSpan)
                let firstSpan = max(0, floor(availableSpan * CGFloat(ratio)))
                let secondSpan = max(0, availableSpan - firstSpan)

                if axis == .horizontal {
                    HStack(spacing: 0) {
                        TerminalSplitTreeView(
                            node: first,
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connectPane: connectPane
                        )
                        .frame(width: firstSpan, height: geo.size.height)

                        TerminalSplitDividerView(
                            axis: .horizontal,
                            mint: mint,
                            lineSeparator: lineSeparator,
                            onDragStart: { beginInteractiveSplitResize(initialRatio: ratio) },
                            onDragDelta: { delta in
                                let base = dragStartRatio ?? ratio
                                var tx = Transaction(); tx.disablesAnimations = true
                                withTransaction(tx) {
                                    splitContainer.updateRatio(splitID: splitID, ratio: base + Double(delta / dragSpan))
                                }
                            },
                            onDragEnd: endInteractiveSplitResize,
                            onDoubleClickReset: { resetSplitRatio(splitID: splitID) }
                        )
                        .zIndex(4)

                        TerminalSplitTreeView(
                            node: second,
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connectPane: connectPane
                        )
                        .frame(width: secondSpan, height: geo.size.height)
                    }
                } else {
                    VStack(spacing: 0) {
                        TerminalSplitTreeView(
                            node: first,
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connectPane: connectPane
                        )
                        .frame(width: geo.size.width, height: firstSpan)

                        TerminalSplitDividerView(
                            axis: .vertical,
                            mint: mint,
                            lineSeparator: lineSeparator,
                            onDragStart: { beginInteractiveSplitResize(initialRatio: ratio) },
                            onDragDelta: { delta in
                                let base = dragStartRatio ?? ratio
                                var tx = Transaction(); tx.disablesAnimations = true
                                withTransaction(tx) {
                                    splitContainer.updateRatio(splitID: splitID, ratio: base + Double(delta / dragSpan))
                                }
                            },
                            onDragEnd: endInteractiveSplitResize,
                            onDoubleClickReset: { resetSplitRatio(splitID: splitID) }
                        )
                        .zIndex(4)

                        TerminalSplitTreeView(
                            node: second,
                            splitContainer: splitContainer,
                            isDark: isDark,
                            primaryText: primaryText,
                            secondary: secondary,
                            mint: mint,
                            pillBackground: pillBackground,
                            lineSeparator: lineSeparator,
                            reduceMotion: reduceMotion,
                            connectPane: connectPane
                        )
                        .frame(width: geo.size.width, height: secondSpan)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func leafView(for paneSession: SSHTerminalSession) -> some View {
        let isFocused = (splitContainer.focusedSessionID == paneSession.id)
        let isBroadcast = splitContainer.isBroadcastInputEnabled
        let accentColor = isBroadcast ? TerminalActivityPalette.broadcastAmber : mint

        VStack(spacing: 0) {
            if splitContainer.hasCrossServerPanes {
                HStack(spacing: 5) {
                    Circle()
                        .fill(paneSession.tabActivityState.accentTint(mint: mint))
                        .frame(width: 5.5, height: 5.5)
                    Text(cleanLabel(paneSession.server.displayName))
                        .font(.system(size: 10.5, weight: isFocused ? .semibold : .medium))
                        .foregroundStyle(isFocused ? primaryText : secondary)
                        .lineLimit(1)
                    if !paneSession.compactDirectoryLabel.isEmpty {
                        Text("· \(paneSession.compactDirectoryLabel)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(secondary.opacity(0.8))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if isBroadcast {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(TerminalActivityPalette.broadcastAmber)
                    }
                }
                .padding(.horizontal, 10)
                .frame(height: 21)
                .background(isDark ? Color.white.opacity(0.035) : Color.black.opacity(0.03))
                .overlay(alignment: .bottom) { lineSeparator.frame(height: 0.5) }
                .contentShape(Rectangle())
                .onTapGesture { splitContainer.focus(paneSession.id) }
            }

            TerminalSessionStatusBanner(
                session: paneSession,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )

            TerminalInlineActionPromptsSlot(
                session: paneSession,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )

            TerminalStickyCommandBannerSlot(
                session: paneSession,
                isDark: isDark,
                primaryText: primaryText,
                secondary: secondary,
                mint: mint,
                lineSeparator: lineSeparator
            )

            ZStack(alignment: .bottomTrailing) {
                if paneSession.canvasState.hasStarted {
                    TerminalEmulatorSurface(sessionID: paneSession.id, view: paneSession.terminal)
                        .equatable()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "terminal")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(secondary)
                        Text("连接到 " + cleanLabel(paneSession.server.displayName))
                            .font(.system(size: 12, weight: .medium))
                        Button(paneSession.isDemo ? "预览分屏" : (paneSession.isPeerDirect ? "启动终端" : "连接 SSH")) {
                            connectPane(paneSession)
                        }
                        .buttonStyle(.bordered)
                        .tint(mint)
                        .controlSize(.small)
                        .disabled(!paneSession.isDemo && !paneSession.canStartConnection)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .onTapGesture { splitContainer.focus(paneSession.id) }
                }

                TerminalFloatingOverlayPills(
                    session: paneSession,
                    isDark: isDark,
                    primaryText: primaryText,
                    mint: mint,
                    pillBackground: pillBackground,
                    lineSeparator: lineSeparator,
                    reduceMotion: reduceMotion,
                    focusPane: { splitContainer.focus(paneSession.id) }
                )
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .top) {
            Rectangle()
                .fill((isFocused || isBroadcast) ? accentColor.opacity(isDark ? 0.78 : 0.86) : Color.clear)
                .frame(height: isBroadcast ? 2.0 : 1.5)
                .allowsHitTesting(false)
        }
        .overlay {
            Rectangle()
                .strokeBorder(
                    isBroadcast
                        ? TerminalActivityPalette.broadcastAmber.opacity(isDark ? 0.55 : 0.65)
                        : (isFocused ? mint.opacity(isDark ? 0.24 : 0.30) : Color.clear),
                    lineWidth: isBroadcast ? 1.25 : 0.75
                )
                .allowsHitTesting(false)
        }
        .clipped()
    }
}
