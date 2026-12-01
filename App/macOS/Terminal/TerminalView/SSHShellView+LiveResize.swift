import AppKit
import Foundation
import QuartzCore
import SwiftTerm

extension SSHShellView {
    var isPtyRunningForWinSize: Bool {
        process.running || (inProcessCallbacks?.isRunning() == true) || simulateRunningProcessForWinSizeTesting
    }

    func applyPtyWindowSizeNow() {
        resizeWorkItems.pendingWinSize?.cancel()
        resizeWorkItems.pendingWinSize = nil
        guard isPtyRunningForWinSize else { return }
        lastWinSizeSentNs = DispatchTime.now().uptimeNanoseconds
        var size = getWindowSize()
        let cols = max(1, Int(size.ws_col))
        let rows = max(1, Int(size.ws_row))
        if let cb = inProcessCallbacks, cb.isRunning() {
            cb.resize(cols, rows)
        } else if process.running {
            _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        }
        lastSyncedPtyDimensions = (cols: cols, rows: rows)
        winSizeApplyCountForTesting &+= 1
        onPtyWindowSizeAppliedForTesting?(size)
    }

    /// Reconciles remote PTY dimensions against the current SwiftTerm grid when the session
    /// connects, migrates links, re-attaches to a window, or exits a geometry transition.
    func syncPtyWindowSizeIfNeeded(force: Bool = false) {
        guard isPtyRunningForWinSize else { return }
        let term = getTerminal()
        let cols = max(1, term.cols)
        let rows = max(1, term.rows)
        if !force, let last = lastSyncedPtyDimensions, last.cols == cols, last.rows == rows {
            return
        }
        applyPtyWindowSizeNow()
    }

    func resetSyncedPtyDimensions() {
        lastSyncedPtyDimensions = nil
    }

    func flushPendingWindowSizeIfNeeded() {
        guard resizeWorkItems.pendingWinSize != nil else { return }
        applyPtyWindowSizeNow()
    }

    func cancelPendingResizeWork() {
        let wasHUDVisible = isLiveResizeHUDVisible
        resizeWorkItems.cancelAll()
        if let pill = liveResizeHUDView {
            pill.isHidden = true
            pill.alphaValue = 0
        }
        if wasHUDVisible {
            onLiveResizeDimensionsChanged?(nil)
        }
    }

    var isInInteractiveLiveResize: Bool {
        #if canImport(MetalKit)
        return isInteractiveLiveResizeActive
        #else
        return inLiveResize || isInteractiveDividerResizing || (window?.inLiveResize == true)
        #endif
    }

