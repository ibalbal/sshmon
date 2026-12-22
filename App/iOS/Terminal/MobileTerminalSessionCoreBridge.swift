import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

/// Single `@MainActor` bridge between `MobileTerminalHostView` (06C-A) and
/// `TerminalSessionCore` (`SSHMonCore`), owning per-group Metal presentation revisions,
/// surface policy synchronization, monotonic `TerminalEngineConfiguration` submission,
/// pinch/scroll/subrow coordination, IME presentation, and custom snippet routing.
@MainActor
final class MobileTerminalSessionCoreBridge: MobileTerminalHostEventReceiver {
    private struct LayoutKey: Equatable {
        let font: TerminalFontDescription; let drawableSize: TerminalPixelSize
        let scale: Double; let contentInsets: TerminalEdgeInsets
        let columns: Int; let rows: Int; let cellMetrics: TerminalCellMetrics; let ligaturesEnabled: Bool
    }

    private struct AppearanceKey: Equatable {
        let themeID: String; let isDark: Bool; let accessibility: TerminalAccessibilityPreferences
    }

    private struct EngineConfigKey: Equatable {
        let drawableSize: TerminalPixelSize; let scale: Double; let contentInsets: TerminalEdgeInsets
        let columns: Int; let rows: Int; let cellMetrics: TerminalCellMetrics
        let palette: TerminalEnginePalette; let scrollbackLines: Int
        let cursorStyle: TerminalCursorStyle; let osc52Policy: TerminalOSC52Policy
    }

    private struct PinchSession {
        let startEffectiveFontSize: CGFloat; let startTemporaryOffset: CGFloat
    }

    weak var owner: MobileTerminalSessionController?

    private var layoutRevision: UInt64 = 0
    private var appearanceRevision: UInt64 = 0
    private var interactionRevision: UInt64 = 0
    private var transformRevision: UInt64 = 0
    private var configRevision: UInt64 = 0
    private var inputEventSequence: UInt64 = 0

    private var presentation: TerminalPresentationState
    private var policy: TerminalSurfacePolicyState
    private var lastLayoutKey: LayoutKey?
    private var lastAppearanceKey: AppearanceKey?
    private var lastEngineKey: EngineConfigKey?
    private var lastInteractionContext: MobileTerminalHostInteractionContext?
    private var lastEffectiveFontSize: CGFloat
    private var isFocused = false
    private var pinchSession: PinchSession?
    private var syncedSnippetsByID: [String: TerminalSnippet] = [:]
    private(set) var currentLayoutSnapshot: TerminalLayoutSnapshot

    init(initialSize: TerminalSize, initialFontSize: CGFloat) {
        self.lastEffectiveFontSize = initialFontSize
        let initialFont = MobileTerminalAppearancePolicy.fontDescription(
            family: "auto", pointSize: initialFontSize, lineHeightMultiplier: 1.12
        )
        let metrics = MobileTerminalAppearancePolicy.fallbackCellMetrics(for: initialFont, scale: 3.0)
        let cols = max(2, initialSize.cols)
        let rows = max(1, initialSize.rows)
        let drawable = TerminalPixelSize(
            width: max(1, Int((Double(cols) * metrics.widthPoints * 3.0).rounded())),
            height: max(1, Int((Double(rows) * metrics.heightPoints * 3.0).rounded()))
        )
        let layout = TerminalLayoutSnapshot(
            revision: 0, drawableSize: drawable, scale: 3.0,
            cellMetrics: metrics, columns: cols, rows: rows, contentInsets: .zero, subrowOffset: 0
        )
        self.currentLayoutSnapshot = layout
        self.presentation = TerminalPresentationState(
            layout: TerminalLayoutPresentation(layoutRevision: 0, layout: layout, font: initialFont),
            appearance: .default,
            interaction: TerminalInteractionPresentation(interactionRevision: 0, isFocused: false),
            transform: TerminalTransformPresentation(
                transformRevision: 0, drawableSize: drawable, subrowOffset: 0, contentInsets: .zero
            ),
            accessibility: .default
        )
        self.policy = TerminalSurfacePolicyState(
            isVisible: false, isWindowMinimized: false, isAppActive: true, isFocused: false,
            isLowPowerModeEnabled: false, displayMaxRefreshRateHz: 120,
            drawableSize: drawable, accessibility: .default
        )
    }

    // MARK: - Presentation, Policy & Engine Configuration Sync

