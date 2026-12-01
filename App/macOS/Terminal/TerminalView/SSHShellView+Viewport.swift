import AppKit
import Foundation
import SwiftTerm

extension SSHShellView {
    // MARK: - Viewport, Find & Scroller Core

    func returnToLatest() {
        scrollAccumulator.reset()
        pendingSyncNewOutput = false
        scrollToBottom()
        notifyViewport()
    }

    func findInOutput() {
        window?.makeFirstResponder(self)
        let item = NSMenuItem()
        item.tag = Int(NSTextFinder.Action.showFindInterface.rawValue)
        performTextFinderAction(item)
    }

    func findMatch(next: Bool) {
        let item = NSMenuItem()
        item.tag = Int((next ? NSTextFinder.Action.nextMatch : NSTextFinder.Action.previousMatch).rawValue)
        performTextFinderAction(item)
    }

    func configureScrollIndicator() {
        scrollerStyle = .overlay
        for indicator in subviews.compactMap({ $0 as? NSScroller }) {
            indicator.knobStyle = .light
            indicator.alphaValue = 0
            indicator.setAccessibilityLabel("终端输出历史")
        }
    }

    func showScrollIndicator() {
        fadeToken = UUID()
        fadeTask?.cancel()
        fadeTask = nil
        for indicator in subviews.compactMap({ $0 as? NSScroller }) { indicator.alphaValue = 0.65 }
    }

    func fadeScrollIndicator() {
        fadeTask?.cancel()
        let token = UUID()
        fadeToken = token
        fadeTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.fadeToken == token {
                    self.fadeTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(850)) } catch { return }
            guard let self, !Task.isCancelled, self.fadeToken == token else { return }
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.18
                for indicator in self.subviews.compactMap({ $0 as? NSScroller }) {
                    indicator.animator().alphaValue = 0
                }
            }
        }
    }

    func notifyViewport(newOutput: Bool = false) {
        pendingNewOutput = pendingNewOutput || newOutput
        guard !viewportPending else { return }
        viewportPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.viewportPending = false
            let pending = self.pendingNewOutput; self.pendingNewOutput = false
            let currentDist = self.scrollbackDistance
            self.lastNotifiedScrollback = currentDist
            self.viewportChanged?(currentDist, currentDist > 0 && pending)
        }
    }
}
