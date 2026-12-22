import AppKit
import Foundation
import QuartzCore

extension SSHShellView {
    // MARK: - Subtle 120ms Visual Bell Overlay (Respects Reduce Motion & `visualBellEnabled`)

    static let visualBellDurationSeconds: TimeInterval = 0.12

    func triggerVisualBellFlash(duration: TimeInterval = visualBellDurationSeconds) {
        guard visualBellEnabled else { return }
        isVisualBellFlashing = true

        wantsLayer = true
        if let rootLayer = layer {
            let flashLayer: CALayer
            if let existing = visualBellOverlayLayer {
                flashLayer = existing
                if flashLayer.superlayer !== rootLayer {
                    rootLayer.addSublayer(flashLayer)
                }
            } else {
                let created = CALayer()
                created.zPosition = 999
                created.actions = [
                    "bounds": NSNull(),
                    "position": NSNull(),
                    "frame": NSNull(),
                    "backgroundColor": NSNull(),
                    "opacity": NSNull()
                ]
                rootLayer.addSublayer(created)
                visualBellOverlayLayer = created
                flashLayer = created
            }

            let tint = appliedPaletteIsDark
                ? NSColor(calibratedWhite: 1.0, alpha: 0.13)
                : NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.22, alpha: 0.16)
            flashLayer.frame = bounds
            flashLayer.backgroundColor = tint.cgColor
            flashLayer.removeAllAnimations()

            let reduceMotion = appearanceInput.accessibility.reduceMotion
                || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if reduceMotion {
                flashLayer.opacity = 0.55
            } else {
                flashLayer.opacity = 0
                let anim = CABasicAnimation(keyPath: "opacity")
                anim.fromValue = 1.0
                anim.toValue = 0.0
                anim.duration = max(0.05, duration)
                anim.timingFunction = CAMediaTimingFunction(name: .easeOut)
                flashLayer.add(anim, forKey: "visualBellFlash")
            }
        }

        visualBellTask?.cancel()
        let token = UUID()
        visualBellToken = token
        let clampedMs = max(50, Int((duration * 1_000).rounded()))
        visualBellTask = Task { @MainActor [weak self] in
            defer {
                if let self, self.visualBellToken == token {
                    self.visualBellTask = nil
                }
            }
            do { try await Task.sleep(for: .milliseconds(clampedMs)) } catch { return }
            guard let self, !Task.isCancelled, self.visualBellToken == token else { return }
            self.visualBellOverlayLayer?.opacity = 0
            self.isVisualBellFlashing = false
        }
    }

    func layoutVisualBellLayerIfNeeded() {
        guard let flashLayer = visualBellOverlayLayer, flashLayer.frame != bounds else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        flashLayer.frame = bounds
        CATransaction.commit()
    }
}