    func handleTerminalSizeChanged(newCols: Int, newRows: Int) {
        processDelegate?.sizeChanged(source: self, newCols: newCols, newRows: newRows)
        if scrollbackDistance != lastNotifiedScrollback {
            notifyViewport()
        }
        let interactiveResize = isInInteractiveLiveResize
        if interactiveResize {
            showLiveResizeHUD(cols: newCols, rows: newRows)
        }
        guard isPtyRunningForWinSize else { return }

        if interactiveResize {
            // Trailing quiet-period debounce (iTerm2 pattern): while the user actively drags the
            // window border or column/split divider, local SwiftTerm reflows at 60/120fps on every
            // frame while PTY SIGWINCH is deferred until motion pauses (or drag ends via flush),
            // preventing delayed remote zsh/prompt/CLI cursor-up + ESC[J redraws from fighting local reflow.
            resizeWorkItems.pendingWinSize?.cancel()
            let debounceNs = isAlternateScreen
                ? Self.liveResizeAlternateWinSizeDebounceNs
                : Self.liveResizeNormalWinSizeDebounceNs
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeWorkItems.pendingWinSize = nil
                self.applyPtyWindowSizeNow()
            }
            resizeWorkItems.pendingWinSize = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .nanoseconds(Int(debounceNs)),
                execute: item
            )
            return
        }

        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= lastWinSizeSentNs ? (nowNs - lastWinSizeSentNs) : Self.winSizeCoalesceIntervalNs
        if elapsedNs >= Self.winSizeCoalesceIntervalNs && resizeWorkItems.pendingWinSize == nil {
            applyPtyWindowSizeNow()
            return
        }
        if resizeWorkItems.pendingWinSize == nil {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.resizeWorkItems.pendingWinSize = nil
                self.applyPtyWindowSizeNow()
            }
            resizeWorkItems.pendingWinSize = item
            DispatchQueue.main.asyncAfter(
                deadline: .now() + .nanoseconds(Int(Self.winSizeCoalesceIntervalNs)),
                execute: item
            )
        }
    }

    func showLiveResizeHUD(cols: Int, rows: Int) {
        let (container, label) = ensureLiveResizeHUDView()
        let text = "\(cols) × \(rows)"
        if label.stringValue != text {
            label.stringValue = text
        }
        let paletteIsDark = appliedColorKey?.paletteIsDark ?? true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if paletteIsDark {
            container.layer?.backgroundColor = NSColor(srgbRed: 0.14, green: 0.17, blue: 0.21, alpha: 0.90).cgColor
            container.layer?.borderColor = NSColor(white: 1.0, alpha: 0.16).cgColor
            label.textColor = NSColor(white: 0.96, alpha: 1.0)
        } else {
            container.layer?.backgroundColor = NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 0.92).cgColor
            container.layer?.borderColor = NSColor(white: 0.0, alpha: 0.14).cgColor
            label.textColor = NSColor(srgbRed: 0.12, green: 0.15, blue: 0.18, alpha: 1.0)
        }
        container.isHidden = false
        container.alphaValue = 1
        CATransaction.commit()
        layoutLiveResizeHUDIfNeeded()
        onLiveResizeDimensionsChanged?((cols: cols, rows: rows))
        scheduleLiveResizeHUDAutoHide()
    }

    func scheduleLiveResizeHUDAutoHide() {
        resizeWorkItems.hudAutoHide?.cancel()
        resizeWorkItems.hudAutoHide = nil
        guard isLiveResizeHUDVisible else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.resizeWorkItems.hudAutoHide = nil
            guard let pill = self.liveResizeHUDView else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pill.isHidden = true
            pill.alphaValue = 0
            CATransaction.commit()
            self.onLiveResizeDimensionsChanged?(nil)
        }
        resizeWorkItems.hudAutoHide = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.liveResizeHUDAutoHideDelay, execute: item)
    }

    private func ensureLiveResizeHUDView() -> (container: NSView, label: NSTextField) {
        if let container = liveResizeHUDView, let label = liveResizeHUDLabel {
            return (container, label)
        }
        let container = LiveResizeOverlayPillView(frame: .zero)
        container.wantsLayer = true
        container.layer?.cornerRadius = 11
        container.layer?.cornerCurve = .continuous
        container.layer?.masksToBounds = true
        container.layer?.borderWidth = 0.75
        container.layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "frame": NSNull(),
            "hidden": NSNull(),
            "opacity": NSNull(),
            "backgroundColor": NSNull()
        ]

        let label = NSTextField(labelWithString: "")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        label.alignment = .center
        label.lineBreakMode = .byClipping
        label.drawsBackground = false
        label.isBordered = false
        label.isEditable = false
        label.isSelectable = false
        container.addSubview(label)
        container.isHidden = true
        addSubview(container)

        liveResizeHUDView = container
        liveResizeHUDLabel = label
        return (container, label)
    }

    func layoutLiveResizeHUDIfNeeded() {
        guard let container = liveResizeHUDView, !container.isHidden, let label = liveResizeHUDLabel else { return }
        label.sizeToFit()
        let labelSize = label.frame.size
        let padX: CGFloat = 10
        let padY: CGFloat = 4
        let pillWidth = ceil(labelSize.width + padX * 2)
        let pillHeight = max(22, ceil(labelSize.height + padY * 2))
        let marginX: CGFloat = 12
        let marginY: CGFloat = 10
        let originX = max(marginX, bounds.width - pillWidth - marginX)
        let originY = isFlipped
            ? marginY
            : max(marginY, bounds.height - pillHeight - marginY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        container.frame = NSRect(x: originX, y: originY, width: pillWidth, height: pillHeight)
        label.frame = NSRect(
            x: floor((pillWidth - labelSize.width) * 0.5),
            y: floor((pillHeight - labelSize.height) * 0.5),
            width: ceil(labelSize.width),
            height: ceil(labelSize.height)
        )
        CATransaction.commit()
    }
}