    func preparePresentationAndConfiguration(
        emitHUDIfFontChanged: Bool,
        forceEngineConfig: Bool = false
    ) -> TerminalEngineConfiguration? {
        guard let owner else { return nil }
        let store = owner.appearanceStore
        let effectiveFont = owner.effectiveFontSize
        if emitHUDIfFontChanged && abs(effectiveFont - lastEffectiveFontSize) >= 0.25 {
            owner.incrementFontHUDRevision()
        }
        lastEffectiveFontSize = effectiveFont

        let visibility = owner.hostView.visibilityState
        let font = MobileTerminalAppearancePolicy.fontDescription(
            family: store.fontFamily, pointSize: effectiveFont, lineHeightMultiplier: store.lineHeightMultiplier
        )
        let currentSubrow = presentation.transform.subrowOffset
        let rawLayout = resolveLayoutSnapshot(font: font, visibility: visibility, subrowOffset: currentSubrow, host: owner.hostView)

        var presentationChanged = applyLayoutUpdateIfNeeded(
            rawLayout: rawLayout, font: font, ligaturesEnabled: store.ligaturesEnabled,
            subrowOffset: currentSubrow, owner: owner
        )
        let themeID = owner.resolvedTerminalThemeID
        if applyAppearanceUpdateIfNeeded(themeID: themeID, isDark: owner.isDarkAppearance, accessibility: owner.accessibilityPreferences) {
            presentationChanged = true
        }
        if presentation.transform.drawableSize != rawLayout.drawableSize
            || presentation.transform.contentInsets != rawLayout.contentInsets {
            transformRevision &+= 1
            presentation.transform = TerminalTransformPresentation(
                transformRevision: transformRevision, drawableSize: rawLayout.drawableSize,
                subrowOffset: currentSubrow, contentInsets: rawLayout.contentInsets,
                clipRect: presentation.transform.clipRect
            )
            presentationChanged = true
        }

        let nextPolicy = TerminalSurfacePolicyState(
            isVisible: visibility.isMountedInWindow && visibility.isVisible,
            isWindowMinimized: false, isAppActive: owner.platformAdapter.isAppActive(),
            isFocused: isFocused, isLowPowerModeEnabled: owner.platformAdapter.isLowPowerModeEnabled(),
            displayMaxRefreshRateHz: visibility.displayMaxRefreshRateHz,
            drawableSize: visibility.drawableSize, accessibility: owner.accessibilityPreferences
        )
        if nextPolicy != policy { policy = nextPolicy; owner.hostView.applyPolicy(nextPolicy) }
        if presentationChanged { owner.hostView.applyPresentation(presentation) }
        return buildEngineConfigurationIfNeeded(store: store, themeID: themeID, isDark: owner.isDarkAppearance, force: forceEngineConfig)
    }

    private func resolveLayoutSnapshot(
        font: TerminalFontDescription, visibility: MobileTerminalHostVisibilityState,
        subrowOffset: Double, host: any MobileTerminalHostView
    ) -> TerminalLayoutSnapshot {
        if let computed = host.computeLayoutSnapshot(for: font, revision: layoutRevision, subrowOffset: subrowOffset) { return computed }
        let scale = max(1.0, visibility.scale)
        let metrics = MobileTerminalAppearancePolicy.fallbackCellMetrics(for: font, scale: scale)
        let drawable = visibility.drawableSize.isEmpty ? currentLayoutSnapshot.drawableSize : visibility.drawableSize
        return TerminalLayoutSnapshot(
            revision: layoutRevision, drawableSize: drawable, scale: scale, cellMetrics: metrics,
            columns: max(2, currentLayoutSnapshot.columns), rows: max(1, currentLayoutSnapshot.rows),
            contentInsets: visibility.contentInsets, subrowOffset: subrowOffset
        )
    }

    private func applyLayoutUpdateIfNeeded(
        rawLayout: TerminalLayoutSnapshot, font: TerminalFontDescription,
        ligaturesEnabled: Bool, subrowOffset: Double, owner: MobileTerminalSessionController
    ) -> Bool {
        let key = LayoutKey(
            font: font, drawableSize: rawLayout.drawableSize, scale: rawLayout.scale,
            contentInsets: rawLayout.contentInsets, columns: max(2, rawLayout.columns),
            rows: max(1, rawLayout.rows), cellMetrics: rawLayout.cellMetrics, ligaturesEnabled: ligaturesEnabled
        )
        guard key != lastLayoutKey else { return false }
        layoutRevision &+= 1
        lastLayoutKey = key
        let normalized = TerminalLayoutSnapshot(
            revision: layoutRevision, drawableSize: rawLayout.drawableSize, scale: rawLayout.scale,
            cellMetrics: rawLayout.cellMetrics, columns: key.columns, rows: key.rows,
            contentInsets: rawLayout.contentInsets, subrowOffset: subrowOffset
        )
        currentLayoutSnapshot = normalized
        presentation.layout = TerminalLayoutPresentation(
            layoutRevision: layoutRevision, layout: normalized, font: font,
            ligaturesEnabled: ligaturesEnabled, customProceduralGlyphsEnabled: true, antiAliasCustomBlockGlyphs: false
        )
        owner.updateGridDimensions(cols: key.columns, rows: key.rows)
        return true
    }

