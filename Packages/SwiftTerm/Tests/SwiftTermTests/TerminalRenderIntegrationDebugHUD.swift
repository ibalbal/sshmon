import Foundation
import CoreGraphics
import os
#if os(macOS)
import AppKit
#endif
@testable import SwiftTerm

// MARK: - Debug-Only Performance HUD & Standalone Visible Overlay (§5.2.1 & UX #12)

#if DEBUG
/// Host-side diagnostic HUD strictly gated to Debug builds (default OFF, <= 4 Hz).
/// Reads `TerminalRenderDiagnostics.report()` only; NEVER triggers terminal invalidation,
/// NEVER extends active refresh, and NEVER logs terminal text, input, or image bytes.
final class StandaloneDebugPerformanceHUD {
    var isEnabled: Bool = false
    let minRefreshInterval: Duration = .milliseconds(250)
    private var lastSampleTime: ContinuousClock.Instant?
    private(set) var refreshCount: Int = 0
    private(set) var lastFormattedText: String = ""

    private static func fmtMs(_ ns: UInt64) -> String {
        String(format: "%.3f", Double(ns) / 1_000_000.0)
    }

    private static func fmtTiming(_ label: String, _ t: TerminalTimingStats) -> String {
        "\(label) P50=\(fmtMs(t.p50Nanoseconds)) P95=\(fmtMs(t.p95Nanoseconds)) P99=\(fmtMs(t.p99Nanoseconds)) Max=\(fmtMs(t.maxNanoseconds))ms (n=\(t.sampleCount) over=\(t.overBudgetCount))"
    }

    @discardableResult
    func refreshIfDue(
        paneLabel: String,
        diagnostics: TerminalRenderDiagnostics,
        mode: TerminalRenderDiagnosticsMode? = nil,
        at now: ContinuousClock.Instant
    ) -> Bool {
        guard isEnabled else { return false }
        if let last = lastSampleTime, last.duration(to: now) < minRefreshInterval {
            return false
        }
        lastSampleTime = now
        refreshCount += 1
        let report = diagnostics.report(for: mode)
        let s = report.snapshot
        let cadenceHzStr = String(format: "%.1f", report.measuredDisplayCadenceHz)
        let hitRatePct = String(format: "%.1f%%", diagnostics.rowCacheHitRate * 100.0)
        lastFormattedText = [
            "AirTTY Render Diagnostics [\(paneLabel)] mode=\(report.mode.label)",
            "Cadence: target=\(report.displayMaxRefreshRateHz)Hz measured=\(cadenceHzStr)Hz | " + Self.fmtTiming("Interval", report.displayCadenceStats),
            "Frames: presented=\(s.presentedFrames) effective=\(s.effectivePresentedFrames) nonScreen=\(s.nonScreenCompletedFrames) dropped=\(s.droppedFrames) failed=\(s.failedSubmissions) retry=\(s.retryCount) stalls>50ms=\(report.stallsOver50msCount)",
            Self.fmtTiming("LockWait", s.lockWaitStats),
            Self.fmtTiming("LockHold", s.lockHoldStats),
            Self.fmtTiming("Shape   ", s.shapeStats) + " hitRate=\(hitRatePct)",
            Self.fmtTiming("Encode  ", s.encodeStats),
            Self.fmtTiming("GPUComp ", s.gpuCompleteStats),
            Self.fmtTiming("DLWait  ", s.displayLinkWaitStats) + " prePrep=\(s.prePreparedFrames)",
            Self.fmtTiming("Interact", s.presentLatencyStats),
            "Cache: atlas=\(s.glyphAtlasBytes)B images=\(s.imageTextureBytes)B | InFlight=\(s.inFlightFrames)/\(s.maxInFlightFrames) | Wake=\(s.displayLinkWakeups) Pause=\(s.idlePauses) Blink=\(s.blinkWakeups) HiddenSup=\(s.suppressedHiddenWakeups)",
            "Gen: S=\(s.surfaceGeneration) D=\(s.deviceGeneration) B=\(s.bindingGeneration) Scene=\(s.lastPresentedSceneRevision)"
        ].joined(separator: "\n")
        return true
    }
}

#if os(macOS)
/// Real visible AppKit Debug HUD overlay mounted in `StandaloneMacMetalHost`.
/// Hidden & inactive by default; refreshes at <= 4 Hz using an independent timer without ever
/// invalidating the terminal surface or extending active display-link refresh windows.
@MainActor
final class StandaloneDebugHUDOverlayView: NSView {
    let hud = StandaloneDebugPerformanceHUD()
    private let textField: NSTextField
    private var refreshTimer: DispatchSourceTimer?

