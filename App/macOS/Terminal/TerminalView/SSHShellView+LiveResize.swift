import AppKit
import Foundation
import QuartzCore
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    struct ShellLayoutInputKey: Equatable {
        let widthBits: UInt64
        let heightBits: UInt64
        let scaleBits: UInt64
        let fontFamily: String
        let effectiveFontSizeBits: UInt64
        let lineHeightMultiplierBits: UInt64
        let ligaturesEnabled: Bool
        let contentInsets: TerminalEdgeInsets
        let subrowOffsetBits: UInt64
        let fontRegistryGeneration: UInt64
    }

    // MARK: - Continuous Live Resize & Monotonic Layout Publication (P2-00 §5.2.1, §13.4; Motion §4)

    static let liveResizeHUDAutoHideDelay: DispatchTimeInterval = .milliseconds(450)

    var isInInteractiveLiveResize: Bool {
        inLiveResize || isInteractiveDividerResizing || (window?.inLiveResize == true)
    }

    func notifyInteractiveResizeStateChanged() {
        let active = isInInteractiveLiveResize
        surfaceHost?.updateInteraction(.interactiveGesture(active))
        interactiveResizeStateChanged?(active)
    }

    /// Recomputes the authoritative `TerminalLayoutSnapshot` from current view bounds, backing scale,
    /// and font description, publishes it to `surfaceHost`, and commits the matching
    /// `TerminalEngineConfiguration` to `driver` immediately (Core coalesces superseded configs on
    /// `parserQueue` without deferring until drag release).
    func recomputeLayoutAndCommitIfNeeded(force: Bool = false) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale = Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
        var effectiveInsets = baseContentInsets
        let reservedTop = surfaceHost?.reservedTopInsetPoints ?? 0
        if reservedTop.isFinite && reservedTop > effectiveInsets.top {
            effectiveInsets.top = reservedTop
        }
        let fontRegistryGen = SSHTerminalAppearance.fontRegistryGeneration
        let inputKey = ShellLayoutInputKey(
            widthBits: Double(bounds.width).bitPattern,
            heightBits: Double(bounds.height).bitPattern,
            scaleBits: scale.bitPattern,
            fontFamily: appearanceInput.fontFamily,
            effectiveFontSizeBits: appearanceInput.effectiveFontSize.bitPattern,
            lineHeightMultiplierBits: appearanceInput.lineHeightMultiplier.bitPattern,
            ligaturesEnabled: appearanceInput.ligaturesEnabled,
            contentInsets: effectiveInsets,
            subrowOffsetBits: subrowOffset.bitPattern,
            fontRegistryGeneration: fontRegistryGen
        )
        if !force, lastComputedLayoutKey == inputKey {
            return
        }
        let font = SSHTerminalAppearance.presentationBuilder.fontDescription(for: appearanceInput)
        let nextRevision = layoutRevision &+ 1
        let candidate = SSHTerminalAppearance.layoutMetrics.layoutSnapshot(
            revision: nextRevision,
            boundsSize: bounds.size,
            backingScale: scale,
            font: font,
            contentInsets: effectiveInsets,
            subrowOffset: subrowOffset
        )
        lastComputedLayoutKey = inputKey

        let geometryChanged = candidate.drawableSize != currentLayout.drawableSize
            || abs(candidate.scale - currentLayout.scale) > 1e-4
            || candidate.cellMetrics != currentLayout.cellMetrics
            || candidate.columns != currentLayout.columns
            || candidate.rows != currentLayout.rows
            || candidate.contentInsets != currentLayout.contentInsets
        let fontChanged = (font != lastAppliedFontDescription)
            || (lastAppliedFontRegistryGeneration != fontRegistryGen)
        guard force || geometryChanged || fontChanged else { return }

        let gridChanged = candidate.columns != currentLayout.columns || candidate.rows != currentLayout.rows
        layoutRevision = nextRevision
        currentLayout = candidate
        lastAppliedFontDescription = font
        lastAppliedFontRegistryGeneration = fontRegistryGen
        if let window {
            lastAppliedBackingScaleFactor = window.backingScaleFactor
        }

        let layoutPresentation = TerminalLayoutPresentation(
            layoutRevision: layoutRevision,
            layout: candidate,
            font: font,
            ligaturesEnabled: appearanceInput.ligaturesEnabled,
            customProceduralGlyphsEnabled: true,
            antiAliasCustomBlockGlyphs: false
        )
        surfaceHost?.applyLayout(layoutPresentation)
        if force || geometryChanged {
            commitCurrentEngineConfiguration()
        }

        if isInInteractiveLiveResize && (gridChanged || force) {
            showLiveResizeHUD(cols: candidate.columns, rows: candidate.rows)
        }
        if gridChanged {
            notifyViewport()
        }
    }

    func commitCurrentEngineConfiguration() {
        guard let driver else { return }
        engineConfigRevision &+= 1
        let config = SSHTerminalAppearance.presentationBuilder.engineConfiguration(
            revision: engineConfigRevision,
            layout: currentLayout,
            input: appearanceInput
        )
        Task { @MainActor in
            _ = await driver.applyConfiguration(config)
        }
    }

    func cancelPendingResizeWork() {
        resizeWorkItems.cancelAll()
        if let pill = liveResizeHUDView {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            pill.isHidden = true
            pill.alphaValue = 0
            CATransaction.commit()
        }
    }

    func showLiveResizeHUD(cols: Int, rows: Int) {
        let (container, label) = ensureLiveResizeHUDView()
        let text = "\(cols) × \(rows)"
        if label.stringValue != text {
            label.stringValue = text
        }
        let paletteIsDark = appliedPaletteIsDark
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
        scheduleLiveResizeHUDAutoHide()
    }

    func scheduleLiveResizeHUDAutoHide() {
        resizeWorkItems.hudAutoHide?.cancel()
        resizeWorkItems.hudAutoHide = nil
        guard isLiveResizeHUDVisible else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.resizeWorkItems.hudAutoHide = nil
                guard let pill = self.liveResizeHUDView else { return }
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                pill.isHidden = true
                pill.alphaValue = 0
                CATransaction.commit()
            }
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