    private func applyAppearanceUpdateIfNeeded(themeID: String, isDark: Bool, accessibility: TerminalAccessibilityPreferences) -> Bool {
        let key = AppearanceKey(themeID: themeID, isDark: isDark, accessibility: accessibility)
        guard key != lastAppearanceKey else { return false }
        appearanceRevision &+= 1
        lastAppearanceKey = key
        presentation.appearance = MobileTerminalAppearancePolicy.appearancePresentation(
            revision: appearanceRevision, themeID: themeID, appIsDark: isDark
        )
        presentation.accessibility = accessibility
        return true
    }

    private func buildEngineConfigurationIfNeeded(store: TerminalAppearanceStore, themeID: String, isDark: Bool, force: Bool) -> TerminalEngineConfiguration? {
        let palette = MobileTerminalAppearancePolicy.enginePalette(forThemeID: themeID, appIsDark: isDark)
        let key = EngineConfigKey(
            drawableSize: currentLayoutSnapshot.drawableSize, scale: currentLayoutSnapshot.scale,
            contentInsets: currentLayoutSnapshot.contentInsets, columns: currentLayoutSnapshot.columns,
            rows: currentLayoutSnapshot.rows, cellMetrics: currentLayoutSnapshot.cellMetrics,
            palette: palette, scrollbackLines: store.scrollbackLines,
            cursorStyle: store.cursorStyle, osc52Policy: store.osc52Policy
        )
        guard force || key != lastEngineKey else { return nil }
        lastEngineKey = key
        configRevision &+= 1
        let engineLayout = TerminalLayoutSnapshot(
            revision: configRevision, drawableSize: currentLayoutSnapshot.drawableSize,
            scale: currentLayoutSnapshot.scale, cellMetrics: currentLayoutSnapshot.cellMetrics,
            columns: currentLayoutSnapshot.columns, rows: currentLayoutSnapshot.rows,
            contentInsets: currentLayoutSnapshot.contentInsets, subrowOffset: 0
        )
        return TerminalEngineConfiguration(
            revision: configRevision, layout: engineLayout, palette: palette,
            scrollbackLines: store.scrollbackLines, cursorStyle: store.cursorStyle, osc52Policy: store.osc52Policy
        )
    }

    func pushInteractionContext(from state: TerminalSessionState) {
        guard let owner else { return }
        let context = MobileTerminalHostInteractionContext(
            isAlternateScreen: state.modes.alternateScreen,
            isMouseReportingEnabled: state.modes.mouseReportingEnabled,
            isMouseButtonMotionEnabled: state.modes.mouseButtonMotionEnabled,
            isMouseAnyMotionEnabled: state.modes.mouseAnyMotionEnabled,
            isWritable: state.canWrite && !owner.isShareCollabLocked,
            isHistoryOnly: state.isHistoryOnly,
            scroll: state.scroll
        )
        let previous = lastInteractionContext
        guard context != previous else { return }
        lastInteractionContext = context
        if (previous?.isWritable == true && !context.isWritable)
            || (previous?.isHistoryOnly != true && context.isHistoryOnly) {
            clearIMEOverlayAndHostComposition()
        }
        owner.hostView.applyInteractionContext(context)
    }

    func resetSubrowOffsetAtomically() {
        guard let owner else { return }
        owner.hostView.cancelScrollInertiaAndResetSubrowOffset()
        updateSubrowOffset(0)
    }

    func updateCustomSnippets(_ snippets: [TerminalSnippet]) {
        guard let owner else { return }
        var map: [String: TerminalSnippet] = [:]
        map.reserveCapacity(snippets.count)
        let projected: [MobileTerminalHostSnippet] = snippets.map { item in
            map[item.id.uuidString] = item
            return item.asHostSnippet
        }
        syncedSnippetsByID = map
        owner.hostView.updateCustomSnippets(projected)
    }