    override init(frame frameRect: NSRect) {
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = NSFont.monospacedSystemFont(ofSize: 9.5, weight: .medium)
        label.textColor = NSColor(calibratedRed: 0.90, green: 0.97, blue: 0.92, alpha: 1.0)
        label.backgroundColor = .clear
        label.isBezeled = false
        label.drawsBackground = false
        label.isEditable = false
        label.isSelectable = false
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        self.textField = label

        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor(calibratedRed: 0.05, green: 0.07, blue: 0.10, alpha: 0.88).cgColor
        layer?.cornerRadius = 8
        layer?.borderWidth = 1
        layer?.borderColor = NSColor(calibratedRed: 0.25, green: 0.82, blue: 0.55, alpha: 0.75).cgColor
        isHidden = true

        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var displayedText: String { textField.stringValue }

    func setEnabled(
        _ enabled: Bool,
        paneLabel: String,
        diagnostics: TerminalRenderDiagnostics,
        mode: TerminalRenderDiagnosticsMode? = nil
    ) {
        hud.isEnabled = enabled
        isHidden = !enabled
        refreshTimer?.cancel()
        refreshTimer = nil
        guard enabled else { return }

        if hud.refreshIfDue(paneLabel: paneLabel, diagnostics: diagnostics, mode: mode, at: .now) {
            textField.stringValue = hud.lastFormattedText
            needsLayout = true
            layoutSubtreeIfNeeded()
        }

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.hud.isEnabled else { return }
                if self.hud.refreshIfDue(paneLabel: paneLabel, diagnostics: diagnostics, mode: mode, at: .now) {
                    self.textField.stringValue = self.hud.lastFormattedText
                }
            }
        }
        refreshTimer = timer
        timer.resume()
    }

    func forceSampleIfDue(
        paneLabel: String,
        diagnostics: TerminalRenderDiagnostics,
        mode: TerminalRenderDiagnosticsMode? = nil,
        at now: ContinuousClock.Instant = .now
    ) -> Bool {
        let didRefresh = hud.refreshIfDue(paneLabel: paneLabel, diagnostics: diagnostics, mode: mode, at: now)
        if didRefresh {
            textField.stringValue = hud.lastFormattedText
            layoutSubtreeIfNeeded()
        }
        return didRefresh
    }

    func stop() {
        hud.isEnabled = false
        isHidden = true
        refreshTimer?.cancel()
        refreshTimer = nil
    }

    /// Captures a full-window PNG combining the real Metal terminal output with the live AppKit
    /// `StandaloneDebugHUDOverlayView` rendered at the window's exact backing scale (TCC-free).
    func captureFullWindowPNG(
        metalCapture: TerminalOffscreenCaptureResult,
        in hostView: NSView,
        scale: CGFloat,
        to url: URL
    ) throws {
        hostView.layoutSubtreeIfNeeded()
        layoutSubtreeIfNeeded()
        let widthPx = metalCapture.width
        let heightPx = metalCapture.height
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: nil, width: widthPx, height: heightPx, bitsPerComponent: 8, bytesPerRow: widthPx * 4,
            space: colorSpace, bitmapInfo: bitmapInfo
        ) else {
            throw MetalError.pipelineCreationFailed("Failed to create CGContext for Debug HUD window screenshot")
        }

        // 1. Draw the exact real Metal rendered terminal frame covering the window content rect.
        let metalCG = try RenderTestImageIO.makeCGImage(from: metalCapture)
        ctx.draw(metalCG, in: CGRect(x: 0, y: 0, width: widthPx, height: heightPx))

        // 2. Render the live visible AppKit Debug HUD overlay view directly into the matching pixel rect.
        if !isHidden, let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            if let hudCG = rep.cgImage {
                let hudFrameInHost = convert(bounds, to: hostView)
                let pixelRect = CGRect(
                    x: hudFrameInHost.origin.x * scale,
                    y: hudFrameInHost.origin.y * scale,
                    width: hudFrameInHost.size.width * scale,
                    height: hudFrameInHost.size.height * scale
                )
                ctx.draw(hudCG, in: pixelRect)
            }
        }

        guard let finalImage = ctx.makeImage() else {
            throw MetalError.pipelineCreationFailed("Failed to finalize composite Debug HUD CGImage")
        }
        try RenderTestImageIO.writeCGImageAsPNG(finalImage, to: url)
    }
}
#endif
#endif
