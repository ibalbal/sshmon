#if os(iOS) || os(visionOS)
import UIKit

// MARK: - TerminalDelegate & DECSET 2026 / OSC 777 Callbacks

extension MobileTerminalView {
    public func send(source: Terminal, data: ArraySlice<UInt8>) {
        mobileDelegate?.mobileTerminalSend(source: self, data: Data(data))
    }
    public func synchronizedOutputChanged(source: Terminal, active: Bool) {
        if !active {
            let commitBlock = { [weak self] in
                guard let self else { return }
                self.pendingSynchronizedFrameCommit = false
                self.notifyScrollState()
                self.mobileDelegate?.mobileTerminalViewportDidUpdate(source: self)
                self.setNeedsDisplay()
            }
            if Thread.isMainThread { commitBlock() } else { DispatchQueue.main.async(execute: commitBlock) }
        } else {
            TerminalViewDeadline.arm(source)
            pendingSynchronizedFrameCommit = true
        }
    }
    public func showCursor(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.terminal.isSynchronizedOutputActive else { return }
            self.setNeedsDisplay()
        }
    }

    public func hideCursor(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.terminal.isSynchronizedOutputActive else { return }
            self.setNeedsDisplay()
        }
    }

    public func setTerminalTitle(source: Terminal, title: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mobileDelegate?.mobileTerminalSetTitle(source: self, title: title)
        }
    }

    public func bell(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
            self.mobileDelegate?.mobileTerminalBell(source: self)
        }
    }

    /// Forwards `OSC 777;notify;<title>;<body>` notifications cleanly when invoked by `Terminal`.
    public func notify(source: Terminal, title: String, body: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mobileDelegate?.mobileTerminalNotification(source: self, title: title, body: body)
        }
    }

    public func scrolled(source: Terminal, yDisp: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.terminal.isSynchronizedOutputActive else { return }
            self.layoutSelectionHandles()
            self.notifyScrollState()
            self.setNeedsDisplay()
        }
    }

    public func bufferActivated(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.subRowPixelOffset = 0
            self.rowShaper.invalidateAll()
            self.clearSelection()
            if !self.terminal.isSynchronizedOutputActive {
                self.setNeedsDisplay()
            }
        }
    }

    public func colorChanged(source: Terminal, idx: Int?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.colorPalette.invalidate()
            self.setNeedsDisplay()
        }
    }
}
#endif