    private func clearIMEOverlayAndHostComposition() {
        guard let owner else { return }
        owner.hostView.clearIMEComposition()
        if presentation.interaction.ime != nil {
            interactionRevision &+= 1
            presentation.interaction.interactionRevision = interactionRevision
            presentation.interaction.ime = nil
            owner.hostView.applyPresentation(presentation)
        }
    }

    private func updateSubrowOffset(_ points: Double) {
        guard let owner else { return }
        let safe = points.isFinite ? points : 0
        guard presentation.transform.subrowOffset != safe else { return }
        transformRevision &+= 1
        presentation.transform.transformRevision = transformRevision
        presentation.transform.subrowOffset = safe
        owner.hostView.applyPresentation(presentation)
    }

    private func recordInputActivity() {
        guard let owner else { return }
        inputEventSequence &+= 1
        interactionRevision &+= 1
        presentation.interaction.interactionRevision = interactionRevision
        presentation.interaction.lastInputEventSequence = inputEventSequence
        presentation.interaction.lastInputActivityTime = ContinuousClock.now
        owner.hostView.applyPresentation(presentation)
    }

    // MARK: - MobileTerminalHostEventReceiver (16 Frozen Boundary Methods)

    func hostView(_ view: any MobileTerminalHostView, didReceiveKey event: TerminalKeyEvent) {
        _ = view
        guard let owner, !owner.isShareCollabLocked else { return }
        recordInputActivity()
        owner.core.send(.key(event))
        if owner.state.canWrite && !owner.isPTYInputLocked {
            owner.workspaceDelegate?.session(owner, didSendBroadcastInput: .key(event))
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didReceiveText text: String) {
        _ = view
        guard let owner, !text.isEmpty, !owner.isShareCollabLocked else { return }
        recordInputActivity()
        owner.core.send(.text(text))
        if owner.state.canWrite && !owner.isPTYInputLocked {
            owner.workspaceDelegate?.session(owner, didSendBroadcastInput: .text(text))
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didReceiveMouse event: TerminalMouseEvent) {
        _ = view; guard let owner, !owner.isShareCollabLocked else { return }
        owner.core.send(.mouse(event))
    }

    func hostView(_ view: any MobileTerminalHostView, didRequestPaste text: String) {
        _ = view; guard let owner else { return }
        owner.handlePasteRequest(text)
    }

    func hostView(_ view: any MobileTerminalHostView, didTriggerShortcut shortcut: MobileTerminalHostShortcut) {
        _ = view
        guard let owner else { return }
        switch shortcut {
        case .newTab, .closeTab, .selectTab, .splitRight, .splitDown, .equalizeSplits, .focusSplitNeighbor:
            owner.workspaceDelegate?.session(owner, didTriggerWorkspaceShortcut: shortcut)
        case .toggleSearch: owner.emitPresentationEvent(.toggleSearch)
        case .searchNext: Task { @MainActor [weak owner] in _ = await owner?.moveSearch(.next) }
        case .searchPrevious: Task { @MainActor [weak owner] in _ = await owner?.moveSearch(.previous) }
        case .openTextSnapshot: owner.emitPresentationEvent(.openTextSnapshot)
        case .openSnippets: owner.emitPresentationEvent(.openSnippets(parameterSnippet: nil))
        case .copySelection:
            Task { @MainActor [weak owner] in
                guard let owner, let text = await owner.selectedText(), !text.isEmpty else { return }
                owner.platformAdapter.writeClipboardText(text)
            }
        case .pasteFromClipboard: owner.requestPasteFromClipboard()
        case .clearScrollback:
            owner.clearScrollback()
            if owner.state.canWrite && !owner.isPTYInputLocked { owner.core.send(.bytes(Data([0x0C]))) }
        case .zoomIn: owner.adjustFontSize(by: 1.0)
        case .zoomOut: owner.adjustFontSize(by: -1.0)
        case .zoomReset: owner.resetFontSize()
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didRequestScroll request: TerminalScrollRequest?, subrowOffsetPoints: Double) {
        _ = view
        guard let owner else { return }
        if let request { owner.core.scroll(request) }
        updateSubrowOffset(subrowOffsetPoints)
    }

    func hostView(_ view: any MobileTerminalHostView, didChangePinchScale scale: Double, anchorPoint: TerminalPoint, phase: MobileTerminalGesturePhase) {
        _ = (view, anchorPoint)
        guard let owner else { return }
        switch phase {
        case .began:
            pinchSession = PinchSession(startEffectiveFontSize: owner.effectiveFontSize, startTemporaryOffset: owner.temporaryFontSizeOffset)
            hostView(owner.hostView, didChangeInteractiveGestureActive: true)
        case .changed:
            guard scale.isFinite, scale > 0 else { return }
            let start = pinchSession ?? PinchSession(startEffectiveFontSize: owner.effectiveFontSize, startTemporaryOffset: owner.temporaryFontSizeOffset)
            pinchSession = start
            owner.applyPinchTargetFontSize(MobileTerminalAppearancePolicy.clampDisplayFontSize(start.startEffectiveFontSize * CGFloat(scale)))
        case .ended:
            pinchSession = nil
            hostView(owner.hostView, didChangeInteractiveGestureActive: false)
            owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
        case .cancelled:
            if let start = pinchSession { owner.restoreTemporaryFontSizeOffset(start.startTemporaryOffset) }
            pinchSession = nil
            hostView(owner.hostView, didChangeInteractiveGestureActive: false)
            owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didActivateLink url: URL) {
        _ = view
        guard let owner else { return }
        if let host = url.host?.lowercased(),
           (host == "localhost" || host == "127.0.0.1" || host == "0.0.0.0"),
           let port = url.port, (1...65535).contains(port) {
            owner.emitPresentationEvent(.openPortForward(port: port))
        } else {
            owner.platformAdapter.openExternalURL(url)
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeInteractiveGestureActive isActive: Bool) {
        _ = view
        guard let owner, presentation.interaction.isInteractiveGestureActive != isActive else { return }
        interactionRevision &+= 1
        presentation.interaction.interactionRevision = interactionRevision
        presentation.interaction.isInteractiveGestureActive = isActive
        owner.hostView.applyPresentation(presentation)
    }

    @discardableResult
    func hostView(_ view: any MobileTerminalHostView, didRequestAnchoredSelection request: TerminalAnchoredSelectionRequest) -> TerminalAnchoredSelectionOutcome {
        _ = view
        guard let owner else { return .rejectedBufferChanged }
        return owner.core.select(request)
    }

    func hostView(_ view: any MobileTerminalHostView, didRequestSelection command: MobileTerminalHostSelectionCommand) {
        _ = view
        guard let owner else { return }
        switch command {
        case .clear: owner.core.select(.clear)
        case .word(let row, let col): owner.core.select(.word(row: row, col: col))
        case .line(let row): owner.core.select(.line(row: row))
        case .all: owner.core.select(.all)
        }
    }

    func hostViewDidRequestCopySelection(_ view: any MobileTerminalHostView) {
        _ = view
        guard let owner else { return }
        Task { @MainActor [weak owner] in
            guard let owner, let text = await owner.selectedText(), !text.isEmpty else { return }
            owner.platformAdapter.writeClipboardText(text)
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didUpdateIMEComposition composition: TerminalIMEComposition?) {
        _ = view
        guard let owner, presentation.interaction.ime != composition else { return }
        interactionRevision &+= 1
        presentation.interaction.interactionRevision = interactionRevision
        presentation.interaction.ime = composition
        if composition != nil { presentation.interaction.lastInputActivityTime = ContinuousClock.now }
        owner.hostView.applyPresentation(presentation)
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeVisibility visibility: MobileTerminalHostVisibilityState) {
        _ = (view, visibility)
        owner?.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeFocus isFocused: Bool) {
        _ = view
        guard let owner else { return }
        self.isFocused = isFocused
        if owner.state.canWrite && !owner.isPTYInputLocked { owner.core.send(.focus(isFocused)) }
        if policy.isFocused != isFocused {
            policy.isFocused = isFocused
            owner.hostView.applyPolicy(policy)
        }
        if presentation.interaction.isFocused != isFocused || isFocused {
            interactionRevision &+= 1
            presentation.interaction.interactionRevision = interactionRevision
            presentation.interaction.isFocused = isFocused
            if isFocused { presentation.interaction.lastInputActivityTime = ContinuousClock.now }
            owner.hostView.applyPresentation(presentation)
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didSelectCustomSnippet snippet: MobileTerminalHostSnippet) {
        _ = view
        guard let owner else { return }
        if let resolved = syncedSnippetsByID[snippet.id] {
            owner.selectCustomSnippet(resolved)
        } else {
            owner.selectCustomSnippet(TerminalSnippet(
                title: snippet.title, commandTemplate: snippet.command,
                category: snippet.category, autoExecute: snippet.autoExecute
            ))
        }
    }
}
